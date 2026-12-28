package com.andadapt.adsync.engine;

import java.io.File;
import java.io.RandomAccessFile;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.Random;

/** Tests that need nothing but Java. Usage: EngineTest (temporary folder). */
public final class EngineTest {
    static final int SR = Fingerprint.SR;

    public static void main(String[] args) throws Exception {
        File dir = new File(args[0]);
        fourier();
        Fixtures fx = new Fixtures(new File(dir, "season"));
        File saved = new File(dir, "java-fp");
        FingerprintCatalog cat = fx.build(saved);
        fingerprints(fx, saved, cat);
        for (Scenario s : Scenario.all(fx)) follow(s, cat);
        subtitles();
        Check.finish("Engine tests");
    }

    static void fourier() {
        Random r = new Random(1);
        for (int n : new int[] {4, 8, 64, 1024}) {
            float[] x = new float[n];
            for (int i = 0; i < n; i++) x[i] = (float) r.nextGaussian();
            RealFft fft = new RealFft(n);
            fft.forward(x, n);
            double worst = 0;
            for (int k = 0; k <= n / 2; k++) {
                double re = 0, im = 0;
                for (int i = 0; i < n; i++) { re += 2 * x[i] * Math.cos(2 * Math.PI * k * i / n); im -= 2 * x[i] * Math.sin(2 * Math.PI * k * i / n); }
                double gr = k == 0 ? fft.re[0] : k == n / 2 ? fft.im[0] : fft.re[k], gi = k == 0 || k == n / 2 ? 0 : fft.im[k];
                worst = Math.max(worst, Math.max(Math.abs(re - gr), Math.abs(im - gi)));
            }
            double[] out = new double[n];
            fft.inverse(fft.re.clone(), fft.im.clone(), out);
            for (int i = 0; i < n; i++) worst = Math.max(worst, Math.abs(out[i] / n - x[i]));
            Check.that(worst < 1e-8, "Fourier transform of %d samples is right, there and back", n);
        }
    }

    static void fingerprints(Fixtures fx, File saved, FingerprintCatalog cat) throws Exception {
        // The low-memory way must find the same peaks as the simple way.
        short[] pcm = new short[100 * SR];
        float[] x = Fixtures.readWav(fx.sources.get(0)), y = new float[pcm.length];
        for (int i = 0; i < pcm.length; i++) { pcm[i] = (short) (x[i] * 32767); y[i] = (float) pcm[i] / 32767; }
        long[] whole = Fingerprint.hashes(Fingerprint.peaksOf(y));
        long[] pieces = Fingerprint.hashes(Fingerprint.soundtrackPeaks(java.nio.ShortBuffer.wrap(pcm), null));
        Check.that(whole.length > 1000 && Arrays.equals(whole, pieces), "whole-soundtrack peaks match the simple way (%d hashes)", whole.length);
        Check.that(Fingerprint.hashes(Fingerprint.peaksOf(new float[500])).length == 0 && cat.query(new float[500], null) == null, "too little sound gives nothing");
        Check.that(cat.query(new float[4 * SR], null) == null, "silence gives nothing");

        File wav = fx.sources.get(0), data = EpisodeFingerprints.dataFile(wav, saved);
        Check.that(EpisodeFingerprints.isSaved(wav, saved), "fingerprints are saved");
        long modified = wav.lastModified();
        wav.setLastModified(modified + 5000);
        Check.that(!EpisodeFingerprints.isSaved(wav, saved), "a changed audio file needs new fingerprints");
        wav.setLastModified(modified);
        File bad = new File(saved.getParentFile(), "bad.fp");
        Files.copy(data.toPath(), bad.toPath());
        boolean refused = false;
        try (RandomAccessFile f = new RandomAccessFile(bad, "rw")) { f.setLength(f.length() - 3); }
        try { EpisodeFingerprints.load("bad", bad); } catch (java.io.IOException e) { refused = true; }
        Check.that(refused, "a cut-short fingerprint file is refused");
        try (EpisodeFingerprints.Builder b = new EpisodeFingerprints.Builder(new File("half.wav"), saved)) { b.add(y, 0, 1000); }
        String[] left = saved.list((d, n) -> n.endsWith(".tmp") || n.startsWith("half"));
        Check.that(left.length == 0, "stopping half way leaves nothing behind");

        int right = 0, tries = 0;
        double worst = 0;
        for (int e = 0; e < 3; e++) for (double t = 20.37; t < 190; t += 11.3) {
            tries++;
            FingerprintCatalog.Match m = cat.query(fx.tv(e, t, t + 4), null);
            if (m != null && m.episode == e && Math.abs(m.time - t) < 0.01) { right++; worst = Math.max(worst, Math.abs(m.time - t)); }
        }
        Check.that(right >= tries * 0.9, "4-second look-ups found the place %d times in %d, within %.1f ms", right, tries, worst * 1000);
        FingerprintCatalog.Match m = cat.query(fx.tv(1, 5, 9), null);
        Check.that(m != null && !m.distinctive(), "the shared opening isn't taken as proof of an episode");
        Check.that(cat.query(fx.tv(1, 5, 9), 1).episode == 1, "choosing an episode searches only that one");
        float[] other = TestAudio.room(new TestAudio().add(77, 0, 4, false).render(0, 4), 3);
        m = cat.query(other, null);
        Check.that(m == null || m.votes < FingerprintCatalog.MIN_VOTES || m.verify < 1.2, "other sound isn't found");
    }

    /**
     * Whenever the engine says it's safe to play narration, it must be right, apart from the few
     * seconds it takes to notice that the programme has stopped or jumped. And it must be following,
     * confidently, for most of the time the programme is on.
     */
    static void follow(Scenario s, FingerprintCatalog cat) {
        Scenario.Result r = s.run(cat);
        double worst = 0, longestWrong = 0, wrongSince = -1, following = 0, on = 0;
        for (Scenario.Moment m : r.moments) {
            double[] truth = s.at(m.time);
            if (truth[0] >= 0) on += 0.1;
            boolean right = m.confident && m.episode == truth[0] && Math.abs(m.position - truth[1]) < 0.03;
            if (right) { following += 0.1; worst = Math.max(worst, Math.abs(m.position - truth[1])); }
            if (m.confident && !right) {
                if (wrongSince < 0) wrongSince = m.time;
                longestWrong = Math.max(longestWrong, m.time - wrongSince + 0.1);
            } else {
                wrongSince = -1;
            }
        }
        Scenario.Moment end = r.moments.get(r.moments.size() - 1);
        boolean advert = s.options.contains("adverts"), jump = s.name.contains("jump");
        double allowed = advert ? 12 : jump ? 8 : s.name.contains("itself") ? 6 : 3.5;
        Check.that(end.confident && Math.abs(end.position - s.at(end.time)[1]) < 0.03 && end.episode == s.at(end.time)[0] && longestWrong <= allowed,
                "%s: right for %.0f of %.0f s, within %.1f ms; wrong for at most %.1f s in a row (%.1f allowed)", s.name, following, on, worst * 1000, longestWrong, allowed);
        if (advert) {
            boolean seen = false;
            for (Scenario.Moment m : r.moments) seen |= m.inAdvert;
            Check.that(seen && !end.inAdvert, "%s: noticed, and the programme found again", s.name);
        }
        if (s.name.startsWith("speed: ")) Check.that(s.name.endsWith(r.variant.name), "%s: worked out", s.name);
        if (s.name.contains("normal speed")) Check.that(r.variant == SpeedVariant.NORMAL, "%s: left alone", s.name);
        if (s.name.contains("beep")) {
            double heard = -1;
            for (SyncEvent e : r.events) if (e.kind.equals("chirp")) heard = heard < 0 ? e.micTime : -2;
            Check.that(Math.abs(heard - 2.2) < 0.001, "%s: heard once, at the right time", s.name);
        }
    }

    static void subtitles() {
        Check.that(Subtitles.words("6-7").equals(Arrays.asList("six", "seven")) && Subtitles.words("Wanna").equals(Arrays.asList("want", "to"))
                && Subtitles.words("Mr.").equals(Arrays.asList("mister")) && Subtitles.words("007").equals(Arrays.asList("seven"))
                && Subtitles.words("13").equals(Arrays.asList("13")), "written words are made comparable");
        String srt = "1\r\n00:00:01,000 --> 00:00:02,000\r\n{\\an8}<i>Hello</i> [door\r\ncreaks] there, old friend\r\n\r\n2\r\n00:00:03,000 --> 00:00:04,000\r\n\u266A (sings) I'm gonna go \u266A\r\n";
        Check.that(Subtitles.subtitleWords(srt).equals(Arrays.asList("hello", "there", "old", "friend", "im", "going", "to", "go")), "subtitle words leave out cues, asides, tags and notes");
        double[] f = Subtitles.matchFractions(Arrays.asList(Arrays.asList("Hello", "there", "old", "friend."), Arrays.asList("He", "walks", "to", "the", "door"),
                Arrays.asList("I'm", "going", "to", "leave"), Arrays.<String>asList()), srt);
        Check.that(Arrays.equals(f, new double[] {1, 0, 0.75, 0}), "phrases are matched with the subtitles");
        Check.that(Subtitles.subtitleWords("").isEmpty() && Subtitles.matchFractions(new java.util.ArrayList<>(), srt).length == 0, "nothing in, nothing out");
        // The matcher against the plain definition of the longest match.
        Random r = new Random(5);
        boolean ok = true;
        for (int n = 0; n < 300; n++) {
            int[] a = r.ints(r.nextInt(30), 0, 4).toArray(), b = r.ints(r.nextInt(30), 0, 4).toArray();
            java.util.List<Subtitles.Block> got = Subtitles.matchingBlocks(a, b, 4);
            int longest = 0, best = 0, endA = 0, endB = 0;
            for (int i = 0; i < a.length; i++) for (int j = 0; j < b.length; j++) {
                int k = 0;
                while (i + k < a.length && j + k < b.length && a[i + k] == b[j + k]) k++;
                longest = Math.max(longest, k);
            }
            for (Subtitles.Block k : got) {
                best = Math.max(best, k.size);
                ok &= k.a >= endA && k.b >= endB;
                for (int i = 0; i < k.size; i++) ok &= a[k.a + i] == b[k.b + i];
                endA = k.a + k.size;
                endB = k.b + k.size;
            }
            ok &= best >= longest;
        }
        Check.that(ok, "300 random lists: matches are true, in order, and include the longest");
    }
}
