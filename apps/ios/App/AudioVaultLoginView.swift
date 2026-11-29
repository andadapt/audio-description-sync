// Sign in to AudioVault on the site's own login page, in a web view. The person types their email
// and password into the site (or iOS Passwords fills them in); the app never sees them. When a page
// other than /login has no Login link, the person is signed in: the session cookies are copied for
// downloads and the sheet closes. A Done button closes it at any time.
import SwiftUI
import WebKit

struct AudioVaultLoginView: View {
    @Environment(AudioVault.self) private var vault
    @Environment(\.dismiss) private var dismiss
    @State private var checking = false
    @State private var note = ""

    var body: some View {
        NavigationStack {
            LoginWebView { await finished(auto: true) }
                .navigationTitle("Sign in to AudioVault")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { Task { await finished(auto: false) } } }
                }
                .safeAreaInset(edge: .bottom) {
                    if checking || !note.isEmpty {
                        Text(checking ? "Checking sign-in…" : note)
                            .padding().frame(maxWidth: .infinity).background(.regularMaterial)
                    }
                }
        }
    }

    private func finished(auto: Bool) async {
        checking = true
        await vault.adoptWebCookies()
        checking = false
        if vault.signedIn {
            AccessibilityNotification.Announcement("Signed in to AudioVault.").post()
            dismiss()
        } else if !auto {
            note = "AudioVault doesn't show you as signed in yet. Sign in on this page, then tap Done."
            AccessibilityNotification.Announcement(note).post()
        }
    }
}

private struct LoginWebView: UIViewRepresentable {
    let onSignedIn: () async -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSignedIn) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()          // persistent, so the session survives restarts
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: AudioVault.base.appendingPathComponent("login")))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onSignedIn: () async -> Void
        init(_ f: @escaping () async -> Void) { onSignedIn = f }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let url = webView.url, !url.path.hasSuffix("/login") else { return }
            // Any other page: signed in if it no longer offers a Login link.
            webView.evaluateJavaScript("!!document.querySelector('a[href$=\"/login\"]')") { r, _ in
                if (r as? Bool) == false { Task { await self.onSignedIn() } }
            }
        }

        // Keep the person on AudioVault: open anything else in Safari.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if let host = action.request.url?.host, !host.hasSuffix("audiovault.net"), action.navigationType == .linkActivated {
                if let u = action.request.url { UIApplication.shared.open(u) }
                decisionHandler(.cancel); return
            }
            decisionHandler(.allow)
        }
    }
}
