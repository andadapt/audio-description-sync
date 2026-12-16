// Narrator voice clue: train a narrator-vs-other sound classifier from the season's
// own confident phrases, then score every phrase. Mirrors tools/voice_clips.py,
// tools/swift/VoiceModel.swift and tools/score_voice.py.

import AVFoundation
import CoreML
import CreateML
import Foundation
import SoundAnalysis

/// One transcript phrase as written by the pipeline test.
struct PipelinePhrase {
    var index: Int, text: String, start: Double, end: Double
    var subtitleMatch: Double, modelLabel: String, narration: Bool
    var confidence: Double?   // mean recogniser confidence of the phrase's words

    init?(_ d: [String: Any]) {
        guard let i = d["index"] as? Int, let s = d["start"] as? Double, let e = d["end"] as? Double else { return nil }
        index = i; start = s; end = e
        text = d["text"] as? String ?? ""
        subtitleMatch = d["subtitleMatch"] as? Double ?? 0
        modelLabel = d["modelLabel"] as? String ?? ""
        narration = d["narration"] as? Bool ?? false
        confidence = d["confidence"] as? Double
    }

    /// Heard clearly by the recogniser (nil when the pipeline output has no confidence).
    var clear: Bool? { confidence.map { $0 >= clearConfidence } }

    /// Training label, or nil if the phrase is too short or not confident. Narrator phrases
    /// may be short (describers often say just "At school."); they are padded to 1 s when cut.
    var trainingLabel: String? {
        let dur = end - start
        if narration && modelLabel == "narration" {                      // subtitles and model agree
            return dur >= 0.4 && clear != false ? "narrator" : nil        // skip garbled lines
        }
        if subtitleMatch >= 0.8 && dur >= 1.0 { return "other" }          // mostly in the subtitles
        return nil
    }

    /// A describer's scene header, such as "At the restaurant." or "Later.": short and
    /// starting with a place or time word. The voice clue never drops these, because
    /// they are often spoken over loud scene-change music.
    var isSceneHeader: Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.split(separator: " ").count <= 6 else { return false }
        return t.range(of: #"^(at|in|on|inside|outside|back at|back in|later|meanwhile|that night|the next (day|morning)|now)\b"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
    }
}

extension PipelinePhrase {
    /// Describers don't ask questions, exclaim or trail off. Hand-checking (batch b1) found
    /// most false narration ends this way ("Ah!", "What?", "I am not..."). Across both shows,
    /// against the agreed answer keys: precision +0.6 to +1.2 points, recall -0.7 to 0.
    /// A one- or two-word line that reads like audio description: someone doing something in the
    /// present tense ("Zeke misses.", "She smirks."), a place or person ("At school.", "With Louise."),
    /// a time ("Next day.") or an ongoing action ("Looking on.").
    var readsLikeDescription: Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = t.split(separator: " ")
        if words.count == 2, t.range(of: #"^(he|she|they|it|one|someone|everyone|[A-Z][a-z'’\-]+) [a-z]+s[.,]?$"#, options: .regularExpression) != nil {
            let verb = words[1].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,"))
            let notVerbs: Set<String> = ["is", "was", "has", "does", "his", "hers", "its", "this", "yes", "us", "bus", "boss", "miss",
                                         "less", "plus", "thus", "dress", "guess", "chess", "glass", "kiss", "press", "business",
                                         "princess", "mess", "gas", "series", "news"]
            if !notVerbs.contains(verb) { return true }
        }
        let patterns = [#"^(at|with|to|into|inside|outside|in|on|back at|back in|near|under|behind) (the )?[a-z'’]+[.,]?$"#,
                        #"^(next day|present day|later|meanwhile|that night|morning|night|days later|years later)[.,]?$"#,
                        #"^[a-z]+ing (on|away|off|back|out|in|up|down|around|over)[.,]?$"#]
        return patterns.contains { t.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    var soundsLikeDialogue: Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasSuffix("?") || t.hasSuffix("!") || t.hasSuffix("...") || t.hasSuffix("…")
    }
}

/// At most this many "other" training clips per narrator clip (keeps the classes balanced).
let otherPerNarrator = 3
/// At most this many narrator clips (so at most 4x this in all). Bob's Burgers' 22 episodes trained
/// on 2,872 clips on the phone; the two test seasons use 315 and 429, so they are unaffected.
let maxNarratorClips = 600

let voiceVeto = 0.2         // drop flagged phrases that score below this (if also unclear)
let voiceRescue = 0.7       // add unflagged phrases above this that aren't in the subtitles (if clear)
let clearConfidence = 0.8   // recogniser confidence that counts as "heard clearly"
/// Flagged lines of 1 or 2 words need at least this voice score ("Lisa.", "Captain."), unless they
/// read like a description ("Zeke misses.", "At school."), which need only `describedShortLineVoice`.
/// Mac test on 249 known short lines (2026-12-06): keeps 37 of 43 narration lines with the same 3
/// mistakes as before; a flat 0.3 bar kept 37 with 4, and played bare words like "Captain.".
let shortLineVoice = 0.5
let describedShortLineVoice = 0.2

/// Mean recogniser confidence of a transcript phrase's words.
func meanConfidence(_ s: TranscriptSegment) -> Double? {
    let c = s.words.compactMap(\.confidence)
    return c.isEmpty ? nil : c.reduce(0, +) / Double(c.count)
}

/// Write a 16 kHz mono float WAV.
func writeWAV(_ samples: ArraySlice<Float>, to url: URL) throws {
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SR, channels: 1, interleaved: false)!
    let file = try AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let chunk = 1 << 16
    var i = samples.startIndex
    while i < samples.endIndex {
        let n = min(chunk, samples.endIndex - i)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        buf.frameLength = AVAudioFrameCount(n)
        samples[i..<(i + n)].withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
        try file.write(from: buf)
        i += n
    }
}

/// Cut labelled phrases of one episode into dir/narrator and dir/other.
func writeTrainingClips(samples: [Float], labelled: [(phrase: PipelinePhrase, label: String)], episode: String, dir: URL) throws -> [String: [URL]] {
    var out: [String: [URL]] = ["narrator": [], "other": []]
    for (p, label) in labelled {
        var t0 = p.start, t1 = p.end
        if t1 - t0 < 1.0 { let c = (t0 + t1) / 2; t0 = max(0, c - 0.5); t1 = c + 0.5 }   // pad short clips to 1 s
        let a = max(0, Int(t0 * SR)), b = min(samples.count, Int(t1 * SR))
        guard b > a else { continue }
        let d = dir.appendingPathComponent(label)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let url = d.appendingPathComponent(String(format: "%@_%04d.wav", episode, p.index))
        try writeWAV(samples[a..<b], to: url)
        out[label]!.append(url)
    }
    return out
}

/// VGGish features with logistic regression. On voice-isolated audio this beat Create ML's default
/// features on both test shows (docs/narrator-voice-experiments.md, 2026-12-06).
func trainVoiceModel(_ data: [String: [URL]]) throws -> MLModel {
    typealias MP = MLSoundClassifier.ModelParameters
    let params = MP(validation: .none, maxIterations: 50, overlapFactor: 0.5,
                    algorithm: .transferLearning(featureExtractor: .vggish(revision: 1), classifier: .logisticRegressor),
                    featureExtractionTimeWindowSize: 0.975)
    return try MLSoundClassifier(trainingData: .filesByLabel(data), parameters: params).model
}

/// 16 kHz samples from a temporary raw file (native Float32), as written by saveVoiceIsolated.
func loadSamples(_ url: URL) throws -> [Float] {
    let d = try Data(contentsOf: url, options: .alwaysMapped)
    return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

/// Decode an episode with everything but voices removed (Apple's sound isolation, the same unit
/// used for playback), as 16 kHz mono, into `dest` (raw Float32, for loadSamples). Falls back to the
/// plain mix if isolation isn't available. Written a piece at a time: holding the samples (230 MB for
/// an hour) and a copy to save them doubled that while transcription and the language model ran too.
func saveVoiceIsolated(_ audio: URL, tmp: URL, to dest: URL) throws {
    let f = try AVAudioFile(forReading: audio)
    let seconds = Double(f.length) / f.processingFormat.sampleRate
    let iso = tmp.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: iso) }
    // In 60 s pieces: isolateNarration reads each clip whole (several full-rate copies), which for a
    // whole hour-long episode closed the app on the phone. Each piece warms up on the second before it.
    let pieces = stride(from: 0.0, to: seconds, by: 60.0).map { NarrationClip(episode: "", start: $0, end: min(seconds, $0 + 60)) }
    var source = iso
    do {
        try isolateNarration(source: audio, clips: pieces, to: iso, fadeOut: 0.02)
    } catch {
        source = audio
    }
    try? FileManager.default.removeItem(at: dest)
    FileManager.default.createFile(atPath: dest.path, contents: nil)
    let fh = try FileHandle(forWritingTo: dest)
    defer { try? fh.close() }
    try decodeChunks(source) { try fh.write(contentsOf: Data(buffer: $0)) }
}

private final class WindowCollector: NSObject, SNResultsObserving {
    var windows: [(start: Double, end: Double, p: Double)] = []
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let s = r.timeRange.start.seconds
        windows.append((s, s + r.timeRange.duration.seconds, r.classification(forIdentifier: "narrator")?.confidence ?? 0))
    }
}

/// Narrator probability for each 0.975 s window (50% overlap) of 16 kHz mono samples (already
/// decoded, so the episode is read only once in the voice stage).
func scoreVoiceWindows(model: MLModel, samples: [Float]) throws -> [(start: Double, end: Double, p: Double)] {
    let request = try SNClassifySoundRequest(mlModel: model)
    request.overlapFactor = 0.5
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SR, channels: 1, interleaved: false)!
    let analyzer = SNAudioStreamAnalyzer(format: fmt)
    let collector = WindowCollector()
    try analyzer.add(request, withObserver: collector)
    let chunk = 1 << 15
    var i = 0
    while i < samples.count {
        let n = min(chunk, samples.count - i)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        buf.frameLength = AVAudioFrameCount(n)
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress! + i, count: n) }
        analyzer.analyze(buf, atAudioFramePosition: AVAudioFramePosition(i))
        i += n
    }
    analyzer.completeAnalysis()
    return collector.windows
}

/// Mean window score per phrase (windows centred inside it, else the nearest window).
func phraseVoiceScores(_ windows: [(start: Double, end: Double, p: Double)], _ phrases: [PipelinePhrase]) -> [Double] {
    let centres = windows.map { ($0.start + $0.end) / 2 }
    return phrases.map { ph in
        let inside = centres.indices.filter { centres[$0] >= ph.start && centres[$0] <= ph.end }
        if !inside.isEmpty { return inside.reduce(0) { $0 + windows[$1].p } / Double(inside.count) }
        let mid = (ph.start + ph.end) / 2
        guard let k = centres.indices.min(by: { abs(centres[$0] - mid) < abs(centres[$1] - mid) }) else { return 0 }
        return windows[k].p
    }
}

/// Final narration decision with the voice clue. Drop a flagged phrase only if it sounds
/// unlike the narrator and was heard unclearly, and isn't a scene header; add one only if it sounds like the
/// narrator, was heard clearly and isn't in the subtitles. Without confidence, voice alone decides.
func narrationWithVoice(_ p: PipelinePhrase, voice: Double) -> Bool {
    if p.soundsLikeDialogue { return false }
    if p.narration {
        if p.isSceneHeader { return true }
        // One- or two-word lines ("Lisa.", "Oh crap.") must sound like the narrator, less so if they
        // read like a description ("Zeke misses.").
        if p.text.split(separator: " ").count <= 2 && voice < (p.readsLikeDescription ? describedShortLineVoice : shortLineVoice) { return false }
        return voice >= voiceVeto || p.clear == true
    }
    return voice > voiceRescue && p.subtitleMatch < rescueSubtitleLimit && p.clear != false
}

/// Final decision for an episode without subtitles: the language model and the voice must agree.
func narrationWithoutSubtitles(_ p: PipelinePhrase, voice: Double) -> Bool {
    p.narration && voice > 0.5 && !p.soundsLikeDialogue
}

/// A phrase may be added on voice alone if at most this share of it is in the subtitles (a phrase that
/// mixes a character line and narration). With the VGGish model this found more narration on Bob's
/// Burgers with no extra wrong words; South Park was unchanged.
let rescueSubtitleLimit = 0.6

// MARK: Learning the voice without subtitles
//
// With no subtitles there are no sure examples of either voice. Start from lines only a describer says
// (credits, "has been described by …"), then over a few rounds add the language model's narration
// picks that the last round's model agrees sound like the narrator. Tested on two shows:
// docs/narrator-voice-experiments.md.

/// Written into every *_voice.json row, so results from this version of the voice step can be told
/// apart from older ones (the Tuning tab only samples titles with current results).
let voiceMethod = "isolated-vggish-1"

/// Fewer subtitle-confirmed "other" clips than this across the title: learn the voice from credit lines.
let minSubtitleOtherClips = 20
let seedRounds = 3          // cleaning rounds after the first model
let seedAddVoice = 0.7      // the last round must score a phrase at least this to add it as narrator

extension PipelinePhrase {
    /// Credit-style wording only a describer says: credits, and the audio description company's line.
    /// Found at the end of some shows (South Park) and the start of others (Bob's Burgers).
    var isDescriberLine: Bool {
        subtitleMatch < subtitleCandidateThreshold && (isCreditLine(text) ||
            text.range(of: #"\b(described by|audio description|description (by|provided)|narrated by|producers?\b.*,|captioned by)"#,
                       options: [.regularExpression, .caseInsensitive]) != nil)
    }

    /// Training label when learning from credit lines. `previous` is the last round's voice score (nil in round 0).
    func seededLabel(previous: Double?) -> String? {
        let dur = end - start
        if isDescriberLine { return "narrator" }
        if let v = previous, narration, clear == true, dur >= 0.4, v >= seedAddVoice, !soundsLikeDialogue { return "narrator" }
        if dur >= 1.0, modelLabel == "dialogue", previous.map({ $0 < 0.5 }) ?? true { return "other" }
        return nil
    }
}

struct VoiceTrainingError: LocalizedError {
    var errorDescription: String? {
        "there are no subtitles to learn the describer's voice from, and no credits read by the describer were found. Add subtitles for at least one episode"
    }
}

/// Decide again from saved voice results (*_voice.json rows), with the current settings, without
/// training or scoring again. `translations`: also play translated subtitles the describer reads
/// (Translations.swift), found with the episode's subtitles `srt`. Returns the rows and how many decisions changed.
func redecideVoiceRows(_ rows: [[String: Any]], translations: Bool = false, srt: String? = nil) -> (rows: [[String: Any]], changed: Int) {
    let hasSubtitles = rows.contains { ($0["subtitleMatch"] as? Double ?? 0) > 0 }
    var out = rows
    for i in out.indices {
        out[i]["narration"] = out[i]["narrationBefore"]
        out[i]["translation"] = nil
        guard let p = PipelinePhrase(out[i]), let v = out[i]["voice"] as? Double else { continue }
        out[i]["narration"] = hasSubtitles ? narrationWithVoice(p, voice: v) : narrationWithoutSubtitles(p, voice: v)
    }
    if translations {
        for i in translatedSubtitleRows(out, srt: srt) { out[i]["narration"] = true; out[i]["translation"] = true }
    }
    let changed = out.indices.filter { (out[$0]["narration"] as? Bool) != (rows[$0]["narration"] as? Bool)
                                        || (out[$0]["translation"] != nil) != (rows[$0]["translation"] != nil) }.count
    return (out, changed)
}
