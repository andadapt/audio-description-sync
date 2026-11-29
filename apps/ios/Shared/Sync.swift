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
let FREE_CHECK_EVERY = 2.0    // ...checked this often
let FREE_LOOKUP_EVERY = 6.0   // ...and looked up this often, to catch a small jump in the timeline
let FREE_SHIFT_MAX = 2.5      // ...of at most this much         // while confident, ignore lookups this close to the current position (same episode)
let COAST_NARRATION = 0.25   // coast through a failed check if at least this share of the window is narration
let COAST_MAX = 10.0         // ...for at most this many seconds in a row
let COAST_LEVEL = 0.25       // ...and only if the mic level is at least this fraction of its usual level

/// Fingerprints of a season, plus the reference audio (16 kHz Int16) for fine verification.
final class FingerprintCatalog: @unchecked Sendable {
    private(set) var names: [String] = []
    private var audio: [[Int16]] = []
    private var H: [UInt32] = [], T: [Int32] = [], E: [UInt16] = []

    var hashCount: Int { H.count }
    func duration(_ ep: Int) -> Double { Double(audio[ep].count) / SR }

    /// Build from audio files (decoded in parallel). Order of `files` sets episode numbers.
    static func build(files: [URL]) async throws -> FingerprintCatalog {
        let parts = try await withThrowingTaskGroup(of: (Int, [Int16], [(hash: UInt32, t: Int32)]).self) { g in
            for (i, f) in files.enumerated() {
                g.addTask {
                    let x = try decode(f)
                    let (S, frames, bins) = spectrogram(x)
                    let h = hashes(peaks(S, frames, bins))
                    var q = [Int16](repeating: 0, count: x.count)
                    for k in 0..<x.count { q[k] = Int16(max(-32767, min(32767, x[k] * 32767))) }
                    return (i, q, h)
                }
            }
            var out: [(Int, [Int16], [(hash: UInt32, t: Int32)])] = []
            for try await p in g { out.append(p) }
            return out.sorted { $0.0 < $1.0 }
        }
        let c = FingerprintCatalog()
        var all: [(UInt32, Int32, UInt16)] = []
        for (i, q, h) in parts {
            c.names.append(files[i].deletingPathExtension().lastPathComponent)
            c.audio.append(q)
            all.reserveCapacity(all.count + h.count)
            for e in h { all.append((e.hash, e.t, UInt16(i))) }
        }
        all.sort { $0.0 < $1.0 }
        c.H = all.map(\.0); c.T = all.map(\.1); c.E = all.map(\.2)
        return c
    }

    // MARK: Saved catalogs. The fingerprints never change for a given set of AD files, so build them
    // once (when a show is prepared) and load them afterwards. The key file records the format
    // version and each source file's name, size and modification date; any change rebuilds.

    private static let formatVersion = 1

    static func key(for files: [URL]) -> String {
        let parts = files.map { f -> String in
            let a = try? FileManager.default.attributesOfItem(atPath: f.path)
            let size = (a?[.size] as? NSNumber)?.intValue ?? 0
            let date = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(f.lastPathComponent):\(size):\(Int(date))"
        }
        return "v\(formatVersion)|" + parts.joined(separator: "|")
    }

    /// Load the saved catalog in `dir` if it was built from these files, else build and save it.
    static func loadOrBuild(files: [URL], dir: URL) async throws -> (catalog: FingerprintCatalog, built: Bool) {
        let keyURL = dir.appendingPathComponent("catalog.key"), dataURL = dir.appendingPathComponent("catalog.bin")
        let k = key(for: files)
        if (try? String(contentsOf: keyURL, encoding: .utf8)) == k, let c = try? load(dataURL) { return (c, false) }
        let c = try await build(files: files)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try c.save(dataURL)
        try k.write(to: keyURL, atomically: true, encoding: .utf8)
        return (c, true)
    }

    private func save(_ url: URL) throws {
        var d = Data()
        func put<T>(_ a: [T]) {
            var n = UInt64(a.count); d.append(Data(bytes: &n, count: 8))
            a.withUnsafeBytes { d.append(contentsOf: $0) }
        }
        put(Array(names.joined(separator: "\n").utf8))
        for q in audio { put(q) }
        put(H); put(T); put(E)
        try d.write(to: url, options: .atomic)
    }

    private static func load(_ url: URL) throws -> FingerprintCatalog {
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
        let c = FingerprintCatalog()
        c.names = String(decoding: try get(UInt8.self), as: UTF8.self).split(separator: "\n").map(String.init)
        for _ in c.names { c.audio.append(try get(Int16.self)) }
        c.H = try get(UInt32.self); c.T = try get(Int32.self); c.E = try get(UInt16.self)
        guard c.T.count == c.H.count, c.E.count == c.H.count else { throw CocoaError(.fileReadCorruptFile) }
        return c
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
    func query(_ q: [Float], only: Int? = nil) -> Match? {
        let (S, frames, bins) = spectrogram(q)
        let qh = hashes(peaks(S, frames, bins))
        guard !qh.isEmpty else { return nil }
        var votes: [Int64: Int] = [:]
        for (h, t) in qh {
            var i = lowerBound(h)
            while i < H.count && H[i] == h {
                if let only, Int(E[i]) != only { i += 1; continue }
                let key = Int64(E[i]) * 1_000_000 + Int64(T[i] - t) + 500_000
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
        let ep = Int(best.key / 1_000_000)
        let tRef = Double(best.key % 1_000_000 - 500_000) * Double(HOP) / SR
        var second = 0
        for (k, n) in votes where n * 3 > second {
            if k / 1_000_000 == best.key / 1_000_000 && abs(k - best.key) <= 40 { continue }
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
        locked != nil && (freeRunning || (failures == 0 && recentOK && (settleSeconds == nil || distinctConfirmed)))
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
        paused = true
        locked = nil; lockedAt = nil; failures = 0; recentOK = false; coastSince = nil; candidates.removeAll(); distinctConfirmed = false; challenger = nil
        log("paused", lastWall, heard, ep: hint?.ep, pos: hint?.time)
    }

    /// The audio stopped arriving for `seconds` (the app was suspended, the mic was interrupted).
    /// The TV kept playing, so move the timeline on by that much, then confirm it before trusting it
    /// (one good lookup near the expected place is enough, as after a pause).
    func noteGap(seconds: Double) {
        guard seconds > 0 else { return }
        heard += Int(seconds * SR)
        nextChirp = heard
        log("gap", lastWall, heard, ep: locked?.ep, pos: locked.map { $0.start + Double(heard) / SR }, verify: seconds)
        if !paused && locked != nil { resync(nearLast: true) }
        else { buf.removeAll(); bufStart = heard; nextStep = heard + Int(LOOKUP_S * SR) }
    }

    /// Start finding the programme again: after a pause (`nearLast`: expect it near where it was
    /// paused, so one good lookup there is enough), or a fresh search after an ad, skip or new episode.
    func resync(nearLast: Bool) {
        if !nearLast { hint = nil } else if !paused, let L = locked { hint = (L.ep, L.start + Double(heard) / SR) }
        paused = false
        locked = nil; lockedAt = nil; failures = 0; recentOK = false; coastSince = nil; candidates.removeAll(); distinctConfirmed = false; challenger = nil
        buf.removeAll(); bufStart = heard            // only audio from now on
        nextStep = heard + Int(LOOKUP_S * SR)
        log("resync", lastWall, heard, ep: hint?.ep, pos: hint?.time)
    }

    /// Current estimate of the reference time "now" (end of the audio heard so far).
    var position: (episode: String, time: Double)? {
        locked.map { (catalog.names[$0.ep], $0.start + Double(heard) / SR) }
    }

    /// Feed 16 kHz mono samples. `wallAtEnd` is the wall-clock time of the last sample.
    private var lastWall = 0.0
    func append(_ x: [Float], wallAtEnd: Double) {
        lastWall = wallAtEnd
        buf += x; heard += x.count
        let keep = Int(12 * SR)
        if buf.count > keep { let d = buf.count - keep; buf.removeFirst(d); bufStart += d }
        while heard >= nextChirp {
            detectChirp(wallAtEnd: wallAtEnd - Double(heard - nextChirp) / SR, endSample: nextChirp)
            nextChirp += Int(CHIRP_EVERY * SR)
        }
        while heard >= nextStep {
            step(wallAtEnd: wallAtEnd - Double(heard - nextStep) / SR, endSample: nextStep)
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
                log("track", wall, end, ep: L.ep, pos: locked!.start + now, verify: conf)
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
            log("lock", wall, end, ep: m.episode, pos: m.time + secs, votes: m.votes, verify: m.verify)
        }
    }
}

/// Narration intervals per episode from pipeline output (`<ep>_voice.json`, or `<ep>_pipeline.json`),
/// in catalog order. Episodes without a file get no intervals.
func loadNarration(names: [String], dirs: [URL]) -> [[(start: Double, end: Double)]] {
    names.map { ep in
        for dir in dirs {
            for f in ["\(ep)_voice.json", "\(ep)_pipeline.json"] {
                let url = dir.appendingPathComponent(f)
                guard let data = try? Data(contentsOf: url),
                      let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }
                return rows.compactMap { r in
                    guard r["narration"] as? Bool == true, let a = r["start"] as? Double, let b = r["end"] as? Double else { return nil }
                    return (a, b)
                }
            }
        }
        return []
    }
}
