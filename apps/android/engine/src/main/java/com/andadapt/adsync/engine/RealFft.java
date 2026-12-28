package com.andadapt.adsync.engine;

/**
 * Fourier transform of real sound, for lengths that are a power of two. The result is packed as
 * Apple's vDSP packs it (index 0 holds the lowest and highest frequencies) and is, like vDSP's,
 * twice the mathematical value. Not safe to share between threads.
 */
final class RealFft {
    final int n;
    final double[] re, im;                 // n / 2 values each: the last transform's result
    private final int half;
    private final int[] rev;
    private final double[] cos, sin;       // of 2 pi k / n, for k < n / 2

    RealFft(int n) {
        if (n < 4 || Integer.bitCount(n) != 1) throw new IllegalArgumentException("not a power of two: " + n);
        this.n = n;
        half = n / 2;
        re = new double[half];
        im = new double[half];
        rev = new int[half];
        cos = new double[half];
        sin = new double[half];
        int bits = Integer.numberOfTrailingZeros(half);
        for (int k = 0; k < half; k++) {
            rev[k] = Integer.reverse(k) >>> (32 - bits);
            cos[k] = Math.cos(2 * Math.PI * k / n);
            sin[k] = Math.sin(2 * Math.PI * k / n);
        }
    }

    /** Transform x (shorter input is padded with silence) into re and im. */
    void forward(float[] x, int count) {
        for (int k = 0; k < half; k++) {
            int i = 2 * k;
            re[k] = i < count ? x[i] : 0;
            im[k] = i + 1 < count ? x[i + 1] : 0;
        }
        transform(-1);
        double dc = re[0], ny = im[0];
        re[0] = 2 * (dc + ny);
        im[0] = 2 * (dc - ny);
        for (int k = 1; k <= half / 2; k++) {
            int j = half - k;
            double sr = re[k] + re[j], si = im[k] - im[j];
            double dr = re[k] - re[j], di = im[k] + im[j];
            // -i * e^(-2 pi i k / n) * d
            double tr = cos[k] * di - sin[k] * dr, ti = -cos[k] * dr - sin[k] * di;
            re[k] = sr + tr;
            im[k] = si + ti;
            re[j] = sr - tr;
            im[j] = ti - si;
        }
    }

    /** Back to sound: overwrites re and im. The scale is left as it falls. */
    void inverse(double[] r, double[] i, double[] out) {
        re[0] = (r[0] + i[0]) / 2;
        im[0] = (r[0] - i[0]) / 2;
        for (int k = 1; k <= half / 2; k++) {
            int j = half - k;
            double sr = r[k] + r[j], si = i[k] - i[j];
            double dr = r[k] - r[j], di = i[k] + i[j];
            // i * e^(+2 pi i k / n) * d
            double tr = -cos[k] * di - sin[k] * dr, ti = cos[k] * dr - sin[k] * di;
            re[k] = (sr + tr) / 2;
            im[k] = (si + ti) / 2;
            re[j] = (sr - tr) / 2;
            im[j] = (ti - si) / 2;
        }
        transform(1);
        for (int k = 0; k < half; k++) {
            out[2 * k] = re[k];
            out[2 * k + 1] = im[k];
        }
    }

    private void transform(int sign) {
        for (int k = 0; k < half; k++) {
            int j = rev[k];
            if (j > k) {
                double t = re[k]; re[k] = re[j]; re[j] = t;
                t = im[k]; im[k] = im[j]; im[j] = t;
            }
        }
        for (int len = 2; len <= half; len *= 2) {
            int h = len / 2, step = n / len;
            for (int a = 0; a < half; a += len) {
                for (int k = 0, w = 0; k < h; k++, w += step) {
                    double wr = cos[w], wi = sign * sin[w];
                    int p = a + k, q = p + h;
                    double xr = re[q] * wr - im[q] * wi, xi = re[q] * wi + im[q] * wr;
                    re[q] = re[p] - xr;
                    im[q] = im[p] - xi;
                    re[p] += xr;
                    im[p] += xi;
                }
            }
        }
    }
}
