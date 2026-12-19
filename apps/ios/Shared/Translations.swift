// Translated subtitles read by the describer (always on: every title, whenever its lines are decided).
//
// When a character speaks another language (Elvish, Black Speech), the programme shows English
// subtitles and the describer reads them out. Those words match the subtitles, so the voice step
// calls them dialogue and they are never played. Two clues find them again:
//  1. Subtitles for the hard of hearing mark the passage: "[in Sindarin] Obey him." until "[in English]".
//     A phrase there that sounds at all like the describer (voice >= 0.5) is the describer reading it.
//  2. The describer says "A subtitle", in the phrase itself or the one just before.
// Mac test on everything on the phone (work/foreign/): Rings of Power S2 15 lines, S1 6;
// Bob's Burgers, South Park and Project Hail Mary none.

import Foundation

struct SubtitleCue {
    var start: Double, end: Double, text: String
}

/// The cues of an SRT file, text kept as written (tags and all).
func subtitleCues(srt: String) -> [SubtitleCue] {
    func seconds(_ s: Substring) -> Double? {
        let p = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ".", with: ",").split(separator: ":")
        guard p.count == 3, let h = Double(p[0]), let m = Double(p[1]) else { return nil }
        let sm = p[2].split(separator: ",")
        guard let s0 = Double(sm[0]) else { return nil }
        let ms = sm.count > 1 ? (Double(sm[1].prefix(3)) ?? 0) / 1000 : 0
        return h * 3600 + m * 60 + s0 + ms
    }
    var out: [SubtitleCue] = []
    let text = srt.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\u{FEFF}", with: "")
    for block in text.components(separatedBy: "\n\n") {
        let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
        guard let t = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
        let parts = lines[t].components(separatedBy: "-->")
        guard parts.count == 2, let a = seconds(Substring(parts[0])),
              let z = seconds(Substring(parts[1].trimmingCharacters(in: .whitespaces).prefix(12))) else { continue }
        out.append(SubtitleCue(start: a, end: z, text: lines[(t + 1)...].joined(separator: " ")))
    }
    return out
}

/// Stretches of subtitle time (not programme time) where the subtitles say another language is spoken:
/// from a cue tagged "[in Sindarin]", "[speaking Quenya]", "[Adar, in Black Speech]" … through the cues
/// that follow within 4 s, until one tagged "[in English]". Tags about a voice ("[in a deep voice]") don't count.
func foreignPassages(_ cues: [SubtitleCue]) -> [ClosedRange<Double>] {
    // The language keeps its capital ("[in Sindarin]", not "[in distance]"); the word before it needn't
    // ("[In Sindarin]", "[Speaking Quenya]").
    let language = try! NSRegularExpression(pattern: #"\b(?:[Ii]n|[Ss]peaking|[Ss]peaks)\s+(?!English\b)[A-Z][a-z]+"#)
    let english = try! NSRegularExpression(pattern: #"\b[Ii]n English\b"#)
    let tag = try! NSRegularExpression(pattern: #"\[([^\]]*)\]"#)
    func has(_ re: NSRegularExpression, _ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
    var spans: [ClosedRange<Double>] = []
    var current: (start: Double, end: Double)?
    for c in cues {
        let tags = tag.matches(in: c.text, range: NSRange(c.text.startIndex..., in: c.text))
            .compactMap { Range($0.range(at: 1), in: c.text).map { String(c.text[$0]) } }
        if tags.contains(where: { has(language, $0) && !$0.lowercased().contains("voice") }) {
            if let cur = current { spans.append(cur.start...cur.end) }
            current = (c.start, c.end)
        } else if tags.contains(where: { has(english, $0) }) {
            if let cur = current { spans.append(cur.start...cur.end) }
            current = nil
        } else if let cur = current, c.start - cur.end < 4 {
            current = (cur.start, c.end)
        } else {
            if let cur = current { spans.append(cur.start...cur.end) }
            current = nil
        }
    }
    if let cur = current { spans.append(cur.start...cur.end) }
    return spans
}

private func cueWords(_ s: String) -> Set<String> {
    var t = s
    for pattern in ["<[^>]+>", "\\{[^}]*\\}", "\\[.*?\\]", "\\(.*?\\)", "♪"] {
        t = t.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
    }
    return Set(t.split(whereSeparator: \.isWhitespace).flatMap { normTokens(String($0)) })
}

/// The cue within 8 s that holds most of the phrase's words: (share of words, cue).
private func bestCue(_ text: String, at time: Double, _ cues: [SubtitleCue]) -> (Double, SubtitleCue)? {
    let w = cueWords(text)
    guard !w.isEmpty else { return nil }
    var best: (Double, SubtitleCue)?
    for c in cues where abs(c.start - time) <= 8 {
        let share = Double(w.intersection(cueWords(c.text)).count) / Double(w.count)
        if best == nil || share > best!.0 { best = (share, c) }
    }
    return best
}

private func median(_ v: [Double]) -> Double {
    let s = v.sorted()
    return s.isEmpty ? 0 : s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

/// Subtitle files are not always timed to the audio-described track (Rings of Power S2 E05: 6.2 s early).
/// From characters' lines that are plainly in the subtitles: (programme time, programme minus subtitle time).
private func timingPoints(_ rows: [[String: Any]], _ cues: [SubtitleCue]) -> [(Double, Double)] {
    rows.compactMap { d in
        guard let start = d["start"] as? Double, let text = d["text"] as? String,
              (d["narrationBefore"] as? Bool) == false, (d["voice"] as? Double ?? 1) <= 0.2,
              (d["subtitleMatch"] as? Double ?? 0) >= 0.9, text.split(separator: " ").count >= 3,
              let (share, cue) = bestCue(text, at: start, cues), share >= 0.8 else { return nil }
        return (start, start - cue.start)
    }
}

/// The offset near `time`: the median of the points within 5 minutes, else of all of them.
private func offset(at time: Double, _ points: [(Double, Double)]) -> Double {
    let near = points.filter { abs($0.0 - time) <= 300 }.map(\.1)
    return median(near.isEmpty ? points.map(\.1) : near)
}

/// Rows (*_voice.json, already decided) the describer reads as a translated subtitle.
func translatedSubtitleRows(_ rows: [[String: Any]], srt: String?) -> Set<Int> {
    let saysSubtitle = { (s: String) in s.range(of: #"^\W*(a )?subtitle\b"#, options: [.regularExpression, .caseInsensitive]) != nil }
    let cues = srt.map(subtitleCues) ?? []
    let spans = foreignPassages(cues)
    let points = spans.isEmpty ? [] : timingPoints(rows, cues)
    var out = Set<Int>()
    for (i, d) in rows.enumerated() {
        guard (d["narration"] as? Bool) == false, let text = d["text"] as? String, let start = d["start"] as? Double else { continue }
        let voice = d["voice"] as? Double ?? 0, match = d["subtitleMatch"] as? Double ?? 0
        // 2. "A subtitle, go in peace." / "A subtitle." then the line.
        if saysSubtitle(text) { out.insert(i); continue }
        if i > 0, let prev = rows[i - 1]["text"] as? String, saysSubtitle(prev), match >= 0.6,
           let prevEnd = rows[i - 1]["end"] as? Double, start - prevEnd <= 3 { out.insert(i); continue }
        // 1. Inside a passage the subtitles mark as another language, sounding like the describer.
        if voice >= 0.5, match >= 0.6 {
            let t = start - offset(at: start, points)
            if spans.contains(where: { t >= $0.lowerBound - 1 && t <= $0.upperBound + 1 }) { out.insert(i) }
        }
    }
    return out
}
