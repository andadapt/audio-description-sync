package com.andadapt.adsync.engine;

import java.util.ArrayList;
import java.util.List;
import java.util.Random;

/** Made-up sound for the tests: overlapping notes and clatter, the same every time for a seed. */
final class TestAudio {
    private static final class Note {
        double at, length, loud;
        double[] freq, gain, phase;
    }

    private final List<Note> notes = new ArrayList<>();

    /** Notes from `from` to `to` seconds. `voice`: closer together, in a speaking range. */
    TestAudio add(long seed, double from, double to, boolean voice) {
        Random r = new Random(seed);
        for (double t = from; t < to - 0.7; t += (voice ? 0.06 : 0.04) + r.nextDouble() * (voice ? 0.12 : 0.22)) {
            Note n = new Note();
            n.at = t;
            n.length = 0.08 + r.nextDouble() * (voice ? 0.2 : 0.6);
            n.loud = 0.02 + 0.1 * r.nextDouble() * r.nextDouble();
            boolean clatter = r.nextInt(3) == 0;
            int parts = clatter ? 14 : 7;
            double base = voice ? 110 + 160 * r.nextDouble() : 90 * Math.pow(12, r.nextDouble());
            n.freq = new double[parts];
            n.gain = new double[parts];
            n.phase = new double[parts];
            for (int k = 0; k < parts; k++) {
                n.freq[k] = clatter ? 200 * Math.pow(25, r.nextDouble()) : base * (k + 1);
                n.gain[k] = clatter ? 0.4 : (0.3 + r.nextDouble()) / (1 + 0.4 * k);
                n.phase[k] = 2 * Math.PI * r.nextDouble();
            }
            notes.add(n);
        }
        return this;
    }

    /** Seconds a to b of the sound, played `rate` times faster and with its pitch times `pitch`. */
    float[] render(double a, double b, double rate, double pitch) {
        int sr = Fingerprint.SR;
        double[] out = new double[(int) Math.round((b - a) / rate * sr)];
        for (Note n : notes) {
            int first = (int) Math.ceil((n.at - a) / rate * sr), last = (int) ((n.at + n.length - a) / rate * sr);
            for (int k = 0; k < n.freq.length; k++) {
                double f = n.freq[k] * pitch;
                if (f > 7500) continue;
                double w = 2 * Math.PI * f / sr, start = (n.at - a) / rate * sr;
                for (int i = Math.max(0, first); i < Math.min(out.length, last); i++) {
                    double since = i - start, part = since * rate / sr / n.length;
                    double env = Math.min(1, part * 12) * (1 - part) * n.loud * n.gain[k];
                    out[i] += env * Math.sin(w * since + n.phase[k]);
                }
            }
        }
        float[] y = new float[out.length];
        for (int i = 0; i < y.length; i++) y[i] = (float) Math.max(-1, Math.min(1, out[i]));
        return y;
    }

    float[] render(double a, double b) { return render(a, b, 1, 1); }

    /** As a phone across the room would hear it: quieter, with echoes and some hiss. */
    static float[] room(float[] x, long seed) {
        Random r = new Random(seed);
        float[] y = new float[x.length];
        for (int i = 0; i < x.length; i++) {
            y[i] = (float) (0.4 * x[i] + (i >= 640 ? 0.14 * x[i - 640] : 0) + (i >= 1500 ? 0.08 * x[i - 1500] : 0) + 0.002 * r.nextGaussian());
        }
        return y;
    }

    static float[] join(float[]... parts) {
        int n = 0;
        for (float[] p : parts) n += p.length;
        float[] out = new float[n];
        n = 0;
        for (float[] p : parts) { System.arraycopy(p, 0, out, n, p.length); n += p.length; }
        return out;
    }

    /** A described soundtrack: the programme turned down under each stretch of describer. */
    static float[] described(float[] programme, double[][] narration, long seed) {
        TestAudio voice = new TestAudio();
        for (double[] n : narration) voice.add(seed++, n[0], n[1], true);
        float[] v = voice.render(0, (double) programme.length / Fingerprint.SR), out = programme.clone();
        for (double[] n : narration) for (int i = (int) (n[0] * Fingerprint.SR); i < (int) (n[1] * Fingerprint.SR); i++) out[i] = 0.35f * programme[i] + 1.5f * v[i];
        return out;
    }
}
