import SwiftUI

struct LabView: View {
    @State private var bench = Bench()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Run all tests") { Task { await bench.runAll() } }
                        .disabled(bench.isRunning)
                } footer: {
                    Text("Results are also saved to the Files app, in On My iPhone, AD Sync.")
                }
                ForEach(TestID.allCases) { test in
                    Section(test.title) {
                        Text(bench.state(test).text)
                            .accessibilityLabel("Result: \(bench.state(test).text)")
                        Button("Run \(test.title.lowercased())") { Task { await bench.run(test) } }
                            .disabled(bench.isRunning)
                    }
                }
            }
            .navigationTitle("Lab")
        }
        .task {
            // -autorun runs everything; -autorun fingerprintSerial,transcribe runs just those.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-autorun") {
                let only = i + 1 < args.count ? args[i + 1].split(separator: ",").compactMap { TestID(rawValue: String($0)) } : []
                if only.isEmpty { await bench.runAll() } else { for t in only { await bench.run(t) } }
            }
        }
    }
}
