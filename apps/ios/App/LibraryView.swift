// Library tab: your titles first, one status line each. "Add a show or movie" opens the AudioVault
// search; adding downloads, gets subtitles and finds the narration by itself. Tapping a ready title
// lists its episodes; choosing one opens the Watch tab and starts listening. Each title also has
// Watch (the whole season) and Manage actions (VoiceOver actions, or touch and hold); Manage shows
// each episode's progress, and each ready episode has a Watch this episode action.
import SwiftUI
import UniformTypeIdentifiers

enum LibraryRoute: Hashable { case add, title(String), manage(String) }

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

    /// Where one episode is up to, in words.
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

    var body: some View {
        if let t = library.titles.first(where: { $0.id == id }) {
            List {
                Section {
                    Text(t.message.isEmpty ? "No status." : t.message)
                        .accessibilityAddTraits(.updatesFrequently)
                    LabeledContent(t.episodes == ["FILM"] ? "Film" : "Episodes", value: t.episodes == ["FILM"] ? "1 file" : "\(t.episodes.count)")
                    LabeledContent("Subtitles", value: "\(library.subtitleCount(t)) of \(t.episodes.count)")
                }
                Section {
                    if !t.episodes.isEmpty && library.subtitleCount(t) < t.episodes.count {
                        Button("Get subtitles from OpenSubtitles") { Task { await library.fetchSubtitles(t) } }
                            .disabled(library.fetchingSubtitlesID != nil || library.processingID != nil)
                    }
                    if !t.episodes.isEmpty {
                        Button("Add subtitle files") { importing = true }
                    }
                    if !importMessage.isEmpty { Text(importMessage) }
                    if t.stage == .needsProcessing || t.stage == .ready || (t.stage == .failed && !t.episodes.isEmpty) {
                        Button(t.stage == .ready ? "Find the narration again" : "Find the narration") { Task { await library.process(t, fresh: t.stage == .ready) } }
                            .disabled(library.processingID != nil)
                    }
                    if developer, t.stage == .ready, !library.isWatchPrepared(t) {
                        Button("Prepare for watching") { Task { await library.prepareForWatching(t) } }
                            .disabled(library.processingID != nil)
                    }
                } footer: {
                    Text("Subtitles help the app tell the describer apart from the characters. After adding them, find the narration again.")
                }
                if !t.episodes.isEmpty {
                    Section {
                        if let statuses {
                            let names = library.episodeNames(t)
                            ForEach(statuses) { s in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(names[s.id] ?? s.id)
                                    Text(episodeStatus(s, t)).font(.footnote).foregroundStyle(.secondary)
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityActions {
                                    if t.stage == .ready && s.ready { Button("Watch this episode") { watch(t, s.id) } }
                                }
                                .contextMenu {
                                    if t.stage == .ready && s.ready { Button("Watch this episode") { watch(t, s.id) } }
                                }
                            }
                        } else {
                            Text("Checking the episodes…")
                        }
                    } header: {
                        Text(statuses.map { s in "Episodes: \(s.filter(\.ready).count) of \(s.count) ready" } ?? "Episodes")
                    }
                }
                Section { Button("Delete from library", role: .destructive) { confirmDelete = true } }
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
