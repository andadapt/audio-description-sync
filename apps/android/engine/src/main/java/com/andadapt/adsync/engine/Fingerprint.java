package com.andadapt.adsync.engine;

import java.nio.ShortBuffer;
import java.util.Arrays;
import java.util.function.DoubleConsumer;

/**
 * Landmark fingerprints: the loudest points of the sound's spectrum, taken in pairs.
 * A port of apps/ios/Shared/Fingerprint.swift. The constants must stay the same as the iPhone's, or
 * saved fingerprints made by one won't work in the other.
 */
public final class Fingerprint {
    private Fingerprint() {}

    /** All sound in the engine is mono at this many samples a second. */
    public static final int SR = 16000;
    static final int NFFT = 1024, HOP = 256;
    static final int BIN_LO = 4, BIN_HI = 384, BINS = BIN_HI - BIN_LO;      // about 60 Hz to 6 kHz
    static final int PEAK_T = 11, PEAK_F = 11;
    static final float THRESH = 0.5f;
    static final int FAN = 10, DT_MIN = 2, DT_MAX = 64, DF_MAX = 80;

    /** Most memory the medians of a whole soundtrack may use at once, in numbers of 4 bytes. */
    private static final int MEDIAN_FLOATS = 8_000_000;

    /** Loud points: frame t[i], bin f[i], in order of frame then bin. */
    static final class Peaks {
        int[] t = new int[1024], f = new int[1024];
        int count;

        void add(int time, int bin) {
            if (count == t.length) {
                t = Arrays.copyOf(t, count * 2);
                f = Arrays.copyOf(f, count * 2);
            }
            t[count] = time;
            f[count++] = bin;
        }
    }

    static int frames(int samples) { return samples < NFFT ? 0 : (samples - NFFT) / HOP + 1; }

    /** Turns frames of sound into log magnitudes. */
    private static final class Spectrum {
        private final RealFft fft = new RealFft(NFFT);
        private final float[] window = new float[NFFT], frame = new float[NFFT];

        Spectrum() { for (int k = 0; k < NFFT; k++) window[k] = (float) (0.5 - 0.5 * Math.cos(2 * Math.PI * k / NFFT)); }

        /** Bins lo to hi - 1 of the frame starting at x[at], into out from outAt. */
        void frame(float[] x, int at, int lo, int hi, float[] out, int outAt) {
            for (int k = 0; k < NFFT; k++) frame[k] = x[at + k] * window[k];
            fft.forward(frame, NFFT);
            for (int b = lo; b < hi; b++) {
                double r = fft.re[BIN_LO + b], i = fft.im[BIN_LO + b];
                out[outAt + b - lo] = (float) (0.5 * Math.log((float) (r * r + i * i) + 1e-12f));
            }
        }
    }

    /** Peaks of a short piece of sound (a few seconds from the microphone). */
    static Peaks peaksOf(float[] x) {
        int frames = frames(x.length);
        float[] s = new float[frames * BINS];
        Spectrum sp = new Spectrum();
        for (int f = 0; f < frames; f++) sp.frame(x, f * HOP, 0, BINS, s, f * BINS);
        // Take out any fixed colouring: subtract each bin's median over time (from every 8th frame).
        float[] col = new float[(frames + 7) / 8];
        for (int b = 0; b < BINS && frames > 0; b++) {
            for (int k = 0; k < col.length; k++) col[k] = s[k * 8 * BINS + b];
            Arrays.sort(col);
            float med = col[col.length / 2];
            for (int f = 0; f < frames; f++) s[f * BINS + b] -= med;
        }
        Peaks out = new Peaks();
        peaks(s, frames, 0, 0, frames, out);
        return out;
    }

    /**
     * The same for a whole soundtrack, a stretch at a time, so the sound can stay in a file
     * (a mapped buffer) and memory use stays small however long it is.
     */
    static Peaks soundtrackPeaks(ShortBuffer audio, DoubleConsumer progress) {
        ShortBuffer in = audio.duplicate();
        int total = in.limit(), frames = frames(total);
        Peaks out = new Peaks();
        if (frames == 0) return out;
        Spectrum sp = new Spectrum();
        float[] one = new float[NFFT];
        short[] raw = new short[NFFT];

        // Each bin's median over the whole soundtrack, from every 8th frame. A long film is done a
        // group of bins at a time.
        int sampled = (frames + 7) / 8;
        int group = Math.max(1, Math.min(BINS, MEDIAN_FLOATS / sampled));
        float[] medians = new float[BINS], some = new float[group], col = new float[sampled];
        float[] all = new float[sampled * group];
        for (int lo = 0; lo < BINS; lo += group) {
            int hi = Math.min(BINS, lo + group);
            for (int k = 0; k < sampled; k++) {
                read(in, k * 8 * HOP, raw, one, NFFT);
                sp.frame(one, 0, lo, hi, some, 0);
                for (int b = 0; b < hi - lo; b++) all[b * sampled + k] = some[b];
            }
            for (int b = lo; b < hi; b++) {
                System.arraycopy(all, (b - lo) * sampled, col, 0, sampled);
                Arrays.sort(col);
                medians[b] = col[sampled / 2];
            }
        }
        all = null;

        // Stretches overlap by the reach of the peak test, so a peak near an edge is judged on
        // everything around it.
        int stretch = 4096, reach = PEAK_T / 2;
        float[] s = new float[Math.min(frames, stretch + 2 * reach) * BINS];
        for (int start = 0; start < frames; start += stretch) {
            if (progress != null) progress.accept((double) start / frames);
            int a = Math.max(0, start - reach), end = Math.min(frames, start + stretch), b = Math.min(frames, end + reach);
            for (int f = a; f < b; f++) {
                read(in, f * HOP, raw, one, NFFT);
                int at = (f - a) * BINS;
                sp.frame(one, 0, 0, BINS, s, at);
                for (int k = 0; k < BINS; k++) s[at + k] -= medians[k];
            }
            peaks(s, b - a, a, start, end, out);
        }
        return out;
    }

    private static void read(ShortBuffer in, int at, short[] raw, float[] out, int n) {
        in.position(at);
        in.get(raw, 0, n);
        for (int k = 0; k < n; k++) out[k] = (float) raw[k] / 32767;
    }

    /**
     * Points equal to the greatest of the PEAK_T by PEAK_F points around them. Frame 0 of s is frame
     * `first` of the sound; only peaks in frames from `from` up to `to` are kept.
     */
    private static void peaks(float[] s, int frames, int first, int from, int to, Peaks out) {
        int ht = PEAK_T / 2, hf = PEAK_F / 2;
        float[] a = new float[frames * BINS];
        for (int f = 0; f < frames; f++) {
            int row = f * BINS;
            for (int b = 0; b < BINS; b++) {
                float m = Float.NEGATIVE_INFINITY;
                for (int k = Math.max(0, b - hf), e = Math.min(BINS - 1, b + hf); k <= e; k++) if (s[row + k] > m) m = s[row + k];
                a[row + b] = m;
            }
        }
        for (int f = Math.max(0, from - first); f < Math.min(frames, to - first); f++) {
            for (int b = 0; b < BINS; b++) {
                float v = s[f * BINS + b];
                if (v <= THRESH || v < a[f * BINS + b]) continue;
                boolean top = true;
                for (int k = Math.max(0, f - ht), e = Math.min(frames - 1, f + ht); k <= e && top; k++) top = a[k * BINS + b] <= v;
                if (top) out.add(f + first, b);
            }
        }
    }

    /**
     * Pairs of nearby peaks. Each is one number: the pair's hash in the top half and its frame in the
     * bottom half, so sorting the numbers sorts by hash and then by time.
     */
    static long[] hashes(Peaks p) {
        // Counted first, so a film's millions of pairs are never copied to a bigger list.
        long[] out = new long[pairs(p, null)];
        pairs(p, out);
        return out;
    }

    /** Puts the pairs in out, if there is one, and returns how many there are. */
    private static int pairs(Peaks p, long[] out) {
        int count = 0;
        for (int i = 0; i < p.count; i++) {
            for (int j = i + 1, n = 0; j < p.count && n < FAN; j++) {
                int dt = p.t[j] - p.t[i];
                if (dt > DT_MAX) break;
                if (dt < DT_MIN || Math.abs(p.f[j] - p.f[i]) > DF_MAX) continue;
                if (out != null) out[count] = ((long) p.f[i] << 16 | (long) p.f[j] << 7 | dt) << 32 | p.t[i];
                count++;
                n++;
            }
        }
        return count;
    }
}
