package com.andadapt.adsync.engine;

import java.util.Arrays;

/** A stretch of sound that grows at the end and is dropped from the start. */
final class SampleBuffer {
    private float[] data = new float[4096];
    private int from, size;

    int size() { return size; }

    float get(int i) { return data[from + i]; }

    void add(float[] x) {
        if (from + size + x.length > data.length) {
            float[] to = size + x.length > data.length / 2 ? new float[(size + x.length) * 2] : data;
            System.arraycopy(data, from, to, 0, size);
            data = to;
            from = 0;
        }
        System.arraycopy(x, 0, data, from + size, x.length);
        size += x.length;
    }

    void drop(int n) {
        from += n;
        size -= n;
    }

    void clear() { from = size = 0; }

    float[] copy(int at, int n) { return Arrays.copyOfRange(data, from + at, from + at + n); }
}
