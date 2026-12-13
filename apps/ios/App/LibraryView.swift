// Library tab: your titles first, one status line each. "Add a show or movie" opens the AudioVault
// search; adding downloads, gets subtitles and finds the narration by itself. Tapping a ready title
// lists its episodes; choosing one opens the Watch tab and starts listening. Each title also has
// Watch (the whole season) and Manage actions (VoiceOver actions, or touch and hold); Manage lists the
// episodes first (a ready one is a button that watches it) with upkeep below.
import SwiftUI
import UniformTypeIdentifiers

enum LibraryRoute: Hashable { case add, title(String), manage(String), subtitles(String), subtitleVersions(String, String) }

struct LibraryView: View {
    @Environment(AudioVault.self) private var vault
    @Environment(Library.self) private var library
    @Environment(SyncController.self) private var sync
    @Environment(AppNavigation.self) private var nav
    @State private var path: [LibraryRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    NavigationLink(value: LibraryRoute.add) { Label("Add a show or movie", systemImage: "plus") }
                }
                Section {
                    if library.titles.isEmpty {
                        Text("Nothing here yet. Choose Add a show or movie to download one with audio description.")
                    }
                    ForEach(library.titles) { t in
                        NavigationLink(value: LibraryRoute.title(t.id)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.name)
                                if t.stage == .downloading, vault.downloading != nil {
                                    ProgressView(value: vault.progress)
                                        .accessibilityHidden(true)
                                }
                                Text(rowStatus(t)).font(.footnote).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                        // VoiceOver: swipe up or down for these. Everyone else: touch and hold.
                        // Watch starts the whole season (the app works out the episode); to choose one,
                        // open the title, or use an episode's Watch in Manage.
                        .accessibilityActions {
                            if t.stage == .ready { Button("Watch") { watch(t) } }
                            Button("Manage") { path.append(.manage(t.id)) }
                        }
                        .contextMenu {
                            if t.stage == .ready { Button("Watch") { watch(t) } }
                            Button("Manage") { path.append(.manage(t.id)) }
                        }
                    }
                } header: { Text("Your library") }
            }
            .navigationTitle("Library")
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .add: AddTitleView { path = [] }
                case .title(let id): TitleView(id: id) { path.append(.manage(id)) }
                case .manage(let id): ManageTitleView(id: id) { path = [] }
                case .subtitles(let id): SubtitlesView(id: id)
                case .subtitleVersions(let id, let ep): SubtitleVersionsView(id: id, episode: ep)
                }
            }
            .task { await vault.refreshSignedIn() }
        }
    }

    /// Start watching the whole title: the app works out which episode is on (a film: the film).
    private func watch(_ t: LibraryTitle) {
        sync.watch(t, episode: t.episodes == ["FILM"] ? t.episodes.first : nil, library: library, nav: nav)
    }

    /// One line per title: what it's doing, in words.
    private func rowStatus(_ t: LibraryTitle) -> String {
        switch t.stage {
        case .downloading where vault.downloading != nil: return "Downloading, \(Int(vault.progress * 100)) percent."
        case .ready: return sync.titleID == t.id && sync.isListening ? "Now watching." : "Ready to watch."
        default: return t.message
        }
    }
}

/// Search AudioVault and add a title. Adding returns to the Library, where its progress shows.
struct AddTitleView: View {
    var onAdded: () -> Void
    @Environment(AudioVault.self) private var vault
    @Environment(Library.self) private var library
    @State private var showLogin = false
    @State private var query = ""
    @State private var kind: VaultItem.Kind = .show
    @State private var results: [VaultItem] = []
    @State private var searching = false
    @State private var searchMessage = ""
    @State private var confirm: VaultItem?
    @State private var needSignIn = false

    var body: some View {
        List {
            Section {
                Picker("Type", selection: $kind) {
                    Text("TV shows").tag(VaultItem.Kind.show)
                    Text("Movies").tag(VaultItem.Kind.movie)
                }
                .pickerStyle(.segmented)
                TextField("Show or movie name", text: $query)
                    .submitLabel(.search)
                    .onSubmit { Task { await search() } }
                Button("Search") { Task { await search() } }
                    .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || searching)
                if !searchMessage.isEmpty { Text(searchMessage).foregroundStyle(.secondary) }
            } footer: {
                if !vault.signedIn { Text("Downloading needs your AudioVault account. You'll be asked to sign in when you choose a title.") }
            }
            if !results.isEmpty {
                Section("Results") {
                    ForEach(results) { item in
                        Button {
                            if vault.signedIn { confirm = item } else { needSignIn = true }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(item.name)
                                if library.contains(item) { Text("In your library").font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                        .disabled(library.contains(item) || vault.downloading != nil)
                        .accessibilityHint(library.contains(item) ? "" : "Adds it to your library and gets it ready to watch.")
                    }
                }
            }
        }
        .navigationTitle("Add a show or movie")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLogin) { AudioVaultLoginView() }
        .alert("Sign in to AudioVault first", isPresented: $needSignIn) {
            Button("Sign in") { showLogin = true }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Downloads need your AudioVault account. You can also sign in or out in Settings.") }
        .confirmationDialog(confirm.map { "Add \($0.name)?" } ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm) { item in
            Button("Add to library") {
                Task { await library.add(item, vault: vault) }
                AccessibilityNotification.Announcement("Adding \(item.name). Its progress is in your library.").post()
                onAdded()
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The app downloads it, gets subtitles and finds the narration, about a minute per episode. Keep the app open. This uses 1 of today's \(AudioVault.appLimit) AudioVault downloads (\(vault.downloadsToday) used).")
        }
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        searching = true; searchMessage = "Searching…"
        defer { searching = false }
        do {
            let (items, more) = try await vault.search(q, kind: kind)
            results = items
            searchMessage = items.isEmpty ? "Nothing found for \(q)." : "\(items.count) found\(more ? ", showing the first page" : "")."
        } catch {
            results = []; searchMessage = "Search failed. \(error.localizedDescription)"
        }
        AccessibilityNotification.Announcement(searchMessage).post()
    }
}

/// A title: choose an episode to watch (or the film), or see how preparing it is going.
struct TitleView: View {
    let id: String
    var onManage: () -> Void
    @Environment(Library.self) private var library
    @Environment(SyncController.self) private var sync
    @Environment(AppNavigation.self) private var nav

    var body: some View {
        if let t = library.titles.first(where: { $0.id == id }) {
            List {
                if t.stage == .ready {
                    let eps = library.audioFiles(t).map { $0.deletingPathExtension().lastPathComponent }
                    let names = library.episodeNames(t)
                    Section {
                        if eps.count <= 1 {
                            watchButton(t, episode: eps.first, label: "Watch \(t.name)")
                        } else {
                            ForEach(eps, id: \.self) { ep in watchButton(t, episode: ep, label: names[ep] ?? ep) }
                            watchButton(t, episode: nil, label: "Not sure which episode")
                                .accessibilityHint("The app works out the episode itself. That takes until it hears something only one episode has, so it may miss the opening.")
                        }
                    } header: { Text(eps.count <= 1 ? "Watch" : "Choose an episode") } footer: {
                        Text("Start the programme on the TV, then choose it here. The app listens and plays the narration in your headphones.")
                    }
                } else {
                    Section {
                        Text(t.message.isEmpty ? "Getting it ready." : t.message)
                            .accessibilityAddTraits(.updatesFrequently)
                        if (t.stage == .needsProcessing || (t.stage == .failed && !t.episodes.isEmpty)) {
                            Button("Find the narration") { Task { await library.process(t) } }
                                .disabled(library.processingID != nil)
                        }
                    } footer: {
                        Text("After a download the app gets subtitles and finds the narration by itself, about a minute per episode. Keep the app open. You can choose an episode here when it's ready.")
                    }
                }
                Section {
                    Button("Manage this title") { onManage() }
                        .accessibilityHint("Subtitles, processing again, and deleting.")
                }
            }
            .navigationTitle(t.name)
        } else {
            Text("This title is no longer in your library.")
        }
    }

    private func watchButton(_ t: LibraryTitle, episode: String?, label: String) -> some View {
        let current = sync.titleID == t.id && sync.isBusy && sync.chosenEpisode == episode
        return Button(label) { sync.watch(t, episode: episode, library: library, nav: nav) }
            .accessibilityValue(current ? "Now watching" : "")
    }
}

/// Upkeep for a title: subtitles, processing again, deleting.
struct ManageTitleView: View {
    let id: String
    var onDeleted: () -> Void
    @Environment(Library.self) private var library
    @Environment(SyncController.self) private var sync
    @Environment(AppNavigation.self) private var nav
    @AppStorage(Developer.key) private var developer = false
    @State private var importing = false
    @State private var importMessage = ""
    @State private var confirmDelete = false
    @State private var statuses: [EpisodeStatus]?

    private func watch(_ t: LibraryTitle, _ ep: String) {
        sync.watch(t, episode: ep, library: library, nav: nav)
    }

    /// Where one episode is up to, in words: short when it's ready, the steps left when it isn't.
    private func episodeStatus(_ s: EpisodeStatus, _ t: LibraryTitle) -> String {
        if library.processingID == t.id && library.currentEpisode == s.id { return "Working on it now. \(t.message)" }
        let subs = s.subtitles ? "" : " No subtitles."
        if s.ready { return "Ready." + subs }
        let steps = [("narration found", s.narration), ("describer's voice checked", s.voice),
                     ("fingerprints made", s.fingerprints), ("narration cleaned up", s.cleaned)]
        let done = steps.filter(\.1).map(\.0), todo = steps.filter { !$0.1 }.map(\.0)
        if done.isEmpty { return "Not started." + subs }
        return "Done: \(done.joined(separator: ", ")). Still to do: \(todo.joined(separator: ", "))." + subs
    }

    /// One episode (or the film). Ready: a button, double-tap to watch. Not ready: where it's up to.
    @ViewBuilder
    private func episodeRow(_ s: EpisodeStatus, _ t: LibraryTitle, name: String) -> some View {
        let label = VStack(alignment: .leading, spacing: 2) {
            Text(name)
            Text(episodeStatus(s, t)).font(.footnote).foregroundStyle(.secondary)
        }
        if t.stage == .ready && s.ready {
            let current = sync.titleID == t.id && sync.isBusy && sync.chosenEpisode == s.id
            Button { watch(t, s.id) } label: { label }
                .foregroundStyle(.primary)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(current ? "Now watching" : "")
                .accessibilityHint("Opens Watch and starts listening for this episode.")
                .accessibilityActions { Button("Watch this episode") { watch(t, s.id) } }
                .contextMenu { Button("Watch this episode") { watch(t, s.id) } }
        } else {
            label.accessibilityElement(children: .combine)
        }
    }

    var body: some View {
        if let t = library.titles.first(where: { $0.id == id }) {
            let film = t.episodes == ["FILM"]
            let subs = library.subtitleCount(t), missingSubs = !t.episodes.isEmpty && subs < t.episodes.count
            // The title's own status only when it says something the episodes don't: busy or stuck.
            let showMessage = t.stage != .ready || library.processingID == t.id || library.fetchingSubtitlesID == t.id
            List {
                // The episodes first: a ready one is a double-tap away.
                if !t.episodes.isEmpty {
                    Section {
                        if let statuses {
                            let names = library.episodeNames(t)
                            ForEach(statuses) { s in episodeRow(s, t, name: film ? t.name : (names[s.id] ?? s.id)) }
                        } else {
                            Text("Checking the episodes…")
                        }
                    } header: {
                        if film { Text("Film") } else {
                            Text(statuses.map { s in "Episodes: \(s.filter(\.ready).count) of \(s.count) ready" } ?? "Episodes")
                        }
                    }
                }
                Section {
                    if showMessage && !t.message.isEmpty {
                        Text(t.message).accessibilityAddTraits(.updatesFrequently)
                    }
                    if missingSubs {
                        LabeledContent("Subtitles", value: "\(subs) of \(t.episodes.count)")
                        Button("Get subtitles from OpenSubtitles") { Task { await library.fetchSubtitles(t) } }
                            .disabled(library.fetchingSubtitlesID != nil || library.processingID != nil)
                            .accessibilityHint("Subtitles help the app tell the describer apart from the characters.")
                    }
                    if missingSubs {
                        Button("Add subtitle files") { importing = true }
                            .accessibilityHint("Subtitles help the app tell the describer apart from the characters. After adding them, find the narration again.")
                    }
                    if !importMessage.isEmpty { Text(importMessage) }
                    if t.stage == .needsProcessing || t.stage == .ready || (t.stage == .failed && !t.episodes.isEmpty) {
                        Button(t.stage == .ready ? "Find the narration again" : "Find the narration") { Task { await library.process(t, fresh: t.stage == .ready) } }
                            .disabled(library.processingID != nil)
                            .accessibilityHint("About a minute per episode. Keep the app open.")
                    }
                    if t.stage == .ready {
                        Toggle("Read translated subtitles", isOn: Binding(
                            get: { t.readTranslations == true },
                            set: { on in Task { await library.setReadTranslations(t, on) } }))
                            .disabled(library.processingID != nil)
                            .accessibilityHint("Experiment. For shows where characters speak another language and the describer reads the subtitles. Also plays those lines.")
                    }
                    if developer, t.stage == .ready, !library.isWatchPrepared(t) {
                        Button("Prepare for watching") { Task { await library.prepareForWatching(t) } }
                            .disabled(library.processingID != nil)
                    }
                }
                Section {
                    if !t.episodes.isEmpty {
                        NavigationLink(value: LibraryRoute.subtitles(t.id)) {
                            Text(statuses.map { "Subtitles, " + SubtitlesView.summary($0) } ?? "Subtitles")
                        }
                        .accessibilityHint("Check how well each episode's subtitles match, and choose a different version.")
                    }
                    Button("Delete from library", role: .destructive) { confirmDelete = true }
                }
            }
            .navigationTitle("Manage")
            // Look again whenever the title's progress changes.
            .task(id: "\(t.message)|\(library.processingID ?? "")|\(library.currentEpisode ?? "")") {
                let audio = library.audioFiles(t), folder = library.folder(t), key = library.cacheKey(t)
                statuses = await Task.detached(priority: .utility) {
                    Library.episodeStatuses(audio: audio, folder: folder, cacheKey: key)
                }.value
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "srt") ?? .plainText, .plainText],
                          allowsMultipleSelection: true) { r in
                if case .success(let urls) = r {
                    let n = library.importSubtitles(urls, for: t)
                    importMessage = n == 0 ? "None of those files matched an episode." : "Added subtitles for \(n) episode\(n == 1 ? "" : "s")."
                    AccessibilityNotification.Announcement(importMessage).post()
                }
            }
            .confirmationDialog("Delete \(t.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if sync.titleID == t.id { sync.forget() }
                    library.delete(t)
                    onDeleted()
                }
            } message: { Text("This removes the downloaded audio and results from the phone. Downloading it again uses one of the day's AudioVault downloads.") }
        } else {
            Text("This title is no longer in your library.")
        }
    }
}
