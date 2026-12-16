// Landmark fingerprinting in Swift + Accelerate, mirroring tools/fingerprint.py.
// Shared by the Mac CLI (apps/ios/MacCLI) and the iPhone test app.

import AVFoundation
import Accelerate
import Foundation

let SR = 16000.0
let NFFT = 1024, HOP = 256
let BIN_LO = 4, BIN_HI = 384          // ~60 Hz - 6 kHz
let PEAK_T = 11, PEAK_F = 11, THRESH: Float = 0.5
let FAN = 10, DT_MIN = 2, DT_MAX = 64, DF_MAX = 80


/// Decode any AVFoundation-readable file to 16 kHz mono Float.
func decode(_ url: URL) throws -> [Float] {
    var samples = [Float]()
    try decodeChunks(url, reserve: { samples.reserveCapacity($0) }) { samples.append(contentsOf: $0) }
    return samples
}

/// Decode to 16 kHz mono Float, handing over the samples a piece at a time (`reserve` first gets the
/// expected count), so a long file needn't be held in memory.
func decodeChunks(_ url: URL, reserve: (Int) -> Void = { _ in }, _ body: (UnsafeBufferPointer<Float>) throws -> Void) throws {
    let file = try AVAudioFile(forReading: url)
    let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SR, channels: 1, interleaved: false)!
    let conv = AVAudioConverter(from: file.processingFormat, to: out)!
    let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1 << 16)!
    reserve(Int(Double(file.length) * SR / file.processingFormat.sampleRate) + 1024)
    var done = false
    while !done {
        let outBuf = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: 1 << 16)!
        var err: NSError?
        let status = conv.convert(to: outBuf, error: &err) { _, st in
            do {
                try file.read(into: inBuf)
                if inBuf.frameLength == 0 { st.pointee = .endOfStream; return nil }
                st.pointee = .haveData; return inBuf
            } catch { st.pointee = .endOfStream; return nil }
        }
        if let p = outBuf.floatChannelData?[0], outBuf.frameLength > 0 {
            try body(UnsafeBufferPointer(start: p, count: Int(outBuf.frameLength)))
        }
        if status == .endOfStream || status == .error { done = true }
    }
}

/// Log-magnitude spectrogram, bins BIN_LO..<BIN_HI, laid out [frame][bin].
func spectrogram(_ x: [Float]) -> (S: [Float], frames: Int, bins: Int) {
    let bins = BIN_HI - BIN_LO
    let frames = max(0, (x.count - NFFT) / HOP + 1)
    let fft = vDSP.FFT(log2n: vDSP_Length(10), radix: .radix2, ofType: DSPSplitComplex.self)!
    let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: NFFT, isHalfWindow: false)
    var S = [Float](repeating: 0, count: frames * bins)
    var frame = [Float](repeating: 0, count: NFFT)
    var re = [Float](repeating: 0, count: NFFT / 2), im = [Float](repeating: 0, count: NFFT / 2)
    var mag = [Float](repeating: 0, count: NFFT / 2)
    x.withUnsafeBufferPointer { xp in
        for f in 0..<frames {
            vDSP.multiply(UnsafeBufferPointer(rebasing: xp[(f * HOP)..<(f * HOP + NFFT)]), window, result: &frame)
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var sc = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    frame.withUnsafeBufferPointer { fp in
                        fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: NFFT / 2) {
                            vDSP_ctoz($0, 2, &sc, 1, vDSP_Length(NFFT / 2))
                        }
                    }
                    fft.forward(input: sc, output: &sc)
                    vDSP.squareMagnitudes(sc, result: &mag)
                }
            }
            for b in 0..<bins { S[f * bins + b] = 0.5 * logf(mag[BIN_LO + b] + 1e-12) }
        }
    }
    // Flatten fixed EQ: subtract each bin's median over time (sampled every 8th frame).
    for b in 0..<bins {
        var col = stride(from: 0, to: frames, by: 8).map { S[$0 * bins + b] }
        col.sort()
        let med = col.isEmpty ? 0 : col[col.count / 2]
        for f in 0..<frames { S[f * bins + b] -= med }
    }
    return (S, frames, bins)
}

/// Peaks: points equal to the max of their PEAK_T x PEAK_F neighbourhood (separable max filter).
func peaks(_ S: [Float], _ frames: Int, _ bins: Int) -> [(t: Int32, f: Int16)] {
    var A = [Float](repeating: 0, count: S.count)
    let ht = PEAK_T / 2, hf = PEAK_F / 2
    for f in 0..<frames {                       // max over frequency
        for b in 0..<bins {
            var m = -Float.infinity
            for k in max(0, b - hf)...min(bins - 1, b + hf) { m = max(m, S[f * bins + k]) }
            A[f * bins + b] = m
        }
    }
    var out = [(t: Int32, f: Int16)]()
    for f in 0..<frames {                       // max over time, then test
        for b in 0..<bins {
            let v = S[f * bins + b]
            if v <= THRESH || v < A[f * bins + b] { continue }
            var m = -Float.infinity
            for k in max(0, f - ht)...min(frames - 1, f + ht) { m = max(m, A[k * bins + b]) }
            if v >= m { out.append((Int32(f), Int16(b))) }
        }
    }
    return out
}

func hashes(_ p: [(t: Int32, f: Int16)]) -> [(hash: UInt32, t: Int32)] {
    var out = [(hash: UInt32, t: Int32)]()
    out.reserveCapacity(p.count * FAN)
    for i in 0..<p.count {
        var n = 0, j = i + 1
        while j < p.count && n < FAN {
            let dt = Int(p[j].t - p[i].t)
            if dt > DT_MAX { break }
            if dt >= DT_MIN && abs(Int(p[j].f) - Int(p[i].f)) <= DF_MAX {
                out.append((UInt32(p[i].f) << 16 | UInt32(p[j].f) << 7 | UInt32(dt), p[i].t)); n += 1
            }
            j += 1
        }
    }
    return out
}


struct FingerprintTiming: Codable {
    let file: String
    let audioSeconds: Double
    let fingerprints: Int
    let decode: Double, spectrogram: Double, peaks: Double, pairs: Double
    var total: Double { decode + spectrogram + peaks + pairs }
}

/// Fingerprint one file, timing each stage. Returns the hashes and the timing.
func fingerprintFile(_ url: URL) throws -> ([(hash: UInt32, t: Int32)], FingerprintTiming) {
    let clock = { Date().timeIntervalSince1970 }
    let t0 = clock()
    let x = try decode(url)
    let t1 = clock(); let (S, frames, bins) = spectrogram(x)
    let t2 = clock(); let p = peaks(S, frames, bins)
    let t3 = clock(); let h = hashes(p)
    let t4 = clock()
    return (h, FingerprintTiming(file: url.lastPathComponent, audioSeconds: Double(x.count) / SR,
                                 fingerprints: h.count, decode: t1 - t0, spectrogram: t2 - t1,
                                 peaks: t3 - t2, pairs: t4 - t3))
}
