// Clips to hand-check, and the answers given in the Tuning tab.
//
// Clips come from the Library: for each ready title, a random sample of its transcript phrases,
// stratified by what the app decided (played as narration, skipped, borderline), so the answers
// give fair precision and recall figures. Nothing is cut: a clip plays straight from the episode's
// audio. The sample and the answers are saved to Documents/tuning_items.json and
// Documents/tuning_answers.json, which `make results` copies back to the Mac for scoring.
// Answers are for measuring only; they don't change how the app finds narration.
import Foundation
import Observation

struct ClipItem: Codable, Identifiable, Hashable {
    let id: String                     // "<title id>|<episode>|<start in ms>": stable across reprocessing
    let show: String, showName: String // title id and name
    let episode: String, audioFile: String
    let index: Int
    let start: Double, end: Double     // the phrase, in episode seconds
    let clipStart: Double, clipEnd: Double
    let text: String
    let category: String               // played, skipped, skipped-in-subtitles, borderline
    let stratumSize: Int               // phrases in the title this category was drawn from
    let played: Bool                   // the app's decision when sampled
    let voice: Double?, subtitleMatch: Double, modelLabel: String
    let sampledAt: Date
    let order: Int
    var voiceMethod: String? = nil     // the voice step the results came from (nil: before 2026-12-06)
}

struct ClipAnswer: Codable {
    var label: String          // narrator, other, both, none, unsure
    var note: String
    var at: Date
    var show: String, episode: String, index: Int, start: Double
}

enum AnswerChoice: String, CaseIterable, Identifiable {
    case narrator, other, both, none, unsure
    var id: String { rawValue }
    var title: String {
        switch self {
        case .narrator: return "Narrator only"
        case .other: return "Other voices only"
        case .both: return "Narrator and other voices"
        case .none: return "No speech"
        case .unsure: return "Not sure"
        }
    }
    var hint: String {
        switch self {
        case .narrator: return "The describer, with nobody else speaking."
        case .other: return "Characters, singing, or a TV in the scene."
        case .both: return "Both at once, or one after the other."
        case .none: return "Music, sound effects or silence."
        case .unsure: return "Can't tell. The clip stays in the queue."
        }
    }
}

/// How many clips of each kind to draw per title.
private let sampleSizes: [(category: String, count: Int)] = [
    ("played", 20), ("skipped", 20), ("skipped-in-subtitles", 8), ("borderline", 12),
]
private let clipPad = 0.5   // seconds of audio either side of the phrase

/// Small deterministic random numbers, so a title's sample doesn't depend on the run.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@MainActor @Observable
final class LabelStore {
    private(set) var items: [ClipItem] = []
    private(set) var answers: [String: ClipAnswer] = [:]
    private(set) var isSampling = false

    private static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let itemsURL = docs.appendingPathComponent("tuning_items.json")
    let answersURL = docs.appendingPathComponent("tuning_answers.json")

    init() {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let d = try? Data(contentsOf: itemsURL), let saved = try? dec.decode([ClipItem].self, from: d) { items = saved }
        if let d = try? Data(contentsOf: answersURL), let saved = try? dec.decode([String: ClipAnswer].self, from: d) { answers = saved }
    }

    var shows: [(id: String, name: String)] {
        var seen = Set<String>(); var out: [(String, String)] = []
        for it in items where seen.insert(it.show).inserted { out.append((it.show, it.showName)) }
        return out
    }

    /// Bring the sample up to date with the Library: drop titles that are gone, sample ready titles
    /// whose narration was found with the current voice step, and resample a title whose narration was
    /// found again if none of its clips is answered. Answered clips are always kept, for scoring.
    func refresh(from library: Library) async {
        guard !isSampling else { return }
        isSampling = true
        defer { isSampling = false }
        let ready = library.titles.filter { $0.stage == .ready }
        var kept = items.filter { it in answers[it.id] != nil || ready.contains { $0.id == it.show } }
        for t in ready {
            let mine = kept.filter { $0.show == t.id && $0.voiceMethod == voiceMethod }
            let results = library.folder(t).appendingPathComponent("results")
            let newest = Self.newestVoiceFile(results)
            let answered = mine.contains { answers[$0.id] != nil }
            if !mine.isEmpty && (answered || newest.map { $0 <= mine.map(\.sampledAt).max()! } ?? true) { continue }
            let files = library.audioFiles(t)
            let fresh = await Task.detached(priority: .userInitiated) {
                Self.sample(titleID: t.id, name: t.name, results: results, audio: files)
            }.value
            guard let fresh else {       // older results: keep only answered clips
                kept.removeAll { $0.show == t.id && answers[$0.id] == nil }
                continue
            }
            guard !fresh.isEmpty else { continue }
            kept.removeAll { $0.show == t.id && answers[$0.id] == nil }
            kept.removeAll { old in fresh.contains { $0.id == old.id } }
            kept += fresh
        }
        if kept != items {
            items = kept
            try? save(items, to: itemsURL)
        }
    }

    func audioURL(_ item: ClipItem, library: Library) -> URL? {
        guard let t = library.titles.first(where: { $0.id == item.show }) else { return nil }
        return library.folder(t).appendingPathComponent("audio").appendingPathComponent(item.audioFile)
    }

    func answer(_ item: ClipItem, _ choice: AnswerChoice, note: String) throws {
        answers[item.id] = ClipAnswer(label: choice.rawValue, note: note, at: Date(), show: item.show,
                                      episode: item.episode, index: item.index, start: item.start)
        try save(answers, to: answersURL)
    }

    func clearAll() throws { answers = [:]; try save(answers, to: answersURL) }

    private func save<T: Encodable>(_ value: T, to url: URL) throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try enc.encode(value).write(to: url, options: .atomic)
    }

    /// Answered, and not "not sure".
    func isDone(_ item: ClipItem) -> Bool { answers[item.id].map { $0.label != AnswerChoice.unsure.rawValue } ?? false }

    // MARK: Sampling

    nonisolated private static func newestVoiceFile(_ dir: URL) -> Date? {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.lastPathComponent.hasSuffix("_voice.json") }
            .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
    }

    /// nil if the title's results come from an older voice step.
    nonisolated private static func sample(titleID: String, name: String, results: URL, audio: [URL]) -> [ClipItem]? {
        struct Row { let ep: String; let file: String; let d: [String: Any] }
        var rows: [Row] = []
        for f in audio {
            let ep = f.deletingPathExtension().lastPathComponent
            let url = results.appendingPathComponent("\(ep)_voice.json")
            guard let raw = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [[String: Any]] else { continue }
            rows += raw.map { Row(ep: ep, file: f.lastPathComponent, d: $0) }
        }
        guard !rows.isEmpty else { return [] }
        guard rows.allSatisfy({ $0.d["voiceMethod"] as? String == voiceMethod }) else { return nil }
        func dbl(_ r: Row, _ k: String) -> Double { r.d[k] as? Double ?? 0 }
        func played(_ r: Row) -> Bool { r.d["narration"] as? Bool ?? false }
        func category(_ r: Row) -> String? {
            if dbl(r, "end") - dbl(r, "start") < 0.3 { return nil }
            let v = r.d["voice"] as? Double
            if played(r) != (r.d["narrationBefore"] as? Bool ?? played(r)) || v.map({ $0 >= 0.3 && $0 <= 0.7 }) == true { return "borderline" }
            if played(r) { return "played" }
            return dbl(r, "subtitleMatch") < subtitleCandidateThreshold ? "skipped" : "skipped-in-subtitles"
        }
        var seed: UInt64 = 1469598103934665603
        for b in titleID.utf8 { seed = (seed ^ UInt64(b)) &* 1099511628211 }
        var rng = SplitMix(state: seed)
        let grouped = Dictionary(grouping: rows, by: category)
        var picked: [(Row, String, Int)] = []
        for (cat, n) in sampleSizes {
            let pool = grouped[cat] ?? []
            picked += pool.shuffled(using: &rng).prefix(n).map { ($0, cat, pool.count) }
        }
        picked.shuffle(using: &rng)
        let now = Date()
        return picked.enumerated().map { k, p in
            let (r, cat, size) = p
            let s = dbl(r, "start"), e = dbl(r, "end")
            return ClipItem(id: "\(titleID)|\(r.ep)|\(Int((s * 1000).rounded()))", show: titleID, showName: name,
                            episode: r.ep, audioFile: r.file, index: r.d["index"] as? Int ?? 0,
                            start: s, end: e, clipStart: max(0, s - clipPad), clipEnd: e + clipPad,
                            text: r.d["text"] as? String ?? "", category: cat, stratumSize: size,
                            played: played(r), voice: r.d["voice"] as? Double, subtitleMatch: dbl(r, "subtitleMatch"),
                            modelLabel: r.d["modelLabel"] as? String ?? "", sampledAt: now, order: k,
                            voiceMethod: voiceMethod)
        }
    }
}
