// On-device transcription of an audio file with Apple's SpeechAnalyzer +
// SpeechTranscriber, keeping per-word (per-run) time ranges.

import AVFoundation
import Foundation
import Speech

struct TimedWord: Codable {
    let text: String
    let start: Double
    let end: Double
    var confidence: Double? = nil   // recogniser confidence, 0 to 1
}

struct TranscriptSegment: Codable {
    let text: String
    let start: Double
    let end: Double
    let words: [TimedWord]
}

enum TranscribeError: Error { case unsupportedLocale }

/// Transcribe a whole file. `progress` gets called with seconds of audio finalised so far.
func transcribeFile(_ url: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> [TranscriptSegment] {
    guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
        throw TranscribeError.unsupportedLocale
    }
    let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                        attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        try await request.downloadAndInstall()
    }
    let analyzer = SpeechAnalyzer(modules: [transcriber])

    let collector = Task { () -> [TranscriptSegment] in
        var segments: [TranscriptSegment] = []
        for try await result in transcriber.results {
            var words: [TimedWord] = []
            for run in result.text.runs {
                guard let r = run.audioTimeRange else { continue }
                let w = String(result.text[run.range].characters).trimmingCharacters(in: .whitespaces)
                if w.isEmpty { continue }
                words.append(TimedWord(text: w, start: r.start.seconds, end: r.end.seconds,
                                        confidence: run.transcriptionConfidence))
            }
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            segments.append(TranscriptSegment(text: text, start: result.range.start.seconds,
                                              end: result.range.end.seconds, words: words))
            progress?(result.range.end.seconds)
        }
        return segments
    }

    let file = try AVAudioFile(forReading: url)
    if let last = try await analyzer.analyzeSequence(from: file) {
        try await analyzer.finalizeAndFinish(through: last)
    } else {
        await analyzer.cancelAndFinishNow()
    }
    return try await collector.value
}

/// Split transcript phrases into sentences at words ending in . ? or ! (not after titles such as
/// "Mr." or initials such as "C." and "J.D."). The recogniser sometimes runs a character's line and
/// the describer's next line into one phrase ("Got it. At the restaurant."); splitting lets each
/// sentence be matched to the subtitles and labelled on its own.
func splitIntoSentences(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
    let titles: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "st.", "jr.", "sr.", "vs.", "prof.", "mt."]
    func endsSentence(_ w: String) -> Bool {
        let t = w.trimmingCharacters(in: .whitespaces)
        guard let last = t.last, ".?!".contains(last) else { return false }
        if last == "." {
            if titles.contains(t.lowercased()) { return false }
            if t.range(of: #"^([A-Za-z]\.)+$"#, options: .regularExpression) != nil { return false }   // C. / J.D.
        }
        return true
    }
    var out: [TranscriptSegment] = []
    for seg in segments {
        guard seg.words.count > 1 else { out.append(seg); continue }
        var run: [TimedWord] = []
        var pieces: [[TimedWord]] = []
        for (i, w) in seg.words.enumerated() {
            run.append(w)
            if endsSentence(w.text) && i < seg.words.count - 1 { pieces.append(run); run = [] }
        }
        if !run.isEmpty { pieces.append(run) }
        if pieces.count == 1 { out.append(seg); continue }
        for p in pieces {
            out.append(TranscriptSegment(text: p.map(\.text).joined(separator: " "),
                                         start: p.first!.start, end: p.last!.end, words: p))
        }
    }
    return out
}
