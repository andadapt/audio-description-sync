// AudioVault (audiovault.net): search, sign-in state and downloads.
//
// The site is a plain HTML Laravel app. Search is public: GET /shows?search=… or /movies?search=…
// (100 rows a page, `&page=N`), a table of ID, name and a /download/<id> link. Downloads need a
// signed-in session (without one, /download redirects to /login).
//
// Signing in happens on the site's own login page in a web view (AudioVaultLoginView), so the app
// never sees the password; the session cookies are then shared with URLSession.
//
// The site's rules (FAQ, checked 2026-11-28): **25 downloads per day per account, one connection at a
// time**; going over gets the account blocked. So downloads are strictly one at a time, and the app
// counts them per day and refuses at the limit.
import Foundation
import Observation
import WebKit

struct VaultItem: Identifiable, Hashable, Codable {
    enum Kind: String, Codable { case show, movie }
    let id: Int
    let name: String          // e.g. "South Park - Season 28 (2025)"
    let kind: Kind
}

enum VaultError: Error, LocalizedError {
    case notSignedIn, dailyLimit, busy, http(Int), notAZip, botCheck
    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "You're not signed in to AudioVault."
        case .dailyLimit: return "You've reached today's AudioVault download limit. AudioVault allows \(AudioVault.dailyLimit) downloads a day."
        case .busy: return "Another download is still running."
        case .http(let c): return "AudioVault answered with error \(c)."
        case .notAZip: return "AudioVault didn't send a zip file. You may need to sign in again."
        case .botCheck: return "AudioVault's robot check stopped the download. In Settings, sign out of AudioVault and sign in again, then try once more."
        }
    }
}

@MainActor @Observable
final class AudioVault: NSObject {
    nonisolated static let base = URL(string: "https://audiovault.net")!
    nonisolated static let dailyLimit = 25
    /// Stop a little short of the site's limit, so the account is never at risk.
    nonisolated static let appLimit = 20

    private(set) var signedIn = false
    private(set) var downloading: VaultItem?
    private(set) var progress: Double = 0           // 0...1 for the current download
    private(set) var bytesReceived: Int64 = 0

    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 1          // the site asks for one connection
        c.httpCookieStorage = .shared
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: c)
    }()

    // MARK: Daily count (per account would be better; the app has one account)

    var downloadsToday: Int {
        let d = UserDefaults.standard
        return d.string(forKey: "vault.countDay") == Self.today ? d.integer(forKey: "vault.count") : 0
    }
    private func countDownload() {
        let d = UserDefaults.standard
        d.set(Self.today, forKey: "vault.countDay")
        d.set(downloadsToday + 1, forKey: "vault.count")
    }
    private static var today: String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }

    // MARK: Sign-in

    /// Copy the web view's cookies (after signing in) into the shared store used for downloads, then
    /// check whether the site sees us as signed in.
    func adoptWebCookies() async {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for c in cookies where c.domain.contains("audiovault.net") { HTTPCookieStorage.shared.setCookie(c) }
        await refreshSignedIn()
    }

    /// Signed in if the home page no longer links to the login page. Saves a small diagnostic
    /// (yes/no answers and cookie names only, no page content) to Documents/vault_signin.json.
    func refreshSignedIn() async {
        guard let (data, resp) = try? await session.data(from: Self.base) else { return }
        let html = String(decoding: data, as: UTF8.self).lowercased()
        let loginLink = html.contains("audiovault.net/login\"") || html.contains("href=\"/login\"")
        signedIn = !loginLink
        let names = (HTTPCookieStorage.shared.cookies ?? []).filter { $0.domain.contains("audiovault") }.map(\.name)
        let d: [String: Any] = ["time": Date().timeIntervalSince1970, "status": (resp as? HTTPURLResponse)?.statusCode ?? 0,
                                "finalURL": resp.url?.absoluteString ?? "", "hasLoginLink": loginLink,
                                "pageTitle": Self.pageTitle(html), "botCheck": Self.isBotCheck(html, resp),
                                "hasLogout": html.contains("logout"), "cookieNames": names, "signedIn": signedIn]
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if let j = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted]) { try? j.write(to: docs.appendingPathComponent("vault_signin.json")) }
    }

    /// The page's <title> (no other content), for the diagnostics.
    nonisolated static func pageTitle(_ lowerHTML: String) -> String {
        guard let a = lowerHTML.range(of: "<title>"), let b = lowerHTML.range(of: "</title>", range: a.upperBound..<lowerHTML.endIndex) else { return "" }
        return String(lowerHTML[a.upperBound..<b.lowerBound].prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Cloudflare's "checking you're not a robot" page rather than the site.
    nonisolated static func isBotCheck(_ lowerHTML: String, _ resp: URLResponse?) -> Bool {
        if (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "cf-mitigated") != nil { return true }
        // Not "challenge-platform": Cloudflare adds that script to the site's normal pages too.
        let title = pageTitle(lowerHTML)
        return lowerHTML.contains("cf-chl") || title.hasPrefix("just a moment") || lowerHTML.contains("verify you are human")
    }

    func signOut() async {
        for c in HTTPCookieStorage.shared.cookies ?? [] where c.domain.contains("audiovault.net") { HTTPCookieStorage.shared.deleteCookie(c) }
        let store = WKWebsiteDataStore.default()
        let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records.filter { $0.displayName.contains("audiovault") })
        signedIn = false
    }

    // MARK: Search

    func search(_ query: String, kind: VaultItem.Kind, page: Int = 1) async throws -> (items: [VaultItem], more: Bool) {
        var c = URLComponents(url: Self.base.appendingPathComponent(kind == .show ? "shows" : "movies"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "search", value: query)] + (page > 1 ? [URLQueryItem(name: "page", value: "\(page)")] : [])
        let (data, resp) = try await session.data(from: c.url!)
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 { throw VaultError.http(h.statusCode) }
        let html = String(decoding: data, as: UTF8.self)
        return (Self.parseRows(html, kind: kind), html.contains("page=\(page + 1)"))
    }

    /// Table rows: <tr><td> ID </td><td> Name </td><td><a href=".../download/ID">.
    nonisolated static func parseRows(_ html: String, kind: VaultItem.Kind) -> [VaultItem] {
        let re = try! NSRegularExpression(pattern: #"<tr>\s*<td>\s*(\d+)\s*</td>\s*<td>\s*(.*?)\s*</td>"#, options: [.dotMatchesLineSeparators])
        return re.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let a = Range(m.range(at: 1), in: html), let b = Range(m.range(at: 2), in: html), let id = Int(html[a]) else { return nil }
            return VaultItem(id: id, name: decodeEntities(String(html[b])), kind: kind)
        }
    }

    nonisolated static func decodeEntities(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (k, v) in ["&amp;": "&", "&#039;": "'", "&#39;": "'", "&quot;": "\"", "&lt;": "<", "&gt;": ">", "&nbsp;": " "] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Download

    /// Download one item's zip to `dest`. One at a time; counts toward the daily limit.
    /// Downloads to `dest`. Seasons come as a zip; returns nil then. A single audio file (films may
    /// come this way) is saved as it is, and its extension is returned ("mp3", "m4a" …).
    @discardableResult
    func download(_ item: VaultItem, to dest: URL) async throws -> String? {
        guard downloading == nil else { throw VaultError.busy }
        guard downloadsToday < Self.appLimit else { throw VaultError.dailyLimit }
        guard signedIn else { throw VaultError.notSignedIn }
        downloading = item; progress = 0; bytesReceived = 0
        defer { downloading = nil }
        let url = Self.base.appendingPathComponent("download/\(item.id)")
        countDownload()      // count the attempt: the site counts requests, not finished files
        let (tmp, resp) = try await session.download(from: url, delegate: ProgressDelegate { [weak self] got, total in
            Task { @MainActor in
                self?.bytesReceived = got
                self?.progress = total > 0 ? Double(got) / Double(total) : 0
            }
        })
        guard let h = resp as? HTTPURLResponse else { throw VaultError.http(0) }
        guard h.statusCode == 200 else { throw VaultError.http(h.statusCode) }
        // Signed out: the site redirects to the login page, which arrives as HTML.
        // A web page instead of the zip: the login page (signed out) or Cloudflare's robot check.
        // Saves what came back (status, address, headers' names, page title; no page content) to
        // Documents/vault_download.json.
        if (h.mimeType ?? "").contains("html") || h.url?.path.contains("login") == true {
            let html = String(decoding: (try? FileHandle(forReadingFrom: tmp).read(upToCount: 200_000)) ?? Data(), as: UTF8.self).lowercased()
            try? FileManager.default.removeItem(at: tmp)
            let bot = Self.isBotCheck(html, h)
            let login = h.url?.path.contains("login") == true || html.contains("name=\"password\"")
            let d: [String: Any] = ["time": Date().timeIntervalSince1970, "item": item.id, "status": h.statusCode,
                                    "finalURL": h.url?.absoluteString ?? "", "mime": h.mimeType ?? "",
                                    "pageTitle": Self.pageTitle(html), "botCheck": bot, "loginForm": login,
                                    "headers": h.allHeaderFields.keys.map { "\($0)" }.sorted()]
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            if let j = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted]) { try? j.write(to: docs.appendingPathComponent("vault_download.json")) }
            if bot { throw VaultError.botCheck }
            if login { signedIn = false; throw VaultError.notSignedIn }
            throw VaultError.notAZip
        }
        let head = ((try? FileHandle(forReadingFrom: tmp).read(upToCount: 16)) ?? nil) ?? Data()
        let isZip = head.starts(with: [0x50, 0x4B, 0x03, 0x04])
        let audioExt = isZip ? nil : Self.audioExtension(head: head, response: h)
        guard isZip || audioExt != nil else {
            // Keep a note of what came instead (type, suggested name, first bytes; no content).
            let size = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? 0
            let d: [String: Any] = ["time": Date().timeIntervalSince1970, "item": item.id, "status": h.statusCode,
                                    "finalURL": h.url?.absoluteString ?? "", "mime": h.mimeType ?? "",
                                    "suggestedName": h.suggestedFilename ?? "", "bytes": size,
                                    "firstBytes": head.map { String(format: "%02x", $0) }.joined(separator: " "),
                                    "headers": h.allHeaderFields.keys.map { "\($0)" }.sorted()]
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            if let j = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted]) { try? j.write(to: docs.appendingPathComponent("vault_download.json")) }
            try? FileManager.default.removeItem(at: tmp)
            throw VaultError.notAZip
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: tmp, to: dest)
        progress = 1
        return audioExt
    }

    /// The extension for a downloaded audio file: from the name the site suggests, else the first bytes.
    nonisolated static func audioExtension(head: Data, response: HTTPURLResponse) -> String? {
        let named = ((response.suggestedFilename ?? "") as NSString).pathExtension.lowercased()
        let b = [UInt8](head)
        let looksAudio = b.starts(with: Array("ID3".utf8)) || (b.count > 1 && b[0] == 0xFF && b[1] & 0xE0 == 0xE0)
            || (b.count >= 8 && Array(b[4..<8]) == Array("ftyp".utf8)) || b.starts(with: Array("RIFF".utf8))
            || b.starts(with: Array("fLaC".utf8)) || (response.mimeType ?? "").hasPrefix("audio/")
        guard looksAudio else { return nil }
        if audioExtensions.contains(named) { return named }
        if b.count >= 8 && Array(b[4..<8]) == Array("ftyp".utf8) { return "m4a" }
        if b.starts(with: Array("RIFF".utf8)) { return "wav" }
        if b.starts(with: Array("fLaC".utf8)) { return "flac" }
        return "mp3"
    }
}

/// Reports download progress (bytes so far, expected total or -1).
private final class ProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let onProgress: (Int64, Int64) -> Void
    init(_ f: @escaping (Int64, Int64) -> Void) { onProgress = f }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
