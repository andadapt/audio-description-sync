// Watch tab: what's on, the status, and the viewer's controls (Pause/Resume, Re-sync, Stop).
// Normally opened from the Library by choosing an episode, which starts listening straight away.
// Narration options are in Settings; the statistics show only with Developer tools on.
import AVFoundation
import SwiftUI

extension SyncController {
    var isListening: Bool { phase == .listening }
    var isBusy: Bool { phase == .listening || phase == .preparing }

    /// Library > title > episode: follow that title and episode (nil = not sure which), go to the
    /// Watch tab and start listening. If already listening to this title, just switch episode.
    func watch(_ t: LibraryTitle, episode: String?, library: Library, nav: AppNavigation) {
        library.selectedID = t.id
        use(id: t.id, name: t.name, files: library.audioFiles(t), narrationDirs: library.narrationDirs(t),
            cacheKey: library.cacheKey(t), episodeNames: library.episodeNames(t))
        if chosenEpisode != episode { chosenEpisode = episode }
        nav.tab = .watch
        if !isBusy { Task { await start() } }
    }

    /// "South Park, Episode 2: The Woman in the Hat", or the film's name.
    var nowShowing: String {
        guard !titleName.isEmpty else { return "" }
        if episodeFiles.count <= 1 { return titleName }
        guard let ep = chosenEpisode else { return "\(titleName), episode not chosen" }
        return "\(titleName), \(episodeNames[ep] ?? ep)"
    }
}

struct WatchView: View {
    @Environment(SyncController.self) private var controller
    @Environment(Library.self) private var library
    @Environment(AppNavigation.self) private var nav
    @AppStorage(Developer.key) private var developer = false
    @State private var runtime: String?

    /// The chosen episode's audio file (the film's, if there's only one); nil when not sure which.
    private var chosenFile: URL? {
        if controller.episodeFiles.count == 1 { return controller.episodeFiles[0] }
        guard let ep = controller.chosenEpisode else { return nil }
        return controller.episodeFiles.first { $0.deletingPathExtension().lastPathComponent == ep }
    }

    /// "1 hour, 13 minutes", from the length of the audio-described soundtrack.
    private static func runtime(of file: URL) async -> String? {
        guard let d = try? await AVURLAsset(url: file).load(.duration), d.seconds.isFinite, d.seconds > 0 else { return nil }
        let f = DateComponentsFormatter()
        f.allowedUnits = d.seconds >= 3600 ? [.hour, .minute] : [.minute]
        f.unitsStyle = .full
        return f.string(from: (d.seconds / 60).rounded() * 60)
    }

    private func useSelected() {
        guard !controller.isBusy, let t = library.selected else { return }
        controller.use(id: t.id, name: t.name, files: library.audioFiles(t), narrationDirs: library.narrationDirs(t),
                       cacheKey: library.cacheKey(t), episodeNames: library.episodeNames(t))
    }

    var body: some View {
        @Bindable var sync = controller
        return NavigationStack {
            List {
                if sync.titleName.isEmpty {
                    Section {
                        Text("Nothing to watch yet. Add a show or movie in the Library. When it's ready, choose an episode there.")
                        Button("Go to the Library") { nav.tab = .library }
                    }
                } else {
                    Section {
                        Toggle("Auto-detect adverts", isOn: $sync.autoAdverts)
                    } footer: {
                        Text(sync.autoAdverts
                             ? "On: when an advert break starts, the narration stops, and it carries on when the programme comes back. A very quiet scene with a noisy room may now and then be taken for an advert."
                             : "Off: during an advert break, pause, and resume when the programme comes back.")
                    }
                    Section {
                        Toggle("Match the TV's speed", isOn: $sync.matchSpeed)
                    } footer: {
                        Text(sync.matchSpeed
                             ? "On: the app works out whether the TV's version runs at a different speed or pitch from the soundtrack, and allows for it. This can take about 10 seconds the first time."
                             : "Off: sound is matched only at the soundtrack's own speed. Turn this on if the app keeps finding the programme and losing it, or can't find it at all. Some films run about 4 percent faster on European TV.")
                    }
                    Section {
                        Text(sync.nowShowing)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        if let runtime {
                            Text("Runtime: \(runtime)")
                        }
                        Text(sync.status)
                            .font(.title3)
                            .accessibilityAddTraits(.updatesFrequently)
                        if sync.headphonesGone && sync.isListening {
                            Text("Headphones aren't connected, so narration is paused.")
                        }
                    }
                    Section {
                        if sync.isListening {
                            Button(sync.isPaused ? "Resume" : "Pause") { sync.togglePause() }
                                .accessibilityHint(sync.isPaused ? "Finds the programme again, near where you paused." : "Stops the narration until you resume. You can also double-tap with two fingers.")
                            Button("Re-sync") { sync.resync() }
                                .accessibilityHint("Finds the programme again from scratch, for example after an ad break or a skip.")
                            Button("Stop listening", role: .destructive) { sync.stop() }
                        } else {
                            Button("Start listening") { Task { await sync.start() } }
                                .disabled(sync.phase == .preparing)
                        }
                        if sync.episodeFiles.count > 1 {
                            Picker("Episode", selection: $sync.chosenEpisode) {
                                Text("Not sure which").tag(String?.none)
                                ForEach(sync.episodeFiles, id: \.self) { f in
                                    let ep = f.deletingPathExtension().lastPathComponent
                                    Text(sync.episodeNames[ep] ?? ep).tag(Optional(ep))
                                }
                            }
                        }
                    } footer: {
                        Text("Wear headphones and keep the phone where it can hear the TV. Pause here when you pause the TV, and Re-sync after an ad break or a skip. When the next episode starts, choose it here.")
                    }
                    if developer {
                        Section("Details") {
                            LabeledContent("Episodes", value: "\(sync.episodeFiles.count)")
                            LabeledContent("Episodes with narration timings", value: "\(sync.narrationEpisodes)")
                            LabeledContent("Narration clips", value: "\(sync.clipCount)")
                            LabeledContent("Episodes with cleaned narration", value: "\(sync.cleanedEpisodes)")
                            LabeledContent("Speed", value: sync.speedName)
                            LabeledContent("Estimates saved", value: "\(sync.eventCount)")
                        }
                    }
                }
            }
            .navigationTitle("Watch")
            .onAppear { useSelected() }
            .task(id: chosenFile) {
                runtime = nil
                if let f = chosenFile { runtime = await Self.runtime(of: f) }
            }
            .onChange(of: library.selectedID) { useSelected() }
            .accessibilityAction(.magicTap) { sync.togglePause() }
        }
    }
}
