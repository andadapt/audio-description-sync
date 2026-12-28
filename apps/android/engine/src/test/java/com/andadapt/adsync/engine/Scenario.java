package com.andadapt.adsync.engine;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;

/**
 * A made-up viewing: what the microphone hears, what the viewer presses, and where the programme
 * really is. Replayed through this engine by EngineTest, and through both by SwiftCompare.
 */
final class Scenario {
    static final int SR = Fingerprint.SR, CHUNK = SR / 10;

    /** From mic time `at`, episode `ep` plays from soundtrack time `from`; ep -1: not the programme. */
    static final class Part {
        final double at, from, rate;
        final int ep;

        Part(double at, int ep, double from, double rate) { this.at = at; this.ep = ep; this.from = from; this.rate = rate; }
    }

    final String name;
    /** One per line for the Swift program: settle, adverts, speed, narration, only N, start NAME. */
    final List<String> options = new ArrayList<>();
    /** Mic time and what happens: pause, resume, resync, or gap SECONDS. */
    final List<String> actions = new ArrayList<>();
    final List<Part> truth = new ArrayList<>();
    private final List<float[]> sound = new ArrayList<>();
    private final Fixtures fx;
    private int samples;

    Scenario(Fixtures fx, String name, String... options) {
        this.fx = fx;
        this.name = name;
        this.options.addAll(Arrays.asList(options));
    }

    private double now() { return (double) samples / SR; }

    private Scenario add(float[] x) {
        sound.add(x);
        samples += x.length;
        return this;
    }

    Scenario tv(int ep, double from, double to) { return tv(ep, from, to, 1, 1); }

    Scenario tv(int ep, double from, double to, double rate, double pitch) {
        truth.add(new Part(now(), ep, from, rate));
        return add(TestAudio.room(fx.programme[ep].render(from, to, rate, pitch), samples + 7));
    }

    Scenario quiet(double seconds) {
        truth.add(new Part(now(), -1, 0, 1));
        return add(TestAudio.room(new float[(int) (seconds * SR)], samples));
    }

    Scenario advert(double seconds) {
        truth.add(new Part(now(), -1, 0, 1));
        return add(TestAudio.room(new TestAudio().add(4242, 0, seconds, false).render(0, seconds), samples));
    }

    Scenario beep() { return add(SyncEngine.syncChirp()); }

    /** The viewer does something now. */
    Scenario press(String action) {
        actions.add(String.format(Locale.ROOT, "%.3f %s", now(), action));
        return this;
    }

    float[] sound() { return TestAudio.join(sound.toArray(new float[0][])); }

    /** Where the programme really is after `micTime` seconds of sound: {episode, time}; -1 if not on. */
    double[] at(double micTime) {
        Part p = truth.get(0);
        for (Part q : truth) if (q.at <= micTime + 1e-9) p = q;
        return new double[] {p.ep, p.from + (micTime - p.at) * p.rate};
    }

    /** What the engine showed after each tenth of a second. */
    static final class Moment {
        double time, position;
        int episode;
        boolean confident, inAdvert;
    }

    static final class Result {
        final List<SyncEvent> events = new ArrayList<>();
        final List<Moment> moments = new ArrayList<>();
        SpeedVariant variant;
    }

    Result run(FingerprintCatalog cat) {
        Result r = new Result();
        SyncEngine e = new SyncEngine(cat);
        e.onEvent(r.events::add);
        for (String o : options) {
            if (o.equals("settle")) e.setSettleSeconds(SyncEngine.SETTLE_S);
            else if (o.equals("adverts")) e.setDetectAdverts(true);
            else if (o.equals("speed")) e.setMatchSpeed(true);
            else if (o.equals("narration")) e.setNarration(new double[][][] {Fixtures.NARRATION, Fixtures.NARRATION, Fixtures.NARRATION});
            else if (o.startsWith("only ")) e.setOnlyEpisode(Integer.parseInt(o.substring(5)));
            else if (o.startsWith("start ")) e.startVariant(SpeedVariant.named(o.substring(6)));
            else throw new IllegalArgumentException(o);
        }
        float[] x = sound();
        int next = 0;
        for (int i = 0; i < x.length; i += CHUNK) {
            for (; next < actions.size(); next++) {
                String[] a = actions.get(next).split(" ");
                if (Double.parseDouble(a[0]) > (double) i / SR + 1e-9) break;
                if (a[1].equals("pause")) e.pause();
                else if (a[1].equals("resume")) e.resync(true);
                else if (a[1].equals("resync")) e.resync(false);
                else e.noteGap(Double.parseDouble(a[2]));
            }
            int j = Math.min(x.length, i + CHUNK);
            e.append(Arrays.copyOfRange(x, i, j), (double) j / SR);
            Moment m = new Moment();
            m.time = (double) j / SR;
            m.episode = e.episode();
            m.position = e.positionAt(m.time);
            m.confident = e.confident();
            m.inAdvert = e.inAdvert();
            r.moments.add(m);
        }
        r.variant = e.variant();
        return r;
    }

    static List<Scenario> all(Fixtures fx) {
        List<Scenario> s = new ArrayList<>();
        s.add(new Scenario(fx, "watching with a pause and a skip", "settle", "narration")
                .tv(1, 40, 85).press("pause").quiet(20).press("resume").tv(1, 85, 125).press("resync").tv(1, 20, 55));
        // The describer is due to be talking at the second skip, so the engine holds on longer there.
        s.add(new Scenario(fx, "following by itself", "narration").tv(0, 45, 80).quiet(12).tv(0, 80, 105).tv(0, 150, 175).tv(2, 60, 85));
        s.add(new Scenario(fx, "an advert break", "settle", "adverts", "narration").tv(2, 30, 75).advert(40).tv(2, 75, 110));
        s.add(new Scenario(fx, "a gap in the sound", "settle", "narration").tv(1, 60, 90).press("gap 12").tv(1, 102, 130));
        s.add(new Scenario(fx, "the shared opening, episode chosen", "settle", "narration", "only 2").tv(2, 0, 28));
        s.add(new Scenario(fx, "the shared opening, episode not chosen", "settle", "narration").tv(2, 0, 28));
        s.add(new Scenario(fx, "a small jump while settled", "settle", "narration").tv(0, 35, 80).tv(0, 81.5, 118));
        s.add(new Scenario(fx, "the test rig's beep").quiet(2.2).beep().tv(0, 65, 75));
        for (SpeedVariant v : SpeedVariant.ALL) {
            if (v == SpeedVariant.NORMAL) continue;
            s.add(new Scenario(fx, "speed: " + v.name, "speed", "settle", "narration").tv(1, 64, 104, v.rate, 1 / v.pitch));
        }
        SpeedVariant pal = SpeedVariant.ALL.get(2);
        s.add(new Scenario(fx, "speed remembered, with a pause and a gap", "speed", "settle", "narration", "start " + pal.name)
                .tv(1, 64, 95, pal.rate, 1 / pal.pitch).press("pause").quiet(9).press("resume").tv(1, 95, 115, pal.rate, 1 / pal.pitch)
                .press("gap 5").tv(1, 115 + 5 * pal.rate, 140, pal.rate, 1 / pal.pitch));
        s.add(new Scenario(fx, "speed matching on, normal speed", "speed", "settle", "narration").tv(0, 64, 94));
        return s;
    }
}
