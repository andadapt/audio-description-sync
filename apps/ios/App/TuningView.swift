// Tuning tab: hand-check clips from Library titles (Developer tools). Play a clip, say whose voice is
// in the middle of it. Clips play straight from the episode's audio (see LabelStore for the sample).
// Built for VoiceOver: each answer saves, is announced, and moves focus to the next
// clip's Play button. Magic Tap (two-finger double-tap) plays or pauses from anywhere.
import AVFoundation
import SwiftUI

@MainActor @Observable
final class ClipPlayer {
    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private(set) var isPlaying = false
    private(set) var hasPlayed = false
    private var key: String?
    private var start = CMTime.zero

    /// Load part of an audio file: `from` to `to` seconds.
    func load(_ newURL: URL?, from: Double, to: Double) {
        let newKey = newURL.map { "\($0.path)#\(from)" }
        guard newKey != key else { return }
        stop()
        key = newKey; hasPlayed = false
        guard let newURL else { player = nil; return }
        let item = AVPlayerItem(url: newURL)
        start = CMTime(seconds: from, preferredTimescale: 1000)
        item.forwardPlaybackEndTime = CMTime(seconds: to, preferredTimescale: 1000)
        player = AVPlayer(playerItem: item)
        player?.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                             object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.isPlaying = false }
        }
    }

    func toggle() {
        guard let player else { return }
        if isPlaying { player.pause(); isPlaying = false; return }
        if let item = player.currentItem, item.currentTime() >= item.forwardPlaybackEndTime - CMTime(value: 1, timescale: 20) {
            player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play(); isPlaying = true; hasPlayed = true
    }

    func replayFromStart() {
        player?.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        if !isPlaying { toggle() }
    }

    func stop() { player?.pause(); isPlaying = false }
}

struct TuningView: View {
    @Environment(LabelStore.self) private var store
    @Environment(Library.self) private var library
    @AppStorage("tuning.show") private var showFilter = "all"
    @AppStorage("tuning.skipAnswered") private var skipAnswered = true
    @AppStorage("tuning.autoplay") private var autoplay = false
    @AppStorage("tuning.showText") private var showText = false
    @State private var currentID: String?
    @State private var note = ""
    @State private var player = ClipPlayer()
    @State private var saveError: String?
    @AccessibilityFocusState private var playFocused: Bool

    // Only clips from the current voice step; older answered clips stay saved for scoring.
    private var visible: [ClipItem] { store.items.filter { $0.voiceMethod == voiceMethod && (showFilter == "all" || $0.show == showFilter) } }
    private var queue: [ClipItem] { skipAnswered ? visible.filter { !store.isDone($0) } : visible }
    private var current: ClipItem? { visible.first { $0.id == currentID } }
    private var doneCount: Int { visible.filter(store.isDone).count }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    progress
                    if let item = current { clipCard(item) } else { emptyState }
                }
                .padding()
            }
            .navigationTitle("Tuning")
            .accessibilityAction(.magicTap) { player.toggle() }
        }
        .task { await store.refresh(from: library); pickCurrent() }
        .onChange(of: showFilter) { currentID = nil; pickCurrent() }
        .onChange(of: skipAnswered) { pickCurrent() }
        .onChange(of: currentID) { _, _ in
            player.load(current.flatMap { store.audioURL($0, library: library) },
                        from: current?.clipStart ?? 0, to: current?.clipEnd ?? 0)
            note = current.flatMap { store.answers[$0.id]?.note } ?? ""
        }
        .onDisappear { player.stop() }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: Double(doneCount), total: Double(max(1, visible.count)))
                .accessibilityHidden(true)
            Text("\(doneCount) of \(visible.count) clips checked")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.isSampling ? "Choosing clips" : (store.items.isEmpty ? "No clips yet" : "All clips here are checked"))
                .font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(store.isSampling ? "Picking clips from your Library."
                 : (store.items.isEmpty
                    ? "Clips come from titles whose narration was found with this version of the app. In Manage, choose Find the narration again."
                    : "Turn off “Skip clips I've answered” in Settings to go over them again."))
                .foregroundStyle(.secondary)
        }
    }

    private func clipCard(_ item: ClipItem) -> some View {
        let pos = (visible.firstIndex(of: item) ?? 0) + 1
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Clip \(pos) of \(visible.count)")
                    .font(.title2.bold())
                Text("\(item.showName), \(item.episode == "FILM" ? "the film" : "episode \(Int(item.episode.dropFirst()) ?? 0)"), at \(spoken(item.start))")
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            Button { player.toggle() } label: {
                Label(player.isPlaying ? "Pause clip" : (player.hasPlayed ? "Play clip again" : "Play clip"),
                      systemImage: player.isPlaying ? "pause.fill" : "play.fill")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityFocused($playFocused)
            .accessibilityHint("Or two-finger double-tap anywhere.")

            Text("In the middle of the clip, whose voice do you hear?")
                .font(.headline).accessibilityAddTraits(.isHeader)
            VStack(spacing: 10) {
                ForEach(AnswerChoice.allCases) { choice in answerButton(choice, item) }
            }

            TextField("Note, optional", text: $note, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .accessibilityHint("Saved with your next answer.")

            if showText {
                VStack(alignment: .leading, spacing: 4) {
                    Text("What the recogniser heard").font(.subheadline.bold())
                    Text("“\(item.text)”")
                }
                .accessibilityElement(children: .combine)
            }

            HStack {
                Button("Previous clip") { move(-1) }
                Spacer()
                Button("Next clip") { move(1) }
            }
            .buttonStyle(.bordered)

            if let saveError { Text(saveError).foregroundStyle(.red) }
        }
    }

    private func answerButton(_ choice: AnswerChoice, _ item: ClipItem) -> some View {
        let chosen = store.answers[item.id]?.label == choice.rawValue
        return Button { answer(choice, item) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(choice.title).font(.body.bold())
                    Text(choice.hint).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                if chosen { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(choice.title)
        .accessibilityHint(choice.hint)
        .accessibilityValue(chosen ? "Your answer" : "")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func pickCurrent() {
        if let c = current, !skipAnswered || !store.isDone(c) { return }
        currentID = queue.first?.id
    }

    private func move(_ dir: Int) {
        guard !visible.isEmpty else { return }
        let i = current.flatMap { visible.firstIndex(of: $0) } ?? -1
        currentID = visible[(i + dir + visible.count) % visible.count].id
        playFocused = true
    }

    private func answer(_ choice: AnswerChoice, _ item: ClipItem) {
        player.stop()
        do {
            try store.answer(item, choice, note: note.trimmingCharacters(in: .whitespacesAndNewlines))
            saveError = nil
        } catch {
            saveError = "That answer didn't save. Try again."
            AccessibilityNotification.Announcement("That answer didn't save.").post()
            return
        }
        let after = visible.drop { $0 != item }.dropFirst()
        let next = (skipAnswered ? after.first { !store.isDone($0) } ?? queue.first { $0 != item }
                                 : after.first ?? visible.first)
        currentID = next?.id ?? item.id
        let msg = "Saved: \(choice.title). " + (next == nil ? "That was the last clip." : "Next clip ready.")
        AccessibilityNotification.Announcement(msg).post()
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            playFocused = true
            if autoplay, next != nil {
                try? await Task.sleep(for: .seconds(1.5))   // let VoiceOver finish the announcement
                player.toggle()
            }
        }
    }

    private func spoken(_ sec: Double) -> String {
        let m = Int(sec) / 60, s = Int(sec) % 60
        return "\(m) minute\(m == 1 ? "" : "s") \(s) second\(s == 1 ? "" : "s")"
    }
}
