// The app's tabs: Library (your titles; add one; choose an episode to watch), Watch (listen to the
// TV and play the narration) and Settings. The development tabs Tuning (hand-check clips) and Lab
// (tests) only appear with Settings > Developer tools on.
import SwiftUI

enum AppTab: Hashable { case library, watch, settings, tuning, lab }

/// Which tab is showing, so the Library can switch to Watch when an episode is chosen.
@MainActor @Observable
final class AppNavigation {
    var tab: AppTab = ProcessInfo.processInfo.arguments.contains("-autorun") ? .lab : .library
}

/// Settings > Developer tools: the Tuning and Lab tabs, test recordings and details while watching.
enum Developer {
    static let key = "dev.enabled"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

struct RootView: View {
    @Environment(AppNavigation.self) private var nav
    @AppStorage(Developer.key) private var developer = false
    private let autorun = ProcessInfo.processInfo.arguments.contains("-autorun")

    var body: some View {
        @Bindable var nav = nav
        TabView(selection: $nav.tab) {
            Tab("Library", systemImage: "books.vertical", value: AppTab.library) { LibraryView() }
            Tab("Watch", systemImage: "tv", value: AppTab.watch) { WatchView() }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) { SettingsView() }
            if developer || autorun {
                Tab("Tuning", systemImage: "checkmark.bubble", value: AppTab.tuning) { TuningView() }
                Tab("Lab", systemImage: "flask", value: AppTab.lab) { LabView() }
            }
        }
        .onChange(of: developer) { if !developer, nav.tab == .tuning || nav.tab == .lab { nav.tab = .settings } }
    }
}
