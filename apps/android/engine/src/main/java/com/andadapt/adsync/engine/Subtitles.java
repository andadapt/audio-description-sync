package com.andadapt.adsync.engine;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Which phrases of a transcript the subtitles already explain. Those they don't are likely to be the
 * describer. A port of apps/ios/Shared/Subtitles.swift.
 */
public final class Subtitles {
    private Subtitles() {}

    /** Phrases with a smaller share of their words in the subtitles than this may be narration. */
    public static final double CANDIDATE_THRESHOLD = 0.3;

    private static final String[] NUMBERS = "zero one two three four five six seven eight nine ten eleven twelve".split(" ");
    private static final Map<String, List<String>> EXPANSIONS = new HashMap<>();
    static {
        for (String s : new String[] {"wanna want to", "gonna going to", "gotta got to", "kinda kind of", "outta out of",
                "lemme let me", "gimme give me", "ok okay", "mr mister", "mrs missus"}) {
            String[] w = s.split(" ");
            EXPANSIONS.put(w[0], Arrays.asList(w).subList(1, w.length));
        }
    }
    // Tags, position codes, [sound cues] and (asides), which can run over two lines, and music notes.
    // Taken out one after another, as on the iPhone. (Android needs the closing brackets escaped.)
    private static final Pattern[] IGNORED = {Pattern.compile("<[^>]+>"), Pattern.compile("\\{[^\\}]*\\}"),
            Pattern.compile("\\[[^\\]]*\\]"), Pattern.compile("\\([^\\)]*\\)"), Pattern.compile("\u266A")};

    /** One written word as words that can be compared: 6-7, wanna and Mr. are written out. */
    public static List<String> words(String word) {
        List<String> out = new ArrayList<>();
        for (String part : word.toLowerCase(Locale.ROOT).split("[-\u2014\u2013/]")) {
            StringBuilder b = new StringBuilder();
            boolean number = true;
            for (int i = 0; i < part.length(); i++) {
                char c = part.charAt(i);
                if (c >= 'a' && c <= 'z' || c >= '0' && c <= '9') { b.append(c); number &= c <= '9'; }
            }
            if (b.length() == 0) continue;
            String n = b.toString();
            int value = number ? smallNumber(n) : -1;
            if (value >= 0) out.add(NUMBERS[value]);
            else if (EXPANSIONS.containsKey(n)) out.addAll(EXPANSIONS.get(n));
            else out.add(n);
        }
        return out;
    }

    /** The value of a number that has a word in NUMBERS, or -1. */
    private static int smallNumber(String digits) {
        int v = 0;
        for (int i = 0; i < digits.length(); i++) {
            v = v * 10 + digits.charAt(i) - '0';
            if (v >= NUMBERS.length) return -1;
        }
        return v;
    }

    /** The words of an SRT file, in order, without sound cues, asides, tags, position codes and notes. */
    public static List<String> subtitleWords(String srt) {
        List<String> out = new ArrayList<>();
        for (String block : srt.replace("\r", "").split("\n\n")) {
            int arrow = block.indexOf("-->");
            int text = arrow < 0 ? -1 : block.indexOf('\n', arrow);
            if (text < 0) continue;
            String cue = block.substring(text + 1);
            for (Pattern p : IGNORED) cue = p.matcher(cue).replaceAll(" ");
            int from = 0;
            for (int i = 0; i <= cue.length(); i++) {
                if (i < cue.length() && !isSpace(cue.charAt(i))) continue;
                if (i > from) out.addAll(words(cue.substring(from, i)));
                from = i + 1;
            }
        }
        return out;
    }

    private static boolean isSpace(char c) { return Character.isWhitespace(c) || Character.isSpaceChar(c) || c == '\u0085'; }

    /** A run of `size` equal values, starting at a in one list and b in the other. */
    static final class Block {
        final int a, b, size;

        Block(int a, int b, int size) { this.a = a; this.b = b; this.size = size; }
    }

    /**
     * What Python's difflib.SequenceMatcher(None, a, b, autojunk=False).get_matching_blocks() finds,
     * without its closing entry. Values must be from 0 up to `values` - 1.
     */
    static List<Block> matchingBlocks(int[] a, int[] b, int values) {
        // Where each value is in b: places[start[v]] up to places[start[v + 1]].
        int[] start = new int[values + 1], places = new int[b.length];
        for (int v : b) start[v + 1]++;
        for (int v = 0; v < values; v++) start[v + 1] += start[v];
        int[] fill = start.clone();
        for (int j = 0; j < b.length; j++) places[fill[b[j]]++] = j;

        List<Block> found = new ArrayList<>();
        List<int[]> todo = new ArrayList<>();
        todo.add(new int[] {0, a.length, 0, b.length});
        int[] run = new int[b.length + 1];                  // run[j + 1]: length of the match ending at b[j]
        while (!todo.isEmpty()) {
            int[] r = todo.remove(todo.size() - 1);
            int bestA = r[0], bestB = r[2], best = 0;
            for (int i = r[0]; i < r[1]; i++) {
                // Backwards, so run[j] is still the previous word's when it's needed.
                int here = 0, hereB = 0;
                for (int k = start[a[i] + 1] - 1; k >= start[a[i]]; k--) {
                    int j = places[k];
                    if (j >= r[3]) continue;
                    if (j < r[2]) break;
                    run[j + 1] = run[j] + 1;
                    if (run[j + 1] >= here) { here = run[j + 1]; hereB = j; }
                }
                // The previous word's matches have been used now.
                if (i > r[0] && a[i] != a[i - 1]) for (int k = start[a[i - 1]]; k < start[a[i - 1] + 1]; k++) run[places[k] + 1] = 0;
                if (here > best) { best = here; bestA = i - here + 1; bestB = hereB - here + 1; }
            }
            Arrays.fill(run, r[2], r[3] + 1, 0);
            if (best == 0) continue;
            found.add(new Block(bestA, bestB, best));
            if (r[0] < bestA && r[2] < bestB) todo.add(new int[] {r[0], bestA, r[2], bestB});
            if (bestA + best < r[1] && bestB + best < r[3]) todo.add(new int[] {bestA + best, r[1], bestB + best, r[3]});
        }
        found.sort((x, y) -> x.a != y.a ? Integer.compare(x.a, y.a) : Integer.compare(x.b, y.b));
        List<Block> merged = new ArrayList<>();
        for (Block f : found) {
            Block last = merged.isEmpty() ? null : merged.get(merged.size() - 1);
            if (last != null && last.a + last.size == f.a && last.b + last.size == f.b) merged.set(merged.size() - 1, new Block(last.a, last.b, last.size + f.size));
            else merged.add(f);
        }
        return merged;
    }

    /** For each phrase (its words as written), the share of its words found in the subtitles. */
    public static double[] matchFractions(List<List<String>> phrases, String srt) {
        Map<String, Integer> ids = new HashMap<>();
        List<Integer> spoken = new ArrayList<>(), owner = new ArrayList<>(), written = new ArrayList<>();
        for (int p = 0; p < phrases.size(); p++) {
            for (String w : phrases.get(p)) for (String n : words(w)) { spoken.add(id(ids, n)); owner.add(p); }
        }
        for (String n : subtitleWords(srt)) written.add(id(ids, n));
        int[] hit = new int[phrases.size()], all = new int[phrases.size()];
        for (int p : owner) all[p]++;
        for (Block k : matchingBlocks(ints(spoken), ints(written), ids.size())) {
            if (k.size >= 2) for (int i = k.a; i < k.a + k.size; i++) hit[owner.get(i)]++;
        }
        double[] out = new double[phrases.size()];
        for (int p = 0; p < out.length; p++) out[p] = all[p] == 0 ? 0 : (double) hit[p] / all[p];
        return out;
    }

    private static int id(Map<String, Integer> ids, String s) {
        Integer v = ids.get(s);
        if (v == null) ids.put(s, v = ids.size());
        return v;
    }

    private static int[] ints(List<Integer> x) {
        int[] out = new int[x.size()];
        for (int i = 0; i < out.length; i++) out[i] = x.get(i);
        return out;
    }
}
