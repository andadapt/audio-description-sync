package com.andadapt.adsync.engine;

import java.util.ArrayList;
import java.util.List;
import java.util.function.Consumer;

/**
 * Finds which episode the TV is playing and where, from the microphone's sound, and stays with it.
 * A port of SyncEngine in apps/ios/Shared/Sync.swift, whose comments explain how each number was
 * chosen. Give it sound with append; it decides when to look things up and calls onEvent.
 *
 * Use it from one thread: append does the look-ups itself, so not the thread that runs the screen or
 * the one that must keep reading the microphone.
 *
 * When the TV runs at another speed than the soundtrack, the sound is converted before anything else
 * sees it, so all times in here are soundtrack seconds unless they say otherwise.
 */
public final class SyncEngine {
    /** For watch-through mode: keep checking this long after finding the place, then go with the show. */
    public static final double SETTLE_S = 15;

    private static final int SR = Fingerprint.SR;
    private static final double LOOKUP_S = 4, LOOKUP_LONG_S = 8, VERIFY_MIN = 1.2, LOCK_WINDOW = 3.5, RECENT_S = 3;
    private static final double TRACK_EVERY = 1, TRACK_S = 4, TRACK_SEARCH = 1, TRACK_TOL = 0.03, TRACK_SURE = 3, RECENT_TRACK_S = 2;
    private static final int LOST_AFTER = 3;
    private static final double NEAR_JUMP_S = 8;
    private static final double FREE_NUDGE_MAX = 0.05, FREE_CHECK_EVERY = 2, FREE_LOOKUP_EVERY = 6, FREE_SHIFT_MAX = 2.5, FREE_WEAK = 2;
    private static final double COAST_NARRATION = 0.25, COAST_MAX = 10, COAST_LEVEL = 0.25;
    private static final int AD_MIN_PEAKS = 120, AD_MAX_VOTES = 20, AD_MAX_NEAR = 4, AD_CHECKS = 4;
    private static final double AD_WINDOW_S = 8, AD_WEAK = 2, AD_LEVEL = 0.5, AD_CATCHUP_MIN = 5, AD_CATCHUP_MAX = 180;
    private static final double PROBE_S = 8, PROBE_EVERY = 2, PROBE_LEAD = 1.5, PROBE_AGAIN_S = 15;
    private static final int PROBE_MIN_VOTES = 20;
    private static final double CHIRP_EVERY = 0.5, CHIRP_WINDOW = 1, CHIRP_MIN = 0.15;
    private static final int KEEP = 12 * SR;

    /** An episode and a soundtrack time: for a lock, the time at the first sample heard. */
    private static final class Spot {
        final int ep;
        final double time;

        Spot(int ep, double time) { this.ep = ep; this.time = time; }

        boolean near(int episode, double t, double within) { return ep == episode && Math.abs(time - t) < within; }
    }

    private static final class Candidate {
        final Spot start;
        final long at;

        Candidate(Spot start, long at) { this.start = start; this.at = at; }
    }

    // Settings
    private final FingerprintCatalog catalog;
    private Consumer<SyncEvent> onEvent = e -> {};
    private double[][][] narration = new double[0][][];
    private Double settleSeconds;
    private Integer onlyEpisode;
    private boolean detectAdverts, matchSpeed;

    // Sound heard
    private final SampleBuffer buf = new SampleBuffer();        // the last 12 s
    private long bufStart, heard;                               // in samples since the start
    private long nextStep = samples(LOOKUP_S), nextChirp = samples(CHIRP_WINDOW), lastChirp = -SR;
    private final float[] chirp = syncChirp();
    private final Correlator chirpFinder = new Correlator();
    private double lastWall;

    // Following
    private final List<Candidate> candidates = new ArrayList<>();
    private Spot locked, challenger, hint;                      // hint: where the programme was when paused
    private double lockedAt, lastFreeLookup, lastFreeConfidence = TRACK_SURE;
    private int failures;
    private boolean recentOK, paused, distinctConfirmed;
    private Double coastSince, micLevel;

    // Adverts
    private int adChecks;
    private Spot adFrom, beforeAdvert;
    private boolean inAdvert;

    // Speed matching. These times are real seconds.
    private SpeedVariant variant = SpeedVariant.NORMAL;
    private SpeedWarp warp;
    private final SampleBuffer raw = new SampleBuffer();        // the last PROBE_S as heard, while probing
    private int rawSinceProbe;
    private boolean probing;
    private SpeedVariant winner;
    private Spot winnerPlace;
    private double winnerAt, rawHeard, lastFollowing;

    public SyncEngine(FingerprintCatalog catalog) { this.catalog = catalog; }

    /**
     * Called with each entry in the log, on the thread that called append. The engine is part way
     * through its work then, so don't call pause, resync or the like from here.
     */
    public void onEvent(Consumer<SyncEvent> listener) { onEvent = listener; }

    /** When the describer talks: for each episode in the catalog, {start, end} pairs in seconds. */
    public void setNarration(double[][][] intervals) { narration = intervals; }

    /**
     * Watch-through mode: once the programme has been followed for this long, assume it simply plays
     * on, until the viewer pauses or re-syncs. Null: follow skips and let go in pauses and adverts.
     */
    public void setSettleSeconds(Double seconds) { settleSeconds = seconds; }

    /** Search only this episode; null to work out which it is. */
    public void setOnlyEpisode(Integer episode) { onlyEpisode = episode; }

    /** In watch-through mode, notice advert breaks and wait for the programme to come back. */
    public void setDetectAdverts(boolean on) { detectAdverts = on; }

    /** Work out whether the TV's version runs at another speed or pitch than the soundtrack. */
    public void setMatchSpeed(boolean on) {
        if (on == matchSpeed) return;
        matchSpeed = on;
        probing = on;
        forgetProbe();
        if (!on) setVariant(SpeedVariant.NORMAL, null, -1);
    }

    /** Start with the variant this title needed last time (it's still checked). */
    public void startVariant(SpeedVariant v) {
        if (!matchSpeed) return;
        variant = v;
        warp = v == SpeedVariant.NORMAL ? null : new SpeedWarp(v);
    }

    public SpeedVariant variant() { return variant; }

    public boolean paused() { return paused; }

    /** In an advert break, waiting for the programme to come back. */
    public boolean inAdvert() { return inAdvert; }

    /** The episode being followed, or -1. */
    public int episode() { return locked == null ? -1 : locked.ep; }

    /**
     * Soundtrack time at this moment on the clock given to append; NaN if not following. Use this for
     * playback: it allows for the sound still inside the speed conversion (up to about a tenth of a second).
     */
    public double positionAt(double wall) { return position() + (wall - lastWall) * variant.rate; }

    private double position() { return locked == null ? Double.NaN : locked.time + seconds(heard); }

    /** Following, and the latest checks passed: safe to play narration. */
    public boolean confident() {
        return locked != null && adChecks < 2
                && (freeRunning() || (failures == 0 && recentOK && (settleSeconds == null || distinctConfirmed)));
    }

    /** Following in watch-through mode, and settled. */
    public boolean freeRunning() {
        return settleSeconds != null && locked != null && distinctConfirmed && seconds(heard) - lockedAt >= settleSeconds;
    }

    // What the viewer and the phone do

    /** Give it sound as heard, mono at 16,000 samples a second. wallAtEnd: when the last sample was heard. */
    public void append(float[] x, double wallAtEnd) {
        convert(x, wallAtEnd);
        if (!matchSpeed) return;
        rawHeard += (double) x.length / SR;
        if (locked != null || inAdvert || paused) lastFollowing = rawHeard;
        if (!probing && rawHeard - lastFollowing > PROBE_AGAIN_S) { probing = true; winner = null; }
        if (!probing || paused || inAdvert) { raw.clear(); rawSinceProbe = 0; return; }
        raw.add(x);
        rawSinceProbe += x.length;
        int keep = (int) samples(PROBE_S);
        if (raw.size() > keep) raw.drop(raw.size() - keep);
        if (raw.size() == keep && rawSinceProbe >= samples(PROBE_EVERY)) { rawSinceProbe = 0; probeSpeed(wallAtEnd); }
    }

    /** The viewer paused: stop following and remember where we were. */
    public void pause() {
        if (paused) return;
        if (locked != null) hint = new Spot(locked.ep, position());
        paused = true;
        endAdvert();
        letGo();
        candidates.clear();
        challenger = null;
        log("paused", lastWall, heard, hint, -1, Double.NaN);
    }

    /**
     * Find the programme again. nearLast: after a pause, expect it near where it was, so one good
     * look-up there is enough. Otherwise search from scratch, after an advert, a skip or a new episode.
     */
    public void resync(boolean nearLast) {
        forgetProbe();
        if (!nearLast) {
            if (matchSpeed) probing = true;
            hint = null;
        } else if (!paused && locked != null) {
            hint = new Spot(locked.ep, position());
        }
        paused = false;
        endAdvert();
        letGo();
        candidates.clear();
        challenger = null;
        listenAfresh();
        log("resync", lastWall, heard, hint, -1, Double.NaN);
    }

    /**
     * No sound came for this many real seconds (a phone call took the microphone, say). The TV played
     * on, so move on by as much, then check before trusting it.
     */
    public void noteGap(double seconds) {
        if (!(seconds > 0)) return;
        heard += (long) (seconds * variant.rate * SR);
        if (warp != null) warp = new SpeedWarp(variant);
        forgetProbe();
        nextChirp = heard;
        log("gap", lastWall, heard, locked == null ? null : new Spot(locked.ep, position()), -1, seconds);
        if (!paused && locked != null) resync(true); else listenAfresh();
    }

    // Changing state

    private void letGo() {
        locked = null;
        failures = 0;
        recentOK = false;
        coastSince = null;
        distinctConfirmed = false;
    }

    private void endAdvert() {
        inAdvert = false;
        adChecks = 0;
        adFrom = null;
    }

    private void lock(Spot start, double now, boolean distinct) {
        locked = start;
        lockedAt = now;
        failures = 0;
        recentOK = true;
        distinctConfirmed = distinct;
        challenger = null;
    }

    /** Use only sound from now on. */
    private void listenAfresh() {
        buf.clear();
        bufStart = heard;
        nextStep = heard + samples(LOOKUP_S);
    }

    private void forgetProbe() {
        raw.clear();
        rawSinceProbe = 0;
        winner = null;
    }

    // Speed matching

    /** Change the conversion. Timings from the old one mean nothing now, so find the programme again. */
    private void setVariant(SpeedVariant v, Spot near, int votes) {
        if (v == variant) return;
        variant = v;
        warp = v == SpeedVariant.NORMAL ? null : new SpeedWarp(v);
        letGo();
        candidates.clear();
        challenger = null;
        endAdvert();
        micLevel = null;
        hint = near;
        listenAfresh();
        nextChirp = heard + samples(CHIRP_WINDOW);
        onEvent.accept(new SyncEvent(lastWall, seconds(heard), "speed", v.name, false, near == null ? -1 : near.ep,
                near == null ? Double.NaN : near.time, votes, Double.NaN, v.rate));
    }

    /**
     * Look the last PROBE_S up as every variant would hear it. The right one gets far more votes; two
     * wins in a row that agree on the place decide it.
     */
    private void probeSpeed(double wall) {
        float[] all = raw.copy(0, raw.size());
        FingerprintCatalog.Match best = null;
        SpeedVariant v = null;
        int second = 0;
        for (SpeedVariant t : SpeedVariant.ALL) {
            FingerprintCatalog.Match m = catalog.query(t == SpeedVariant.NORMAL ? all : new SpeedWarp(t).process(all), onlyEpisode);
            if (m == null) continue;
            if (best == null || m.votes > best.votes) {
                if (best != null) second = best.votes;
                best = m;
                v = t;
            } else {
                second = Math.max(second, m.votes);
            }
        }
        if (best == null || best.votes < PROBE_MIN_VOTES || !best.distinctive() || best.votes < PROBE_LEAD * second) { winner = null; return; }
        double time = best.time + seconds(all.length) * v.rate;             // soundtrack time now
        boolean again = winner == v && winnerPlace.near(best.episode, time - (rawHeard - winnerAt) * v.rate, 0.15);
        winner = v;
        winnerPlace = new Spot(best.episode, time);
        winnerAt = rawHeard;
        if (!again) return;
        probing = false;
        if (v == variant) return;
        setVariant(v, winnerPlace, best.votes);
        // Give the engine the sound just heard, converted, so it finds its place at once.
        int chunk = SR / 10;
        for (int i = 0; i < all.length; i += chunk) {
            int j = Math.min(all.length, i + chunk);
            convert(java.util.Arrays.copyOfRange(all, i, j), wall - seconds(all.length - j));
        }
    }

    private void convert(float[] x, double wallAtEnd) {
        if (warp == null) { feed(x, wallAtEnd); return; }
        float[] y = warp.process(x);
        if (y.length > 0) feed(y, wallAtEnd - warp.delay());
    }

    // Listening

    private void feed(float[] x, double wallAtEnd) {
        lastWall = wallAtEnd;
        buf.add(x);
        heard += x.length;
        if (buf.size() > KEEP) { int d = buf.size() - KEEP; buf.drop(d); bufStart += d; }
        for (; heard >= nextChirp; nextChirp += samples(CHIRP_EVERY)) {
            detectChirp(wallAtEnd - seconds(heard - nextChirp) / variant.rate, nextChirp);
        }
        while (heard >= nextStep) {
            step(wallAtEnd - seconds(heard - nextStep) / variant.rate, nextStep);
            nextStep += samples(freeRunning() ? FREE_CHECK_EVERY : TRACK_EVERY);
        }
    }

    private float[] window(long end, double seconds) {
        int n = (int) samples(seconds);
        long a = end - n - bufStart;
        return a < 0 || a + n > buf.size() ? null : buf.copy((int) a, n);
    }

    private void log(String kind, double wall, long end, Spot at, int votes, double verify) {
        onEvent.accept(new SyncEvent(wall, seconds(end), kind, locked == null ? "searching" : failures == 0 ? "locked" : "doubtful",
                confident(), at == null ? -1 : at.ep, at == null ? Double.NaN : at.time, votes, verify, variant.rate));
    }

    private void detectChirp(double wall, long end) {
        float[] w = window(end, CHIRP_WINDOW);
        if (w == null) return;
        Correlator.Fit f = chirpFinder.matchedFilter(chirp, w);
        if (f.quality < CHIRP_MIN) return;
        long start = end - w.length + f.lag;
        if (start - lastChirp <= samples(0.3)) return;
        lastChirp = start;
        onEvent.accept(new SyncEvent(wall - seconds(end - start), seconds(start), "chirp", locked == null ? "searching" : "locked",
                false, -1, Double.NaN, -1, f.quality, 1));
    }

    /** The test rig's beep, which lines up the clocks in a recording: 0.5 s rising from 500 Hz to 4 kHz. */
    static float[] syncChirp() {
        int n = SR / 2;
        float[] x = new float[n];
        for (int i = 0; i < n; i++) {
            double t = (double) i / SR, w = 0.5 - 0.5 * Math.cos(2 * Math.PI * i / (n - 1));
            x[i] = (float) (0.5 * Math.sin(2 * Math.PI * (500 * t + 3500 * t * t)) * w);
        }
        return x;
    }

    // Following

    private void step(double wall, long end) {
        if (paused) return;
        if (freeRunning()) { freeStep(wall, end); return; }
        double now = seconds(end);
        // Watch-through mode, not yet sure of the episode: keep looking things up while following.
        boolean wantLookup = settleSeconds != null && locked != null && !distinctConfirmed;
        float[] w = locked == null ? null : window(end, TRACK_S);
        if (w != null) {
            int ep = locked.ep;
            double predicted = locked.time + now - TRACK_S;                 // soundtrack time of the window's start
            FingerprintCatalog.Place p = catalog.refine(w, ep, predicted, TRACK_SEARCH);
            if (Math.abs(p.time - predicted) <= TRACK_TOL || p.confidence >= TRACK_SURE) {
                failures = 0;
                coastSince = null;
                noteLevel(w);
                locked = new Spot(ep, p.time - (now - TRACK_S));
                // Quick check on the most recent sound, to notice a jump straight away.
                float[] r = window(end, RECENT_TRACK_S);
                double rp = locked.time + now - RECENT_TRACK_S;
                FingerprintCatalog.Place q = catalog.refine(r, ep, rp, 0.5);
                recentOK = Math.abs(q.time - rp) <= TRACK_TOL || q.confidence >= TRACK_SURE || canCoast(ep, rp, rp + RECENT_TRACK_S, r, now);
                log("track", wall, end, new Spot(ep, p.time + TRACK_S), -1, p.confidence);
                if (!recentOK || wantLookup) lookup(wall, end);
                return;
            }
            Spot expected = new Spot(ep, predicted + TRACK_S);
            if (canCoast(ep, predicted, predicted + TRACK_S, w, now)) {
                // The describer is talking over this stretch: keep to the timeline, keep searching.
                if (coastSince == null) coastSince = now;
                failures = 0;
                recentOK = true;
                log("coast", wall, end, expected, -1, p.confidence);
                lookup(wall, end);
                return;
            }
            failures++;
            recentOK = false;
            log("track", wall, end, expected, -1, p.confidence);
        }
        lookup(wall, end);
        if (locked != null && failures >= LOST_AFTER) {
            letGo();
            log("lost", wall, end, null, -1, Double.NaN);
        }
    }

    /** Just going with the show. Nudge the timing only on a strong, close match. */
    private void freeStep(double wall, long end) {
        double now = seconds(end);
        float[] w = window(end, TRACK_S);
        if (w != null) {
            int ep = locked.ep;
            double predicted = locked.time + now - TRACK_S;
            FingerprintCatalog.Place p = catalog.refine(w, ep, predicted, 0.1);
            if (Math.abs(p.time - predicted) <= FREE_NUDGE_MAX && p.confidence >= TRACK_SURE) locked = new Spot(ep, p.time - (now - TRACK_S));
            lastFreeConfidence = p.confidence;
            failures = 0;
            recentOK = true;
            if (detectAdverts && p.confidence >= AD_WEAK) noteLevel(w);
            log("track", wall, end, new Spot(ep, locked.time + now), -1, p.confidence);
            if (detectAdverts && advertCheck(w, p.confidence, ep, predicted, wall, end)) return;
        }
        // Look the sound up now and then, and at once if the check was weak: the timeline may have
        // jumped, as at an advert break.
        if (lastFreeConfidence < FREE_WEAK || now - lastFreeLookup >= FREE_LOOKUP_EVERY) {
            lastFreeLookup = now;
            lookup(wall, end);
        }
    }

    private void noteLevel(float[] w) { micLevel = micLevel == null ? (Double) rms(w) : (Double) (0.9 * micLevel + 0.1 * rms(w)); }

    private static double rms(float[] w) {
        double sum = 0;
        for (float v : w) sum += (double) v * v;
        return Math.sqrt(sum / w.length);
    }

    private double narrationShare(int ep, double a, double b) {
        if (ep >= narration.length) return 0;
        double sum = 0;
        for (double[] n : narration[ep]) sum += Math.max(0, Math.min(b, n[1]) - Math.max(a, n[0]));
        return sum / (b - a);
    }

    /** May a failed check of soundtrack time a to b be ignored because the describer is talking? */
    private boolean canCoast(int ep, double a, double b, float[] w, double now) {
        if (narrationShare(ep, a, b) < COAST_NARRATION) return false;
        if (micLevel != null && rms(w) < COAST_LEVEL * micLevel) return false;          // it went quiet: paused
        return coastSince == null || now - coastSince <= COAST_MAX;
    }

    /** One check for adverts: busy sound that matches nothing. True if a break has just been noticed. */
    private boolean advertCheck(float[] w, double confidence, int ep, double start, double wall, long end) {
        double level = micLevel == null ? 1 : rms(w) / Math.max(1e-9, micLevel);
        boolean advert = false;
        if (confidence < AD_WEAK && level >= AD_LEVEL) {
            float[] lw = window(end, AD_WINDOW_S);
            if (lw == null) lw = w;
            FingerprintCatalog.Evidence e = catalog.probe(lw, onlyEpisode, ep, start + TRACK_S - seconds(lw.length));
            advert = e.peaks >= AD_MIN_PEAKS && e.near <= AD_MAX_NEAR && e.best <= AD_MAX_VOTES;
        }
        if (!advert) { adChecks = 0; adFrom = null; return false; }
        if (adChecks == 0) adFrom = new Spot(ep, start);
        if (++adChecks < AD_CHECKS) return false;
        // Stop following, and look for the programme near where it stopped, as after a pause.
        hint = adFrom;
        beforeAdvert = locked;
        endAdvert();
        inAdvert = true;
        letGo();
        candidates.clear();
        challenger = null;
        log("advert", wall, end, hint, -1, Double.NaN);
        return true;
    }

    private void lookup(double wall, long end) {
        double now = seconds(end), secs = 0;
        FingerprintCatalog.Match m = null;
        for (double s : new double[] {LOOKUP_S, LOOKUP_LONG_S}) {
            float[] w = window(end, s);
            FingerprintCatalog.Match t = w == null ? null : catalog.query(w, onlyEpisode);
            if (t != null && t.votes >= FingerprintCatalog.MIN_VOTES && t.verify >= VERIFY_MIN) { m = t; secs = s; break; }
        }
        candidates.removeIf(c -> now - seconds(c.at) > LOCK_WINDOW);
        if (m == null) { log("lookup", wall, end, null, -1, Double.NaN); return; }
        Spot start = new Spot(m.episode, m.time - (now - secs));            // implied time at the first sample heard
        Spot here = new Spot(m.episode, m.time + secs);
        log("lookup", wall, end, here, m.votes, m.verify);
        // Watch-through mode: a look-up that could only be this place, and agrees, confirms the lock.
        if (settleSeconds != null && locked != null && locked.near(start.ep, start.time, 0.1)) {
            if (m.distinctive()) distinctConfirmed = true;
            challenger = null;
            return;
        }
        if (freeRunning()) { freeLookup(m, start, here, now, wall, end); return; }

        boolean agrees = false;
        for (Candidate c : candidates) agrees |= c.start.near(start.ep, start.time, 0.1);
        // After a pause, one good look-up close to where we were is enough.
        if (hint != null && hint.ep == here.ep && here.time - hint.time > -30 && here.time - hint.time < 60) agrees = true;
        // After an advert, one on the old timeline means it was the programme all along.
        if (inAdvert && beforeAdvert != null && beforeAdvert.near(start.ep, start.time, 0.5)) agrees = true;
        candidates.add(new Candidate(start, end));
        if (!agrees) return;
        // Confirm against the most recent sound, so a long window can't find a programme that has
        // already stopped.
        float[] w = window(end, RECENT_S);
        if (w == null) return;
        double predicted = start.time + now - RECENT_S;
        FingerprintCatalog.Place p = catalog.refine(w, start.ep, predicted, 0.2);
        if (Math.abs(p.time - predicted) > TRACK_TOL && p.confidence < TRACK_SURE) return;
        if (locked != null) {
            if (locked.near(start.ep, start.time, 0.1)) return;             // says nothing new
            // Repeated music can match a few seconds away while the describer talks here, so don't
            // jump a short way until two checks in a row have failed.
            if (failures < 2 && locked.near(start.ep, start.time, NEAR_JUMP_S)) return;
        }
        lock(start, now, m.distinctive() || inAdvert);
        coastSince = null;
        hint = null;
        inAdvert = false;
        log("lock", wall, end, here, m.votes, m.verify);
    }

    /**
     * A look-up that disagrees while going with the show. Only small moves in the same episode are
     * believed (or, with advert detection, back to where a missed break began), and only when two
     * agree. Anything else is ignored: songs match elsewhere, and real skips are the viewer's to re-sync.
     */
    private void freeLookup(FingerprintCatalog.Match m, Spot start, Spot here, double now, double wall, long end) {
        double behind = locked.time - start.time;
        boolean weak = lastFreeConfidence < FREE_WEAK, sameEpisode = m.distinctive() && locked.ep == start.ep;
        boolean again = challenger != null && challenger.near(start.ep, start.time, 0.1);
        boolean move;
        if (sameEpisode && detectAdverts && behind >= AD_CATCHUP_MIN && behind <= AD_CATCHUP_MAX) {
            move = weak && again;
        } else if (sameEpisode && Math.abs(behind) <= FREE_SHIFT_MAX) {
            move = (weak && m.verify >= TRACK_SURE) || again;
        } else {
            challenger = null;
            return;
        }
        if (!move) { challenger = start; return; }
        lock(start, now, true);
        // The iPhone app leaves the count alone after a small move, which can keep it from playing
        // narration until it next settles.
        adChecks = 0;
        adFrom = null;
        log("lock", wall, end, here, m.votes, m.verify);
    }

    private static long samples(double seconds) { return (long) (seconds * SR); }

    private static double seconds(long samples) { return (double) samples / SR; }
}
