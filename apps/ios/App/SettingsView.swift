// Settings tab: AudioVault account, subtitles, narration, then Developer tools (the Tuning and Lab
// tabs, test recordings, the Tuning options and saved answers).
import SwiftUI

struct SettingsView: View {
    @Environment(LabelStore.self) private var store
    @Environment(AudioVault.self) private var vault
    @Environment(SyncController.self) private var syncController
    @Environment(Library.self) private var library
    @AppStorage(shortLinesKey) private var keepShortLines = true
    @AppStorage(Developer.key) private var developer = false
    @AppStorage("subs.auto") private var autoSubtitles = true
    @AppStorage("subs.remaining") private var subsRemaining = -1
    @AppStorage("subs.remainingAt") private var subsRemainingAt = 0.0
    @State private var showLogin = false
    @AppStorage("sync.saveMic") private var saveMic = true
    @State private var hasSubtitleKey = false
    @AppStorage("tuning.show") private var showFilter = "all"
    @AppStorage("tuning.skipAnswered") private var skipAnswered = true
    @AppStorage("tuning.autoplay") private var autoplay = false
    @AppStorage("tuning.showText") private var showText = false
    @State private var confirmClear = false
    @State private var message: String?

    var body: some View {
        @Bindable var sync = syncController
        return NavigationStack {
            Form {
                Section {
                    if vault.signedIn {
                        LabeledContent("Account", value: "Signed in")
                        LabeledContent("Downloads today", value: "\(vault.downloadsToday) of \(AudioVault.appLimit)")
                        Button("Sign out of AudioVault") { Task { await vault.signOut() } }
                    } else {
                        LabeledContent("Account", value: "Not signed in")
                        Button("Sign in to AudioVault") { showLogin = true }
                    }
                } header: { Text("AudioVault") } footer: {
                    Text("Shows and movies with audio description come from AudioVault. It allows \(AudioVault.dailyLimit) downloads a day per account; the app stops at \(AudioVault.appLimit) so your account stays safe.")
                }

                Section {
                    Toggle("Get subtitles automatically", isOn: $autoSubtitles)
                    LabeledContent("Language", value: "English")
                    LabeledContent("OpenSubtitles", value: hasSubtitleKey ? "Connected" : "No app key")
                    if subsRemaining >= 0, Calendar.current.isDateInToday(Date(timeIntervalSince1970: subsRemainingAt)) {
                        LabeledContent("Subtitle downloads left today", value: "\(subsRemaining)")
                    }
                } header: { Text("Subtitles") } footer: {
                    Text("After a download, the app gets English subtitles from OpenSubtitles for each episode. They help it tell the describer apart from the characters. Without them it still works, but it's slower and less accurate.")
                }

                Section {
                    Toggle("Play narration", isOn: $sync.playNarration)
                    Stepper(value: $sync.adjustmentMs, in: -500...500, step: 20) {
                        Text("Timing adjustment: \(timingText(sync.adjustmentMs))")
                    }
                    .accessibilityValue(timingText(sync.adjustmentMs))
                } header: { Text("Narration") } footer: {
                    Text("If the narration sounds early or late against the TV, move it in 20 millisecond steps.")
                }

                Section {
                    Toggle("Keep short narration lines", isOn: $keepShortLines)
                        .onChange(of: keepShortLines) { Task { await library.applyNarrationSettings() } }
                } header: { Text("Advanced") } footer: {
                    Text("On: lines of one or two words, like “She smiles.”, are played when they sound like the describer, even if the app isn't sure. A few short character lines may be played too. Off: stricter, and some short narration is missed. Changing this updates your titles; it can take a few minutes.")
                }

                Section {
                    Toggle("Developer tools", isOn: $developer)
                } footer: {
                    Text("Shows the Tuning and Lab tabs, test recordings, and details while watching.")
                }

                if developer {
                Section {
                    Toggle("Save what the microphone hears", isOn: $saveMic)
                } header: { Text("Testing") } footer: {
                    Text("While listening, keeps a recording of the microphone so problems can be replayed and fixed. About 115 megabytes an hour; only the latest session is kept.")
                }

                Section {
                    Picker("Show", selection: $showFilter) {
                        Text("All shows").tag("all")
                        ForEach(store.shows, id: \.id) { s in Text(s.name).tag(s.id) }
                    }
                    Toggle("Skip clips I've answered", isOn: $skipAnswered)
                    Toggle("Play the next clip automatically", isOn: $autoplay)
                    Toggle("Show what the recogniser heard", isOn: $showText)
                } header: {
                    Text("Tuning")
                } footer: {
                    Text("Clips are chosen from each ready title in your Library. Leave the recogniser's text off while checking, so it doesn't sway your answer.")
                }

                Section("Answers") {
                    LabeledContent("Saved answers", value: "\(store.answers.count) of \(store.items.count) clips")
                    if !store.answers.isEmpty {
                        ShareLink(items: [store.answersURL, store.itemsURL]) { Label("Export answers", systemImage: "square.and.arrow.up") }
                        Button("Clear all answers", role: .destructive) { confirmClear = true }
                    }
                    if let message { Text(message) }
                }
                .confirmationDialog("Clear all \(store.answers.count) answers? This can't be undone.",
                                    isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("Clear all answers", role: .destructive) {
                        do { try store.clearAll(); message = "All answers cleared." }
                        catch { message = "The answers couldn't be cleared." }
                    }
                }

                }

                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showLogin) { AudioVaultLoginView() }
            .task { await vault.refreshSignedIn(); hasSubtitleKey = await OpenSubtitles.shared.hasKey }
        }
    }

    private func timingText(_ ms: Int) -> String {
        ms == 0 ? "none" : "\(abs(ms)) milliseconds \(ms > 0 ? "later" : "earlier")"
    }
}
