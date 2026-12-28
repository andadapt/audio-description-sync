package com.andadapt.adsync.engine;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * Compares this engine with the iPhone's, given the same made-up sound.
 * Usage: SwiftCompare make (folder), then swift-compare (folder), then SwiftCompare check (folder).
 */
public final class SwiftCompare {
    static final int SR = Fingerprint.SR;
    static File dir;

    public static void main(String[] args) throws Exception {
        dir = new File(args[1]);
        if (args[0].equals("make")) make(); else { check(); Check.finish("Comparison with Swift"); }
    }

    static void make() throws Exception {
        Fixtures fx = new Fixtures(new File(dir, "season"));
        fx.build(new File(dir, "java-fp"));
        List<String> names = new ArrayList<>();
        for (int e = 0; e < 3; e++) for (double t = 1.13; t < 192; t += 9.7) {
            String n = "q" + names.size() + ".f32";
            floats(n, fx.tv(e, t, t + (names.size() % 3 == 0 ? 8 : 4)));
            names.add(n);
        }
        floats("other.f32", TestAudio.room(new TestAudio().add(77, 0, 4, false).render(0, 4), 3));
        names.add("other.f32");
        text("queries.txt", String.join("\n", names));

        List<Scenario> all = Scenario.all(fx);
        for (int i = 0; i < all.size(); i++) {
            Scenario s = all.get(i);
            floats("s" + i + ".f32", s.sound());
            text("s" + i + "-options.txt", String.join("\n", s.options));
            text("s" + i + "-actions.txt", String.join("\n", s.actions));
        }
        text("scenarios.txt", String.valueOf(all.size()));
        text("narration.txt", java.util.Arrays.stream(Fixtures.NARRATION).map(n -> n[0] + " " + n[1]).collect(java.util.stream.Collectors.joining("\n")));
        floats("warp.f32", fx.tv(0, 60, 70));
        for (int i = 0; i < 6; i++) { text("t" + i + ".srt", srt(i)); text("t" + i + "-phrases.txt", phrases(i)); }
    }

    static void check() throws Exception {
        fingerprints();
        warps();
        scenarios();
        subtitles();
    }

    static void fingerprints() throws Exception {
        List<String> s = lines("swift-files.txt");
        Check.that(s.get(0).equals("true"), "Swift accepts and opens the files saved by Java");
        List<EpisodeFingerprints> mine = new ArrayList<>(), theirs = new ArrayList<>();
        int same = 0, a = 0, b = 0, identical = 0;
        for (String ep : new String[] {"E01", "E02", "E03"}) {
            File jf = new File(dir, "java-fp/" + ep + ".fp"), sf = new File(dir, "swift-fp/" + ep + ".fp");
            if (Files.mismatch(jf.toPath(), sf.toPath()) == -1) identical++;
            EpisodeFingerprints j = EpisodeFingerprints.load(ep, jf), w = EpisodeFingerprints.load(ep, sf);
            mine.add(j);
            theirs.add(w);
            Check.that(j.audio.equals(w.audio), "%s: saved sound is identical", ep);
            Check.that(EpisodeFingerprints.isSaved(new File(dir, "season/" + ep + ".wav"), new File(dir, "swift-fp")), "%s: Java accepts Swift's key file", ep);
            long[] x = packed(j), y = packed(w);
            a += x.length;
            b += y.length;
            for (int i = 0, k = 0; i < x.length && k < y.length;) {
                if (x[i] == y[k]) { same++; i++; k++; } else if (x[i] < y[k]) i++; else k++;
            }
        }
        double share = (double) same / Math.max(a, b);
        Check.that(share >= 0.995, "fingerprints: %d in Java, %d in Swift, %.3f%% the same (at least 99.5%% needed); %d of 3 files identical", a, b, 100 * share, identical);

        FingerprintCatalog own = new FingerprintCatalog(mine), swift = new FingerprintCatalog(theirs);
        int total = 0, agree = 0, votesSame = 0, runnerSame = 0, tried = 0;
        double worst = 0, worstVerify = 0;
        for (String line : lines("swift-queries.txt")) {
            String[] f = line.split(" ");
            float[] q = Fixtures.floats(Files.readAllBytes(new File(dir, f[0]).toPath()), 0);
            tried++;
            FingerprintCatalog.Match m = own.query(q, null), n = swift.query(q, null);
            if (f[1].equals("-")) { total++; if (m == null) agree++; continue; }
            boolean good = Integer.parseInt(f[3]) >= 5 && Double.parseDouble(f[4]) >= 1.2;       // what the engine would use
            if (!good) continue;
            total++;
            if (m == null || m.episode != Integer.parseInt(f[1])) { System.out.println("  differs: " + line); continue; }
            double d = Math.abs(m.time - Double.parseDouble(f[2]));
            if (d <= 0.001) agree++; else System.out.println("  differs: " + line + " / Java " + m.time);
            if (d <= 0.001) worst = Math.max(worst, d);
            worstVerify = Math.max(worstVerify, Math.abs(m.verify / Double.parseDouble(f[4]) - 1));
            if (n.votes == Integer.parseInt(f[3])) votesSame++;
            if (n.runnerUp == Integer.parseInt(f[5])) runnerSame++;
        }
        Check.that(total > tried / 2 && agree == total, "look-ups: %d of %d usable ones (from %d) agree on episode and place; largest difference %.4f ms (1 ms allowed), confidence within %.3f%%",
                agree, total, tried, worst * 1000, worstVerify * 100);
        System.out.println("  note: same vote count " + votesSame + ", same runner-up count " + runnerSame + ", of " + total);
    }

    static long[] packed(EpisodeFingerprints e) {
        long[] x = new long[e.hashCount()];
        for (int i = 0; i < x.length; i++) x[i] = (long) e.hash.get(i) << 32 | e.time.get(i);
        Arrays.sort(x);
        return x;
    }

    static List<String> lines(String name) throws IOException { return Files.readAllLines(new File(dir, name).toPath()); }

    static void text(String name, String s) throws IOException { Files.write(new File(dir, name).toPath(), (s + "\n").getBytes(StandardCharsets.UTF_8)); }

    static void floats(String name, float[] x) throws IOException {
        ByteBuffer b = ByteBuffer.allocate(4 * x.length).order(ByteOrder.LITTLE_ENDIAN);
        b.asFloatBuffer().put(x);
        try (FileOutputStream o = new FileOutputStream(new File(dir, name))) { o.write(b.array()); }
    }

    static void warps() throws Exception {
        float[] x = Fixtures.floats(Files.readAllBytes(new File(dir, "warp.f32").toPath()), 0);
        double worst = 0;
        boolean lengths = true;
        for (int v = 1; v < SpeedVariant.ALL.size(); v++) {
            float[] theirs = Fixtures.floats(Files.readAllBytes(new File(dir, "swift-warp" + v + ".f32").toPath()), 0);
            SpeedWarp w = new SpeedWarp(SpeedVariant.ALL.get(v));
            SampleBuffer mine = new SampleBuffer();
            for (int i = 0; i < x.length; i += 1600) mine.add(w.process(Arrays.copyOfRange(x, i, Math.min(x.length, i + 1600))));
            lengths &= mine.size() == theirs.length;
            for (int i = 0; i < Math.min(theirs.length, mine.size()); i++) worst = Math.max(worst, Math.abs(mine.get(i) - theirs[i]));
        }
        Check.that(lengths && worst < 1e-4, "speed conversion: all 6 kinds give the same sound, sample for sample; largest difference %.7f (0.0001 allowed)", worst);
    }

    static void scenarios() throws Exception {
        List<EpisodeFingerprints> own = new ArrayList<>();
        for (String ep : new String[] {"E01", "E02", "E03"}) own.add(EpisodeFingerprints.load(ep, new File(dir, "java-fp/" + ep + ".fp")));
        List<Scenario> all = Scenario.all(new Fixtures(new File(dir, "season-again")));
        FingerprintCatalog cat = new FingerprintCatalog(own);
        for (int i = 0; i < all.size(); i++) {
            List<String> theirs = lines("swift-s" + i + ".txt");
            List<SyncEvent> mine = all.get(i).run(cat).events;
            int same = 0;
            double worst = 0;
            String first = null;
            for (int k = 0; k < Math.max(mine.size(), theirs.size()); k++) {
                String a = k < mine.size() ? describe(mine.get(k)) : "nothing", b = k < theirs.size() ? theirs.get(k) : "nothing";
                String[] f = a.split("[|]"), g = b.split("[|]");
                boolean ok = f.length == g.length && f.length > 5 && f[0].equals(g[0]) && f[1].equals(g[1]) && f[2].equals(g[2]) && f[3].equals(g[3]);
                for (int c = 4; ok && c < 7; c++) {
                    if (f[c].equals("-") || g[c].equals("-")) { ok = f[c].equals(g[c]); continue; }
                    double d = Math.abs(Double.parseDouble(f[c]) - Double.parseDouble(g[c]));
                    ok = d <= 0.001;
                    if (ok && c == 6) worst = Math.max(worst, d);
                }
                if (ok) same++; else if (first == null) first = "Java " + a + ", Swift " + b;
            }
            Check.that(first == null, "%s: %d of %d log entries agree in kind, state, confidence, episode, clock and place; places within %.4f ms (1 ms allowed)",
                    all.get(i).name, same, Math.max(mine.size(), theirs.size()), worst * 1000);
            if (first != null) System.out.println("  first difference: " + first);
        }
    }

    /** kind|state|confident|episode|mic time|wall|position */
    static String describe(SyncEvent e) {
        return e.kind + "|" + e.state + "|" + e.confident + "|" + (e.episode < 0 ? "-" : "E0" + (e.episode + 1)) + "|" + e.micTime + "|" + e.wall + "|"
                + (Double.isNaN(e.position) ? "-" : String.valueOf(e.position));
    }

    // Made-up subtitles and speech, full of the awkward things real files have.
    private static final String[] VOCABULARY = ("the a he she walks door looks at over gonna wanna Mr. Mrs. OK 6-7 12 13 007 don't I'm caf\u00e9 "
            + "na\u00efve \u0130stanbul well\u2014known and/or \u00bfqu\u00e9? \u5b57\u5e55 $5.50 it's \"quoted\" gimme kinda \u2026 rock-and-roll 99999999999999999999 --").split(" ");

    private static String srt(int seed) {
        java.util.Random r = new java.util.Random(seed);
        String nl = seed % 2 == 0 ? "\r\n" : "\n";
        String[] odd = {"[door" + nl + "creaks]", "(sighs)", "\u266a", "<i>", "</i>", "{\\an8}", "(a [b) c]", "x < y", "\u00a0", "\t"};
        StringBuilder b = new StringBuilder(seed == 3 ? "\ufeff" : "");
        for (int c = 1; c <= 120; c++) {
            b.append(c).append(nl).append("00:00:01,000 --> 00:00:02,000").append(nl);
            for (int w = r.nextInt(9); w >= 0; w--) b.append(r.nextInt(6) == 0 ? odd[r.nextInt(odd.length)] : VOCABULARY[r.nextInt(VOCABULARY.length)]).append(r.nextInt(6) == 0 ? nl : " ");
            b.append(nl).append(r.nextInt(10) == 0 ? nl + nl : nl);
        }
        return b.toString();
    }

    private static String phrases(int seed) {
        java.util.Random r = new java.util.Random(100 + seed);
        List<String> out = new ArrayList<>();
        for (int p = 0; p < 80; p++) {
            StringBuilder b = new StringBuilder(VOCABULARY[r.nextInt(VOCABULARY.length)]);
            for (int w = r.nextInt(9); w > 0; w--) b.append(' ').append(VOCABULARY[r.nextInt(VOCABULARY.length)]);
            out.add(b.toString());
        }
        return String.join("\n", out);
    }

    static void subtitles() throws Exception {
        int words = 0;
        boolean sameWords = true, sameShares = true;
        for (int i = 0; i < 6; i++) {
            String srt = new String(Files.readAllBytes(new File(dir, "t" + i + ".srt").toPath()), StandardCharsets.UTF_8);
            List<String> mine = Subtitles.subtitleWords(srt), theirs = lines("swift-t" + i + "-words.txt");
            words += mine.size();
            sameWords &= mine.equals(theirs);
            for (int k = 0; k < Math.min(mine.size(), theirs.size()) && !mine.equals(theirs); k++) {
                if (!mine.get(k).equals(theirs.get(k))) { System.out.println("  file " + i + " word " + k + ": Java " + mine.get(k) + ", Swift " + theirs.get(k)); break; }
            }
            List<List<String>> phrases = new ArrayList<>();
            for (String p : lines("t" + i + "-phrases.txt")) phrases.add(Arrays.asList(p.split(" ")));
            double[] f = Subtitles.matchFractions(phrases, srt);
            List<String> g = lines("swift-t" + i + "-shares.txt");
            for (int k = 0; k < f.length; k++) sameShares &= Math.abs(f[k] - Double.parseDouble(g.get(k))) < 1e-8;
        }
        Check.that(sameWords, "subtitles: the same %d words from 6 awkward files", words);
        Check.that(sameShares, "subtitles: the same share matched for all 480 phrases");
    }
}
