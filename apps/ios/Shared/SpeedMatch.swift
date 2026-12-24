// The TV's version of a programme and our audio-described soundtrack can run at different speeds: films
// made at 23.976 frames a second are often sped up to 25 for European TV, 4.27% faster. The sped-up
// sound either rises in pitch with the speed, or has its pitch put back. So the TV and the soundtrack
// can each be one of: original, sped up (higher pitch), sped up (same pitch).
//
// The sync engine only matches sound at the soundtrack's own speed and pitch, so `SpeedWarp` converts
// the mic's sound to that before the engine sees it. SyncEngine (matchSpeed) works out which
// `SpeedVariant` is needed. Found with Elf (2003), 2026-12-24.
import Accelerate
import Foundation

let PAL_SPEEDUP = 25.0 / (24000.0 / 1001.0)

/// What must be done to the mic's sound to make it like the soundtrack.
struct SpeedVariant: Equatable {
    let name: String        // for the log and for remembering it per title
    let rate: Double        // soundtrack seconds that pass per real second
    let pitch: Double       // the mic's pitch is multiplied by this

    static let normal = SpeedVariant(name: "normal", rate: 1, pitch: 1)
    /// Every combination of TV version and soundtrack version, `normal` first.
    static let all: [SpeedVariant] = [
        normal,
        SpeedVariant(name: "TV faster, same pitch", rate: PAL_SPEEDUP, pitch: 1),
        SpeedVariant(name: "TV faster, TV pitch higher", rate: PAL_SPEEDUP, pitch: 1 / PAL_SPEEDUP),
        SpeedVariant(name: "same speed, soundtrack pitch higher", rate: 1, pitch: PAL_SPEEDUP),
        SpeedVariant(name: "same speed, TV pitch higher", rate: 1, pitch: 1 / PAL_SPEEDUP),
        SpeedVariant(name: "soundtrack faster, soundtrack pitch higher", rate: 1 / PAL_SPEEDUP, pitch: PAL_SPEEDUP),
        SpeedVariant(name: "soundtrack faster, same pitch", rate: 1 / PAL_SPEEDUP, pitch: 1),
    ]
    static func named(_ n: String?) -> SpeedVariant { all.first { $0.name == n } ?? normal }
}

/// Streaming converter: resampling changes the pitch (and the length with it), then overlapping pieces
/// (WSOLA) set the length without changing the pitch. Output sample n is input time n / rate.
final class SpeedWarp {
    static let window = 1024, hop = 512, search = 256       // samples at 16 kHz: 64 ms pieces, moved up to 16 ms
    let variant: SpeedVariant
    private let stretch: Double
    private(set) var consumed = 0, produced = 0
    // Resampler
    private var inBuf: [Float] = [], inStart = 0, nextOut = 0
    // WSOLA
    private var mid: [Float] = [], midStart = 0
    private var piece = 0, lastPos: Int?
    private var overlap = [Float](repeating: 0, count: SpeedWarp.hop)
    private let win: [Float] = (0..<SpeedWarp.window).map { 0.5 - 0.5 * cos(2 * .pi * Float($0) / Float(SpeedWarp.window)) }

    init(_ v: SpeedVariant) {
        variant = v
        let s = v.rate * v.pitch
        stretch = abs(s - 1) < 1e-6 ? 1 : s
    }

    /// Real seconds of input not yet in the output.
    var delay: Double { (Double(consumed) - Double(produced) / variant.rate) / SR }

    func process(_ x: [Float]) -> [Float] {
        consumed += x.count
        let r = variant.pitch == 1 ? x : resample(x)
        let out = stretch == 1 ? r : overlapAdd(r)
        produced += out.count
        return out
    }

    /// Cubic interpolation, stepping `pitch` input samples per output sample.
    private func resample(_ x: [Float]) -> [Float] {
        inBuf += x
        var out: [Float] = []; out.reserveCapacity(Int(Double(x.count) / variant.pitch) + 2)
        while true {
            let p = Double(nextOut) * variant.pitch
            let i = Int(p), k = i - inStart
            guard k + 2 < inBuf.count else { break }
            let f = Float(p - Double(i))
            let a = k > 0 ? inBuf[k - 1] : inBuf[k], b = inBuf[k], c = inBuf[k + 1], d = inBuf[k + 2]
            out.append(b + 0.5 * f * (c - a + f * (2 * a - 5 * b + 4 * c - d + f * (3 * (b - c) + d - a))))
            nextOut += 1
        }
        let drop = min(inBuf.count, Int(Double(nextOut) * variant.pitch) - inStart - 1)
        if drop > 0 { inBuf.removeFirst(drop); inStart += drop }
        return out
    }

    private func overlapAdd(_ x: [Float]) -> [Float] {
        let W = Self.window, H = Self.hop, S = Self.search
        mid += x
        var out: [Float] = []
        while true {
            let nominal = Int((Double(piece * H) / stretch).rounded())
            // Needs the widest search and the last piece's natural continuation.
            guard max(nominal + S, (lastPos ?? 0) + H) + W <= midStart + mid.count else { break }
            var pos = nominal
            if let last = lastPos {
                // The piece near the nominal place that best carries on from the last one.
                let lo = max(midStart, nominal - S), n = nominal + S - lo + 1
                var corr = [Float](repeating: 0, count: n)
                mid.withUnsafeBufferPointer { m in
                    vDSP_conv(m.baseAddress! + (lo - midStart), 1, m.baseAddress! + (last + H - midStart), 1, &corr, 1, vDSP_Length(n), vDSP_Length(H))
                }
                var v: Float = 0, i: vDSP_Length = 0
                vDSP_maxvi(corr, 1, &v, &i, vDSP_Length(n))
                if v > 0 { pos = lo + Int(i) }
            }
            let a = pos - midStart
            for k in 0..<H { out.append(overlap[k] + mid[a + k] * win[k]) }
            for k in 0..<H { overlap[k] = mid[a + H + k] * win[H + k] }
            lastPos = pos; piece += 1
        }
        let next = Int(Double(piece * H) / stretch) - S - 1
        let drop = min(next, (lastPos ?? 0) + H) - midStart
        if drop > 0 { mid.removeFirst(min(drop, mid.count)); midStart += drop }
        return out
    }
}
