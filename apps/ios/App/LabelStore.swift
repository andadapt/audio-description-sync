// Clips to hand-check, and the answers given in the Tuning tab.
//
// Clips are bundled in the folder LabelClips/<batch>/ (items.json plus <id>.mp4 each),
// copied in by `make label-clips BATCH=b1`. Answers are saved to Documents/labels.json,
// which `make results` copies back to the Mac (tools/score_labels.py scores them).
import Foundation
import Observation

struct ClipItem: Codable, Identifiable, Hashable {
    let id: String
    let show: String, showName: String, episode: String
    let index: Int
    let start: Double, end: Double, clipStart: Double
    let text: String, category: String, batch: String
    let order: Int
}

struct ClipAnswer: Codable {
    var label: String          // narrator, other, both, none, unsure
    var note: String
    var at: Date
    var show: String, episode: String, index: Int, batch: String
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

@MainActor @Observable
final class LabelStore {
    private(set) var items: [ClipItem] = []
    private(set) var answers: [String: ClipAnswer] = [:]
    private var clipDirs: [String: URL] = [:]
    var loadProblem: String?

    let answersURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("labels.json")

    init() { load() }

    var shows: [(id: String, name: String)] {
        var seen = Set<String>(); var out: [(String, String)] = []
        for it in items where seen.insert(it.show).inserted { out.append((it.show, it.showName)) }
        return out
    }

    func load() {
        items = []; clipDirs = [:]; loadProblem = nil
        guard let root = Bundle.main.url(forResource: "LabelClips", withExtension: nil),
              let batches = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            loadProblem = "No clips are bundled in this build."
            return
        }
        let dec = JSONDecoder()
        for dir in batches.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("items.json")),
                  let batchItems = try? dec.decode([ClipItem].self, from: data) else { continue }
            for it in batchItems { clipDirs[it.id] = dir }
            items += batchItems.sorted { $0.order < $1.order }
        }
        let ad = JSONDecoder(); ad.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: answersURL), let saved = try? ad.decode([String: ClipAnswer].self, from: data) {
            answers = saved
        }
    }

    func clipURL(_ item: ClipItem) -> URL? { clipDirs[item.id]?.appendingPathComponent("\(item.id).mp4") }

    func answer(_ item: ClipItem, _ choice: AnswerChoice, note: String) throws {
        answers[item.id] = ClipAnswer(label: choice.rawValue, note: note, at: Date(), show: item.show,
                                      episode: item.episode, index: item.index, batch: item.batch)
        try save()
    }

    func clearAll() throws { answers = [:]; try save() }

    private func save() throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try enc.encode(answers).write(to: answersURL, options: .atomic)
    }

    /// Answered, and not "not sure".
    func isDone(_ item: ClipItem) -> Bool { answers[item.id].map { $0.label != AnswerChoice.unsure.rawValue } ?? false }
}
