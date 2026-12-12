// Narration clips and cleaning them with Apple's voice isolation. Shared by the phone app (the Sync
// tab prepares and plays them) and the Mac CLI (`adlab isolate`, to listen to and check the result).
//
// The narration clips are cut from the AD mix, so they carry the programme underneath the describer
// (music, effects, ducked dialogue). Apple's AUSoundIsolation audio unit (iOS 16 / macOS 13; the
// high-quality model from iOS 18 / macOS 15) keeps voices and removes everything else. It keeps all
// voices, so a character talking under the describer stays, but that is rare and between clips we
// play nothing anyway.
//
// The cleaned file has the AD track's timeline and length, silent outside the clips, so playback
// positions are the same as in the AD track. Apple Lossless keeps the silence nearly free.
import Accelerate
import AVFoundation
import AudioToolbox
import Foundation

struct NarrationClip: Equatable, Codable {
    let episode: String
    let start: Double, end: Double      // AD-track seconds
}

/// How far a played line carries on past the transcriber's end of its last word (see loadNarration's
/// `tail`): up to NARRATION_TAIL s, at least NARRATION_MIN_TAIL s (the old fixed end padding).
let NARRATION_TAIL = 0.6, NARRATION_MIN_TAIL = 0.25

/// Join narration phrases into clips: merge gaps under `gap` s, pad the start a little. The end is
/// already padded: intervals come from loadNarration(..., tail: NARRATION_TAIL).
func narrationClips(episode: String, intervals: [(start: Double, end: Double)],
                    gap: Double = 0.6, padStart: Double = 0.12, padEnd: Double = 0) -> [NarrationClip] {
    var out: [NarrationClip] = []
    for iv in intervals.sorted(by: { $0.start < $1.start }) {
        let a = max(0, iv.start - padStart), b = iv.end + padEnd
        if let last = out.last, a - last.end < gap {
            out[out.count - 1] = NarrationClip(episode: episode, start: last.start, end: max(last.end, b))
        } else {
            out.append(NarrationClip(episode: episode, start: a, end: b))
        }
    }
    return out
}

enum IsolationError: Error { case unavailable, render(String) }

/// Write a voice-isolated copy of `clips` from `source` (an AD mix) to `dest`: same sample rate and
/// length as the source, mono, Apple Lossless, silent outside the clips (20 ms fade in, `fadeOut` s out:
/// a line's last sound is a soft tail, and a 20 ms cut there sounded harsh).
/// Each clip is processed with `preRoll` s of audio before it so the model has settled.
func isolateNarration(source: URL, clips: [NarrationClip], to dest: URL, preRoll: Double = 1.0, fadeOut: Double = 0.08) throws {
    let file = try AVAudioFile(forReading: source)
    let sr = file.processingFormat.sampleRate
    let mono = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
    let engine = AVAudioEngine(), player = AVAudioPlayerNode()
    let desc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
                                         componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    let fx = AVAudioUnitEffect(audioComponentDescription: desc)
    engine.attach(player); engine.attach(fx)
    engine.connect(player, to: fx, format: mono)
    engine.connect(fx, to: engine.mainMixerNode, format: mono)
    guard AudioUnitSetParameter(fx.audioUnit, AudioUnitParameterID(kAUSoundIsolationParam_SoundToIsolate), kAudioUnitScope_Global, 0,
                                Float(kAUSoundIsolationSoundType_HighQualityVoice), 0) == noErr,
          AudioUnitSetParameter(fx.audioUnit, AudioUnitParameterID(kAUSoundIsolationParam_WetDryMixPercent), kAudioUnitScope_Global, 0, 100, 0) == noErr
    else { throw IsolationError.unavailable }
    let block: AVAudioFrameCount = 4096
    try engine.enableManualRenderingMode(.offline, format: mono, maximumFrameCount: block)
    try engine.start()
    player.play()
    defer { engine.stop() }
    // Total delay through the unit: its reported latency plus one render block (measured on the Mac:
    // the output lags by exactly the block size on top of `latency`, for blocks of 1024 to 4096).
    let latency = AVAudioFramePosition((fx.auAudioUnit.latency * sr).rounded()) + AVAudioFramePosition(block)

    try? FileManager.default.removeItem(at: dest)
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: sr,
                                   AVNumberOfChannelsKey: 1, AVEncoderBitDepthHintKey: 16]
    let out = try AVAudioFile(forWriting: dest, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let silence = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 1 << 15)!
    var written: AVAudioFramePosition = 0
    func writeSilence(until end: AVAudioFramePosition) throws {
        while written < end {
            let n = AVAudioFrameCount(min(AVAudioFramePosition(silence.frameCapacity), end - written))
            silence.frameLength = n
            memset(silence.floatChannelData![0], 0, Int(n) * 4)
            try out.write(from: silence); written += AVAudioFramePosition(n)
        }
    }
    let rendered = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: block)!
    let fade = Int(0.02 * sr), fadeOutLen = max(1, Int(fadeOut * sr))
    // Warm the unit up on silence first: its first few clips otherwise came out a block early.
    let warm = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: block * 12)!
    warm.frameLength = warm.frameCapacity
    memset(warm.floatChannelData![0], 0, Int(warm.frameLength) * 4)
    player.scheduleBuffer(warm, at: nil)
    for _ in 0..<12 { _ = try engine.renderOffline(block, to: rendered) }

    for c in clips.sorted(by: { $0.start < $1.start }) {
        let a = max(written, AVAudioFramePosition(c.start * sr))        // clips never overlap what's written
        let b = min(file.length, AVAudioFramePosition(c.end * sr))
        guard b > a else { continue }
        let from = max(0, a - AVAudioFramePosition(preRoll * sr))
        let n = AVAudioFrameCount(b - from)
        // Read and downmix to mono.
        file.framePosition = from
        let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: n)!
        try file.read(into: src, frameCount: n)
        let m = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: n)!
        m.frameLength = src.frameLength
        let chans = Int(file.processingFormat.channelCount), len = Int(src.frameLength)
        let dst = m.floatChannelData![0]
        for i in 0..<len {
            var s: Float = 0
            for ch in 0..<chans { s += src.floatChannelData![ch][i] }
            dst[i] = s / Float(chans)
        }
        // Start each clip from a clean unit: it works in whole blocks, so a clip that ended part-way
        // through one left the next clip's audio a block (85 ms at 48 kHz) early, at random.
        fx.reset()
        player.scheduleBuffer(m, at: nil)
        // Render the clip plus the unit's delay, in whole blocks, then drop the delay and the pre-roll.
        // (One block more than needed: the delay is checked below and may be a block longer.)
        var got = [Float](); got.reserveCapacity(len + Int(latency) + 2 * Int(block))
        var remaining = (len + Int(latency) + 2 * Int(block) - 1) / Int(block) * Int(block)
        while remaining > 0 {
            let k = AVAudioFrameCount(min(Int(block), remaining))
            let st = try engine.renderOffline(k, to: rendered)
            guard st == .success else { throw IsolationError.render("render status \(st.rawValue)") }
            got.append(contentsOf: UnsafeBufferPointer(start: rendered.floatChannelData![0], count: Int(rendered.frameLength)))
            remaining -= Int(rendered.frameLength)
        }
        // The delay is the unit's latency plus one block, but now and then (credits over music on Rings
        // E08) a block more or less: take whichever of the three lines up best with what went in.
        let keep = Int(b - a), lead = Int(a - from)
        var skip = Int(latency) + lead, bestDot = -Float.infinity
        for d in [Int(latency) - Int(block), Int(latency), Int(latency) + Int(block)] where d >= 0 && got.count >= d + lead + keep {
            var dot: Float = 0
            got.withUnsafeBufferPointer { g in vDSP_dotpr(g.baseAddress! + d + lead, 1, dst + lead, 1, &dot, vDSP_Length(keep)) }
            if dot > bestDot { bestDot = dot; skip = d + lead }
        }
        guard got.count >= skip + keep else { continue }
        try writeSilence(until: a)
        let clip = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(keep))!
        clip.frameLength = AVAudioFrameCount(keep)
        let p = clip.floatChannelData![0]
        for i in 0..<keep {
            let g = Float(min(1, Double(i) / Double(fade), Double(keep - 1 - i) / Double(fadeOutLen)))
            p[i] = got[skip + i] * g
        }
        try out.write(from: clip); written += AVAudioFramePosition(keep)
    }
    try writeSilence(until: file.length)
}
