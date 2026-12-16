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
    return try await labelEpisode(segs, srt: srt, transcribeSeconds: Date().timeIntervalSince(tA), progress: progress)
}

/// Stage 1 for several episodes: the next episode is transcribed while the language model labels this
/// one (they use different parts of the chip; on the Mac this, with voice isolation alongside, cut the
/// time by a third). `saved` gets each episode's result, in order, as soon as it's labelled.
/// `progress` gets the episode's place in `eps` and a message; a transcription running ahead says nothing.
func runEpisodesPipeline(_ eps: [(audio: URL, srt: String)],
                         progress: (@Sendable (Int, String) -> Void)? = nil,
                         saved: (Int, EpisodePipelineResult) async throws -> Void) async throws {
    let showing = LockedValue(0)   // the episode whose messages are shown
    func transcribe(_ i: Int) -> Task<([TranscriptSegment], Double), Error> {
        let audio = eps[i].audio
        return Task.detached(priority: .userInitiated) {
            let t = Date()
            let segs = splitIntoSentences(try await transcribeFile(audio) { secs in
                if showing.value == i { progress?(i, String(format: "transcribing, %.0f seconds done", secs)) }
            })
            return (segs, Date().timeIntervalSince(t))
        }
    }
    var next = eps.isEmpty ? nil : transcribe(0)
    for i in eps.indices {
        showing.value = i
        do {
            progress?(i, "starting")
            if next == nil { next = transcribe(i) }
            let (segs, secs) = try await next!.value
            next = transcribeAhead && i + 1 < eps.count ? transcribe(i + 1) : nil
            let r = try await labelEpisode(segs, srt: eps[i].srt, transcribeSeconds: secs) { progress?(i, $0) }
            try await saved(i, r)
        } catch {
            next?.cancel()
            throw error
        }
    }
}

/// Transcribe the next episode while the language model labels this one, and (Library) isolate voices
/// for the voice step from the start. Both off: on the phone (2026-12-16) Apple's language model then
/// refused every request as rate-limited, though the app was on screen, with either one running
/// alongside it. On the Mac both together made a season 43% faster, with no refusals.
var transcribeAhead = false
var isolateAlongside = false

/// A value shared between tasks.
final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

/// Stage 1 after transcription: match the subtitles and ask the language model about the rest.
func labelEpisode(_ segs: [TranscriptSegment], srt: String, transcribeSeconds: Double,
                  progress: (@Sendable (String) -> Void)? = nil) async throws -> EpisodePipelineResult {
    let tB = Date()
    let frac = subtitleMatchFractions(segments: segs, srt: srt)
    let candidates = frac.indices.filter { frac[$0] < subtitleCandidateThreshold }
    let tC = Date()
    let total = candidates.count
    let labels = await classifyLines(candidates.map { segs[$0].text }, batchSize: 1, stopOnError: true, progress: { k in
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
        transcribeSeconds: transcribeSeconds, subtitleSeconds: tC.timeIntervalSince(tB),
        labelSeconds: tD.timeIntervalSince(tC), asked: candidates.count,
        narration: out.filter { $0["narration"] as? Bool == true }.count,
        refused: labels.filter { $0.kind != "narration" && $0.kind != "dialogue" }.count)
}

/// Stage 2's first step, every episode's audio with everything but voices removed. It needs only the
/// audio, so it can start with stage 1 and run alongside it, one episode at a time, into `tmp`.
final class VoiceIsolationJob: @unchecked Sendable {
    let tmp: URL
    let files: [URL]
    private let lock = NSLock()
    private var finished = 0, failure: Error?, busySeconds = 0.0
    private var task: Task<Void, Never>?

    init(audio: [URL], tmp: URL) {
        self.tmp = tmp
        files = audio.indices.map { tmp.appendingPathComponent("audio\($0).f32") }
        try? FileManager.default.removeItem(at: tmp)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let files = files
        task = Task.detached(priority: .userInitiated) { [lock] in
            for (n, a) in audio.enumerated() {
                let t = Date()
                do {
                    try Task.checkCancellation()
                    try saveVoiceIsolated(a, tmp: tmp, to: files[n])
                } catch {
                    lock.withLock { self.failure = error }
                    return
                }
                lock.withLock { self.finished = n + 1; self.busySeconds += Date().timeIntervalSince(t) }
            }
        }
    }

    /// Seconds spent isolating so far.
    var seconds: Double { lock.withLock { busySeconds } }

    /// Episode `n`'s isolated audio, waiting for it if it isn't done yet.
    func file(_ n: Int) async throws -> URL {
        while true {
            let (done, err) = lock.withLock { (finished, failure) }
            if done > n { return files[n] }
            if let err { throw err }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Stop (after the episode in hand) and remove the folder.
    func discard() async {
        task?.cancel()
        await task?.value
        try? FileManager.default.removeItem(at: tmp)
    }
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
    try await runVoiceStage(eps, isolation: VoiceIsolationJob(audio: eps.map(\.audio), tmp: tmp), progress: progress)
}

/// Stage 2 for a season, with voice isolation already started (in the order of `eps`). Its folder is
/// used for scratch files and removed afterwards.
func runVoiceStage(_ eps: [VoiceEpisodeInput], isolation: VoiceIsolationJob,
                   progress: (@Sendable (String) -> Void)? = nil) async throws -> VoiceSeasonResult {
    do {
        let r = try await voiceStage(eps, isolation: isolation, progress: progress)
        await isolation.discard()
        return r
    } catch {
        await isolation.discard()
        throw error
    }
}

private func voiceStage(_ eps: [VoiceEpisodeInput], isolation: VoiceIsolationJob,
                        progress: (@Sendable (String) -> Void)?) async throws -> VoiceSeasonResult {
    let tmp = isolation.tmp

    // Each episode is decoded once, with everything but voices removed, so the model learns the
    // describer's voice rather than the music and effects under it. The samples (about 85 MB per
    // 22 min episode at 16 kHz) go to a temporary file and are read back one episode at a time:
    // a 22-episode season held in memory (1.9 GB) plus training closed the app on the phone.
    var audio: [URL] = []
    for n in eps.indices {
        progress?("episode \(n + 1) of \(eps.count): isolating voices")
        audio.append(try await isolation.file(n))
    }
    let decodeSeconds = isolation.seconds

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
