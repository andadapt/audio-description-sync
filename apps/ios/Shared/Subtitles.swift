// Subtitle clue: which transcript phrases are already explained by the subtitle text.
// A port of tools/detect_text.py (norm_tokens, sub_words) and tools/combine.py
// (difflib matching, blocks of 2+ words, phrase is "subtitle-free" if < 30% of
// its words matched). Phrases that are subtitle-free are narration candidates.

import Foundation

private let numberWords = "zero one two three four five six seven eight nine ten eleven twelve".split(separator: " ").map(String.init)
private let expansions: [String: [String]] = [
    "wanna": ["want", "to"], "gonna": ["going", "to"], "gotta": ["got", "to"],
    "kinda": ["kind", "of"], "outta": ["out", "of"], "lemme": ["let", "me"],
    "gimme": ["give", "me"], "ok": ["okay"], "mr": ["mister"], "mrs": ["missus"],
]

/// Normalise one written word into comparable tokens (handles 6-7, wanna, Mr.).
func normTokens(_ word: String) -> [String] {
    var out: [String] = []
    for part in word.lowercased().split(whereSeparator: { "-\u{2014}\u{2013}/".contains($0) }) {
        let n = String(part.unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) }.map(Character.init))
        if n.isEmpty { continue }
        if let v = Int(n), n.allSatisfy(\.isNumber), v < numberWords.count {
            out.append(numberWords[v])
        } else {
            out.append(contentsOf: expansions[n] ?? [n])
        }
    }
    return out
}

/// Normalised words of an SRT file, ignoring [sound cues], (asides), <tags>, {\an8} position codes and ♪.
func subtitleTokens(srt: String) -> [String] {
    let text = srt.replacingOccurrences(of: "\r", with: "")
    var out: [String] = []
    for block in text.components(separatedBy: "\n\n") {
        let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
        guard let t = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
        var cue = lines[(t + 1)...].joined(separator: "\n")
        // (?s): a [sound cue] or (aside) can run over two lines of a cue.
        for pattern in ["<[^>]+>", "\\{[^}]*\\}", "(?s)\\[.*?\\]", "(?s)\\(.*?\\)", "♪"] {
            cue = cue.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        for w in cue.split(whereSeparator: \.isWhitespace) { out.append(contentsOf: normTokens(String(w))) }
    }
    return out
}

/// difflib.SequenceMatcher(None, a, b, autojunk=False).get_matching_blocks(), without the final sentinel.
func matchingBlocks(_ a: [Int], _ b: [Int]) -> [(a: Int, b: Int, size: Int)] {
    var b2j: [Int: [Int]] = [:]
    for (j, x) in b.enumerated() { b2j[x, default: []].append(j) }

    func longest(_ alo: Int, _ ahi: Int, _ blo: Int, _ bhi: Int) -> (Int, Int, Int) {
        var besti = alo, bestj = blo, bestsize = 0
        var j2len: [Int: Int] = [:]
        for i in alo..<ahi {
            var newj2len: [Int: Int] = [:]
            for j in b2j[a[i]] ?? [] {
                if j < blo { continue }
                if j >= bhi { break }
                let k = (j2len[j - 1] ?? 0) + 1
                newj2len[j] = k
                if k > bestsize { besti = i - k + 1; bestj = j - k + 1; bestsize = k }
            }
            j2len = newj2len
        }
        return (besti, bestj, bestsize)
    }

    var queue = [(0, a.count, 0, b.count)]
    var found: [(Int, Int, Int)] = []
    while let (alo, ahi, blo, bhi) = queue.popLast() {
        let (i, j, k) = longest(alo, ahi, blo, bhi)
        guard k > 0 else { continue }
        found.append((i, j, k))
        if alo < i && blo < j { queue.append((alo, i, blo, j)) }
        if i + k < ahi && j + k < bhi { queue.append((i + k, ahi, j + k, bhi)) }
    }
    found.sort { ($0.0, $0.1) < ($1.0, $1.1) }
    // Merge adjacent blocks, as difflib does.
    var merged: [(a: Int, b: Int, size: Int)] = []
    for (i, j, k) in found {
        if let last = merged.last, last.a + last.size == i, last.b + last.size == j {
            merged[merged.count - 1].size += k
        } else {
            merged.append((i, j, k))
        }
    }
    return merged
}

/// For each transcript phrase, the fraction of its words found in the subtitles.
func subtitleMatchFractions(segments: [TranscriptSegment], srt: String) -> [Double] {
    var ids: [String: Int] = [:]
    func id(_ s: String) -> Int { if let v = ids[s] { return v }; ids[s] = ids.count; return ids.count - 1 }
    var owner: [Int] = []
    var a: [Int] = []
    for (i, s) in segments.enumerated() {
        for w in s.words { for n in normTokens(w.text) { owner.append(i); a.append(id(n)) } }
    }
    let b = subtitleTokens(srt: srt).map(id)
    var matched = [Bool](repeating: false, count: a.count)
    for blk in matchingBlocks(a, b) where blk.size >= 2 {
        for k in blk.a..<(blk.a + blk.size) { matched[k] = true }
    }
    var hit = [Int](repeating: 0, count: segments.count), all = [Int](repeating: 0, count: segments.count)
    for (k, i) in owner.enumerated() { all[i] += 1; if matched[k] { hit[i] += 1 } }
    return (0..<segments.count).map { all[$0] == 0 ? 0 : Double(hit[$0]) / Double(all[$0]) }
}

/// Phrases with under 30% of words in the subtitles are narration candidates.
let subtitleCandidateThreshold = 0.3
