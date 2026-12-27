// Sync engine: find which episode the TV is playing and where, from microphone audio, and keep
// following it. Shared by the phone app (Sync tab, live mic) and the Mac CLI (`adlab synctest`,
// replaying a recording) so the same code is tested on both.
//
// Port of tools/fingerprint.py (Catalog.query) and tools/lock_test.py, plus continuous tracking:
//   lock:  every second, fingerprint the last LOOKUP_S of audio and vote on (episode, offset);
//          refine with a whitened (PHAT) waveform correlation; lock when two lookups in a row
//          agree on episode and implied start within 0.1 s, with votes >= 5 and verify >= 1.2.
//          If a 4 s lookup finds nothing, an 8 s one is tried. Two agreeing lookups within the last
//          LOCK_WINDOW s are enough (one empty lookup in between doesn't reset it), and the lock is
//          confirmed on the last RECENT_S of audio.
//   track: every TRACK_EVERY s, correlate the last TRACK_S of audio against the reference around
//          the predicted position (+-TRACK_SEARCH s). Success = the match lands within TRACK_TOL of
//          the prediction (or is very confident); then nudge the anchor. On a failed check, also
//          search every second, so a jump is picked up quickly; after LOST_AFTER failed checks in
//          a row (pause, ad break) let go. A second, short check on the last RECENT_TRACK_S catches a
//          jump at once: if it disagrees the engine is not `confident` (narration should pause) and
//          searches, without counting a failure.
//   narration: the reference is the AD mix, but the TV plays the programme without narration, so
//          checks fail while the describer talks. With the narration intervals (from the pipeline),
//          a failed check whose window is mostly narration doesn't count: the engine coasts on its
//          timeline (up to COAST_MAX s, and not if the mic has gone quiet, which means a pause).
//   sync beeps: the test rig's session starts with three rising beeps (tools/tv_session.py); they
//          are detected and logged as "chirp" events so a report can line up the clocks exactly.

import Accelerate
import Foundation

let LOOKUP_S = 4.0, MIN_VOTES = 5, VERIFY_MIN = 1.2
var RECENT_TRACK_S = 2.0   // var so the Mac CLI can try other lengths (RECENT_S env)
let TRACK_EVERY = 1.0, TRACK_S = 4.0, TRACK_SEARCH = 1.0, TRACK_TOL = 0.03, TRACK_SURE = 3.0, LOST_AFTER = 3
let LOOKUP_LONG_S = 8.0, LOCK_WINDOW = 3.5, RECENT_S = 3.0
var LONG_CHECK = false         // experiment, off: it slows letting go in a pause. Mac CLI: LONG_CHECK=1
let LONG_CHECK_S = 10.0, LONG_CHECK_MIN = 1.5
let NEAR_JUMP_S = 8.0
let SETTLE_S = 15.0           // watch-through mode: keep checking this long after a lock, then go with the show
let FREE_NUDGE_MAX = 0.05     // ...after which a strong match may nudge the timing by at most this much
var FREE_CHECK_EVERY = 2.0    // ...checked this often
let FREE_LOOKUP_EVERY = 6.0   // ...and looked up this often, to catch a small jump in the timeline
let FREE_SHIFT_MAX = 2.5      // ...of at most this much         // while confident, ignore lookups this close to the current position (same episode)
let COAST_NARRATION = 0.25   // coast through a failed check if at least this share of the window is narration
let COAST_MAX = 10.0         // ...for at most this many seconds in a row
let COAST_LEVEL = 0.25       // ...and only if the mic level is at least this fraction of its usual level
// Advert detection (watch-through mode, `detectAdverts`): a free-running check counts as "not the
// programme" when the sound is busy (at least AD_MIN_PEAKS spectral peaks in TRACK_S, so not a quiet
// scene), not quiet (mic level at least AD_LEVEL of usual), doesn't match the expected place
// (correlation under AD_WEAK) and matches nowhere in the catalog (best place under AD_MAX_VOTES
// votes). AD_CHECKS such checks in a row mean an advert break.
var AD_MIN_PEAKS = 120, AD_MAX_VOTES = 20, AD_MAX_NEAR = 4, AD_CHECKS = 4, AD_WINDOW_S = 8.0
var AD_WEAK = 2.0, AD_LEVEL = 0.5
// Where the described soundtrack is mostly narration (at least AD_NARRATION of the window), a mismatch
// is expected (the TV has no describer), so the check is left out: AD_NARRATION_RESET = it also
// restarts the count, else it's just skipped. 0 = off (default since 2026-12-08: Prime breaks fall at
// scene changes, where the describer speaks, and this rule delayed or missed them; Mac grid on real
// Prime adverts: 81 of 84 breaks caught instead of 49, no extra false alarms on Prime).
var AD_NARRATION = 0.0, AD_NARRATION_RESET = true
// ...unless the mic is at least AD_NARRATION_LOUD times its usual level (adverts are louder than the
// programme): then the check counts anyway. 0 = off.
var AD_NARRATION_LOUD = 0.0
// Catch-up after a missed break: two distinctive lookups that agree the programme is the same episode,
// AD_CATCHUP_MIN to AD_CATCHUP_MAX s behind our timeline, while our own check is weak, move it back
// (Prime carries on from where it stopped). 0 = off.
var AD_CATCHUP_MIN = 5.0, AD_CATCHUP_MAX = 180.0

// Speed matching: how much sound each probe looks up, how often, and what makes a clear winner (votes,
// and the lead over the next best variant). Not following anything for PROBE_AGAIN_S: check again.
var PROBE_S = 8.0, PROBE_EVERY = 2.0, PROBE_MIN_VOTES = 20, PROBE_LEAD = 1.5, PROBE_AGAIN_S = 15.0

/// Fingerprints of a season, plus the reference audio (16 kHz Int16) for fine verification.
final class FingerprintCatalog: @unchecked Sendable {
    private(set) var names: [String] = []
    private var audio: [[Int16]] = []
    private var H: [UInt32] = [], T: [Int32] = [], E: [UInt16] = []

    var hashCount: Int { H.count }
    func duration(_ ep: Int) -> Double { Double(audio[ep].count) / SR }

    /// One episode's fingerprints (sorted by hash) and its reference audio.
    struct Part {
        var audio: [Int16] = []
        var H: [UInt32] = [], T: [Int32] = []
    }

    /// Fingerprint one audio file. Peak memory is about 12 bytes per 16 kHz sample (an hour-long
    /// episode: about 700 MB), so the episodes of a season are done one at a time.
    static func makePart(_ f: URL) throws -> Part {
        var p = Part()
        var h: [(hash: UInt32, t: Int32)]
        do {
            let x = try decode(f)
            do {
                let (S, frames, bins) = spectrogram(x)
                h = hashes(peaks(S, frames, bins))
            }   // the spectrogram (the largest buffer) is freed here
            p.audio = [Int16](repeating: 0, count: x.count)
            for k in 0..<x.count { p.audio[k] = Int16(max(-32767, min(32767, x[k] * 32767))) }
        }
        h.sort { $0.hash < $1.hash }
        p.H = h.map(\.hash); p.T = h.map(\.t)
        return p
    }

    /// Join episodes' parts into a catalog; `names[i]` is part i's episode. Each part is already sorted
    /// by hash, so they are merged rather than sorted again.
    static func assemble(names: [String], parts: [Part]) -> FingerprintCatalog {
        let c = FingerprintCatalog()
        c.names = names
        c.audio = parts.map(\.audio)
        let total = parts.reduce(0) { $0 + $1.H.count }
        c.H.reserveCapacity(total); c.T.reserveCapacity(total); c.E.reserveCapacity(total)
        // Each part's next hash (UInt64.max once it's used up); take the smallest each time.
        let k = parts.count
        var next = [Int](repeating: 0, count: k)
        var head = parts.map { $0.H.isEmpty ? UInt64.max : UInt64($0.H[0]) }
        for _ in 0..<total {
            var best = 0
            for i in 1..<max(1, k) where head[i] < head[best] { best = i }
            let j = next[best]
            c.H.append(UInt32(head[best])); c.T.append(parts[best].T[j]); c.E.append(UInt16(best))
            next[best] = j + 1
            head[best] = j + 1 < parts[best].H.count ? UInt64(parts[best].H[j + 1]) : .max
        }
        return c
    }

    /// Build from audio files, in memory (no saving). Order of `files` sets episode numbers.
    static func build(files: [URL]) throws -> FingerprintCatalog {
        assemble(names: files.map { $0.deletingPathExtension().lastPathComponent }, parts: try files.map(makePart))
    }

    // MARK: Saved catalogs. The fingerprints never change for a given AD file, so each episode's are
    // built once (when a show is prepared) and loaded afterwards: <dir>/<episode>.fp, with
    // <episode>.fpkey recording the format version and the source file's name, size and modification
    // date; any change rebuilds that episode. Saving per episode means a long season is built one
    // episode at a time, and a build that was stopped carries on from the next episode.

    private static let formatVersion = 2

    static func key(for file: URL) -> String {
        let a = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (a?[.size] as? NSNumber)?.intValue ?? 0
        let date = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "v\(formatVersion)|\(file.lastPathComponent):\(size):\(Int(date))"
    }

    private static func partURLs(_ file: URL, dir: URL) -> (data: URL, key: URL) {
        let ep = file.deletingPathExtension().lastPathComponent
        return (dir.appendingPathComponent("\(ep).fp"), dir.appendingPathComponent("\(ep).fpkey"))
    }

    /// True if every file's fingerprints are saved in `dir` and up to date.
    static func isSaved(files: [URL], dir: URL) -> Bool {
        files.allSatisfy { f in
            let u = partURLs(f, dir: dir)
            return (try? String(contentsOf: u.key, encoding: .utf8)) == key(for: f) && FileManager.default.fileExists(atPath: u.data.path)
        }
    }

    /// Load the saved fingerprints in `dir`, building (and saving) any episode that is missing or out
    /// of date first.
    static func loadOrBuild(files: [URL], dir: URL) async throws -> (catalog: FingerprintCatalog, built: Bool) {
        let built = try await buildMissing(files: files, dir: dir)
        let parts = try await Task.detached(priority: .userInitiated) {
            try files.map { try load(partURLs($0, dir: dir).data) }
        }.value
        let names = files.map { $0.deletingPathExtension().lastPathComponent }
        let c = await Task.detached(priority: .userInitiated) { assemble(names: names, parts: parts) }.value
        return (c, built)
    }

    /// Build and save, one at a time, the fingerprints of every episode that is missing or out of date
    /// in `dir`. `progress(done, total)` is called after each. Returns true if any were built.
    /// `allEpisodes`: `files` is the whole title, so saved episodes not among them are no longer in it
    /// and are removed. Leave it false when building only some episodes (watching one), so the others'
    /// fingerprints are kept.
    @discardableResult
    static func buildMissing(files: [URL], dir: URL, allEpisodes: Bool = false,
                             progress: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> Bool {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The old one-file catalog (format 1) and, given the whole title, episodes no longer in it.
        let keep = Set(files.map { $0.deletingPathExtension().lastPathComponent })
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            let ext = f.pathExtension
            let old = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { $0 < Date(timeIntervalSinceNow: -3600) } ?? true
            if f.lastPathComponent.hasPrefix("catalog.") || (allEpisodes && (ext == "fp" || ext == "fpkey") && !keep.contains(f.deletingPathExtension().lastPathComponent))
                || (ext == "tmp" && old) {
                try? FileManager.default.removeItem(at: f)
            }
        }
        let todo = files.filter { !isSaved(files: [$0], dir: dir) }
        for (n, f) in todo.enumerated() {
            let u = partURLs(f, dir: dir)
            try? FileManager.default.removeItem(at: u.key)
            try await Task.detached(priority: .userInitiated) {
                try save(try makePart(f), to: u.data)
            }.value
            try key(for: f).write(to: u.key, atomically: true, encoding: .utf8)
            await progress?(n + 1, todo.count)
        }
        return !todo.isEmpty
    }

    /// Written piece by piece (no second copy of the whole part in memory), then moved into place.
    private static func save(_ p: Part, to url: URL) throws {
        // A name of its own, so two builds of the same episode (Library and Watch tab) can't mix.
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let fh = try FileHandle(forWritingTo: tmp)
        func put<T>(_ a: [T]) throws {
            var n = UInt64(a.count)
            try fh.write(contentsOf: Data(bytes: &n, count: 8))
            try a.withUnsafeBytes { b in
                guard let base = b.baseAddress, b.count > 0 else { return }
                try fh.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: b.count, deallocator: .none))
            }
        }
        do {
            try put(p.audio); try put(p.H); try put(p.T)
            try fh.close()
        } catch { try? fh.close(); try? FileManager.default.removeItem(at: tmp); throw error }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    private static func load(_ url: URL) throws -> Part {
        let d = try Data(contentsOf: url, options: .mappedIfSafe)
        var pos = 0
        func get<T>(_: T.Type) throws -> [T] {
            guard pos + 8 <= d.count else { throw CocoaError(.fileReadCorruptFile) }
            let n = Int(d.subdata(in: pos..<pos + 8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
            pos += 8
            let bytes = n * MemoryLayout<T>.stride
            guard pos + bytes <= d.count else { throw CocoaError(.fileReadCorruptFile) }
            let a = [T](unsafeUninitializedCapacity: n) { buf, count in
                _ = d.copyBytes(to: UnsafeMutableRawBufferPointer(buf), from: pos..<pos + bytes)
                count = n
            }
            pos += bytes
            return a
        }
        var p = Part()
        p.audio = try get(Int16.self); p.H = try get(UInt32.self); p.T = try get(Int32.self)
        guard p.T.count == p.H.count else { throw CocoaError(.fileReadCorruptFile) }
        return p
    }

    /// Advert evidence for a snippet: how much distinct sound it has (spectral peaks); votes at the
    /// expected place (`ep`, reference time of the snippet's first sample, +-3 frames); and the best
    /// and second-best places anywhere. Programme audio, even under narration or across a room, lines
    /// up at the expected place; other sound only gets chance votes, spread evenly.
    func probe(_ q: [Float], only: Int? = nil, ep: Int, at time: Double) -> (peaks: Int, near: Int, best: Int, second: Int) {
        let (S, frames, bins) = spectrogram(q)
        let pk = peaks(S, frames, bins)
        var votes: [Int64: Int] = [:]
        for (h, t) in hashes(pk) {
            var i = lowerBound(h)
            while i < H.count && H[i] == h {
                if only == nil || Int(E[i]) == only! { votes[Int64(E[i]) * Self.perEpisode + Int64(T[i] - t) + Self.zeroFrame, default: 0] += 1 }
                i += 1
            }
        }
        let expected = Int64(ep) * Self.perEpisode + Int64((time * SR / Double(HOP)).rounded()) + Self.zeroFrame
        let near = (-3...3).reduce(0) { $0 + (votes[expected + Int64($1)] ?? 0) }
        var best: (k: Int64, n: Int) = (0, 0)
        for (k, n) in votes { let s = n + (votes[k - 1] ?? 0) + (votes[k + 1] ?? 0); if s > best.n { best = (k, s) } }
        var second = 0
        for (k, n) in votes where abs(k - best.k) > 40 { second = max(second, n + (votes[k - 1] ?? 0) + (votes[k + 1] ?? 0)) }
        return (pk.count, near, best.n, second)
    }

    private func lowerBound(_ h: UInt32) -> Int {
        var lo = 0, hi = H.count
        while lo < hi { let m = (lo + hi) / 2; if H[m] < h { lo = m + 1 } else { hi = m } }
        return lo
    }

    struct Match {
        let episode: Int; let time: Double; let votes: Int; let verify: Double
        /// Votes for the best other place (another episode, or > 0.6 s away). Shared openings and
        /// repeated music give a close runner-up; a match unique to one place doesn't.
        var runnerUp = 0
        var distinctive: Bool { votes >= 2 * MIN_VOTES && votes >= 2 * runnerUp }
    }

    /// Where in the catalog does this snippet (16 kHz mono) come from? `time` is the reference
    /// time of the snippet's first sample.
    /// `only`: count votes for this episode alone (the viewer said which episode is on).
    /// Votes are counted per episode and start frame, packed into one number. There must be room for every
    /// frame of the longest film: at half a million (2 hours 13 minutes) a longer one ran into the
    /// next episode's numbers, and matching its last part closed the app.
    private static let perEpisode: Int64 = 100_000_000, zeroFrame: Int64 = 50_000_000

    func query(_ q: [Float], only: Int? = nil) -> Match? {
        let (S, frames, bins) = spectrogram(q)
        let qh = hashes(peaks(S, frames, bins))
        guard !qh.isEmpty else { return nil }
        var votes: [Int64: Int] = [:]
        for (h, t) in qh {
            var i = lowerBound(h)
            while i < H.count && H[i] == h {
                if let only, Int(E[i]) != only { i += 1; continue }
                let key = Int64(E[i]) * Self.perEpisode + Int64(T[i] - t) + Self.zeroFrame
                votes[key, default: 0] += 1
                i += 1
            }
        }
        guard !votes.isEmpty else { return nil }
        // Allow +-1 frame jitter when counting votes.
        var best: (key: Int64, n: Int) = (0, 0)
        for (k, n) in votes {
            let s = n + (votes[k - 1] ?? 0) + (votes[k + 1] ?? 0)
            if s > best.n || (s == best.n && k < best.key) { best = (k, s) }   // ties: lowest key, so runs repeat exactly
        }
        let ep = Int(best.key / Self.perEpisode)
        let tRef = Double(best.key % Self.perEpisode - Self.zeroFrame) * Double(HOP) / SR
        var second = 0
        for (k, n) in votes where n * 3 > second {
            if k / Self.perEpisode == best.key / Self.perEpisode && abs(k - best.key) <= 40 { continue }
            second = max(second, n + (votes[k - 1] ?? 0) + (votes[k + 1] ?? 0))
        }
        let (t, conf) = refine(q, episode: ep, around: tRef, search: 0.1)
        var m = Match(episode: ep, time: t, votes: best.n, verify: conf)
        m.runnerUp = second
        return m
    }

    /// Fine position by PHAT correlation of `q` against the reference near `around` (+-search s).
    func refine(_ q: [Float], episode ep: Int, around: Double, search: Double) -> (time: Double, conf: Double) {
        let ref = audio[ep]
        let a = max(0, Int((around - search) * SR))
        let b = min(ref.count, a + q.count + Int(2 * search * SR))
        guard b - a > q.count / 2 else { return (around, 0) }
        var r = [Float](repeating: 0, count: b - a)
        for k in 0..<(b - a) { r[k] = Float(ref[a + k]) / 32767 }
        let (lag, conf) = phatOffset(q, r, maxLag: b - a)
        return (Double(a + lag) / SR, conf)
    }
}

/// Lag such that a[n] ~ b[n + lag] (0 <= lag < maxLag), and peak ratio (best / best away from it).
func phatOffset(_ a: [Float], _ b: [Float], maxLag: Int) -> (Int, Double) {
    let n = 1 << Int(ceil(log2(Double(a.count + b.count))))
    let log2n = vDSP_Length(log2(Double(n)))
    guard let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else { return (0, 0) }
    func spectrum(_ x: [Float]) -> ([Float], [Float]) {
        var buf = x + [Float](repeating: 0, count: n - x.count)
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        re.withUnsafeMutableBufferPointer { rp in im.withUnsafeMutableBufferPointer { ip in
            var sc = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
            buf.withUnsafeMutableBufferPointer { bp in
                bp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &sc, 1, vDSP_Length(n / 2)) }
            }
            fft.forward(input: sc, output: &sc)
        } }
        return (re, im)
    }
    let (ar, ai) = spectrum(a), (br, bi) = spectrum(b)
    // R = conj(A) * B, whitened. Packed format: index 0 holds DC (real) and Nyquist (imag).
    var rr = [Float](repeating: 0, count: n / 2), ri = [Float](repeating: 0, count: n / 2)
    for k in 1..<(n / 2) {
        let re = ar[k] * br[k] + ai[k] * bi[k], im = ar[k] * bi[k] - ai[k] * br[k]
        let m = sqrtf(re * re + im * im) + 1e-9
        rr[k] = re / m; ri[k] = im / m
    }
    rr[0] = ar[0] * br[0] >= 0 ? 1 : -1; ri[0] = ai[0] * bi[0] >= 0 ? 1 : -1
    var out = [Float](repeating: 0, count: n)
    rr.withUnsafeMutableBufferPointer { rp in ri.withUnsafeMutableBufferPointer { ip in
        var sc = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
        fft.inverse(input: sc, output: &sc)
        out.withUnsafeMutableBufferPointer { op in
            op.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ztoc(&sc, 1, $0, 2, vDSP_Length(n / 2)) }
        }
    } }
    let span = min(maxLag, n)
    var k = 0; var peak = -Float.infinity
    for i in 0..<span where out[i] > peak { peak = out[i]; k = i }
    var second: Float = 1e-9
    for i in 0..<span where abs(i - k) > 50 { second = max(second, out[i]) }
    return (k, Double(peak / second))
}

/// One entry in the sync log.
struct SyncEvent: Codable {
    let wall: Double          // seconds since 1970 (Mac and phone clocks are network-synced)
    let micTime: Double       // seconds of audio heard since listening started (end of the window)
    let kind: String          // lookup, lock, track, coast, lost, chirp
    let state: String         // searching, locked, doubtful
    var confident: Bool? = nil   // safe to play narration at this moment
    let episode: String?
    let position: Double?     // reference (AD track) time at the END of the window = "now"
    let votes: Int?
    let verify: Double?
    var rate: Double? = nil      // soundtrack seconds per real second, when not 1 (SpeedMatch.swift)
}

/// Plain matched filter (normalised cross-correlation): where does `t` best fit inside `x`, and how
/// well (0 to 1)? Unlike PHAT it copes with room echo, which smears whitened peaks.
func matchedFilter(_ t: [Float], _ x: [Float]) -> (Int, Double) {
    let m = t.count, n = x.count
    guard n >= m else { return (0, 0) }
    var corr = [Float](repeating: 0, count: n - m + 1)
    x.withUnsafeBufferPointer { xp in t.withUnsafeBufferPointer { tp in
        vDSP_conv(xp.baseAddress!, 1, tp.baseAddress!, 1, &corr, 1, vDSP_Length(n - m + 1), vDSP_Length(m))
    } }
    var tEnergy: Float = 0; vDSP_svesq(t, 1, &tEnergy, vDSP_Length(m))
    var sq = [Float](repeating: 0, count: n); vDSP_vsq(x, 1, &sq, 1, vDSP_Length(n))
    var cum = [Double](repeating: 0, count: n + 1)
    for i in 0..<n { cum[i + 1] = cum[i] + Double(sq[i]) }
    var best = 0, bestV = -1.0
    for k in 0..<(n - m + 1) {
        let e = (cum[k + m] - cum[k]) * Double(tEnergy)
        let v = e > 1e-12 ? Double(corr[k]) / sqrt(e) : 0
        if v > bestV { bestV = v; best = k }
    }
    return (best, bestV)
}

/// The test rig's sync beep: a 0.5 s rising sweep from 500 Hz to 4 kHz (as tools/tv_session.py).
func syncChirp(sr: Double = SR, dur: Double = 0.5, f0: Double = 500, f1: Double = 4000) -> [Float] {
    let n = Int(dur * sr)
    return (0..<n).map { i in
        let t = Double(i) / sr
        let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(n - 1))
        return Float(0.5 * sin(2 * .pi * (f0 * t + (f1 - f0) / (2 * dur) * t * t)) * w)
    }
}
let CHIRP_EVERY = 0.5, CHIRP_WINDOW = 1.0, CHIRP_MIN = 0.15   // normalised correlation (beeps 0.2 to 1.0, programme under 0.15)

/// Lock-and-track state machine. Feed it audio with `append`; it decides when to look things up.
final class SyncEngine {
    let catalog: FingerprintCatalog
    private var buf: [Float] = []            // last ~12 s of 16 kHz mono audio
    private var bufStart = 0                  // sample index (since start) of buf[0]
    private var heard = 0                     // total samples received
    private var nextStep = Int(LOOKUP_S * SR)
    private var nextChirp = Int(CHIRP_WINDOW * SR)
    private let chirp = syncChirp()
    private var lastChirp = -Int(SR)
    private var candidates: [(ep: Int, start: Double, at: Int)] = []   // recent good lookups
    private(set) var locked: (ep: Int, start: Double)?                 // start = reference time at mic sample 0
    private var failures = 0
    private var recentOK = false
    private(set) var events: [SyncEvent] = []
    var onEvent: ((SyncEvent) -> Void)?
    /// Narration intervals (AD-track seconds) per catalog episode, from the detection pipeline.
    var narration: [[(start: Double, end: Double)]] = []
    private var coastSince: Double?           // mic time when coasting began
    /// Watch-through mode: once the programme has been followed for `settleSeconds` after a lock,
    /// assume it simply plays on. No more searching and no letting go; occasional checks only
    /// nudge the timing (drift), and only on a strong match. The viewer pauses or re-syncs.
    /// nil = the older fully automatic behaviour (follows skips, lets go in pauses and ads).
    var settleSeconds: Double?
    private var lockedAt: Double?             // mic time of the current lock
    private(set) var paused = false
    /// The viewer chose one episode: only it is searched, so the opening shared by every episode
    /// isn't ambiguous and the engine can lock on during it. nil = work out the episode.
    var onlyEpisode: Int?
    /// Watch-through mode: a distinctive lookup (unique to one episode and place) has agreed with
    /// the current lock. Until then the engine keeps checking and searching, and isn't confident:
    /// openings and recaps are shared between episodes.
    private var distinctConfirmed = false
    private var lastFreeLookup = 0.0
    private var challenger: (ep: Int, start: Double)?
    private var catalogConfOfLastFreeCheck: Double?
    private var hint: (ep: Int, time: Double)?    // where the programme was when paused (reference s)
    private var micLevel: Double?             // typical mic RMS during passed checks
    /// Watch-through mode: notice advert breaks (busy sound that matches nothing), stop following and
    /// wait for the programme to come back near where it stopped. Off: the viewer pauses and re-syncs.
    var detectAdverts = false
    private var adChecks = 0                  // "not the programme" free checks in a row
    private var adFrom: (ep: Int, time: Double)?   // reference time where the first of them began
    /// In an advert break (detected), waiting for the programme to come back.
    private(set) var inAdvert = false
    private var beforeAdvert: (ep: Int, start: Double)?   // the lock when the advert was detected
    /// Mac CLI: each free check's advert evidence (mic time, correlation, peaks, votes, level ratio).
    var adDebug: ((Double, Double, Double, (peaks: Int, near: Int, best: Int, second: Int)) -> Void)?

    // Speed matching (SpeedMatch.swift). When the TV runs at another speed or pitch than the soundtrack,
    // the mic's sound is converted before anything below sees it, so `heard`, `buf`, `micTime` and every
    // time in here are soundtrack seconds, not real ones.
    /// Work out whether the TV's version runs at another speed or pitch. Off: sound is used as heard.
    var matchSpeed = false {
        didSet {
            guard matchSpeed != oldValue else { return }
            probing = matchSpeed; probeWinner = nil; raw.removeAll(); rawSinceProbe = 0
            if !matchSpeed { setVariant(.normal) }
        }
    }
    private(set) var variant = SpeedVariant.normal
    private var warp: SpeedWarp?
    private var raw: [Float] = []             // the last PROBE_S of sound as heard, while probing
    private var rawSinceProbe = 0
    private var probing = false               // still deciding (starts, re-syncs, or nothing found for a while)
    private var probeWinner: (variant: SpeedVariant, ep: Int, time: Double, at: Double)?
    private var rawHeard = 0.0                // real seconds received
    private var lastFollowing = 0.0           // ...when a programme was last being followed

    /// Start with the variant this title needed last time (it's still checked).
    func startVariant(_ v: SpeedVariant) { if matchSpeed { variant = v; warp = v == .normal ? nil : SpeedWarp(v) } }

    /// Change the conversion. Timings from the old one mean nothing now, so find the programme again.
    private func setVariant(_ v: SpeedVariant, near: (ep: Int, time: Double)? = nil, votes: Int? = nil) {
        guard v != variant else { return }
        variant = v; warp = v == .normal ? nil : SpeedWarp(v)
        locked = nil; lockedAt = nil; failures = 0; recentOK = false; coastSince = nil; candidates.removeAll()
        distinctConfirmed = false; challenger = nil; adChecks = 0; adFrom = nil; inAdvert = false; micLevel = nil
        hint = near
        buf.removeAll(); bufStart = heard; nextStep = heard + Int(LOOKUP_S * SR); nextChirp = heard + Int(CHIRP_WINDOW * SR)
        var e = SyncEvent(wall: lastWall, micTime: Double(heard) / SR, kind: "speed", state: v.name,
                          episode: near.map { catalog.names[$0.ep] }, position: near?.time, votes: votes, verify: nil)
        e.confident = false; e.rate = v.rate == 1 ? nil : v.rate
        events.append(e); onEvent?(e)
    }

    /// Look the last PROBE_S up as every variant would hear it. The right one gets far more votes; two
    /// wins in a row that agree on the place decide it.
    private func probeSpeed(wallAtEnd wall: Double) {
        var results: [(v: SpeedVariant, m: FingerprintCatalog.Match, len: Double)] = []
        for v in SpeedVariant.all {
            let q = v == .normal ? raw : SpeedWarp(v).process(raw)
            if let m = catalog.query(q, only: onlyEpisode) { results.append((v, m, Double(raw.count) / SR * v.rate)) }
        }
        results.sort { $0.m.votes > $1.m.votes }
        guard let w = results.first, w.m.votes >= PROBE_MIN_VOTES, w.m.distinctive,
              results.count < 2 || Double(w.m.votes) >= PROBE_LEAD * Double(results[1].m.votes) else { probeWinner = nil; return }
        let time = w.m.time + w.len                // soundtrack time now
        defer { probeWinner = (w.v, w.m.episode, time, rawHeard) }
        guard let p = probeWinner, p.variant == w.v, p.ep == w.m.episode,
              abs(time - p.time - (rawHeard - p.at) * w.v.rate) < 0.15 else { return }
        probing = false
        guard w.v != variant else { return }
        setVariant(w.v, near: (w.m.episode, time), votes: w.m.votes)
        // Give the engine the sound just heard, converted, so it finds its place at once.
        let chunk = Int(0.1 * SR), all = raw
        for i in stride(from: 0, to: all.count, by: chunk) {
            let j = min(all.count, i + chunk)
            convert(Array(all[i..<j]), wallAtEnd: wall - Double(all.count - j) / SR)
        }
    }

    private func convert(_ x: [Float], wallAtEnd: Double) {
        guard let warp else { feed(x, wallAtEnd: wallAtEnd); return }
        let y = warp.process(x)
        if !y.isEmpty { feed(y, wallAtEnd: wallAtEnd - warp.delay) }
    }

    /// Feed 16 kHz mono samples as heard. `wallAtEnd` is the wall-clock time of the last sample.
    func append(_ x: [Float], wallAtEnd: Double) {
        convert(x, wallAtEnd: wallAtEnd)
        guard matchSpeed else { return }
        rawHeard += Double(x.count) / SR
        if locked != nil || inAdvert || paused { lastFollowing = rawHeard }
        if !probing && rawHeard - lastFollowing > PROBE_AGAIN_S { probing = true; probeWinner = nil }
        guard probing, !paused, !inAdvert else { raw.removeAll(); rawSinceProbe = 0; return }
        raw += x; rawSinceProbe += x.count
        let keep = Int(PROBE_S * SR)
        if raw.count > keep { raw.removeFirst(raw.count - keep) }
        if raw.count == keep, rawSinceProbe >= Int(PROBE_EVERY * SR) { rawSinceProbe = 0; probeSpeed(wallAtEnd: wallAtEnd) }
    }

    init(catalog: FingerprintCatalog) { self.catalog = catalog }

    private func narrationShare(_ ep: Int, _ a: Double, _ b: Double) -> Double {
        guard ep < narration.count, b > a else { return 0 }
        return narration[ep].reduce(0) { $0 + max(0, min(b, $1.end) - max(a, $1.start)) } / (b - a)
    }

    private func rms(_ w: [Float]) -> Double {
        var v: Float = 0; vDSP_rmsqv(w, 1, &v, vDSP_Length(w.count)); return Double(v)
    }

    /// May a failed check at reference window [a, b] be ignored because the describer is talking?
    private func canCoast(_ ep: Int, _ a: Double, _ b: Double, mic w: [Float], now: Double) -> Bool {
        guard narrationShare(ep, a, b) >= COAST_NARRATION else { return false }
        if let lvl = micLevel, rms(w) < COAST_LEVEL * lvl { return false }     // mic went quiet: paused
        if let since = coastSince, now - since > COAST_MAX { return false }
        return true
    }

    /// True while following and both the last check and the recent check passed (safe to play narration).
    var confident: Bool {
        locked != nil && adChecks < 2
            && (freeRunning || (failures == 0 && recentOK && (settleSeconds == nil || distinctConfirmed)))
    }

    /// Following in watch-through mode (settled after a lock).
    var freeRunning: Bool {
        guard let s = settleSeconds, locked != nil, let at = lockedAt, distinctConfirmed else { return false }
        return Double(heard) / SR - at >= s
    }

    /// The viewer paused: stop following and remember where we were.
    func pause() {
        guard !paused else { return }
        if let L = locked { hint = (L.ep, L.start + Double(heard) / SR) }
        paused = true; inAdvert = false; adChecks = 0; adFrom = nil
        locked = nil; lockedAt = nil; failures = 0; recentOK = false; coastSince = nil; candidates.removeAll(); distinctConfirmed = false; challenger = nil
        log("paused", lastWall, heard, ep: hint?.ep, pos: hint?.time)
    }

    /// The audio stopped arriving for `seconds` (the app was suspended, the mic was interrupted).
    /// The TV kept playing, so move the timeline on by that much, then confirm it before trusting it
    /// (one good lookup near the expected place is enough, as after a pause).
    func noteGap(seconds: Double) {
        guard seconds > 0 else { return }
        heard += Int(seconds * variant.rate * SR)
        if warp != nil { warp = SpeedWarp(variant) }
        raw.removeAll(); rawSinceProbe = 0; probeWinner = nil
        nextChirp = heard
        log("gap", lastWall, heard, ep: locked?.ep, pos: locked.map { $0.start + Double(heard) / SR }, verify: seconds)
        if !paused && locked != nil { resync(nearLast: true) }
        else { buf.removeAll(); bufStart = heard; nextStep = heard + Int(LOOKUP_S * SR) }
    }

    /// Start finding the programme again: after a pause (`nearLast`: expect it near where it was
    /// paused, so one good lookup there is enough), or a fresh search after an ad, skip or new episode.
    func resync(nearLast: Bool) {
        raw.removeAll(); rawSinceProbe = 0; probeWinner = nil
        if !nearLast && matchSpeed { probing = true }
        if !nearLast { hint = nil } else if !paused, let L = locked { hint = (L.ep, L.start + Double(heard) / SR) }
        paused = false; inAdvert = false; adChecks = 0; adFrom = nil
        locked = nil; lockedAt = nil; failures = 0; recentOK = false; coastSince = nil; candidates.removeAll(); distinctConfirmed = false; challenger = nil
        buf.removeAll(); bufStart = heard            // only audio from now on
        nextStep = heard + Int(LOOKUP_S * SR)
        log("resync", lastWall, heard, ep: hint?.ep, pos: hint?.time)
    }

    /// Current estimate of the reference time "now" (end of the audio heard so far).
    var position: (episode: String, time: Double)? {
        locked.map { (catalog.names[$0.ep], $0.start + Double(heard) / SR) }
    }

    private var lastWall = 0.0
    private func feed(_ x: [Float], wallAtEnd: Double) {
        lastWall = wallAtEnd
        buf += x; heard += x.count
        let keep = Int(12 * SR)
        if buf.count > keep { let d = buf.count - keep; buf.removeFirst(d); bufStart += d }
        while heard >= nextChirp {
            detectChirp(wallAtEnd: wallAtEnd - Double(heard - nextChirp) / SR / variant.rate, endSample: nextChirp)
            nextChirp += Int(CHIRP_EVERY * SR)
        }
        while heard >= nextStep {
            step(wallAtEnd: wallAtEnd - Double(heard - nextStep) / SR / variant.rate, endSample: nextStep)
            nextStep += Int((freeRunning ? FREE_CHECK_EVERY : confident ? TRACK_EVERY : 1.0) * SR)
        }
    }

    private func window(endingAt end: Int, seconds: Double) -> [Float]? {
        let n = Int(seconds * SR), a = end - n - bufStart
        guard a >= 0, a + n <= buf.count else { return nil }
        return Array(buf[a..<(a + n)])
    }

    private func log(_ kind: String, _ wall: Double, _ end: Int, ep: Int?, pos: Double?, votes: Int? = nil, verify: Double? = nil) {
        var e = SyncEvent(wall: wall, micTime: Double(end) / SR, kind: kind,
                          state: locked == nil ? "searching" : (failures == 0 ? "locked" : "doubtful"),
                          episode: ep.map { catalog.names[$0] }, position: pos, votes: votes, verify: verify)
        e.confident = confident
        if variant.rate != 1 { e.rate = variant.rate }
        events.append(e); onEvent?(e)
    }

    private func detectChirp(wallAtEnd wall: Double, endSample end: Int) {
        guard let w = window(endingAt: end, seconds: CHIRP_WINDOW) else { return }
        let (lag, ratio) = matchedFilter(chirp, w)
        guard ratio >= CHIRP_MIN else { return }
        let startSample = end - w.count + lag
        guard startSample - lastChirp > Int(0.3 * SR) else { return }
        lastChirp = startSample
        let e = SyncEvent(wall: wall - Double(end - startSample) / SR, micTime: Double(startSample) / SR, kind: "chirp",
                          state: locked == nil ? "searching" : "locked", episode: nil, position: nil, votes: nil, verify: ratio)
        events.append(e); onEvent?(e)
    }

    private func step(wallAtEnd wall: Double, endSample end: Int) {
        let now = Double(end) / SR
        if paused { return }
        if freeRunning, let L = locked {
            // Just going with the show. Nudge the timing only on a strong, close match.
            if let w = window(endingAt: end, seconds: TRACK_S) {
                let predicted = L.start + now - TRACK_S
                let (t, conf) = catalog.refine(w, episode: L.ep, around: predicted, search: 0.1)
                if abs(t - predicted) <= FREE_NUDGE_MAX && conf >= TRACK_SURE { locked = (L.ep, t - (now - TRACK_S)) }
                catalogConfOfLastFreeCheck = conf
                failures = 0; recentOK = true
                if detectAdverts && conf >= AD_WEAK { micLevel = micLevel.map { 0.9 * $0 + 0.1 * rms(w) } ?? rms(w) }
                log("track", wall, end, ep: L.ep, pos: locked!.start + now, verify: conf)
                if detectAdverts && advertCheck(w, conf: conf, ep: L.ep, windowStart: predicted, wall: wall, end: end) { return }
            }
            // Every FREE_LOOKUP_EVERY s, look the audio up. Two distinctive lookups in a row that agree
            // on somewhere else mean the identification was wrong (or the viewer moved): switch.
            // A weak check (the timeline may have jumped, e.g. at an ad-break point) looks up at once.
            let weak = (catalogConfOfLastFreeCheck ?? TRACK_SURE) < 2.0
            if weak || now - lastFreeLookup >= FREE_LOOKUP_EVERY {
                lastFreeLookup = now
                lookup(wall: wall, end: end)
            }
            return
        }
        // Watch-through mode, not yet confirmed: keep looking things up while following.
        let wantLookup = settleSeconds != nil && locked != nil && !distinctConfirmed
        if let L = locked, let w = window(endingAt: end, seconds: TRACK_S) {
            let predicted = L.start + now - TRACK_S                     // reference time of the window start
            let (t, conf) = catalog.refine(w, episode: L.ep, around: predicted, search: TRACK_SEARCH)
            if abs(t - predicted) <= TRACK_TOL || conf >= TRACK_SURE {
                failures = 0; coastSince = nil
                micLevel = micLevel.map { 0.9 * $0 + 0.1 * rms(w) } ?? rms(w)
                locked = (L.ep, t - (now - TRACK_S))
                // Quick check on the most recent audio, to notice a jump straight away.
                if let r = window(endingAt: end, seconds: RECENT_TRACK_S) {
                    let rp = locked!.start + now - RECENT_TRACK_S
                    let (rt, rc) = catalog.refine(r, episode: L.ep, around: rp, search: 0.5)
                    recentOK = abs(rt - rp) <= TRACK_TOL || rc >= TRACK_SURE
                        || canCoast(L.ep, rp, rp + RECENT_TRACK_S, mic: r, now: now)
                }
                log("track", wall, end, ep: L.ep, pos: t + TRACK_S, verify: conf)
                if recentOK { if wantLookup { lookup(wall: wall, end: end) }; return }
                lookup(wall: wall, end: end)
                return
            }
            // Under narration, a short check often fails even in the right place. Before coasting,
            // try a longer check (LONG_CHECK_S) held tightly to the predicted position. With a
            // narration-free reference (the AD mix minus the isolated voice) this usually passes.
            if LONG_CHECK, narrationShare(L.ep, predicted, predicted + TRACK_S) >= COAST_NARRATION,
               let wl = window(endingAt: end, seconds: LONG_CHECK_S) {
                let pl = L.start + now - LONG_CHECK_S
                let (tl, cl) = catalog.refine(wl, episode: L.ep, around: pl, search: 0.1)
                if abs(tl - pl) <= TRACK_TOL && cl >= LONG_CHECK_MIN {
                    failures = 0; recentOK = true; coastSince = nil
                    log("track", wall, end, ep: L.ep, pos: tl + LONG_CHECK_S, verify: cl)
                    return
                }
            }
            if canCoast(L.ep, predicted, predicted + TRACK_S, mic: w, now: now) {
                // The describer is talking over this stretch: keep to the timeline, keep searching.
                if coastSince == nil { coastSince = now }
                failures = 0; recentOK = true     // coasting counts as following (narration may play)
                log("coast", wall, end, ep: L.ep, pos: predicted + TRACK_S, verify: conf)
                lookup(wall: wall, end: end)
                return
            }
            failures += 1; recentOK = false
            log("track", wall, end, ep: L.ep, pos: predicted + TRACK_S, verify: conf)
        }
        lookup(wall: wall, end: end)
        if locked != nil && failures >= LOST_AFTER {
            locked = nil; lockedAt = nil; failures = 0; recentOK = false; coastSince = nil; distinctConfirmed = false
            log("lost", wall, end, ep: nil, pos: nil)
        }
    }

    /// One free check's advert evidence. Returns true if an advert break has just been detected (the
    /// engine has let go and is waiting near where the programme stopped).
    private func advertCheck(_ w: [Float], conf: Double, ep: Int, windowStart: Double, wall: Double, end: Int) -> Bool {
        let level = micLevel.map { rms(w) / max(1e-9, $0) } ?? 1
        var notProgramme = false
        let lw = window(endingAt: end, seconds: AD_WINDOW_S) ?? w
        let lstart = windowStart + TRACK_S - Double(lw.count) / SR
        let p = catalog.probe(lw, only: onlyEpisode, ep: ep, at: lstart)
        adDebug?(Double(end) / SR, conf, level, p)
        if conf < AD_WEAK && level >= AD_LEVEL {
            notProgramme = p.peaks >= AD_MIN_PEAKS && p.near <= AD_MAX_NEAR && p.best <= AD_MAX_VOTES
        }
        if notProgramme && !(AD_NARRATION_LOUD > 0 && level >= AD_NARRATION_LOUD)
            && AD_NARRATION > 0 && narrationShare(ep, lstart, lstart + Double(lw.count) / SR) >= AD_NARRATION {
            if AD_NARRATION_RESET { adChecks = 0; adFrom = nil }
            return false
        }
        guard notProgramme else { adChecks = 0; adFrom = nil; return false }
        if adChecks == 0 { adFrom = (ep, windowStart) }
        adChecks += 1
        guard adChecks >= AD_CHECKS, let from = adFrom else { return false }
        // Advert break: stop following; look for the programme near where it stopped (Prime carries
        // on from there), as after a pause. Narration stops because nothing is locked.
        hint = from; beforeAdvert = locked
        inAdvert = true; adChecks = 0; adFrom = nil
        locked = nil; lockedAt = nil; failures = 0; recentOK = false; coastSince = nil; candidates.removeAll(); distinctConfirmed = false; challenger = nil
        log("advert", wall, end, ep: from.ep, pos: from.time)
        return true
    }

    private func lookup(wall: Double, end: Int) {
        let now = Double(end) / SR
        var found: (FingerprintCatalog.Match, Double)?
        for secs in [LOOKUP_S, LOOKUP_LONG_S] {
            guard let w = window(endingAt: end, seconds: secs), let m = catalog.query(w, only: onlyEpisode),
                  m.votes >= MIN_VOTES, m.verify >= VERIFY_MIN else { continue }
            found = (m, secs); break
        }
        candidates.removeAll { now - Double($0.at) / SR > LOCK_WINDOW }
        guard let (m, secs) = found else { log("lookup", wall, end, ep: nil, pos: nil); return }
        let start = m.time - (now - secs)                               // implied reference time at mic sample 0
        log("lookup", wall, end, ep: m.episode, pos: m.time + secs, votes: m.votes, verify: m.verify)
        // Watch-through mode: a distinctive lookup that agrees with the lock confirms it.
        if settleSeconds != nil, let L = locked, L.ep == m.episode, abs(L.start - start) < 0.1 {
            if m.distinctive { distinctConfirmed = true }
            challenger = nil
            return
        }
        if freeRunning {
            // Following on our own: only small corrections, within the same episode (the TV's version
            // can have a second more or less than the AD track at an ad-break point). Two distinctive,
            // agreeing lookups are needed. Anything further away is ignored: repeated music and songs
            // match elsewhere, and real skips are the viewer's to re-sync.
            if detectAdverts, AD_CATCHUP_MAX > 0, m.distinctive, let L = locked, L.ep == m.episode,
               L.start - start >= AD_CATCHUP_MIN, L.start - start <= AD_CATCHUP_MAX {
                let ownWeak = (catalogConfOfLastFreeCheck ?? TRACK_SURE) < AD_WEAK
                if ownWeak, challenger.map({ $0.ep == m.episode && abs($0.start - start) < 0.1 }) ?? false {
                    locked = (m.episode, start); lockedAt = now; distinctConfirmed = true; challenger = nil
                    failures = 0; recentOK = true; adChecks = 0; adFrom = nil
                    log("lock", wall, end, ep: m.episode, pos: m.time + secs, votes: m.votes, verify: m.verify)
                } else {
                    challenger = (m.episode, start)
                }
                return
            }
            guard m.distinctive, let L = locked, L.ep == m.episode, abs(L.start - start) <= FREE_SHIFT_MAX else { challenger = nil; return }
            // When our own check has just come back weak, one strong lookup is enough for a small shift.
            let ownWeak = (catalogConfOfLastFreeCheck ?? TRACK_SURE) < 2.0
            if (ownWeak && m.verify >= TRACK_SURE) || (challenger.map { $0.ep == m.episode && abs($0.start - start) < 0.1 } ?? false) {
                locked = (m.episode, start); lockedAt = now; distinctConfirmed = true; challenger = nil
                failures = 0; recentOK = true
                log("lock", wall, end, ep: m.episode, pos: m.time + secs, votes: m.votes, verify: m.verify)
            } else {
                challenger = (m.episode, start)
            }
            return
        }
        var agrees = candidates.contains { $0.ep == m.episode && abs($0.start - start) < 0.1 }
        // Resuming after a pause: one good lookup close to where we paused is enough.
        if let h = hint, h.ep == m.episode, (m.time + secs) - h.time > -30, (m.time + secs) - h.time < 60 { agrees = true }
        // Waiting after a detected advert: a lookup on the old timeline means it was the programme all
        // along (a hard scene, not an advert), so take it straight back.
        if inAdvert, let b = beforeAdvert, b.ep == m.episode, abs(b.start - start) < 0.5 { agrees = true }
        candidates.append((m.episode, start, end))
        // Confirm against the most recent audio, so a long window can't lock onto programme
        // that has already stopped (a pause or an ad break inside the window).
        var ok = false
        if agrees, let w = window(endingAt: end, seconds: RECENT_S) {
            let predicted = start + now - RECENT_S
            let (t, conf) = catalog.refine(w, episode: m.episode, around: predicted, search: 0.2)
            ok = abs(t - predicted) <= TRACK_TOL || conf >= TRACK_SURE
        }
        if agrees && ok {
            // A lookup that only agrees with the current lock confirms nothing: just after a skip its
            // window is still mostly the old audio. Only tracking checks confirm the current position.
            let same = locked.map { $0.ep == m.episode && abs($0.start - start) < 0.1 } ?? false
            if same { return }
            // Repeated music: a soundtrack can contain the same stretch twice a few seconds apart (South
            // Park E05 at 1362 s: an exact 4.34 s repeat), and lookups then match the other copy strongly.
            // The copy under narration matches worse than the clean one, so one failed check (the
            // describer talking) isn't enough: don't jump a short way within the episode until two
            // checks in a row have failed. A real skip fails them quickly (or is longer than NEAR_JUMP_S).
            if failures < 2, let L = locked, L.ep == m.episode, abs(L.start - start) < NEAR_JUMP_S { return }
            locked = (m.episode, start); failures = 0; recentOK = true; coastSince = nil
            lockedAt = now; hint = nil; distinctConfirmed = m.distinctive; challenger = nil
            // Back from an advert break: it's the same place, so trust it as after a resume.
            if inAdvert { inAdvert = false; distinctConfirmed = true }
            log("lock", wall, end, ep: m.episode, pos: m.time + secs, votes: m.votes, verify: m.verify)
        }
    }
}

/// Narration intervals per episode from pipeline output (`<ep>_voice.json`, or `<ep>_pipeline.json`),
/// in catalog order. Episodes without a file get no intervals.
/// `tail`: for playback, carry each line on up to `tail` s past the transcriber's end of its last word
/// (it marks word ends early: Rings E08, the voice runs on a median 0.35 s, 95% within 0.55 s), but not
/// into the next transcript phrase (narration or dialogue: isolation keeps every voice), and never less
/// than NARRATION_MIN_TAIL. 0 = the transcriber's ends (the sync engine's narration map).
func loadNarration(names: [String], dirs: [URL], tail: Double = 0) -> [[(start: Double, end: Double)]] {
    names.map { ep in
        for dir in dirs {
            for f in ["\(ep)_voice.json", "\(ep)_pipeline.json"] {
                let url = dir.appendingPathComponent(f)
                guard let data = try? Data(contentsOf: url),
                      let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }
                let starts = rows.compactMap { $0["start"] as? Double }.sorted()
                return rows.compactMap { r in
                    guard r["narration"] as? Bool == true, let a = r["start"] as? Double, let b = r["end"] as? Double else { return nil }
                    guard tail > 0 else { return (a, b) }
                    let next = starts.first { $0 > a } ?? .infinity
                    return (a, max(b + NARRATION_MIN_TAIL, min(b + tail, next - 0.05)))
                }
            }
        }
        return []
    }
}
