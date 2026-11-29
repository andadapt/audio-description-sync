// Speed tests for the on-phone pipeline. Each test returns a plain-language
// summary line and records details for results.json in the Documents folder.

import Foundation
import Observation
import UIKit

enum TestID: String, CaseIterable, Identifiable {
    case fingerprintSerial, fingerprintParallel, transcribe, classify, pipeline, voice
    var id: String { rawValue }
    var title: String {
        switch self {
        case .pipeline: return "Subtitles then labels, all episodes"
        case .voice: return "Narrator voice model, all episodes"
        case .fingerprintSerial: return "Fingerprint season, one at a time"
        case .fingerprintParallel: return "Fingerprint season, all at once"
        case .transcribe: return "Transcribe episode 1"
        case .classify: return "Label episode 1 lines"
        }
    }
}

enum TestState: Equatable {
    case notRun, running(String), done(String), failed(String)
    var text: String {
        switch self {
        case .notRun: return "Not run"
        case .running(let s): return "Running. \(s)"
        case .done(let s): return s
        case .failed(let s): return "Failed. \(s)"
        }
    }
}

@MainActor @Observable
final class Bench {
    var states: [TestID: TestState] = [:]
    var isRunning = false
    private var details: [String: Any] = [:]
    private var transcriptURL: URL?

    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    var episodes: [URL] {
        // South Park S28 is no longer bundled: use the copy downloaded in the Library (AudioVault 25881).
        let dir = docs.appendingPathComponent("Library/25881/audio")
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension.lowercased() == "mp3" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func state(_ t: TestID) -> TestState { states[t] ?? .notRun }

    func runAll() async {
        for t in TestID.allCases { await run(t) }
        announce("All tests finished.")
    }

    func run(_ t: TestID) async {
        isRunning = true
        defer { isRunning = false }
        states[t] = .running("Please wait.")
        let start = Date()
        do {
            let summary: String
            switch t {
            case .fingerprintSerial: summary = try await fingerprint(parallel: false)
            case .fingerprintParallel: summary = try await fingerprint(parallel: true)
            case .transcribe: summary = try await transcribe()
            case .classify: summary = try await classify()
            case .pipeline: summary = try await pipeline()
            case .voice: summary = try await voice()
            }
            states[t] = .done(summary)
            announce("\(t.title) finished. \(summary)")
        } catch {
            states[t] = .failed(error.localizedDescription)
            announce("\(t.title) failed.")
        }
        details["\(t.rawValue).wallSeconds"] = Date().timeIntervalSince(start)
        details["device"] = UIDevice.current.model + " " + UIDevice.current.systemVersion
        details["thermalStateAfter_\(t.rawValue)"] = ProcessInfo.processInfo.thermalState.rawValue
        save()
    }

    // MARK: tests

    private func fingerprint(parallel: Bool) async throws -> String {
        let files = episodes
        guard !files.isEmpty else { throw NSError(domain: "ADLab", code: 1, userInfo: [NSLocalizedDescriptionKey: "No episodes in the app bundle."]) }
        let t0 = Date()
        var timings: [FingerprintTiming] = []
        if parallel {
            timings = try await withThrowingTaskGroup(of: FingerprintTiming.self) { group in
                for f in files { group.addTask { try fingerprintFile(f).1 } }
                var out: [FingerprintTiming] = []
                for try await t in group { out.append(t) }
                return out
            }
        } else {
            for (i, f) in files.enumerated() {
                states[parallel ? .fingerprintParallel : .fingerprintSerial] = .running("Episode \(i + 1) of \(files.count).")
                let t = try await Task.detached(priority: .userInitiated) { try fingerprintFile(f).1 }.value
                timings.append(t)
            }
        }
        let wall = Date().timeIntervalSince(t0)
        let audio = timings.reduce(0) { $0 + $1.audioSeconds }
        let count = timings.reduce(0) { $0 + $1.fingerprints }
        let key = parallel ? "fingerprintParallel" : "fingerprintSerial"
        details[key] = timings.map { ["file": $0.file, "audio": $0.audioSeconds, "fingerprints": $0.fingerprints,
                                      "decode": $0.decode, "spectrogram": $0.spectrogram, "peaks": $0.peaks,
                                      "pairs": $0.pairs] }
        return String(format: "%d episodes, %.0f minutes of audio, %d fingerprints, in %.1f seconds. About %.1f seconds per episode.",
                      timings.count, audio / 60, count, wall, wall / Double(timings.count))
    }

    private func transcribe() async throws -> String {
        guard let ep = episodes.first else { throw NSError(domain: "ADLab", code: 1) }
        let t0 = Date()
        let segs = try await transcribeFile(ep) { secs in
            Task { @MainActor in self.states[.transcribe] = .running(String(format: "%.0f of about 1340 seconds done.", secs)) }
        }
        let wall = Date().timeIntervalSince(t0)
        let url = docs.appendingPathComponent("E01_transcript_phone.json")
        try JSONEncoder().encode(segs).write(to: url)
        transcriptURL = url
        let audio = segs.last?.end ?? 0
        let words = segs.reduce(0) { $0 + $1.words.count }
        details["transcribe"] = ["segments": segs.count, "words": words, "audio": audio, "seconds": wall]
        return String(format: "%d phrases, %d words, %.0f seconds of audio in %.1f seconds. %.0f times faster than real time.",
                      segs.count, words, audio, wall, audio / wall)
    }

    private func classify() async throws -> String {
        let status = languageModelStatus()
        guard status == "available" else {
            throw NSError(domain: "ADLab", code: 2, userInfo: [NSLocalizedDescriptionKey: "Apple Intelligence model is \(status)."])
        }
        let url = transcriptURL ?? Bundle.main.url(forResource: "E01_transcript", withExtension: "json")!
        let segs = try JSONDecoder().decode([TranscriptSegment].self, from: Data(contentsOf: url))
        let t0 = Date()
        let total = segs.count
        let out = await classifyLines(segs.map(\.text), batchSize: 1) { n in
            if n % 10 == 0 { Task { @MainActor in self.states[.classify] = .running("\(n) of \(total) lines.") } }
        }
        let wall = Date().timeIntervalSince(t0)
        try JSONEncoder().encode(out).write(to: docs.appendingPathComponent("E01_classified_phone.json"))
        let counts = Dictionary(grouping: out, by: \.kind).mapValues(\.count)
        details["classify"] = ["lines": out.count, "seconds": wall, "counts": counts]
        return String(format: "%d lines in %.1f seconds. %d narration, %d dialogue, %d other.",
                      out.count, wall, counts["narration"] ?? 0, counts["dialogue"] ?? 0,
                      out.count - (counts["narration"] ?? 0) - (counts["dialogue"] ?? 0))
    }

    /// The planned on-phone pipeline: transcribe, match against subtitles, then ask the
    /// language model only about phrases the subtitles don't explain.
    private func pipeline() async throws -> String {
        let status = languageModelStatus()
        guard status == "available" else {
            throw NSError(domain: "ADLab", code: 2, userInfo: [NSLocalizedDescriptionKey: "Apple Intelligence model is \(status)."])
        }
        let files = episodes
        var perEp: [[String: Any]] = []
        var lines: [String] = []
        let t0 = Date()
        for (n, file) in files.enumerated() {
            let ep = String(format: "E%02d", n + 1)
            guard let srtURL = Bundle.main.url(forResource: ep, withExtension: "srt") else {
                throw NSError(domain: "ADLab", code: 3, userInfo: [NSLocalizedDescriptionKey: "No subtitles for \(ep) in the app."])
            }
            let srt = try String(contentsOf: srtURL, encoding: .utf8)

            let total = files.count
            let r0 = try await runEpisodePipeline(audio: file, srt: srt) { msg in
                Task { @MainActor in self.states[.pipeline] = .running("Episode \(n + 1) of \(total): \(msg).") }
            }
            try JSONEncoder().encode(r0.segments).write(to: docs.appendingPathComponent("\(ep)_transcript_phone.json"))
            try JSONSerialization.data(withJSONObject: r0.phrases, options: [.prettyPrinted]).write(to: docs.appendingPathComponent("\(ep)_pipeline.json"))
            let r: [String: Any] = ["episode": ep, "audio": r0.segments.last?.end ?? 0, "phrases": r0.segments.count,
                                    "transcribeSeconds": r0.transcribeSeconds, "subtitleSeconds": r0.subtitleSeconds,
                                    "labelSeconds": r0.labelSeconds, "asked": r0.asked,
                                    "narration": r0.narration, "otherOrRefused": r0.refused,
                                    "thermalState": ProcessInfo.processInfo.thermalState.rawValue]
            perEp.append(r)
            lines.append(String(format: "Episode %d: %d phrases, transcribed in %.0f s, subtitles matched in %.2f s, %d phrases sent to the model in %.0f s, %d narration.",
                                n + 1, r0.segments.count, r0.transcribeSeconds, r0.subtitleSeconds, r0.asked, r0.labelSeconds, r0.narration))
            details["pipeline"] = perEp
        }
        return lines.joined(separator: " ") + String(format: " Total %.0f seconds.", Date().timeIntervalSince(t0))
    }

    /// Narrator voice clue: train on this season's confident phrases (from the pipeline
    /// test's output, or the bundled copy), then score every phrase of each episode.
    private func voice() async throws -> String {
        let files = episodes
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("voice", isDirectory: true)
        var inputs: [VoiceEpisodeInput] = []
        var sources: [String: String] = [:]
        let t0 = Date()
        for (n, file) in files.enumerated() {
            let ep = String(format: "E%02d", n + 1)
            let phoneURL = docs.appendingPathComponent("\(ep)_pipeline.json")
            let useBundle = !FileManager.default.fileExists(atPath: phoneURL.path)
            guard let url = useBundle ? Bundle.main.url(forResource: "\(ep)_pipeline", withExtension: "json") : phoneURL else {
                throw NSError(domain: "ADLab", code: 4, userInfo: [NSLocalizedDescriptionKey: "No pipeline results for \(ep). Run the subtitles test first."])
            }
            let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]] ?? []
            inputs.append(VoiceEpisodeInput(name: ep, audio: file, phrases: raw.compactMap(PipelinePhrase.init)))
            sources[ep] = useBundle ? "bundled Mac copy" : "phone"
        }
        let res = try await runVoiceStage(inputs, tmp: tmp) { msg in
            Task { @MainActor in self.states[.voice] = .running("\(msg.prefix(1).uppercased() + msg.dropFirst()).") }
        }
        var perEp: [[String: Any]] = []
        var lines: [String] = []
        for (n, e) in res.episodes.enumerated() {
            try JSONSerialization.data(withJSONObject: e.phrases, options: [.prettyPrinted]).write(to: docs.appendingPathComponent("\(e.name)_voice.json"))
            perEp.append(["episode": e.name, "labelsFrom": sources[e.name] ?? "", "windows": e.windows, "scoreSeconds": e.scoreSeconds,
                          "vetoed": e.vetoed, "rescued": e.rescued])
            lines.append(String(format: "Episode %d: scored in %.1f s, %d dropped, %d added.", n + 1, e.scoreSeconds, e.vetoed, e.rescued))
        }
        let wall = Date().timeIntervalSince(t0)
        let scoreSeconds = res.episodes.reduce(0) { $0 + $1.scoreSeconds }
        details["voice"] = ["episodes": perEp, "decodeSeconds": res.decodeSeconds, "clipSeconds": res.clipSeconds,
                            "trainSeconds": res.trainSeconds, "scoreSeconds": scoreSeconds,
                            "narratorClips": res.narratorClips, "otherClips": res.otherClips,
                            "thermalState": ProcessInfo.processInfo.thermalState.rawValue]
        return String(format: "Trained on %d narrator and %d other clips in %.1f s. ", res.narratorClips, res.otherClips, res.trainSeconds)
            + lines.joined(separator: " ")
            + String(format: " Decoding %.1f s, cutting clips %.1f s. Total %.0f seconds.", res.decodeSeconds, res.clipSeconds, wall)
    }

    // MARK: output

    private func save() {
        var lines = ["AD Sync results, \(Date())", "Device: \(details["device"] ?? "")"]
        for t in TestID.allCases { lines.append("\(t.title): \(state(t).text)") }
        try? lines.joined(separator: "\n").write(to: docs.appendingPathComponent("results.txt"), atomically: true, encoding: .utf8)
        if let data = try? JSONSerialization.data(withJSONObject: details, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: docs.appendingPathComponent("results.json"))
        }
    }

    private func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}
