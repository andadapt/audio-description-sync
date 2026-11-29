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

    /// "E02" -> "Episode 2: The Woman in the Hat", from the names in the download.
    func episodeNames(_ t: LibraryTitle) -> [String: String] {
        let url = folder(t).appendingPathComponent("original_names.json")
        let orig = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: String] ?? [:]
        var out: [String: String] = [:]
        for ep in t.episodes {
            let n = Int(ep.dropFirst()) ?? 0
            var title = ((orig[ep] ?? "") as NSString).deletingPathExtension
            // Drop the "[S28.E02]" / "S28E02 -" prefix and separators.
            title = title.replacingOccurrences(of: #"^\s*\[?[Ss]\d+\s*[\.\-_ ]?\s*[Ee]\d+\]?\s*[-–:.]?\s*"#, with: "", options: .regularExpression)
            out[ep] = ep == "FILM" ? t.name : (title.isEmpty ? "Episode \(n)" : "Episode \(n): \(title)")
        }
        return out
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
            // Work that was interrupted (the app closed) has to be started again.
            if t.stage == .processing || t.stage == .unzipping || t.stage == .downloading {
                t.stage = FileManager.default.fileExists(atPath: d.appendingPathComponent("audio").path) ? .needsProcessing : .failed
                t.message = t.stage == .failed ? "The download didn't finish. Delete this and download it again." : "Processing was interrupted."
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
    func prepareForWatching(_ t: LibraryTitle) async {
        guard processingID == nil, t.stage == .ready else { return }
        processingID = t.id
        UIApplication.shared.isIdleTimerDisabled = true
        defer { processingID = nil; UIApplication.shared.isIdleTimerDisabled = false }
        let id = t.id, before = t.message
        do {
            try await WatchPrep.prepare(files: audioFiles(t), narrationDirs: narrationDirs(t), key: cacheKey(t)) { msg in
                self.update(id) { $0.message = msg }
            }
            update(id) { $0.message = before.hasPrefix("Ready") ? before : "Ready to watch." }
            AccessibilityNotification.Announcement("\(t.name) is ready to watch.").post()
        } catch {
            update(id) { $0.message = "Couldn't prepare for watching: \(error.localizedDescription)" }
        }
    }

    private(set) var processingID: String?

    /// Find the narration in every episode (transcribe, subtitles if any, the language model, then
    /// the narrator voice model across the title), and save the timings for the Sync tab.
    func process(_ t: LibraryTitle) async {
        guard processingID == nil else { return }
        let status = languageModelStatus()
        guard status == "available" else {
            update(t.id) { $0.stage = .failed; $0.message = "Apple Intelligence is needed to find the narration, and it's \(status)." }
            return
        }
        processingID = t.id
        UIApplication.shared.isIdleTimerDisabled = true      // keep the phone awake while processing
        defer { processingID = nil; UIApplication.shared.isIdleTimerDisabled = false }
        let files = audioFiles(t)
        let results = folder(t).appendingPathComponent("results"), subs = folder(t).appendingPathComponent("subs")
        try? FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        let started = Date()
        var inputs: [VoiceEpisodeInput] = []
        do {
            for (n, f) in files.enumerated() {
                let ep = f.deletingPathExtension().lastPathComponent
                let srt = (try? String(contentsOf: subs.appendingPathComponent("\(ep).srt"), encoding: .utf8)) ?? ""
                let label = files.count == 1 ? "" : "Episode \(n + 1) of \(files.count): "
                update(t.id) { $0.stage = .processing; $0.message = "\(label)starting." }
                let id = t.id
                let r = try await runEpisodePipeline(audio: f, srt: srt) { msg in
                    Task { @MainActor in self.update(id) { $0.message = "\(label)\(msg)." } }
                }
                try JSONSerialization.data(withJSONObject: r.phrases, options: [.prettyPrinted]).write(to: results.appendingPathComponent("\(ep)_pipeline.json"))
                inputs.append(VoiceEpisodeInput(name: ep, audio: f, phrases: r.phrases.compactMap(PipelinePhrase.init)))
            }
            update(t.id) { $0.message = "Learning the describer's voice." }
            let id = t.id
            let v = try await runVoiceStage(inputs, tmp: FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(t.id)")) { msg in
                Task { @MainActor in self.update(id) { $0.message = msg.prefix(1).uppercased() + msg.dropFirst() + "." } }
            }
            for e in v.episodes {
                try JSONSerialization.data(withJSONObject: e.phrases, options: [.prettyPrinted]).write(to: results.appendingPathComponent("\(e.name)_voice.json"))
            }
            // Ready the Sync tab: fingerprints and voice-isolated narration.
            try await WatchPrep.prepare(files: files, narrationDirs: narrationDirs(t), key: cacheKey(t)) { msg in
                self.update(id) { $0.message = msg }
            }
            let lines = v.episodes.reduce(0) { $0 + $1.phrases.filter { $0["narration"] as? Bool == true }.count }
            let mins = Int(Date().timeIntervalSince(started) / 60)
            update(t.id) { $0.stage = .ready; $0.message = "Ready to watch. Found \(lines) narration lines, in \(mins) minute\(mins == 1 ? "" : "s")." }
            AccessibilityNotification.Announcement("\(t.name) is ready to watch.").post()
        } catch {
            update(t.id) { $0.stage = .failed; $0.message = "Processing failed: \(error.localizedDescription)" }
        }
    }
}
