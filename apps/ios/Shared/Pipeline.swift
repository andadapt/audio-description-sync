// The narration-detection pipeline, shared by the phone app (App/Bench.swift) and the
// Mac command line (MacCLI, `adlab season`), so both run exactly the same code.
//
// Stage 1, per episode: transcribe the AD mix, split it into sentences, match them against the subtitles, and
// ask the language model only about phrases the subtitles don't explain.
// Stage 2, per season: train the narrator voice model on the season's confident phrases,
// then score every phrase and apply the voice rules (see VoiceModel.swift).

import Foundation

struct EpisodePipelineResult {
    let phrases: [[String: Any]]          // one dictionary per transcript phrase (the *_pipeline.json rows)
    let segments: [TranscriptSegment]
    let transcribeSeconds: Double, subtitleSeconds: Double, labelSeconds: Double
    let asked: Int, narration: Int, refused: Int
}

/// Stage 1 for one episode.
func runEpisodePipeline(audio: URL, srt: String,
                        progress: (@Sendable (String) -> Void)? = nil) async throws -> EpisodePipelineResult {
    let tA = Date()
    let segs = splitIntoSentences(
        try await transcribeFile(audio) { secs in progress?(String(format: "transcribing, %.0f seconds done", secs)) })
    let tB = Date()
    let frac = subtitleMatchFractions(segments: segs, srt: srt)
    let candidates = frac.indices.filter { frac[$0] < subtitleCandidateThreshold }
    let tC = Date()
    let total = candidates.count
    let labels = await classifyLines(candidates.map { segs[$0].text }, batchSize: 1) { k in
        if k % 10 == 0 { progress?("labelling, \(k) of \(total) phrases") }
    }
    let tD = Date()

    var kind = [Int: String]()
    for (c, l) in zip(candidates, labels) {
        // Credits read by the describer are never in the subtitles; trust the wording over the model.
        kind[c] = l.kind != "narration" && isCreditLine(segs[c].text) ? "narration" : l.kind
    }
    let out: [[String: Any]] = segs.indices.map { i in
        ["index": i, "text": segs[i].text, "start": segs[i].start, "end": segs[i].end,
         "subtitleMatch": frac[i], "modelLabel": kind[i] ?? "not asked",
         "narration": kind[i] == "narration", "confidence": meanConfidence(segs[i]) ?? NSNull()]
    }
    return EpisodePipelineResult(
        phrases: out, segments: segs,
        transcribeSeconds: tB.timeIntervalSince(tA), subtitleSeconds: tC.timeIntervalSince(tB),
        labelSeconds: tD.timeIntervalSince(tC), asked: candidates.count,
        narration: out.filter { $0["narration"] as? Bool == true }.count,
        refused: labels.filter { $0.kind != "narration" && $0.kind != "dialogue" }.count)
}

struct VoiceEpisodeInput {
    let name: String          // e.g. "E01"
    let audio: URL            // the AD mix
    let phrases: [PipelinePhrase]
}

struct VoiceEpisodeOutput {
    let name: String
    let phrases: [[String: Any]]   // the *_voice.json rows
    let windows: Int, scoreSeconds: Double, vetoed: Int, rescued: Int
}

struct VoiceSeasonResult {
    let episodes: [VoiceEpisodeOutput]
    let decodeSeconds: Double, clipSeconds: Double, trainSeconds: Double
    let narratorClips: Int, otherClips: Int
}

/// Stage 2 for a season. `tmp` is a scratch folder (emptied and removed afterwards).
func runVoiceStage(_ eps: [VoiceEpisodeInput], tmp: URL,
                   progress: (@Sendable (String) -> Void)? = nil) async throws -> VoiceSeasonResult {
    try? FileManager.default.removeItem(at: tmp)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // Each episode is decoded once; the samples are kept for scoring (about 85 MB per 22 min
    // episode at 16 kHz), instead of writing and re-reading a WAV copy.
    var data: [String: [URL]] = ["narrator": [], "other": []]
    var audio: [[Float]] = []
    var decodeSeconds = 0.0, clipSeconds = 0.0
    for (n, e) in eps.enumerated() {
        progress?("episode \(n + 1) of \(eps.count): cutting training clips")
        let clipDir = tmp.appendingPathComponent("clips")
        let (dec, cut, clips, samples) = try await Task.detached(priority: .userInitiated) {
            let a = Date()
            let samples = try decode(e.audio)
            let b = Date()
            let clips = try writeTrainingClips(samples: samples, phrases: e.phrases, episode: e.name, dir: clipDir)
            return (b.timeIntervalSince(a), Date().timeIntervalSince(b), clips, samples)
        }.value
        decodeSeconds += dec; clipSeconds += cut
        for (k, v) in clips { data[k, default: []] += v }
        audio.append(samples)
    }

    // Balance the classes: keep an evenly spread subset of "other" clips (deterministic).
    let maxOther = max(1, otherPerNarrator * data["narrator"]!.count)
    if data["other"]!.count > maxOther {
        let all = data["other"]!.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let step = Double(all.count) / Double(maxOther)
        data["other"] = (0..<maxOther).map { all[Int(Double($0) * step)] }
    }
    let nNarr = data["narrator"]!.count, nOther = data["other"]!.count
    progress?("training the voice model on \(nNarr) narrator and \(nOther) other clips")
    let tTrain = Date()
    let trainingData = data
    let model = try await Task.detached(priority: .userInitiated) { try trainVoiceModel(trainingData) }.value
    let trainSeconds = Date().timeIntervalSince(tTrain)

    var outs: [VoiceEpisodeOutput] = []
    for (n, (e, samples)) in zip(eps, audio).enumerated() {
        progress?("episode \(n + 1) of \(eps.count): scoring voices")
        let tS = Date()
        let windows = try await Task.detached(priority: .userInitiated) { try scoreVoiceWindows(model: model, samples: samples) }.value
        let secs = Date().timeIntervalSince(tS)
        let scores = phraseVoiceScores(windows, e.phrases)
        var vetoed = 0, rescued = 0
        var rows: [[String: Any]] = []
        for (p, v) in zip(e.phrases, scores) {
            let final = narrationWithVoice(p, voice: v)
            if p.narration && !final { vetoed += 1 }
            if !p.narration && final { rescued += 1 }
            rows.append(["index": p.index, "text": p.text, "start": p.start, "end": p.end,
                         "subtitleMatch": p.subtitleMatch, "modelLabel": p.modelLabel,
                         "narrationBefore": p.narration, "voice": v, "narration": final,
                         "confidence": p.confidence ?? NSNull()])
        }
        outs.append(VoiceEpisodeOutput(name: e.name, phrases: rows, windows: windows.count,
                                       scoreSeconds: secs, vetoed: vetoed, rescued: rescued))
    }
    return VoiceSeasonResult(episodes: outs, decodeSeconds: decodeSeconds, clipSeconds: clipSeconds,
                             trainSeconds: trainSeconds, narratorClips: nNarr, otherClips: nOther)
}
