// Mac-only voice-step experiments on saved pipeline output. Uses apps/ios/Shared unchanged.
//
// voicexp labelall <src pipeline dir> <out dir> <eps...>
//     No-subtitle path: ask the language model about every phrase; subtitleMatch = 0.
// voicexp voice <media dir> <pipeline dir> <out dir> <eps...>
//     Env: SEED=subs|credits  ROUNDS=n (self-cleaning rounds after the first)  ISOLATE=1
//          OTHER=subs|lm (where "other" clips come from)  ITER=50
import AVFoundation
import CoreML
import CreateML
import Foundation

let args = CommandLine.arguments
let env = ProcessInfo.processInfo.environment
func now() -> Double { Date().timeIntervalSince1970 }
func log(_ s: String) { print(s); fflush(stdout) }

func readRows(_ url: URL) throws -> [[String: Any]] {
    try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]] ?? []
}
func writeRows(_ rows: [[String: Any]], _ url: URL) throws {
    try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted]).write(to: url)
}

/// Credit-style lines the describer reads (wider than the app's isCreditLine: also "described by").
func isSeedLine(_ t: String) -> Bool {
    isCreditLine(t) || t.range(of: #"\b(described by|audio description|description (by|provided)|narrated by|producers?\b.*,|captioned by)"#,
                                options: [.regularExpression, .caseInsensitive]) != nil
}

/// Voice-isolate a whole episode (Apple's AUSoundIsolation), return 16 kHz mono samples. Cached.
func isolatedSamples(_ audio: URL, cache: URL) throws -> [Float] {
    if !FileManager.default.fileExists(atPath: cache.path) {
        let dur = Double(try AVAudioFile(forReading: audio).length) / (try AVAudioFile(forReading: audio).processingFormat.sampleRate)
        try isolateNarration(source: audio, clips: [NarrationClip(episode: "x", start: 0, end: dur)], to: cache, preRoll: 0)
    }
    return try decode(cache)
}

switch args.count > 1 ? args[1] : "" {
case "labelall":
    let src = URL(fileURLWithPath: args[2]), out = URL(fileURLWithPath: args[3])
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    for ep in args.dropFirst(4) {
        let t0 = now()
        var rows = try readRows(src.appendingPathComponent("\(ep)_pipeline.json"))
        let labels = await classifyLines(rows.map { $0["text"] as? String ?? "" }, batchSize: 1)
        for i in rows.indices {
            let text = rows[i]["text"] as? String ?? ""
            let k = labels[i].kind != "narration" && isCreditLine(text) ? "narration" : labels[i].kind
            rows[i]["realSubtitleMatch"] = rows[i]["subtitleMatch"]
            rows[i]["subtitleMatch"] = 0.0
            rows[i]["modelLabel"] = k
            rows[i]["narration"] = k == "narration"
        }
        try writeRows(rows, out.appendingPathComponent("\(ep)_pipeline.json"))
        log(String(format: "%@: %d phrases labelled in %.0f s, %d narration", ep, rows.count, now() - t0,
                   rows.filter { $0["narration"] as? Bool == true }.count))
    }

case "voice":
    let media = URL(fileURLWithPath: args[2]), pipeDir = URL(fileURLWithPath: args[3]), out = URL(fileURLWithPath: args[4])
    let eps = Array(args.dropFirst(5))
    let seed = env["SEED"] ?? "subs", otherSrc = env["OTHER"] ?? "subs"
    let rounds = Int(env["ROUNDS"] ?? "0")!, isolate = env["ISOLATE"] == "1"
    let iters = Int(env["ITER"] ?? "50")!
    let addV = Double(env["ADDV"] ?? "0.5")!
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("voicexp-\(ProcessInfo.processInfo.processIdentifier)")
    defer { try? FileManager.default.removeItem(at: tmp) }

    var phrases: [[PipelinePhrase]] = [], rawRows: [[[String: Any]]] = [], audio: [[Float]] = []
    let t0 = now()
    for ep in eps {
        let rows = try readRows(pipeDir.appendingPathComponent("\(ep)_pipeline.json"))
        rawRows.append(rows)
        phrases.append(rows.compactMap(PipelinePhrase.init))
        let mp3 = media.appendingPathComponent("ad/\(ep).mp3")
        if isolate {
            let cacheDir = URL(fileURLWithPath: env["ISO_CACHE"] ?? "/tmp/voicexp-iso")
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            audio.append(try isolatedSamples(mp3, cache: cacheDir.appendingPathComponent("\(media.lastPathComponent)_\(ep).caf")))
        } else {
            audio.append(try decode(mp3))
        }
    }
    log(String(format: "decoded %d episodes in %.0f s (isolate %@)", eps.count, now() - t0, isolate ? "on" : "off"))

    // Training labels for a round. prev = last round's voice scores (nil in round 0).
    func label(_ p: PipelinePhrase, prev: Double?) -> String? {
        let dur = p.end - p.start
        let seedOK = isSeedLine(p.text) && p.subtitleMatch < subtitleCandidateThreshold
        var narr: Bool
        switch seed {
        case "credits": narr = seedOK
        default: narr = p.trainingLabel == "narrator"
        }
        if let v = prev, !narr {
            // Self-cleaning: add flagged phrases the previous round agrees with.
            narr = p.narration && p.clear == true && dur >= 0.4 && v >= addV && !p.soundsLikeDialogue
        }
        if let v = prev, narr, !seedOK, v < 0.5 { narr = false }
        if narr { return "narrator" }
        guard dur >= 1.0 else { return nil }
        switch otherSrc {
        case "lm":
            if p.modelLabel == "dialogue" && (prev.map { $0 < 0.5 } ?? true) { return "other" }
        default:
            if p.subtitleMatch >= 0.8 { return "other" }
        }
        return nil
    }

    var prev: [[Double]]? = nil
    var scores: [[Double]] = []
    for r in 0...rounds {
        let dir = tmp.appendingPathComponent("r\(r)")
        var data: [String: [URL]] = ["narrator": [], "other": []]
        for (e, ep) in eps.enumerated() {
            var chosen: [PipelinePhrase] = []
            for (i, p) in phrases[e].enumerated() {
                guard let l = label(p, prev: prev?[e][i]) else { continue }
                // writeTrainingClips uses trainingLabel; build fake phrases carrying the label we want.
                var q = p
                q.narration = l == "narrator"; q.modelLabel = l == "narrator" ? "narration" : "x"
                q.subtitleMatch = l == "other" ? 1 : 0; q.confidence = 1
                if l == "other" && q.end - q.start < 1 { continue }
                chosen.append(q)
            }
            let clips = try writeTrainingClips(samples: audio[e], phrases: chosen, episode: ep, dir: dir)
            for (k, v) in clips { data[k, default: []] += v }
        }
        let maxOther = max(1, otherPerNarrator * data["narrator"]!.count)
        if data["other"]!.count > maxOther {
            let all = data["other"]!.sorted { $0.lastPathComponent < $1.lastPathComponent }
            let step = Double(all.count) / Double(maxOther)
            data["other"] = (0..<maxOther).map { all[Int(Double($0) * step)] }
        }
        let tT = now()
        typealias MP = MLSoundClassifier.ModelParameters
        let cls: MP.ClassifierType = env["MLP"].map { .multilayerPerceptron(layerSizes: $0.split(separator: ",").map { Int($0)! }) } ?? .logisticRegressor
        let fx: MP.FeatureExtractorType = env["FX"] == "afp" ? .audioFeaturePrint(type: .sound, revision: 1) : .vggish(revision: 1)
        let alg: MP.ModelAlgorithmType = .transferLearning(featureExtractor: fx, classifier: cls)
        let win = Double(env["WIN"] ?? "0.975")!
        let params = MLSoundClassifier.ModelParameters(validation: .none, maxIterations: iters, overlapFactor: 0.5, algorithm: alg, featureExtractionTimeWindowSize: win)
        let model = try MLSoundClassifier(trainingData: .filesByLabel(data), parameters: params).model
        let trainS = now() - tT
        scores = []
        for e in eps.indices {
            let w = try scoreVoiceWindows(model: model, samples: audio[e])
            scores.append(phraseVoiceScores(w, phrases[e]))
        }
        log(String(format: "round %d: %d narrator, %d other clips; trained in %.0f s", r,
                   data["narrator"]!.count, data["other"]!.count, trainS))
        prev = scores
    }

    for (e, ep) in eps.enumerated() {
        var rows: [[String: Any]] = []
        for (k, p) in phrases[e].enumerated() {
            let v = scores[e][k]
            var row = rawRows[e][k]
            row["narrationBefore"] = p.narration
            row["voice"] = v
            row["narration"] = narrationWithVoice(p, voice: v)
            rows.append(row)
        }
        try writeRows(rows, out.appendingPathComponent("\(ep)_voice.json"))
    }
    log(String(format: "done in %.0f s", now() - t0))

case "resplit":
    // voicexp resplit <media dir> <old pipeline dir> <out dir> <eps...>
    // Split phrases where the subtitle match switches for at least MINRUN words; label new candidates.
    let media = URL(fileURLWithPath: args[2]), old = URL(fileURLWithPath: args[3]), out = URL(fileURLWithPath: args[4])
    let minRun = Int(env["MINRUN"] ?? "2")!
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    for ep in args.dropFirst(5) {
        let segs = try JSONDecoder().decode([TranscriptSegment].self, from: Data(contentsOf: old.appendingPathComponent("\(ep)_transcript.json")))
        let oldRows = try readRows(old.appendingPathComponent("\(ep)_pipeline.json"))
        let srt = try String(contentsOf: media.appendingPathComponent("subs/\(ep).srt"), encoding: .utf8)
        // Word-level match flags (same matching as subtitleMatchFractions).
        var ids: [String: Int] = [:]
        func id(_ s: String) -> Int { if let v = ids[s] { return v }; ids[s] = ids.count; return ids.count - 1 }
        var owner: [(Int, Int)] = [], a: [Int] = []
        for (i, s) in segs.enumerated() { for (j, w) in s.words.enumerated() { for n in normTokens(w.text) { owner.append((i, j)); a.append(id(n)) } } }
        let b = subtitleTokens(srt: srt).map(id)
        var hit = Set<Int>()   // token positions matched
        for blk in matchingBlocks(a, b) where blk.size >= 2 { for k in blk.a..<(blk.a + blk.size) { hit.insert(k) } }
        var wordMatched: [[Bool?]] = segs.map { [Bool?](repeating: nil, count: $0.words.count) }
        for (k, (i, j)) in owner.enumerated() { wordMatched[i][j] = (wordMatched[i][j] ?? false) || hit.contains(k) }
        var newSegs: [TranscriptSegment] = []
        var split = 0
        for (i, s) in segs.enumerated() {
            let m = wordMatched[i].map { $0 ?? true }   // words with no tokens go with neighbours
            // Runs of equal flags; merge runs shorter than minRun into the previous run.
            var runs: [(flag: Bool, words: [TimedWord])] = []
            for (j, w) in s.words.enumerated() {
                if let last = runs.last, last.flag == m[j] { runs[runs.count - 1].words.append(w) } else { runs.append((m[j], [w])) }
            }
            var merged: [(flag: Bool, words: [TimedWord])] = []
            for r in runs {
                if r.words.count < minRun, !merged.isEmpty { merged[merged.count - 1].words += r.words }
                else if let last = merged.last, last.flag == r.flag { merged[merged.count - 1].words += r.words }
                else { merged.append(r) }
            }
            if merged.count > 1, merged[0].words.count < minRun { merged[1].words = merged[0].words + merged[1].words; merged.removeFirst() }
            if merged.count <= 1 { newSegs.append(s); continue }
            split += 1
            for r in merged {
                newSegs.append(TranscriptSegment(text: r.words.map(\.text).joined(separator: " "),
                                                 start: r.words.first!.start, end: r.words.last!.end, words: r.words))
            }
        }
        let frac = subtitleMatchFractions(segments: newSegs, srt: srt)
        // Reuse old labels for unchanged phrases.
        var oldLabel: [String: String] = [:]
        for r in oldRows { oldLabel["\(r["text"] as? String ?? "")@\(r["start"] as? Double ?? 0)"] = r["modelLabel"] as? String }
        var kind = [Int: String](), ask: [Int] = []
        for i in newSegs.indices where frac[i] < subtitleCandidateThreshold {
            if let l = oldLabel["\(newSegs[i].text)@\(newSegs[i].start)"], l != "not asked" { kind[i] = l } else { ask.append(i) }
        }
        let labels = await classifyLines(ask.map { newSegs[$0].text }, batchSize: 1)
        for (i, l) in zip(ask, labels) { kind[i] = l.kind }
        for (i, k) in kind where k != "narration" && isCreditLine(newSegs[i].text) { kind[i] = "narration" }
        let rows: [[String: Any]] = newSegs.indices.map { i in
            ["index": i, "text": newSegs[i].text, "start": newSegs[i].start, "end": newSegs[i].end,
             "subtitleMatch": frac[i], "modelLabel": kind[i] ?? "not asked",
             "narration": kind[i] == "narration", "confidence": meanConfidence(newSegs[i]) ?? NSNull()]
        }
        try writeRows(rows, out.appendingPathComponent("\(ep)_pipeline.json"))
        try JSONEncoder().encode(newSegs).write(to: out.appendingPathComponent("\(ep)_transcript.json"))
        log("\(ep): \(segs.count) -> \(newSegs.count) phrases, \(split) split, \(ask.count) newly asked, \(rows.filter { $0["narration"] as? Bool == true }.count) narration")
    }

default:
    print("usage: voicexp labelall|voice ...")
}
