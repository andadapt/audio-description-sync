package com.andadapt.adsync.engine;

import java.util.HashMap;
import java.util.Map;

/** Lines two pieces of sound up exactly. Not safe to share between threads. */
final class Correlator {
    /** Where the best fit is, in samples, and how good it is. */
    static final class Fit {
        final int lag;
        final double quality;

        Fit(int lag, double quality) { this.lag = lag; this.quality = quality; }
    }

    private static final class Work {
        final RealFft fft;
        final double[] ar, ai, rr, ri, out;

        Work(int n) {
            fft = new RealFft(n);
            ar = new double[n / 2]; ai = new double[n / 2];
            rr = new double[n / 2]; ri = new double[n / 2];
            out = new double[n];
        }
    }

    private final Map<Integer, Work> works = new HashMap<>();

    private Work work(int length) {
        int n = 4;
        while (n < length) n *= 2;
        Work w = works.get(n);
        if (w == null) works.put(n, w = new Work(n));
        return w;
    }

    /** conj(A) * B; whitened, every frequency counts the same. */
    private static void cross(Work w, float[] a, float[] b, boolean whiten) {
        int half = w.rr.length;
        w.fft.forward(a, a.length);
        System.arraycopy(w.fft.re, 0, w.ar, 0, half);
        System.arraycopy(w.fft.im, 0, w.ai, 0, half);
        w.fft.forward(b, b.length);
        double[] br = w.fft.re, bi = w.fft.im;
        for (int k = 1; k < half; k++) {
            double re = w.ar[k] * br[k] + w.ai[k] * bi[k], im = w.ar[k] * bi[k] - w.ai[k] * br[k];
            double m = whiten ? Math.sqrt(re * re + im * im) + 1e-9 : 1;
            w.rr[k] = re / m;
            w.ri[k] = im / m;
        }
        double dc = w.ar[0] * br[0], ny = w.ai[0] * bi[0];
        w.rr[0] = whiten ? (dc >= 0 ? 1 : -1) : dc;
        w.ri[0] = whiten ? (ny >= 0 ? 1 : -1) : ny;
        w.fft.inverse(w.rr, w.ri, w.out);
    }

    /** The lag at which a[n] is most like b[n + lag], and how far it stands above any other lag. */
    Fit phat(float[] a, float[] b, int maxLag) {
        Work w = work(a.length + b.length);
        cross(w, a, b, true);
        double[] out = w.out;
        int span = Math.min(maxLag, out.length), k = 0;
        double peak = Double.NEGATIVE_INFINITY, second = 1e-9;
        for (int i = 0; i < span; i++) if (out[i] > peak) { peak = out[i]; k = i; }
        for (int i = 0; i < span; i++) if (Math.abs(i - k) > 50 && out[i] > second) second = out[i];
        return new Fit(k, peak / second);
    }

    /** Where t fits best inside x, and how well (0 to 1). Unlike phat, it copes with a room's echo. */
    Fit matchedFilter(float[] t, float[] x) {
        int m = t.length, n = x.length;
        if (n < m) return new Fit(0, 0);
        Work w = work(m + n);
        cross(w, t, x, false);
        double energy = 0, inWindow = 0, bestV = -1;
        for (float v : t) energy += (double) v * v;
        for (int i = 0; i < m; i++) inWindow += (double) x[i] * x[i];
        double scale = 1.0 / (4.0 * (w.out.length / 2));        // both transforms are doubled; the inverse isn't divided
        int best = 0;
        for (int k = 0; k <= n - m; k++) {
            double e = inWindow * energy, v = e > 1e-12 ? w.out[k] * scale / Math.sqrt(e) : 0;
            if (v > bestV) { bestV = v; best = k; }
            if (k < n - m) inWindow += (double) x[k + m] * x[k + m] - (double) x[k] * x[k];
        }
        return new Fit(best, bestV);
    }
}
