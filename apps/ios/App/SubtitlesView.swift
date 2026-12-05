// Library > title > Manage > Subtitles: how well each episode's subtitles match what's said, and a
// way to choose a different version (from OpenSubtitles, or a file) for any episode. Changing an
// episode's subtitles finds that episode's narration again by itself.
import SwiftUI
import UniformTypeIdentifiers

/// The episodes' statuses for a title, refreshed whenever its progress changes.
private struct StatusLoader: ViewModifier {
    let t: LibraryTitle
    @Binding var statuses: [EpisodeStatus]?
    @Environment(Library.self) private var library

    func body(content: Content) -> some View {
        content.task(id: "\(t.message)|\(t.stage)|\(library.processingID ?? "")|\(library.currentEpisode ?? "")") {
            let audio = library.audioFiles(t), folder = library.folder(t), key = library.cacheKey(t)
            statuses = await Task.detached(priority: .utility) {
                Library.episodeStatuses(audio: audio, folder: folder, cacheKey: key)
            }.value
        }
    }
}

/// How one episode's subtitles stand, in words.
func subtitleWords(_ s: EpisodeStatus) -> String {
    if !s.subtitles { return "No subtitles." }
    return s.subtitleFit?.words ?? "Not checked yet. They're checked when the narration is found."
}

struct SubtitlesView: View {
    let id: String
    @Environment(Library.self) private var library
    @State private var statuses: [EpisodeStatus]?

    /// "all match well", "2 may be wrong", "1 missing": for the heading and Manage's link.
    static func summary(_ st: [EpisodeStatus]) -> String {
        let poor = st.filter { $0.subtitleFit == .poor }.count, partial = st.filter { $0.subtitleFit == .partial }.count
        let missing = st.filter { !$0.subtitles }.count, unchecked = st.filter { $0.subtitles && $0.subtitleMatch == nil }.count
        var parts: [String] = []
        if poor > 0 { parts.append("\(poor) may be wrong") }
        if partial > 0 { parts.append("\(partial) partial") }
        if missing > 0 { parts.append("\(missing) missing") }
        if unchecked > 0 { parts.append("\(unchecked) not checked") }
        if parts.isEmpty { return st.count == 1 ? "matches well" : "all match well" }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        if let t = library.titles.first(where: { $0.id == id }) {
            let film = t.episodes == ["FILM"]
            List {
                Section {
                    if let statuses {
                        let names = library.episodeNames(t)
                        ForEach(statuses) { s in
                            NavigationLink(value: LibraryRoute.subtitleVersions(t.id, s.id)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(film ? t.name : (names[s.id] ?? s.id))
                                    Text(subtitleWords(s)).font(.footnote).foregroundStyle(.secondary)
                                }
                                .accessibilityElement(children: .combine)
                            }
                            .accessibilityHint("Shows the versions you can choose from.")
                        }
                    } else {
                        Text("Checking the subtitles…")
                    }
                } header: {
                    Text(statuses.map { "Subtitles: " + Self.summary($0) } ?? "Subtitles")
                }
                if library.processingID == t.id {
                    Section { Text(t.message).accessibilityAddTraits(.updatesFrequently) }
                }
            }
            .navigationTitle("Subtitles")
            .modifier(StatusLoader(t: t, statuses: $statuses))
        } else {
            Text("This title is no longer in your library.")
        }
    }
}

/// One episode: the subtitles in use, the versions on OpenSubtitles, and adding your own file.
struct SubtitleVersionsView: View {
    let id: String
    let episode: String
    @Environment(Library.self) private var library
    @State private var statuses: [EpisodeStatus]?
    @State private var versions: [SubtitleVersion]?
    @State private var searchError: String?
    @State private var working: String?        // what's happening after a choice
    @State private var importing = false

    @AppStorage("subs.remaining") private var subsRemaining = -1
    @AppStorage("subs.remainingAt") private var subsRemainingAt = 0.0
    private var leftToday: String {
        subsRemaining >= 0 && Calendar.current.isDateInToday(Date(timeIntervalSince1970: subsRemainingAt)) ? " \(subsRemaining) left today." : ""
    }

    private func say(_ s: String) { working = s; AccessibilityNotification.Announcement(s).post() }

    private func choose(_ v: SubtitleVersion, _ t: LibraryTitle) {
        say("Downloading these subtitles…")
        Task {
            do {
                try await library.useSubtitles(t, episode: episode, version: v)
                say("Subtitles changed. Finding the narration for this episode again. Keep the app open.")
            } catch {
                say("Couldn't change the subtitles. \(error.localizedDescription)")
            }
        }
    }

    /// "South.Park.S28E02.WEB. 12,345 downloads. Hearing impaired. Trusted uploader. Uploaded March 2025."
    private func describe(_ v: SubtitleVersion) -> String {
        var parts = [v.release, "\(v.downloads.formatted()) download\(v.downloads == 1 ? "" : "s")"]
        if v.hearingImpaired { parts.append("Hearing impaired") }
        if v.trusted { parts.append("Trusted uploader") }
        if let d = v.uploaded { parts.append("Uploaded " + d.formatted(.dateTime.month(.wide).year())) }
        return parts.joined(separator: ". ") + "."
    }

    var body: some View {
        if let t = library.titles.first(where: { $0.id == id }) {
            let name = t.episodes == ["FILM"] ? t.name : (library.episodeNames(t)[episode] ?? episode)
            let s = statuses?.first { $0.id == episode }
            let inUse = s?.subtitleSource?.version?.fileID
            let busy = library.processingID != nil || working == "Downloading these subtitles…"
            List {
                Section {
                    if let s {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(subtitleWords(s))
                            if let v = s.subtitleSource?.version {
                                Text("In use: \(v.release), from OpenSubtitles.").font(.footnote).foregroundStyle(.secondary)
                            } else if let f = s.subtitleSource?.fileName {
                                Text("In use: your file \(f).").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let working { Text(working).accessibilityAddTraits(.updatesFrequently) }
                    if library.processingID == t.id { Text(t.message).accessibilityAddTraits(.updatesFrequently) }
                } header: { Text(name) }

                Section {
                    if let searchError {
                        Text(searchError)
                        Button("Try again") { Task { await search(t) } }
                    } else if let versions {
                        if versions.isEmpty { Text("OpenSubtitles has no English subtitles for this one.") }
                        ForEach(versions) { v in
                            if v.fileID == inUse {
                                Text(describe(v) + " In use.")
                            } else {
                                Button(describe(v)) { choose(v, t) }
                                    .disabled(busy)
                                    .accessibilityHint("Uses this version, then finds this episode's narration again.")
                            }
                        }
                    } else {
                        Text("Looking on OpenSubtitles…")
                    }
                } header: {
                    Text(versions.map { "Versions on OpenSubtitles: \($0.count)" } ?? "Versions on OpenSubtitles")
                } footer: {
                    Text("Most downloaded first. Each choice uses one of the day's OpenSubtitles downloads." + leftToday)
                }

                Section {
                    Button("Add a subtitle file") { importing = true }
                        .disabled(busy)
                        .accessibilityHint("Uses an SRT file from Files for this episode, whatever it's called.")
                }
                if busy && library.processingID != nil && library.processingID != t.id {
                    Section { Text("Another title is being processed. You can change subtitles when it's done.") }
                }
            }
            .navigationTitle("Choose subtitles")
            .modifier(StatusLoader(t: t, statuses: $statuses))
            .task { if versions == nil { await search(t) } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "srt") ?? .plainText, .plainText]) { r in
                if case .success(let url) = r {
                    say(library.useSubtitleFile(url, for: t, episode: episode)
                        ? "Subtitles changed. Finding the narration for this episode again. Keep the app open."
                        : "That file couldn't be read.")
                }
            }
        } else {
            Text("This title is no longer in your library.")
        }
    }

    private func search(_ t: LibraryTitle) async {
        searchError = nil
        do { versions = try await library.subtitleVersions(t, episode: episode) }
        catch { searchError = "Couldn't search OpenSubtitles. \(error.localizedDescription)" }
    }
}
