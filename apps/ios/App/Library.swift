// The person's library of audio-described titles: downloaded from AudioVault (or built in), unzipped,
// processed on the phone (find the narration), and ready to watch in the Sync tab.
//
// Storage, per title: Documents/Library/<AudioVault id>/
//   title.json            what it is and how far it has got
//   download.zip          removed after unzipping
//   audio/E01.mp3 …       one file per episode (a film is FILM.<ext>)
//   subs/E01.srt …        optional subtitles (imported by the person); make detection more accurate
//   results/E01_pipeline.json, E01_voice.json   detection results; *_voice.json drives narration
import Foundation
import Observation
import UIKit

struct LibraryTitle: Identifiable, Codable, Hashable {
    enum Stage: String, Codable { case downloading, unzipping, needsProcessing, processing, ready, failed }
    let id: String               // AudioVault id
    var name: String
    var kind: VaultItem.Kind
    var vaultID: Int?
    var stage: Stage
    var message: String = ""     // progress or error, in words
    var episodes: [String] = []  // "E01", … or ["FILM"]
    /// Times processing has been carried on automatically after the app stopped part-way, with no
    /// step finished since. After two, it waits for the person, so a step that always stops the app
    /// can't keep restarting it.
    var resumes: Int? = nil
}

/// How far one episode has got. The steps, in the order processing does them.
struct EpisodeStatus: Identifiable {
    let id: String               // "E01", or "FILM"
    var subtitles = false
    var narration = false        // the narration has been found (transcript, subtitles, language model)
    var voice = false            // checked against the describer's voice (done across the whole title)
    var fingerprints = false     // the Sync tab can recognise it
    var cleaned = false          // the narration has been cleaned up for playing
    var ready: Bool { narration && voice && fingerprints && cleaned }
}

@MainActor @Observable
final class Library {
    private(set) var titles: [LibraryTitle] = []
    /// The title the Sync tab follows.
    var selectedID: String = UserDefaults.standard.string(forKey: "library.selected") ?? "" {
        didSet { UserDefaults.standard.set(selectedID, forKey: "library.selected") }
    }
    let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Library")

    init() {
        load()
        // Carry on with processing that stopped part-way (the app was closed or stopped by iOS).
        // One title after another, in library order. Then make any ready title's missing fingerprints
        // or cleaned narration (titles from older versions of the app), so watching starts at once.
        let stopped = titles.filter { $0.stage == .needsProcessing && ($0.resumes ?? 0) > 0 }.map(\.id)
        Task {
            for id in stopped {
                if let t = titles.first(where: { $0.id == id }) { await process(t) }
            }
            for t in titles where t.stage == .ready {
                let files = audioFiles(t), dirs = narrationDirs(t), key = cacheKey(t)
                let prepared = await Task.detached(priority: .utility) {
                    WatchPrep.isPrepared(files: files, narrationDirs: dirs, key: key)
                }.value
                if !prepared { await prepareForWatching(t, quietly: true) }
            }
        }
        // South Park S28 used to be built into the app; drop its old caches (it's downloaded now).
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        for d in ["Fingerprints/south-park-s28", "CleanNarration/south-park-s28"] { try? FileManager.default.removeItem(at: caches.appendingPathComponent(d)) }
    }

    /// The title the Sync tab follows: the chosen one if it's ready, else the first ready title.
    var selected: LibraryTitle? {
        titles.first { $0.id == selectedID && $0.stage == .ready } ?? titles.first { $0.stage == .ready }
    }

    func folder(_ t: LibraryTitle) -> URL { root.appendingPathComponent(t.id) }

    // MARK: Files for the Sync tab

    /// Episode audio files, in episode order.
    func audioFiles(_ t: LibraryTitle) -> [URL] {
        let dir = folder(t).appendingPathComponent("audio")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { audioExtensions.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Folders holding <ep>_voice.json / <ep>_pipeline.json narration timings, best first.
    func narrationDirs(_ t: LibraryTitle) -> [URL] {
        return [folder(t).appendingPathComponent("results")]
    }

    /// "E02" -> "E02 - The Woman in the Hat", from the names in the download (without the show's name,
    /// which some downloads repeat in every file name).
    func episodeNames(_ t: LibraryTitle) -> [String: String] {
        let url = folder(t).appendingPathComponent("original_names.json")
        let orig = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: String] ?? [:]
        var out: [String: String] = [:]
        for ep in t.episodes {
            var title = ((orig[ep] ?? "") as NSString).deletingPathExtension
            // Drop the "[S28.E02]" / "S28E02 -" prefix and separators.
            title = title.replacingOccurrences(of: #"^\s*\[?[Ss]\d+\s*[\.\-_ ]?\s*[Ee]\d+\]?\s*[-–:.]?\s*"#, with: "", options: .regularExpression)
            title = String(Self.dropShowName(title, show: t.name).drop { " -–:._".contains($0) })
            out[ep] = ep == "FILM" ? t.name : (title.isEmpty ? ep : "\(ep) - \(title)")
        }
        return out
    }

    /// "The Lord of the Rings The Rings of Power - Adar" -> "Adar" for the title "The Lord of the Rings:
    /// The Rings of Power - Season 1 (2022)". Compares letters and digits only, so punctuation differences
    /// don't matter. Unchanged if the name doesn't start with the show's name (or is only the show's name).
    nonisolated static func dropShowName(_ name: String, show: String) -> String {
        let base = show.replacingOccurrences(of: #"\s*[-–:]?\s*(Season|Series)\s+\d+.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*\(\d{4}\)\s*$"#, with: "", options: .regularExpression)
        let want = base.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !want.isEmpty else { return name }
        var got = "", i = name.startIndex
        while i < name.endIndex, got.count < want.count {
            let c = name[i]
            if c.isLetter || c.isNumber { got += c.lowercased() }
            i = name.index(after: i)
        }
        guard got == want else { return name }
        let rest = name[i...].drop { " -–:.,_".contains($0) }
        return rest.isEmpty ? name : String(rest)
    }

    /// A short name for caches (fingerprints, cleaned narration).
    func cacheKey(_ t: LibraryTitle) -> String { t.id }

    // MARK: Persistence

    private func load() {
        var list: [LibraryTitle] = []
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for d in dirs {
            guard let data = try? Data(contentsOf: d.appendingPathComponent("title.json")),
                  var t = try? JSONDecoder().decode(LibraryTitle.self, from: data) else { continue }
            // Work that was interrupted (the app closed). A download starts again; processing carries on
            // from the last finished step (see `process`), by itself unless that keeps failing.
            if t.stage == .processing || t.stage == .unzipping || t.stage == .downloading {
                let wasProcessing = t.stage == .processing
                t.stage = FileManager.default.fileExists(atPath: d.appendingPathComponent("audio").path) ? .needsProcessing : .failed
                if t.stage == .failed {
                    t.message = "The download didn't finish. Delete this and download it again."
                } else if wasProcessing && (t.resumes ?? 0) < 2 {
                    t.resumes = (t.resumes ?? 0) + 1
                    t.message = "Processing stopped part-way. Carrying on from where it got to."
                } else {
                    t.resumes = nil
                    t.message = wasProcessing
                        ? "Processing stopped part-way more than once at the same step. Keep the app open and choose Find the narration to carry on."
                        : "Processing was interrupted. Choose Find the narration to carry on."
                }
                try? JSONEncoder().encode(t).write(to: d.appendingPathComponent("title.json"))
            }
            list.append(t)
        }
        titles = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func save(_ t: LibraryTitle) {
        if let i = titles.firstIndex(where: { $0.id == t.id }) { titles[i] = t } else { titles.append(t) }
        try? FileManager.default.createDirectory(at: folder(t), withIntermediateDirectories: true)
        try? JSONEncoder().encode(t).write(to: folder(t).appendingPathComponent("title.json"))
    }

    private func update(_ id: String, _ f: (inout LibraryTitle) -> Void) {
        guard var t = titles.first(where: { $0.id == id }) else { return }
        f(&t); save(t)
    }

    func contains(_ item: VaultItem) -> Bool { titles.contains { $0.vaultID == item.id } }

    func delete(_ t: LibraryTitle) {
        try? FileManager.default.removeItem(at: folder(t))
        titles.removeAll { $0.id == t.id }
        if selectedID == t.id { selectedID = "" }
    }

    // MARK: Download and unzip

    func add(_ item: VaultItem, vault: AudioVault) async {
        let t = LibraryTitle(id: "\(item.id)", name: item.name, kind: item.kind, vaultID: item.id, stage: .downloading, message: "Downloading…")
        save(t)
        let zip = folder(t).appendingPathComponent("download.zip")
        do {
            try await vault.download(item, to: zip)
        } catch {
            update(t.id) { $0.stage = .failed; $0.message = error.localizedDescription }
            try? FileManager.default.removeItem(at: zip)
            return
        }
        update(t.id) { $0.stage = .unzipping; $0.message = "Unzipping…" }
        let dir = folder(t)
        let kind = item.kind
        let result = await Task.detached(priority: .userInitiated) { () -> Result<[String], Error> in
            Result { try Library.unpack(zipURL: zip, into: dir, kind: kind) }
        }.value
        try? FileManager.default.removeItem(at: zip)
        switch result {
        case .success(let eps) where !eps.isEmpty:
            update(t.id) { $0.episodes = eps; $0.stage = .needsProcessing; $0.message = "Downloaded \(eps.count == 1 ? "1 file" : "\(eps.count) episodes"). Ready to process." }
            // Carry straight on: subtitles, then finding the narration.
            if let t2 = titles.first(where: { $0.id == t.id }) {
                if UserDefaults.standard.object(forKey: "subs.auto") as? Bool ?? true { await fetchSubtitles(t2) }
                if let t3 = titles.first(where: { $0.id == t.id }) { await process(t3) }
            }
        case .success:
            update(t.id) { $0.stage = .failed; $0.message = "The download had no audio files in it." }
        case .failure(let e):
            update(t.id) { $0.stage = .failed; $0.message = e.localizedDescription }
        }
    }

    /// Extract the audio files, named by episode (E01 …), or FILM for a single file.
    nonisolated static func unpack(zipURL: URL, into dir: URL, kind: VaultItem.Kind) throws -> [String] {
        let z = try ZipArchive(url: zipURL)
        let audio = z.entries.filter { !$0.isDirectory && !$0.name.contains("__MACOSX")
            && audioExtensions.contains(($0.name as NSString).pathExtension.lowercased()) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let out = dir.appendingPathComponent("audio")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // Episode codes from the names; if any are missing or repeated, number in name order instead.
        let names = audio.map { ($0.name as NSString).lastPathComponent }
        var codes = names.map { episodeCode(from: $0) }
        if audio.count == 1 && (kind == .movie || codes[0] == nil) { codes = ["FILM"] }
        else if codes.contains(where: { $0 == nil }) || Set(codes.compactMap { $0 }).count != codes.count {
            codes = audio.indices.map { String(format: "E%02d", $0 + 1) }
        }
        var eps: [String] = []
        for (e, code) in zip(audio, codes) {
            let ext = (e.name as NSString).pathExtension.lowercased()
            try z.extract(e, to: out.appendingPathComponent("\(code!).\(ext)"))
            eps.append(code!)
        }
        // Keep a record of the original names.
        let map = Dictionary(uniqueKeysWithValues: zip(eps, names))
        try? JSONSerialization.data(withJSONObject: map, options: [.prettyPrinted, .sortedKeys]).write(to: dir.appendingPathComponent("original_names.json"))
        return eps.sorted()
    }

    // MARK: Subtitles

    /// Import .srt files: each goes to the episode named in its file name (or the film).
    /// Returns how many were matched.
    func importSubtitles(_ urls: [URL], for t: LibraryTitle) -> Int {
        let dir = folder(t).appendingPathComponent("subs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var n = 0
        for u in urls {
            let ok = u.startAccessingSecurityScopedResource()
            defer { if ok { u.stopAccessingSecurityScopedResource() } }
            let code = t.episodes == ["FILM"] ? "FILM" : episodeCode(from: u.lastPathComponent)
            guard let code, t.episodes.contains(code), let data = try? Data(contentsOf: u) else { continue }
            try? data.write(to: dir.appendingPathComponent("\(code).srt"))
            n += 1
        }
        if n > 0, t.stage == .ready { update(t.id) { $0.stage = .needsProcessing; $0.message = "Subtitles added. Process again to use them." } }
        return n
    }

    private(set) var fetchingSubtitlesID: String?

    /// Get English subtitles from OpenSubtitles for every episode that has none yet.
    func fetchSubtitles(_ t: LibraryTitle) async {
        guard fetchingSubtitlesID == nil else { return }
        fetchingSubtitlesID = t.id
        defer { fetchingSubtitlesID = nil }
        let dir = folder(t).appendingPathComponent("subs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let parts = TitleParts(t.name)
        let isShow = t.kind == .show && t.episodes != ["FILM"]
        let missing = t.episodes.filter { !FileManager.default.fileExists(atPath: dir.appendingPathComponent("\($0).srt").path) }
        guard !missing.isEmpty else { return }
        let prior = t.message
        update(t.id) { $0.message = "Getting subtitles…" }
        var got = 0, problems: [String] = []
        do {
            let feature = try await OpenSubtitles.shared.findFeature(parts, isShow: isShow)
            for (n, ep) in missing.enumerated() {
                update(t.id) { $0.message = "Getting subtitles, \(n + 1) of \(missing.count)…" }
                do {
                    let epNum = Int(ep.dropFirst())
                    let file = try await OpenSubtitles.shared.bestFile(feature: feature, season: isShow ? parts.season : nil, episode: isShow ? epNum : nil)
                    let (srt, left) = try await OpenSubtitles.shared.download(fileID: file)
                    if let left { UserDefaults.standard.set(left, forKey: "subs.remaining"); UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "subs.remainingAt") }
                    try srt.write(to: dir.appendingPathComponent("\(ep).srt"), atomically: true, encoding: .utf8)
                    got += 1
                } catch SubtitleError.quota(let m) {
                    problems.append("the daily limit was reached. \(m)"); break
                } catch {
                    problems.append("\(ep): \(error.localizedDescription)")
                }
            }
        } catch {
            problems.append(error.localizedDescription)
        }
        let have = subtitleCount(t)
        let msg = "Subtitles for \(have) of \(t.episodes.count)\(problems.isEmpty ? "." : ". Some couldn't be found: " + problems.prefix(2).joined(separator: "; "))"
        update(t.id) { $0.message = got > 0 || !problems.isEmpty ? msg : prior }
        AccessibilityNotification.Announcement(msg).post()
    }

    func subtitleCount(_ t: LibraryTitle) -> Int {
        let dir = folder(t).appendingPathComponent("subs")
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".srt") }.count
    }

    // MARK: Processing

    /// Fingerprints and cleaned narration are up to date (titles processed before these were part
    /// of preparing need them added).
    func isWatchPrepared(_ t: LibraryTitle) -> Bool {
        t.stage == .ready && WatchPrep.isPrepared(files: audioFiles(t), narrationDirs: narrationDirs(t), key: cacheKey(t))
    }

    /// Add the fingerprints and cleaned narration to a title whose narration is already found.
    /// `quietly`: done by itself when the app opens, so no announcement when it's finished.
    func prepareForWatching(_ t: LibraryTitle, quietly: Bool = false) async {
        guard processingID == nil, t.stage == .ready else { return }
        processingID = t.id
        UIApplication.shared.isIdleTimerDisabled = true
        defer { processingID = nil; currentEpisode = nil; UIApplication.shared.isIdleTimerDisabled = false }
        let id = t.id, before = t.message
        do {
            try await WatchPrep.prepare(files: audioFiles(t), narrationDirs: narrationDirs(t), key: cacheKey(t)) { msg, ep in
                self.currentEpisode = ep
                self.update(id) { $0.message = msg }
            }
            update(id) { $0.message = before.hasPrefix("Ready") ? before : "Ready to watch." }
            if !quietly { AccessibilityNotification.Announcement("\(t.name) is ready to watch.").post() }
        } catch {
            update(id) { $0.message = "Couldn't prepare for watching: \(error.localizedDescription)" }
        }
    }

    private(set) var processingID: String?
    /// The episode being worked on now (nil between episodes, or in a step for the whole title).
    private(set) var currentEpisode: String?

    /// How far each episode has got, from the files on disk. Reads every episode's results, so call
    /// it off the main thread.
    nonisolated static func episodeStatuses(audio: [URL], folder: URL, cacheKey: String) -> [EpisodeStatus] {
        let results = folder.appendingPathComponent("results"), subs = folder.appendingPathComponent("subs")
        let name = { (f: URL) in f.deletingPathExtension().lastPathComponent }
        let pipelines = audio.map { results.appendingPathComponent("\(name($0))_pipeline.json") }
        let narr = WatchPrep.narration(files: audio, dirs: [results])
        let fpDir = WatchPrep.fingerprintDir(cacheKey)
        return audio.enumerated().map { i, f in
            let ep = name(f), srt = subs.appendingPathComponent("\(ep).srt")
            var s = EpisodeStatus(id: ep)
            s.subtitles = FileManager.default.fileExists(atPath: srt.path)
            s.narration = upToDate(pipelines[i], inputs: [f, srt])
            s.voice = s.narration && upToDate(results.appendingPathComponent("\(ep)_voice.json"), inputs: pipelines)
            s.fingerprints = FingerprintCatalog.isSaved(files: [f], dir: fpDir)
            s.cleaned = s.voice && WatchPrep.cleaned(f, intervals: narr[ep] ?? [], key: cacheKey) != nil
            return s
        }
    }

    /// The modification date of a file, or nil if it doesn't exist.
    private nonisolated static func modified(_ u: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date
    }

    /// A saved result is up to date if it is newer than every input it was made from.
    private nonisolated static func upToDate(_ result: URL, inputs: [URL]) -> Bool {
        guard let r = modified(result) else { return false }
        return inputs.allSatisfy { (modified($0) ?? .distantPast) <= r }
    }

    /// Find the narration in every episode (transcribe, subtitles if any, the language model, then
    /// the narrator voice model across the title), and save the timings for the Sync tab.
    /// Each step's results are saved as it finishes, and a step whose results are already saved (and
    /// newer than its inputs) is skipped, so processing that stopped part-way carries on from there.
    /// `fresh`: do every step again (Find the narration again).
    func process(_ t: LibraryTitle, fresh: Bool = false) async {
        guard processingID == nil else { return }
        let status = languageModelStatus()
        guard status == "available" else {
            update(t.id) { $0.stage = .failed; $0.message = "Apple Intelligence is needed to find the narration, and it's \(status)."; $0.resumes = nil }
            return
        }
        processingID = t.id
        UIApplication.shared.isIdleTimerDisabled = true      // keep the phone awake while processing
        defer { processingID = nil; currentEpisode = nil; UIApplication.shared.isIdleTimerDisabled = false }
        let id = t.id
        let files = audioFiles(t)
        let results = folder(t).appendingPathComponent("results"), subs = folder(t).appendingPathComponent("subs")
        try? FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        if fresh {
            for f in (try? FileManager.default.contentsOfDirectory(at: results, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: f)
            }
        }
        /// A step finished and was saved: progress, so stopping again may carry on by itself.
        func stepDone() { update(id) { $0.resumes = nil } }
        let started = Date()
        var inputs: [VoiceEpisodeInput] = []
        do {
            for (n, f) in files.enumerated() {
                let ep = f.deletingPathExtension().lastPathComponent
                let srtURL = subs.appendingPathComponent("\(ep).srt")
                let out = results.appendingPathComponent("\(ep)_pipeline.json")
                if Self.upToDate(out, inputs: [f, srtURL]),
                   let rows = (try? JSONSerialization.jsonObject(with: Data(contentsOf: out))) as? [[String: Any]] {
                    inputs.append(VoiceEpisodeInput(name: ep, audio: f, phrases: rows.compactMap(PipelinePhrase.init)))
                    continue
                }
                let srt = (try? String(contentsOf: srtURL, encoding: .utf8)) ?? ""
                let label = files.count == 1 ? "" : "Episode \(n + 1) of \(files.count): "
                currentEpisode = ep
                update(id) { $0.stage = .processing; $0.message = "\(label)starting." }
                let r = try await runEpisodePipeline(audio: f, srt: srt) { msg in
                    Task { @MainActor in self.update(id) { $0.message = "\(label)\(msg)." } }
                }
                try JSONSerialization.data(withJSONObject: r.phrases, options: [.prettyPrinted]).write(to: out, options: .atomic)
                inputs.append(VoiceEpisodeInput(name: ep, audio: f, phrases: r.phrases.compactMap(PipelinePhrase.init)))
                stepDone()
            }
            // The voice step learns the describer across the whole title, so it's redone if any
            // episode's results are newer than its own.
            let pipelines = files.map { results.appendingPathComponent("\($0.deletingPathExtension().lastPathComponent)_pipeline.json") }
            let voices = files.map { results.appendingPathComponent("\($0.deletingPathExtension().lastPathComponent)_voice.json") }
            currentEpisode = nil
            if !voices.allSatisfy({ Self.upToDate($0, inputs: pipelines) }) {
                update(id) { $0.stage = .processing; $0.message = "Learning the describer's voice." }
                let v = try await runVoiceStage(inputs, tmp: FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(id)")) { msg in
                    Task { @MainActor in self.update(id) { $0.message = msg.prefix(1).uppercased() + msg.dropFirst() + "." } }
                }
                for e in v.episodes {
                    try JSONSerialization.data(withJSONObject: e.phrases, options: [.prettyPrinted]).write(to: results.appendingPathComponent("\(e.name)_voice.json"), options: .atomic)
                }
                stepDone()
            }
            // Ready the Sync tab: fingerprints and voice-isolated narration (each episode saved as it's done).
            // Its first message comes before any work; each later one means an episode was saved.
            update(id) { $0.stage = .processing }
            var messages = 0
            try await WatchPrep.prepare(files: files, narrationDirs: narrationDirs(t), key: cacheKey(t)) { msg, ep in
                messages += 1
                self.currentEpisode = ep
                self.update(id) { $0.message = msg; if messages > 1 { $0.resumes = nil } }
            }
            currentEpisode = nil
            let lines = voices.reduce(0) { n, u in
                let rows = (try? JSONSerialization.jsonObject(with: Data(contentsOf: u))) as? [[String: Any]] ?? []
                return n + rows.filter { $0["narration"] as? Bool == true }.count
            }
            let mins = Int(Date().timeIntervalSince(started) / 60)
            update(id) { $0.stage = .ready; $0.resumes = nil; $0.message = "Ready to watch. Found \(lines) narration lines, in \(mins) minute\(mins == 1 ? "" : "s")." }
            AccessibilityNotification.Announcement("\(t.name) is ready to watch.").post()
        } catch {
            update(id) { $0.stage = .failed; $0.resumes = nil; $0.message = "Processing failed: \(error.localizedDescription). Choose Find the narration to carry on from where it got to." }
        }
    }
}
