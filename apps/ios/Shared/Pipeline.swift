// The narration-detection pipeline, shared by the phone app (App/Bench.swift) and the
// Mac command line (MacCLI, `adlab season`), so both run exactly the same code.
//
// Stage 1, per episode: transcribe the AD mix, split it into sentences, match them against the subtitles, and
// ask the language model only about phrases the subtitles don't explain.
// Stage 2, per season: train the narrator voice model on the season's confident phrases (or, without
// subtitles, on the describer's credit lines over a few cleaning rounds), then score every phrase and
// apply the voice rules (see VoiceModel.swift).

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
    let labels = await classifyLines(candidates.map { segs[$0].text }, batchSize: 1, progress: { k in
        if k % 10 == 0 { progress?("labelling, \(k) of \(total) phrases") }
    }, waiting: { w in
        if w { progress?("waiting for Apple Intelligence. Keep AD Sync open on screen") }
    })
    // Never save an episode with failed lines as finished: it would be skipped next time.
    let failed = labels.filter { $0.kind.hasPrefix("error") }
    if let f = failed.first { throw LanguageModelFailure(count: failed.count, sample: String(f.kind.dropFirst(7).prefix(80))) }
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

    // Each episode is decoded once, with everything but voices removed, so the model learns the
    // describer's voice rather than the music and effects under it. The samples (about 85 MB per
    // 22 min episode at 16 kHz) go to a temporary file and are read back one episode at a time:
    // a 22-episode season held in memory (1.9 GB) plus training closed the app on the phone.
    var audio: [URL] = []
    var decodeSeconds = 0.0
    for (n, e) in eps.enumerated() {
        progress?("episode \(n + 1) of \(eps.count): isolating voices")
        let a = Date()
        let file = tmp.appendingPathComponent("audio\(n).f32")
        try await Task.detached(priority: .userInitiated) {
            try saveSamples(try decodeVoiceIsolated(e.audio, tmp: tmp), to: file)
        }.value
        decodeSeconds += Date().timeIntervalSince(a)
        audio.append(file)
    }

    // With enough subtitles, they say which lines are characters. Without, start from the credit lines.
    let subtitleOther = eps.reduce(0) { $0 + $1.phrases.filter { $0.trainingLabel == "other" }.count }
    let seeded = subtitleOther < minSubtitleOtherClips
    if seeded && !eps.contains(where: { $0.phrases.contains(where: \.isDescriberLine) }) { throw VoiceTrainingError() }
    let rounds = seeded ? seedRounds : 0

    var clipSeconds = 0.0, trainSeconds = 0.0, scoreSeconds = [Double](repeating: 0, count: eps.count)
    var nNarr = 0, nOther = 0
    var scores: [[Double]] = []
    var windowCounts = [Int](repeating: 0, count: eps.count)
    for round in 0...rounds {
        let clipDir = tmp.appendingPathComponent("clips\(round)")
        var data: [String: [URL]] = ["narrator": [], "other": []]
        let previous = scores
        let c0 = Date()
        for (n, e) in eps.enumerated() {
            progress?(round == 0 ? "episode \(n + 1) of \(eps.count): cutting training clips"
                                 : "round \(round + 1) of \(rounds + 1): cutting clips for episode \(n + 1)")
            let labelled: [(phrase: PipelinePhrase, label: String)] = e.phrases.enumerated().compactMap { k, p in
                let l = seeded ? p.seededLabel(previous: previous.isEmpty ? nil : previous[n][k]) : p.trainingLabel
                return l.map { (p, $0) }
            }
            let file = audio[n]
            let clips = try await Task.detached(priority: .userInitiated) {
                try writeTrainingClips(samples: try loadSamples(file), labelled: labelled, episode: e.name, dir: clipDir)
            }.value
            for (k, v) in clips { data[k, default: []] += v }
        }
        clipSeconds += Date().timeIntervalSince(c0)

        // Cap the narrator clips (training memory grows with the clip count; long, heavily described
        // seasons need many more than training needs), then balance the classes: evenly spread
        // subsets, deterministic.
        if data["narrator"]!.count > maxNarratorClips {
            let all = data["narrator"]!.sorted { $0.lastPathComponent < $1.lastPathComponent }
            let step = Double(all.count) / Double(maxNarratorClips)
            data["narrator"] = (0..<maxNarratorClips).map { all[Int(Double($0) * step)] }
        }
        let maxOther = max(1, otherPerNarrator * data["narrator"]!.count)
        if data["other"]!.count > maxOther {
            let all = data["other"]!.sorted { $0.lastPathComponent < $1.lastPathComponent }
            let step = Double(all.count) / Double(maxOther)
            data["other"] = (0..<maxOther).map { all[Int(Double($0) * step)] }
        }
        nNarr = data["narrator"]!.count; nOther = data["other"]!.count
        progress?(rounds == 0 ? "training the voice model on \(nNarr) narrator and \(nOther) other clips"
                              : "round \(round + 1) of \(rounds + 1): training on \(nNarr) narrator and \(nOther) other clips")
        let tTrain = Date()
        let trainingData = data
        let model = try await Task.detached(priority: .userInitiated) { try trainVoiceModel(trainingData) }.value
        trainSeconds += Date().timeIntervalSince(tTrain)
        try? FileManager.default.removeItem(at: clipDir)

        scores = []
        for (n, e) in eps.enumerated() {
            progress?(rounds == 0 ? "episode \(n + 1) of \(eps.count): scoring voices"
                                  : "round \(round + 1) of \(rounds + 1): scoring episode \(n + 1)")
            let tS = Date()
            let file = audio[n]
            let windows = try await Task.detached(priority: .userInitiated) { try scoreVoiceWindows(model: model, samples: try loadSamples(file)) }.value
            scoreSeconds[n] += Date().timeIntervalSince(tS)
            windowCounts[n] = windows.count
            scores.append(phraseVoiceScores(windows, e.phrases))
        }
    }

    var outs: [VoiceEpisodeOutput] = []
    for (n, e) in eps.enumerated() {
        // An episode none of whose words are in subtitles has none: language model and voice must agree.
        let hasSubtitles = e.phrases.contains { $0.subtitleMatch > 0 }
        var vetoed = 0, rescued = 0
        var rows: [[String: Any]] = []
        for (p, v) in zip(e.phrases, scores[n]) {
            let final = hasSubtitles ? narrationWithVoice(p, voice: v) : narrationWithoutSubtitles(p, voice: v)
            if p.narration && !final { vetoed += 1 }
            if !p.narration && final { rescued += 1 }
            rows.append(["index": p.index, "text": p.text, "start": p.start, "end": p.end,
                         "subtitleMatch": p.subtitleMatch, "modelLabel": p.modelLabel,
                         "narrationBefore": p.narration, "voice": v, "narration": final,
                         "confidence": p.confidence ?? NSNull(), "voiceMethod": voiceMethod])
        }
        outs.append(VoiceEpisodeOutput(name: e.name, phrases: rows, windows: windowCounts[n],
                                       scoreSeconds: scoreSeconds[n], vetoed: vetoed, rescued: rescued))
    }
    return VoiceSeasonResult(episodes: outs, decodeSeconds: decodeSeconds, clipSeconds: clipSeconds,
                             trainSeconds: trainSeconds, narratorClips: nNarr, otherClips: nOther)
}
