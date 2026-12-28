package com.andadapt.adsync.engine;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;

/** A made-up season of three episodes that share an opening, used by both test programs. */
final class Fixtures {
    static final int SR = Fingerprint.SR;
    static final double LENGTH = 200, OPENING = 15;
    static final double[][] NARRATION = {{30, 33}, {58, 63}, {90, 92}, {120, 126}, {150, 153}, {175, 178}};

    final File dir;
    final TestAudio[] programme = new TestAudio[3];
    final List<File> sources = new ArrayList<>();

    Fixtures(File dir) throws IOException {
        this.dir = dir;
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("Can't make " + dir);
        for (int e = 0; e < 3; e++) {
            programme[e] = new TestAudio().add(99, 0, OPENING, false).add(1000 + e, OPENING, LENGTH, false);
            File wav = new File(dir, "E0" + (e + 1) + ".wav");
            writeWav(wav, TestAudio.described(programme[e].render(0, LENGTH), NARRATION, 500 + 10 * e));
            sources.add(wav);
        }
    }

    /** The programme, as heard from the TV: no describer. */
    float[] tv(int episode, double from, double to) { return TestAudio.room(programme[episode].render(from, to), (long) (from * 10) + episode); }

    /** Fingerprint each episode and open the results. */
    FingerprintCatalog build(File saved) throws IOException {
        List<EpisodeFingerprints> out = new ArrayList<>();
        for (File f : sources) out.add(build(f, saved));
        return new FingerprintCatalog(out);
    }

    static EpisodeFingerprints build(File wav, File saved) throws IOException {
        float[] x = readWav(wav);
        try (EpisodeFingerprints.Builder b = new EpisodeFingerprints.Builder(wav, saved)) {
            for (int i = 0; i < x.length; i += 7001) b.add(x, i, Math.min(7001, x.length - i));
            return b.finish(null);
        }
    }

    /** 32-bit float WAV, mono, 16 kHz. */
    static void writeWav(File f, float[] x) throws IOException {
        ByteBuffer b = ByteBuffer.allocate(44 + 4 * x.length).order(ByteOrder.LITTLE_ENDIAN);
        b.put(ascii("RIFF")).putInt(36 + 4 * x.length).put(ascii("WAVEfmt ")).putInt(16);
        b.putShort((short) 3).putShort((short) 1).putInt(SR).putInt(4 * SR).putShort((short) 4).putShort((short) 32);
        b.put(ascii("data")).putInt(4 * x.length);
        for (float v : x) b.putFloat(v);
        try (FileOutputStream o = new FileOutputStream(f)) { o.write(b.array()); }
    }

    static float[] readWav(File f) throws IOException { return floats(Files.readAllBytes(f.toPath()), 44); }

    static float[] floats(byte[] raw, int skip) {
        ByteBuffer b = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN);
        b.position(skip);
        float[] x = new float[b.remaining() / 4];
        b.asFloatBuffer().get(x);
        return x;
    }

    private static byte[] ascii(String s) { return s.getBytes(java.nio.charset.StandardCharsets.US_ASCII); }
}
