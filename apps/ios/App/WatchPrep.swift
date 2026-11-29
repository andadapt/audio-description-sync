// Getting a title ready to watch, after its narration has been found: the fingerprints the Sync tab
// recognises the programme by, and the voice-isolated narration it plays. Both are kept in Caches
// per title and remade only when their inputs change. Done at the end of preparing a title (Library),
// so the Sync tab starts at once; the Sync tab still makes anything missing.
import Foundation

enum WatchPrep {
    static let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    static func fingerprintDir(_ key: String) -> URL { caches.appendingPathComponent("Fingerprints/\(key)") }
    static func cleanDir(_ key: String) -> URL { caches.appendingPathComponent("CleanNarration/\(key)") }

    /// Narration intervals per episode name (E01 …), from the detection results.
    static func narration(files: [URL], dirs: [URL]) -> [String: [(start: Double, end: Double)]] {
        let names = files.map { $0.deletingPathExtension().lastPathComponent }
        return Dictionary(uniqueKeysWithValues: zip(names, loadNarration(names: names, dirs: dirs)))
    }

    /// A fixed description of the clips (sorted keys: JSONEncoder's key order can change between
    /// launches, which made every start think the cleaned narration was out of date).
    private static func clipKey(_ clips: [NarrationClip]) -> String {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(clips)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The cleaned narration file for one episode if it is up to date, else nil.
    static func cleaned(_ src: URL, intervals: [(start: Double, end: Double)], key: String) -> URL? {
        let ep = src.deletingPathExtension().lastPathComponent, dir = cleanDir(key)
        let dest = dir.appendingPathComponent("\(ep).caf")
        let k = clipKey(narrationClips(episode: ep, intervals: intervals))
        guard (try? String(contentsOf: dir.appendingPathComponent("\(ep).key"), encoding: .utf8)) == k,
              FileManager.default.fileExists(atPath: dest.path) else { return nil }
        return dest
    }

    /// Make one episode's cleaned narration (Apple voice isolation). Returns the file, or nil on failure.
    static func clean(_ src: URL, intervals: [(start: Double, end: Double)], key: String) async -> URL? {
        if let done = cleaned(src, intervals: intervals, key: key) { return done }
        let ep = src.deletingPathExtension().lastPathComponent, dir = cleanDir(key)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clips = narrationClips(episode: ep, intervals: intervals)
        let dest = dir.appendingPathComponent("\(ep).caf")
        let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
            do { try isolateNarration(source: src, clips: clips, to: dest); return true } catch { return false }
        }.value
        guard ok else { try? FileManager.default.removeItem(at: dest); return nil }
        try? clipKey(clips).write(to: dir.appendingPathComponent("\(ep).key"), atomically: true, encoding: .utf8)
        return dest
    }

    /// True if both the fingerprints and every episode's cleaned narration are up to date.
    static func isPrepared(files: [URL], narrationDirs: [URL], key: String) -> Bool {
        let fp = fingerprintDir(key).appendingPathComponent("catalog.key")
        guard (try? String(contentsOf: fp, encoding: .utf8)) == FingerprintCatalog.key(for: files) else { return false }
        let narr = narration(files: files, dirs: narrationDirs)
        return files.allSatisfy { cleaned($0, intervals: narr[$0.deletingPathExtension().lastPathComponent] ?? [], key: key) != nil }
    }

    /// Build the fingerprints and clean every episode's narration. `progress` gets plain-language steps.
    static func prepare(files: [URL], narrationDirs: [URL], key: String,
                        progress: @escaping @MainActor (String) -> Void) async throws {
        await progress("Preparing the fingerprints for following the programme.")
        _ = try await FingerprintCatalog.loadOrBuild(files: files, dir: fingerprintDir(key))
        let narr = narration(files: files, dirs: narrationDirs)
        for (n, f) in files.enumerated() {
            await progress(files.count == 1 ? "Cleaning up the narration." : "Cleaning up the narration, episode \(n + 1) of \(files.count).")
            _ = await clean(f, intervals: narr[f.deletingPathExtension().lastPathComponent] ?? [], key: key)
        }
    }
}
