// Narration playback: play the describer's lines, cut from the AD track, through the headphones
// at the moment the TV reaches them. Driven by the sync engine's estimates (SyncController).
//
// Timing: the engine says "the TV is at reference time R at wall time W" (as heard at the phone's
// mic). A clip starting at reference time C should be heard at W + (C - R). It is scheduled on the
// audio engine's clock that much ahead, minus the output path delay (AVAudioSession.outputLatency,
// which includes Bluetooth), plus the user's timing adjustment.
import AVFoundation
import Foundation

// NarrationClip and narrationClips(...) are in Shared/Narration.swift.

@MainActor
final class NarrationPlayer {
    private let engine: AVAudioEngine
    private let node = AVAudioPlayerNode()
    private var files: [String: AVAudioFile] = [:]
    private var clips: [String: [NarrationClip]] = [:]
    /// Places a clip may start from: its own start and the start of every sentence inside it, so a
    /// long clip (several sentences close together) can be joined at the next sentence.
    private var entries: [String: [(point: Double, clip: NarrationClip)]] = [:]
    private(set) var current: NarrationClip?
    private var currentToken = 0
    /// Extra delay the user can add (positive = later), seconds.
    var adjustment: Double = 0
    /// Soundtrack seconds per real second (not 1 when the TV's version runs at another speed). Lines
    /// start at the right moment but are spoken at their own speed.
    var rate: Double = 1
    var onPlay: ((NarrationClip, Double) -> Void)?     // clip, wall time it should be heard

    init(engine: AVAudioEngine, episodeFiles: [URL], narration: [String: [(start: Double, end: Double)]]) {
        self.engine = engine
        for url in episodeFiles {
            let ep = url.deletingPathExtension().lastPathComponent
            files[ep] = try? AVAudioFile(forReading: url)
            clips[ep] = narrationClips(episode: ep, intervals: narration[ep] ?? [])
            var e: [(point: Double, clip: NarrationClip)] = []
            for c in clips[ep] ?? [] {
                let inside = (narration[ep] ?? []).map { max(c.start, $0.start - 0.12) }.filter { $0 > c.start + 0.05 && $0 < c.end }
                for p in [c.start] + inside.sorted() { e.append((p, c)) }
            }
            entries[ep] = e
        }
        engine.attach(node)
        // One node, one format: the cleaned files are mono. Drop any file in another format (an AD
        // track used as a fallback) rather than fail when it's scheduled.
        let fmt = files.values.map(\.processingFormat).first { $0.channelCount == 1 } ?? files.values.first?.processingFormat
        if let fmt { files = files.filter { $0.value.processingFormat == fmt } }
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
    }

    var clipCount: Int { clips.values.reduce(0) { $0 + $1.count } }

    func start() { if !node.isPlaying { node.play() } }

    /// Stop because the estimate moved or the programme was lost: remember the clip to pick it up again.
    private func cut() {
        if let c = current { interrupted = c }
        stop()
    }

    /// Remove from the audio engine (switching to another title).
    func detach() {
        stop(); node.stop()
        engine.detach(node)
    }

    /// Stop the current clip with a short fade.
    func stop() {
        guard current != nil else { return }
        current = nil; currentToken += 1
        let n = node
        n.volume = 0.0
        n.stop()
        n.volume = 1.0
        if engine.isRunning { n.play() }
    }

    /// The clip that was cut off (by a move or loss of the programme), so it can be picked up again.
    private var interrupted: NarrationClip?
    /// Clips already played (by episode and start), so a clip is never started twice: a short clip
    /// used to restart from the middle when its "finished" call came before it had been heard.
    private var played: Set<String> = []
    private var lastRefNow: Double?
    /// Where the playing clip expects the TV to be: reference time `ref` at wall time `wall`.
    private var playingTimeline: (ref: Double, wall: Double)?

    /// Called every ~100 ms with the latest estimate: TV at reference `ref` (episode `ep`) at wall
    /// time `wall`, and whether the engine is confident. `ref` is nil once the engine has lost the
    /// programme.
    ///
    /// A line that is playing carries on through a moment of doubt (the describer talking over quiet
    /// programme often makes a check fail) as long as the estimate hasn't moved: it stops only if the
    /// programme is lost, the episode changes, or the estimate jumps. New lines start only when the
    /// engine is confident. A line that was cut off is picked up again, mid-line, when it can be.
    func update(episode ep: String?, ref: Double?, wall: Double, confident: Bool) {
        guard let ep, let ref, let file = files[ep] else { cut(); return }
        let now = Date().timeIntervalSince1970
        let refNow = ref + (now - wall) * rate
        // Moved back (re-sync, rewind): lines from there on may play again.
        if let last = lastRefNow, refNow < last - 2 { played.removeAll() }
        lastRefNow = refNow
        if let c = current {
            let expected = playingTimeline.map { $0.ref + (now - $0.wall) * rate } ?? refNow
            if c.episode != ep || abs(refNow - expected) > 0.25 || refNow > c.end + 0.5 + max(0, rate - 1) * (c.end - c.start) { cut() } else { return }
        }
        guard confident else { return }
        // What to play: the clip that was cut off (from where we are now), else the next clip or
        // sentence starting within the coming 0.4 s (or begun less than 1 s ago), not played yet.
        let c: NarrationClip, from: Double
        if let cut = interrupted, cut.episode == ep, cut.end > refNow + 0.3, refNow > cut.start - 0.4 {
            c = cut; from = cut.start
        } else if let e = entries[ep]?.first(where: { $0.clip.end > $0.point + 0.3 && $0.point - refNow < 0.4
                    && refNow - $0.point < 1.0 && !played.contains("\(ep)@\($0.point)") }) {
            c = e.clip; from = e.point
        } else { return }
        let session = AVAudioSession.sharedInstance()
        let outDelay = session.outputLatency + session.ioBufferDuration
        let sr = file.processingFormat.sampleRate
        var startRef = from, lead = (from - refNow) / rate                // seconds until it should be heard
        if lead < 0 { startRef = refNow; lead = 0 }               // joined late: start mid-clip, now
        let hearAt = now + lead + adjustment
        let playAt = hearAt - outDelay
        let delayTicks = AVAudioTime.hostTime(forSeconds: max(0, playAt - Date().timeIntervalSince1970))
        let when = AVAudioTime(hostTime: mach_absolute_time() + delayTicks)
        let first = AVAudioFramePosition(startRef * sr), count = AVAudioFrameCount(max(0, (c.end - startRef) * sr))
        guard count > 0, first < file.length else { return }
        currentToken += 1
        let token = currentToken
        current = c; interrupted = nil
        // Everything from here to the clip's end is now covered: never start those again.
        for e in entries[ep] ?? [] where e.clip == c && e.point >= from - 0.01 { played.insert("\(ep)@\(e.point)") }
        playingTimeline = (startRef, hearAt - adjustment)
        start()
        // .dataPlayedBack: called when the clip has actually been heard, not just handed over.
        node.scheduleSegment(file, startingFrame: first, frameCount: count, at: when, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in if self?.currentToken == token { self?.current = nil } }
        }
        onPlay?(NarrationClip(episode: c.episode, start: startRef, end: c.end), hearAt)   // log where playback really starts
    }
}
