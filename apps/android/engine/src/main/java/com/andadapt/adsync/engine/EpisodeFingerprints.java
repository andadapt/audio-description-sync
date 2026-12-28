package com.andadapt.adsync.engine;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.IntBuffer;
import java.nio.MappedByteBuffer;
import java.nio.ShortBuffer;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.UUID;
import java.util.function.DoubleConsumer;

/**
 * One episode's saved fingerprints and its sound, in the iPhone app's file format (version 2):
 * &lt;episode&gt;.fp holds three lists, each a count (8 bytes) and then its values, lowest byte first: the
 * sound (16-bit samples), the hashes in order (32-bit) and their frames (32-bit). &lt;episode&gt;.fpkey
 * records which audio file it was made from. The file is mapped, not read into memory: a film's
 * would not fit in an Android app's memory.
 */
public final class EpisodeFingerprints {
    static final int FORMAT = 2;

    public final String name;
    final ShortBuffer audio;
    final IntBuffer hash, time;

    private EpisodeFingerprints(String name, ShortBuffer audio, IntBuffer hash, IntBuffer time) {
        this.name = name;
        this.audio = audio;
        this.hash = hash;
        this.time = time;
    }

    public int hashCount() { return hash.limit(); }

    public double duration() { return (double) audio.limit() / Fingerprint.SR; }

    /** First place in the ordered hashes that isn't below h. */
    int lowerBound(int h) {
        int lo = 0, hi = hash.limit();
        while (lo < hi) {
            int m = (lo + hi) >>> 1;
            if (hash.get(m) < h) lo = m + 1; else hi = m;       // hashes use 25 bits, so never negative
        }
        return lo;
    }

    /** The text of the key file for this source audio file. */
    public static String key(File source) {
        return "v" + FORMAT + "|" + source.getName() + ":" + source.length() + ":" + source.lastModified() / 1000;
    }

    static String episodeName(File source) {
        String n = source.getName();
        int dot = n.lastIndexOf('.');
        return dot > 0 ? n.substring(0, dot) : n;
    }

    public static File dataFile(File source, File dir) { return new File(dir, episodeName(source) + ".fp"); }

    static File keyFile(File source, File dir) { return new File(dir, episodeName(source) + ".fpkey"); }

    /** Whether fingerprints for this audio file are saved in dir and up to date. */
    public static boolean isSaved(File source, File dir) {
        File k = keyFile(source, dir);
        if (!k.isFile() || !dataFile(source, dir).isFile() || k.length() > 1 << 16) return false;
        byte[] b = new byte[(int) k.length()];
        try (FileInputStream in = new FileInputStream(k)) {
            int got = 0, n;
            while (got < b.length && (n = in.read(b, got, b.length - got)) > 0) got += n;
            return got == b.length && key(source).equals(new String(b, StandardCharsets.UTF_8));
        } catch (IOException e) {
            return false;
        }
    }

    /** Open saved fingerprints, checking that the file is whole. */
    public static EpisodeFingerprints load(String name, File data) throws IOException {
        try (RandomAccessFile f = new RandomAccessFile(data, "r"); FileChannel ch = f.getChannel()) {
            long size = ch.size(), pos = 0;
            ByteBuffer[] part = new ByteBuffer[3];
            int[] width = {2, 4, 4};
            for (int i = 0; i < 3; i++) {
                if (pos + 8 > size) throw new IOException("Fingerprint file is cut short");
                f.seek(pos);
                long n = Long.reverseBytes(f.readLong());
                pos += 8;
                if (n < 0 || n > (size - pos) / width[i] || n > Integer.MAX_VALUE / width[i]) throw new IOException("Fingerprint file is damaged");
                part[i] = ch.map(FileChannel.MapMode.READ_ONLY, pos, n * width[i]).order(ByteOrder.LITTLE_ENDIAN);
                pos += n * width[i];
            }
            EpisodeFingerprints e = new EpisodeFingerprints(name, part[0].asShortBuffer(), part[1].asIntBuffer(), part[2].asIntBuffer());
            if (pos != size || e.hash.limit() != e.time.limit()) throw new IOException("Fingerprint file is damaged");
            return e;
        }
    }

    /**
     * Makes and saves the fingerprints of one audio file. Give it the decoded sound (mono, 16,000
     * samples a second, -1 to 1) a piece at a time with add, then call finish. Close it whether or
     * not it finished; until finish is done, nothing is saved under the episode's name.
     */
    public static final class Builder implements AutoCloseable {
        private final File source, dir, tmp;
        private final RandomAccessFile file;
        private final FileChannel ch;
        private final ByteBuffer out = ByteBuffer.allocate(1 << 16).order(ByteOrder.LITTLE_ENDIAN);
        private long samples;
        private boolean done;

        public Builder(File source, File dir) throws IOException {
            this.source = source;
            this.dir = dir;
            if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("Can't make folder " + dir);
            tmp = new File(dir, "." + UUID.randomUUID() + ".tmp");
            file = new RandomAccessFile(tmp, "rw");
            ch = file.getChannel();
            out.putLong(0);                 // the number of samples, filled in at the end
        }

        public void add(float[] x, int from, int count) throws IOException {
            for (int i = from; i < from + count; i++) {
                if (out.remaining() < 2) flush();
                out.putShort((short) Math.max(-32767, Math.min(32767, x[i] * 32767)));
            }
            samples += count;
        }

        public EpisodeFingerprints finish(DoubleConsumer progress) throws IOException {
            if (samples > Integer.MAX_VALUE / 2) throw new IOException("The audio is too long");
            flush();
            MappedByteBuffer audio = ch.map(FileChannel.MapMode.READ_ONLY, 8, samples * 2);
            long[] h = Fingerprint.hashes(Fingerprint.soundtrackPeaks(audio.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer(), progress));
            Arrays.sort(h);
            for (int shift = 32; shift >= 0; shift -= 32) {
                if (out.remaining() < 8) flush();
                out.putLong(h.length);
                for (long v : h) {
                    if (out.remaining() < 4) flush();
                    out.putInt((int) (v >>> shift));
                }
            }
            flush();
            file.seek(0);
            file.writeLong(Long.reverseBytes(samples));
            file.close();
            File data = dataFile(source, dir), key = keyFile(source, dir), newKey = new File(dir, tmp.getName() + "key.tmp");
            // The key goes last, so half-saved fingerprints are never taken as good.
            if (key.exists() && !key.delete()) throw new IOException("Can't replace " + key);
            replace(tmp, data);
            try (FileOutputStream k = new FileOutputStream(newKey)) { k.write(key(source).getBytes(StandardCharsets.UTF_8)); }
            replace(newKey, key);
            done = true;
            return load(episodeName(source), data);
        }

        private static void replace(File from, File to) throws IOException {
            if (!from.renameTo(to) && !(to.delete() && from.renameTo(to))) throw new IOException("Can't save " + to);
        }

        private void flush() throws IOException {
            out.flip();
            while (out.hasRemaining()) ch.write(out);
            out.clear();
        }

        @Override public void close() throws IOException {
            file.close();
            if (!done) tmp.delete();
        }
    }
}
