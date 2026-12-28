package com.andadapt.adsync.engine;

/**
 * Converts sound to another speed and pitch as it arrives. Resampling changes the pitch (and the
 * length with it), then overlapping pieces set the length without changing the pitch. Output sample n
 * is input time n / rate. A port from apps/ios/Shared/SpeedMatch.swift.
 */
final class SpeedWarp {
    static final int WINDOW = 1024, HOP = 512, SEARCH = 256;       // 64 ms pieces, moved up to 16 ms

    private final SpeedVariant variant;
    private final double stretch;
    private long consumed, produced;
    // Resampler
    private final SampleBuffer in = new SampleBuffer();
    private long inStart, nextOut;
    // Overlapping pieces
    private final SampleBuffer mid = new SampleBuffer();
    private long midStart, piece, lastPos = -1;                     // lastPos -1: no piece yet
    private final float[] overlap = new float[HOP], window = new float[WINDOW];

    SpeedWarp(SpeedVariant v) {
        variant = v;
        double s = v.rate * v.pitch;
        stretch = Math.abs(s - 1) < 1e-6 ? 1 : s;
        for (int i = 0; i < WINDOW; i++) window[i] = (float) (0.5 - 0.5 * Math.cos(2 * Math.PI * i / WINDOW));
    }

    /** Real seconds of input not yet in the output. */
    double delay() { return (consumed - produced / variant.rate) / Fingerprint.SR; }

    float[] process(float[] x) {
        consumed += x.length;
        float[] r = variant.pitch == 1 ? x : resample(x);
        float[] out = stretch == 1 ? r : overlapAdd(r);
        produced += out.length;
        return out;
    }

    /** Cubic interpolation, stepping `pitch` input samples per output sample. */
    private float[] resample(float[] x) {
        in.add(x);
        int n = 0;
        while ((long) ((nextOut + n) * variant.pitch) - inStart + 2 < in.size()) n++;
        float[] out = new float[n];
        for (int o = 0; o < n; o++, nextOut++) {
            double p = nextOut * variant.pitch;
            long i = (long) p;
            int k = (int) (i - inStart);
            float f = (float) (p - i);
            float a = in.get(k > 0 ? k - 1 : k), b = in.get(k), c = in.get(k + 1), d = in.get(k + 2);
            out[o] = b + 0.5f * f * (c - a + f * (2 * a - 5 * b + 4 * c - d + f * (3 * (b - c) + d - a)));
        }
        int drop = (int) Math.min(in.size(), (long) (nextOut * variant.pitch) - inStart - 1);
        if (drop > 0) { in.drop(drop); inStart += drop; }
        return out;
    }

    private float[] overlapAdd(float[] x) {
        mid.add(x);
        SampleBuffer out = new SampleBuffer();
        float[] done = new float[HOP];
        while (true) {
            long nominal = Math.round(piece * HOP / stretch);
            // Needs the widest search and the last piece's natural continuation.
            if (Math.max(nominal + SEARCH, Math.max(0, lastPos) + HOP) + WINDOW > midStart + mid.size()) break;
            long pos = nominal;
            if (lastPos >= 0) {
                // The piece near the nominal place that best carries on from the last one.
                long lo = Math.max(midStart, nominal - SEARCH);
                float[] next = mid.copy((int) (lastPos + HOP - midStart), HOP);
                float[] around = mid.copy((int) (lo - midStart), (int) (nominal + SEARCH - lo) + HOP);
                double best = 0;
                for (int i = 0; i + HOP <= around.length; i++) {
                    double sum = 0;
                    for (int k = 0; k < HOP; k++) sum += around[i + k] * next[k];
                    if (sum > best) { best = sum; pos = lo + i; }
                }
            }
            int a = (int) (pos - midStart);
            for (int k = 0; k < HOP; k++) {
                done[k] = overlap[k] + mid.get(a + k) * window[k];
                overlap[k] = mid.get(a + HOP + k) * window[HOP + k];
            }
            out.add(done);
            lastPos = pos;
            piece++;
        }
        long next = (long) (piece * HOP / stretch) - SEARCH - 1;
        int drop = (int) (Math.min(next, Math.max(0, lastPos) + HOP) - midStart);
        if (drop > 0) { drop = Math.min(drop, mid.size()); mid.drop(drop); midStart += drop; }
        return out.copy(0, out.size());
    }
}
