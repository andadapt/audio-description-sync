// Watch tab: listen to the TV through the microphone, find the episode and position, keep following
// it, and play the narration in time (NarrationPlayer). Every estimate and every narration clip is
// logged to Documents/sync_log.json for the Mac-as-TV test rig (tools/tv_session.py, tools/sync_report.py).
import AVFoundation
import SwiftUI

@MainActor @Observable
final class SyncController {
    enum Phase: Equatable { case idle, preparing, listening, failed(String) }
    private(set) var phase: Phase = .idle
    private(set) var status = "Not listening."
    private(set) var episode: String?
    private(set) var position: Double?
    private(set) var confident = false
    private(set) var eventCount = 0
    private(set) var narrationEpisodes = 0
    private(set) var clipCount = 0
    private(set) var playing: String?
    private(set) var isPaused = false
    var playNarration = UserDefaults.standard.object(forKey: "sync.playNarration") as? Bool ?? true {
        didSet { UserDefaults.standard.set(playNarration, forKey: "sync.playNarration"); if !playNarration { player?.stop() } }
    }
    var adjustmentMs = UserDefaults.standard.integer(forKey: "sync.adjustMs") {
        didSet { UserDefaults.standard.set(adjustmentMs, forKey: "sync.adjustMs"); player?.adjustment = Double(adjustmentMs) / 1000 }
    }
    /// Watch tab switch "Auto-detect adverts": on, the engine notices an advert break (busy sound that
    /// matches nothing), stops the narration and finds its place when the programme comes back.
    /// Off: the viewer pauses and re-syncs (the behaviour before 2026-12-06).
    var autoAdverts = UserDefaults.standard.bool(forKey: "sync.autoAdverts") {
        didSet {
            UserDefaults.standard.set(autoAdverts, forKey: "sync.autoAdverts")
            if let engine { let on = autoAdverts; work.async { engine.detectAdverts = on } }
        }
    }
    /// Watch tab switch "Match the TV's speed": on, the engine works out whether the TV's version runs at
    /// another speed or pitch than the soundtrack (SpeedMatch.swift) and allows for it. On unless the viewer turns it off. Off: as heard.
    var matchSpeed = UserDefaults.standard.object(forKey: "sync.matchSpeed") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(matchSpeed, forKey: "sync.matchSpeed")
            guard matchSpeed != oldValue else { return }
            if !matchSpeed { speedName = SpeedVariant.normal.name }
            if let engine { let on = matchSpeed; work.async { engine.matchSpeed = on } }
        }
    }
    /// The speed difference in use (SpeedVariant.name); remembered per title.
    private(set) var speedName = SpeedVariant.normal.name
    private var speedKey: String { "sync.speed.\(titleID)" }
    private var inAdvertBreak = false
    private var player: NarrationPlayer?
    private var anchor: (episode: String, ref: Double, wall: Double, confident: Bool, rate: Double)?
    private var plays: [SyncEvent] = []
    private var playTimer: Timer?

    private var catalog: FingerprintCatalog?
    private var engine: SyncEngine?
    private let audioEngine = AVAudioEngine()
    private let work = DispatchQueue(label: "sync.engine")
    private var converter: AVAudioConverter?
    // Diagnostics, saved to Documents/sync_diag.json: is sound arriving from the mic at all?
    @ObservationIgnored private var lastWallAtEnd: Double?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// The headphones went away: narration waits (it would otherwise come out of the loudspeaker).
    private(set) var headphonesGone = false
    @ObservationIgnored private var micBuffers = 0
    @ObservationIgnored private var samplesFed = 0
    @ObservationIgnored private var convertErrors = 0
    @ObservationIgnored private var startedAt = Date.distantPast
    @ObservationIgnored private var warnedNoSound = false
    @ObservationIgnored private var tapFormat = ""
    @ObservationIgnored private var lastError = ""
    /// What the mic heard (16 kHz mono), for replaying real rooms on the Mac (`adlab synctest`).
    let micURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sync_mic.wav")
    private var micFile: AVAudioFile?
    let diagURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sync_diag.json")
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SR, channels: 1, interleaved: false)!
    private var lastAnnounced: String?
    private var heardBeeps = false
    private var saveTimer: Timer?
    let logURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sync_log.json")

    /// What we're watching (set by the Library tab via `use(...)`).
    private(set) var titleName = ""
    private(set) var episodeFiles: [URL] = []
    private var narrationDirs: [URL] = []
    private(set) var show = ""          // cache key
    private(set) var titleID = ""

    /// Switch to a title. Fingerprints and cleaned narration are per title, so a change drops them.
    /// Episode names for the picker ("E02" -> "Episode 2: The Woman in the Hat").
    private(set) var episodeNames: [String: String] = [:]
    /// Which episode is on: nil = the whole season (the app works it out). Remembered per title.
    var chosenEpisode: String? {
        didSet {
            UserDefaults.standard.set(chosenEpisode, forKey: "sync.episode.\(titleID)")
            // Listening to one episode and another (or "not sure") is chosen: load what that needs.
            if phase == .listening, sessionFiles != wantedFiles {
                stop(quietly: true)
                Task { await start() }
                return
            }
            applyEpisodeChoice()
            if phase == .listening, let engine {
                anchor = nil; player?.stop()
                work.async { engine.resync(nearLast: false) }
                status = chosenEpisode == nil ? "Finding the programme…" : "Finding \(episodeNames[chosenEpisode!] ?? chosenEpisode!)…"
                announce(status)
            }
        }
    }
    private func applyEpisodeChoice() {
        guard let engine, let catalog else { return }
        let i = chosenEpisode.flatMap { catalog.names.firstIndex(of: $0) }
        work.async { engine.onlyEpisode = i }
    }

    /// The episodes the loaded fingerprints and narration cover: the chosen episode alone, or the
    /// whole title when the viewer isn't sure which is on.
    private var sessionFiles: [URL] = []
    private var wantedFiles: [URL] {
        if let ep = chosenEpisode, let f = episodeFiles.first(where: { $0.deletingPathExtension().lastPathComponent == ep }) { return [f] }
        return episodeFiles
    }

    func use(id: String, name: String, files: [URL], narrationDirs: [URL], cacheKey: String, episodeNames: [String: String] = [:]) {
        self.episodeNames = episodeNames
        guard id != titleID || files != episodeFiles else { return }
        if phase == .listening { stop() }
        titleID = id; titleName = name; episodeFiles = files; self.narrationDirs = narrationDirs; show = cacheKey
        let saved = UserDefaults.standard.string(forKey: "sync.episode.\(id)")
        chosenEpisode = files.contains { $0.deletingPathExtension().lastPathComponent == saved } ? saved : nil
        catalog = nil; sessionFiles = []
        if let p = player { p.detach(); player = nil }
        narrationEpisodes = 0; clipCount = 0; cleanedEpisodes = 0
    }
    /// The title was deleted from the Library: stop and forget it.
    func forget() {
        if phase == .listening { stop() }
        titleID = ""; titleName = ""; episodeFiles = []; narrationDirs = []; show = ""; episodeNames = [:]
        catalog = nil; sessionFiles = []
        if let p = player { p.detach(); player = nil }
        narrationEpisodes = 0; clipCount = 0; cleanedEpisodes = 0
    }
    private let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    private(set) var cleanedEpisodes = 0

    /// Voice-isolated narration for each episode (Shared/Narration.swift), made once and kept in
    /// Caches; remade when an episode's clips change. Falls back to the AD track if isolation fails.
    private func cleanNarration(_ byEp: [String: [(start: Double, end: Double)]]) async -> [URL] {
        var out: [URL] = []
        var announced = false
        cleanedEpisodes = 0
        for (n, src) in sessionFiles.enumerated() {
            let iv = byEp[src.deletingPathExtension().lastPathComponent] ?? []
            if WatchPrep.cleaned(src, intervals: iv, key: show) == nil {
                // Normally done when the title was prepared in the Library; make anything missing.
                status = "Cleaning up the narration, episode \(n + 1) of \(sessionFiles.count). This happens once."
                if !announced { announce(status); announced = true }
            }
            if let f = await WatchPrep.clean(src, intervals: iv, key: show) { out.append(f); cleanedEpisodes += 1 } else { out.append(src) }
        }
        return out
    }

    func start() async {
        guard phase == .idle || { if case .failed = phase { return true }; return false }() else { return }
        phase = .preparing      // before any wait, so a second start (say, from an episode switch) stops here
        guard await AVAudioApplication.requestRecordPermission() else {
            fail("AD Sync can't use the microphone. Turn it on in Settings, Privacy and Security, Microphone.")
            return
        }
        guard !episodeFiles.isEmpty else { fail("Add a show or movie in the Library tab first. When it says ready, come back here."); return }
        // Only what's needed: the chosen episode, or every episode when the viewer isn't sure.
        let files = wantedFiles
        if files != sessionFiles {
            catalog = nil
            if let p = player { p.detach(); player = nil }
            sessionFiles = files
        }
        if catalog == nil {
            let what = files.count == 1 && episodeFiles.count > 1 ? "the episode's" : "the season's"
            status = "Loading \(what) fingerprints…"
            do {
                let dir = WatchPrep.fingerprintDir(show)
                let saved = FingerprintCatalog.isSaved(files: files, dir: dir)
                if !saved { status = "Preparing \(what) fingerprints. This happens once."; announce(status) }
                catalog = try await FingerprintCatalog.loadOrBuild(files: files, dir: dir).catalog
            } catch { sessionFiles = []; fail("The episodes couldn't be prepared."); return }
        }
        guard let catalog else { return }
        let engine = SyncEngine(catalog: catalog)
        engine.settleSeconds = SETTLE_S     // find it, then go with the show; the viewer pauses or re-syncs
        engine.detectAdverts = autoAdverts
        engine.matchSpeed = matchSpeed
        let speed = matchSpeed ? SpeedVariant.named(UserDefaults.standard.string(forKey: speedKey)) : .normal
        engine.startVariant(speed); speedName = speed.name
        engine.onlyEpisode = chosenEpisode.flatMap { catalog.names.firstIndex(of: $0) }
        // Where the describer talks (from the phone's own pipeline runs, else the bundled copies), so
        // tracking can coast through narration the TV doesn't have.
        // Prefer the bundled Mac results (make narration), then the phone's own pipeline runs.
        engine.narration = loadNarration(names: catalog.names, dirs: narrationDirs)
        narrationEpisodes = engine.narration.filter { !$0.isEmpty }.count
        if player == nil {
            // Played lines carry on past the last word's end (the engine's map uses the plain ends).
            let played = loadNarration(names: catalog.names, dirs: narrationDirs, tail: NARRATION_TAIL)
            var byEp: [String: [(start: Double, end: Double)]] = [:]
            for (i, n) in catalog.names.enumerated() { byEp[n] = played[i] }
            let files = await cleanNarration(byEp)
            player = NarrationPlayer(engine: audioEngine, episodeFiles: files, narration: byEp)
            player?.onPlay = { [weak self] clip, hearAt in self?.logPlay(clip, hearAt) }
        }
        player?.adjustment = Double(adjustmentMs) / 1000
        clipCount = player?.clipCount ?? 0
        engine.onEvent = { [weak self] e in Task { @MainActor in self?.handle(e) } }
        self.engine = engine
        do {
            let session = AVAudioSession.sharedInstance()
            // Measurement mode turns off voice processing (noise suppression, gain control).
            // A2DP keeps AirPods in high-quality playback; the mic stays the phone's own.
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
            try session.setActive(true)
            if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) { try? session.setPreferredInput(mic) }
            if audioEngine.isRunning { audioEngine.stop() }
            let input = audioEngine.inputNode
            input.removeTap(onBus: 0)
            // Tap in the input's own format; the converter is made from the first buffer's format
            // (and remade if it changes, e.g. when the route changes).
            converter = nil
            let fmt = input.outputFormat(forBus: 0)
            tapFormat = "\(fmt)"
            input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buf, when in
                self?.process(buf, when)
            }
            try audioEngine.start()
        } catch {
            lastError = "\(error)"
            fail("The microphone couldn't start."); saveDiag(); return
        }
        watchAudioSession()
        headphonesGone = !Self.headphonesConnected()
        micBuffers = 0; samplesFed = 0; convertErrors = 0; startedAt = Date(); warnedNoSound = false; lastWallAtEnd = nil
        archiveLastSession()
        try? FileManager.default.removeItem(at: micURL)
        // Test recordings only with Settings > Developer tools on.
        if Developer.enabled, UserDefaults.standard.object(forKey: "sync.saveMic") as? Bool ?? true {
          micFile = try? AVAudioFile(forWriting: micURL, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: SR,
                                                                  AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                                                  AVLinearPCMIsFloatKey: false],
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        try? FileManager.default.removeItem(at: logURL)
        let info: [String: Any] = ["started": Date().timeIntervalSince1970, "title": titleName, "titleID": titleID,
                                   "episode": chosenEpisode ?? "season", "adverts": autoAdverts, "matchSpeed": matchSpeed]
        if let d = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted]) { try? d.write(to: sessionURL, options: .atomic) }
        heardBeeps = false; eventCount = 0; plays = []; anchor = nil
        player?.start()
        playTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        phase = .listening
        status = "Listening for the programme…"
        announce(status)
        saveTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.saveLog() }
        }
    }

    /// Pause button (and VoiceOver's Magic Tap): stop the narration and stop following until Resume.
    func togglePause() {
        guard phase == .listening, let engine else { return }
        if isPaused {
            isPaused = false
            work.async { engine.resync(nearLast: true) }
            status = "Resuming. Finding the programme…"
        } else {
            isPaused = true
            work.async { engine.pause() }
            anchor = nil; player?.stop()
            status = "Paused. Press Resume when the programme plays again."
        }
        announce(status)
    }

    /// Re-sync button: forget the position and find the programme from scratch (after an ad break,
    /// a skip, or a different episode).
    func resync() {
        guard phase == .listening, let engine else { return }
        isPaused = false
        work.async { engine.resync(nearLast: false) }
        anchor = nil; player?.stop(); lastAnnounced = nil
        status = "Finding the programme…"
        announce(status)
    }

    // MARK: Calls, alarms, Siri; headphones coming and going

    private func watchAudioSession() {
        let nc = NotificationCenter.default, session = AVAudioSession.sharedInstance()
        observers.forEach(nc.removeObserver)
        observers = [
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] n in
                let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
                Task { @MainActor in self?.interrupted(began: type == .began) }
            },
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] n in
                let reason = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
                Task { @MainActor in self?.routeChanged(reason) }
            },
        ]
    }

    /// A call, alarm or Siri took the audio. When it ends, start listening again; the gap in the mic
    /// audio makes the engine move on and re-check (SyncEngine.noteGap).
    private func interrupted(began: Bool) {
        guard phase == .listening else { return }
        if began {
            player?.stop()
            status = "Interrupted. Narration will carry on afterwards."
            return
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if !audioEngine.isRunning { try audioEngine.start() }
            player?.start()
            status = "Back. Finding the programme…"
            announce(status)
        } catch {
            lastError = "\(error)"; saveDiag()
            fail("Listening stopped after an interruption. Tap Start listening.")
        }
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        guard phase == .listening, reason == .oldDeviceUnavailable || reason == .newDeviceAvailable else { return }
        let gone = !Self.headphonesConnected()
        guard gone != headphonesGone else { return }
        headphonesGone = gone
        if gone { player?.stop() }
        announce(gone ? "Headphones disconnected. Narration is paused until you reconnect them."
                      : "Headphones connected. Narration carries on.")
    }

    /// Wired, Bluetooth or AirPlay headphones (not the phone's loudspeaker or receiver).
    static func headphonesConnected() -> Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .usbAudio, .airPlay, .carAudio].contains($0.portType)
        }
    }

    /// `quietly`: when switching episode, so VoiceOver doesn't say "Stopped." before listening again.
    func stop(quietly: Bool = false) {
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        micFile = nil      // closes the recording
        isPaused = false
        playTimer?.invalidate(); playTimer = nil
        player?.stop(); playing = nil
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        saveTimer?.invalidate(); saveTimer = nil
        saveLog()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        phase = .idle; confident = false; episode = nil; position = nil; inAdvertBreak = false
        status = "Stopped."
        if !quietly { announce(status) }
        lastAnnounced = nil
    }

    // Audio thread: convert to 16 kHz mono and hand over to the engine's queue with a wall time.
    nonisolated private func process(_ buf: AVAudioPCMBuffer, _ when: AVAudioTime) {
        let hostNow = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let hostStart = AVAudioTime.seconds(forHostTime: when.hostTime)
        let wallAtEnd = Date().timeIntervalSince1970 - (hostNow - hostStart) + Double(buf.frameLength) / buf.format.sampleRate
        Task { @MainActor in self.convertAndFeed(buf, wallAtEnd) }
    }

    private func convertAndFeed(_ buf: AVAudioPCMBuffer, _ wallAtEnd: Double) {
        guard let engine, phase == .listening else { return }
        micBuffers += 1
        if converter == nil || converter!.inputFormat != buf.format {
            converter = AVAudioConverter(from: buf.format, to: target)
            tapFormat = "\(buf.format)"
        }
        guard let converter else { convertErrors += 1; return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * SR / buf.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var used = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, st in
            if used { st.pointee = .noDataNow; return nil }
            used = true; st.pointee = .haveData; return buf
        }
        guard out.frameLength > 0, let p = out.floatChannelData?[0] else {
            convertErrors += 1; if let err { lastError = "\(err)" }; return
        }
        samplesFed += Int(out.frameLength)
        // A gap in the audio (suspended, interrupted): tell the engine how much time went missing.
        let dur = Double(out.frameLength) / SR
        if let last = lastWallAtEnd, wallAtEnd - dur - last > 1.0 {
            let gap = wallAtEnd - dur - last
            work.async { engine.noteGap(seconds: gap) }
        }
        lastWallAtEnd = wallAtEnd
        try? micFile?.write(from: out)
        let samples = Array(UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
        work.async { engine.append(samples, wallAtEnd: wallAtEnd) }
    }

    private func handle(_ e: SyncEvent) {
        eventCount += 1
        guard phase == .listening, let engine else { return }
        if e.kind == "chirp" {
            if !heardBeeps { heardBeeps = true; announce("Heard the sync beeps.") }
            return
        }
        if e.kind == "speed" {
            // The place found before was at the wrong speed; the right one follows in a moment.
            anchor = nil; confident = false; lastAnnounced = nil; inAdvertBreak = false; episode = nil; position = nil
            guard matchSpeed else { return }
            speedName = e.state
            UserDefaults.standard.set(e.state, forKey: speedKey)
            status = "Adjusting to the TV's speed…"
            announce(status)
            return
        }
        if e.kind == "paused" || e.kind == "resync" || e.kind == "gap" { anchor = nil; confident = false; lastAnnounced = nil; inAdvertBreak = false; return }
        if isPaused { return }
        if e.kind == "advert" {
            anchor = nil; confident = false; inAdvertBreak = true; lastAnnounced = "advert"
            episode = nil; position = nil
            status = "Advert break. Narration will carry on when the programme comes back."
            announce("Advert break.")
            return
        }
        confident = e.confident ?? false
        if let ep = e.episode, let pos = e.position, ["lock", "track", "coast"].contains(e.kind) {
            anchor = (ep, pos, e.wall, confident, e.rate ?? 1)
        } else if e.kind == "lost" {
            anchor = nil
        }
        if let pos = engine.position {
            episode = pos.episode; position = pos.time
            status = (confident ? "Following" : "Checking") + " episode \(Int(pos.episode.dropFirst()) ?? 0) at \(spoken(pos.time))."
        } else if inAdvertBreak {
            return              // keep "Advert break." until the programme is back
        } else {
            episode = nil; position = nil
            status = "Listening for the programme…"
        }
        let key = engine.locked == nil ? "searching" : "locked \(engine.position?.episode ?? "")"
        if e.kind == "lock" && inAdvertBreak {
            inAdvertBreak = false; lastAnnounced = key
            announce("Programme's back.")
        } else if e.kind == "lock" || e.kind == "lost", key != lastAnnounced {
            lastAnnounced = key
            announce(e.kind == "lock" ? "Found it. \(status)" : "Lost the programme. Listening again.")
        }
    }

    /// Ten times a second: let the narration player act on the latest estimate.
    private func tick() {
        // If no usable sound has come from the mic 5 s after starting, say so rather than sit silent.
        if phase == .listening, !warnedNoSound, Date().timeIntervalSince(startedAt) > 5, samplesFed == 0 {
            warnedNoSound = true
            status = micBuffers == 0 ? "No sound is coming from the microphone. Tap Stop listening, then Start listening again."
                                     : "The microphone's sound couldn't be read. Tap Stop listening, then Start listening again."
            announce(status); saveDiag()
        }
        guard let player else { return }
        if playNarration && !headphonesGone {
            player.rate = anchor?.rate ?? 1
            player.update(episode: anchor?.episode, ref: anchor?.ref, wall: anchor?.wall ?? 0, confident: anchor?.confident ?? false)
        } else {
            player.stop()
        }
        playing = player.current.map { "\($0.episode) \(String(format: "%.1f", $0.start))" }
    }

    private func logPlay(_ clip: NarrationClip, _ hearAt: Double) {
        var e = SyncEvent(wall: hearAt, micTime: 0, kind: "play", state: "locked", episode: clip.episode,
                          position: clip.start, votes: nil, verify: clip.end - clip.start)
        e.confident = true
        plays.append(e)
    }

    private func saveDiag() {
        let s = AVAudioSession.sharedInstance()
        let d: [String: Any] = ["time": Date().timeIntervalSince1970, "phase": "\(phase)", "micBuffers": micBuffers,
                                "samplesFed": samplesFed, "convertErrors": convertErrors, "events": eventCount,
                                "tapFormat": tapFormat, "lastError": lastError, "engineRunning": audioEngine.isRunning,
                                "category": s.category.rawValue, "mode": s.mode.rawValue, "sampleRate": s.sampleRate,
                                "inputs": s.currentRoute.inputs.map { "\($0.portType.rawValue) \($0.portName)" },
                                "outputs": s.currentRoute.outputs.map { "\($0.portType.rawValue) \($0.portName)" },
                                "inputAvailable": s.isInputAvailable, "recordPermission": AVAudioApplication.shared.recordPermission == .granted]
        if let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted]) { try? data.write(to: diagURL) }
    }

    let sessionURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sync_session.json")
    static let keepSessions = 8

    /// Moves the last session's log, mic recording and diagnostics to Documents/Sessions/<date time> <title>
    /// <episode>/ so a new start doesn't overwrite them; keeps the newest `keepSessions`.
    private func archiveLastSession() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: logURL.path) else { return }
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = docs.appendingPathComponent("Sessions")
        var started = (try? fm.attributesOfItem(atPath: logURL.path)[.modificationDate] as? Date) ?? Date()
        var name = "", ep = ""
        if let d = try? Data(contentsOf: sessionURL), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let t = j["started"] as? Double { started = Date(timeIntervalSince1970: t) }
            name = j["title"] as? String ?? ""; ep = j["episode"] as? String ?? ""
        }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB_POSIX"); f.dateFormat = "yyyy-MM-dd HHmm"
        let safe = String((name.prefix(40) + " " + ep).map { $0.isLetter || $0.isNumber || $0 == " " ? $0 : "-" })
        let dir = root.appendingPathComponent("\(f.string(from: started)) \(safe)".trimmingCharacters(in: .whitespaces))
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for u in [logURL, micURL, diagURL, sessionURL] where fm.fileExists(atPath: u.path) {
            try? fm.removeItem(at: dir.appendingPathComponent(u.lastPathComponent))
            try? fm.moveItem(at: u, to: dir.appendingPathComponent(u.lastPathComponent))
        }
        let all = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in all.dropFirst(Self.keepSessions) { try? fm.removeItem(at: old) }
    }

    private func saveLog() {
        saveDiag()
        guard let engine else { return }
        let events = (work.sync { engine.events } + plays).sorted { $0.wall < $1.wall }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        try? enc.encode(events).write(to: logURL, options: .atomic)
    }

    private func fail(_ msg: String) { phase = .failed(msg); status = msg; announce(msg) }
    private func announce(_ s: String) { AccessibilityNotification.Announcement(s).post() }
    private func spoken(_ sec: Double) -> String {
        let m = Int(sec) / 60, s = Int(sec) % 60
        return "\(m) minute\(m == 1 ? "" : "s") \(s) second\(s == 1 ? "" : "s")"
    }
}

