import AVFoundation
import SwiftUI

@main
struct ADLabApp: App {
    @State private var labels = LabelStore()
    @State private var vault = AudioVault()
    @State private var library = Library()
    @State private var sync = SyncController()
    @State private var nav = AppNavigation()

    init() {
        // Play clips even with the ring/silent switch on, and mix politely with VoiceOver.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
    }

    var body: some Scene {
        WindowGroup {
            RootView().environment(labels).environment(vault).environment(library)
                .environment(sync).environment(nav)
        }
    }
}
