package com.andadapt.adsync.engine;

import java.nio.ShortBuffer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * The fingerprints of a season (or one film), and the look-ups on them. A port of the class of the
 * same name in Sync.swift. The episodes are searched one by one instead of being merged into one
 * list, so they can stay in their files; the votes come out the same.
 */
public final class FingerprintCatalog {
    static final int MIN_VOTES = 5;
    // Votes are counted per episode and start frame, packed into one number.
    private static final long PER_EPISODE = 100_000_000L, ZERO_FRAME = 50_000_000L;

    private final List<EpisodeFingerprints> episodes;
    private final Correlator correlator = new Correlator();

    public FingerprintCatalog(List<EpisodeFingerprints> episodes) { this.episodes = new ArrayList<>(episodes); }

    public int count() { return episodes.size(); }

    public String name(int episode) { return episodes.get(episode).name; }

    public double duration(int episode) { return episodes.get(episode).duration(); }

    /** Where a piece of sound comes from. */
    public static final class Match {
        public final int episode;
        /** Soundtrack time of the piece's first sample. */
        public final double time;
        public final int votes;
        /** How surely the sound itself lines up there. */
        public final double verify;
        /** Votes for the best other place. Shared openings and repeated music give a close one. */
        public final int runnerUp;

        Match(int episode, double time, int votes, double verify, int runnerUp) {
            this.episode = episode;
            this.time = time;
            this.votes = votes;
            this.verify = verify;
            this.runnerUp = runnerUp;
        }

        public boolean distinctive() { return votes >= 2 * MIN_VOTES && votes >= 2 * runnerUp; }
    }

    /** What an advert check found: loud points, votes at the expected place, and at the best place. */
    static final class Evidence {
        final int peaks, near, best;

        Evidence(int peaks, int near, int best) { this.peaks = peaks; this.near = near; this.best = best; }
    }

    /** Votes in order of place: place[i] got n[i]. */
    private static final class Votes {
        long[] place = new long[0];
        int[] n = new int[0];

        /** With one frame either side, as the place can be out by one. */
        int around(int i) {
            int s = n[i];
            if (i > 0 && place[i - 1] == place[i] - 1) s += n[i - 1];
            if (i + 1 < n.length && place[i + 1] == place[i] + 1) s += n[i + 1];
            return s;
        }
    }

    private Votes vote(long[] hashes, Integer only) {
        long[] keys = new long[1024];
        int count = 0;
        for (int e = 0; e < episodes.size(); e++) {
            if (only != null && only != e) continue;
            EpisodeFingerprints ep = episodes.get(e);
            int size = ep.hashCount();
            for (long v : hashes) {
                int h = (int) (v >>> 32), t = (int) v;
                for (int i = ep.lowerBound(h); i < size && ep.hash.get(i) == h; i++) {
                    if (count == keys.length) keys = Arrays.copyOf(keys, count * 2);
                    keys[count++] = e * PER_EPISODE + (ep.time.get(i) - t) + ZERO_FRAME;
                }
            }
        }
        Arrays.sort(keys, 0, count);
        Votes out = new Votes();
        out.place = new long[count];
        out.n = new int[count];
        int used = 0;
        for (int i = 0; i < count; i++) {
            if (used == 0 || out.place[used - 1] != keys[i]) out.place[used++] = keys[i];
            out.n[used - 1]++;
        }
        out.place = Arrays.copyOf(out.place, used);
        out.n = Arrays.copyOf(out.n, used);
        return out;
    }

    /** Where does this sound come from? Null if nowhere. `only`: search this episode alone. */
    public Match query(float[] q, Integer only) {
        Votes v = vote(Fingerprint.hashes(Fingerprint.peaksOf(q)), only);
        if (v.n.length == 0) return null;
        int best = 0, votes = 0, second = 0;
        for (int i = 0; i < v.n.length; i++) if (v.around(i) > votes) { votes = v.around(i); best = i; }   // ties: the lowest
        long key = v.place[best];
        for (int i = 0; i < v.n.length; i++) {
            if (v.place[i] / PER_EPISODE == key / PER_EPISODE && Math.abs(v.place[i] - key) <= 40) continue;
            second = Math.max(second, v.around(i));
        }
        int ep = (int) (key / PER_EPISODE);
        double about = (double) (key % PER_EPISODE - ZERO_FRAME) * Fingerprint.HOP / Fingerprint.SR;
        Place p = refine(q, ep, about, 0.1);
        return new Match(ep, p.time, votes, p.confidence, second);
    }

    Evidence probe(float[] q, Integer only, int ep, double time) {
        Fingerprint.Peaks pk = Fingerprint.peaksOf(q);
        Votes v = vote(Fingerprint.hashes(pk), only);
        long expected = ep * PER_EPISODE + Math.round(time * Fingerprint.SR / Fingerprint.HOP) + ZERO_FRAME;
        int near = 0, best = 0;
        for (int i = 0; i < v.n.length; i++) {
            if (Math.abs(v.place[i] - expected) <= 3) near += v.n[i];
            best = Math.max(best, v.around(i));
        }
        return new Evidence(pk.count, near, best);
    }

    static final class Place {
        final double time, confidence;

        Place(double time, double confidence) { this.time = time; this.confidence = confidence; }
    }

    /** The exact place of q in the soundtrack, within `search` seconds of `around`. */
    synchronized Place refine(float[] q, int ep, double around, double search) {
        ShortBuffer ref = episodes.get(ep).audio.duplicate();
        int a = Math.max(0, (int) ((around - search) * Fingerprint.SR));
        int b = Math.min(ref.limit(), a + q.length + (int) (2 * search * Fingerprint.SR));
        if (b - a <= q.length / 2) return new Place(around, 0);
        short[] raw = new short[b - a];
        float[] r = new float[b - a];
        ref.position(a);
        ref.get(raw);
        for (int k = 0; k < r.length; k++) r[k] = (float) raw[k] / 32767;
        Correlator.Fit f = correlator.phat(q, r, b - a);
        return new Place((double) (a + f.lag) / Fingerprint.SR, f.quality);
    }
}
