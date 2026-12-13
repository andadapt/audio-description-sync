// Subtitles from OpenSubtitles (api.opensubtitles.com, REST v1). Used to tell the describer's
// narration apart from dialogue: lines that are in the subtitles are dialogue.
//
// The API key belongs to the app (consumer "AD Sync", created 2026-11-28 on the andadapt account,
// "Under development": 100 downloads a day without a user login). It is read from
// LocalResources/opensubtitles_key.txt, which is git-ignored and bundled into the app.
// Rules (official docs): every request sends Api-Key and a User-Agent; at most 5 requests a second
// per IP; downloads count when /download is called.
//
// Steps: find the show or film (/features), search its English subtitles per episode (/subtitles),
// then /download gives a temporary link to the .srt.
import Foundation

enum SubtitleError: Error, LocalizedError {
    case noKey, notFound(String), http(Int, String), quota(String)
    var errorDescription: String? {
        switch self {
        case .noKey: return "The app has no OpenSubtitles key."
        case .notFound(let s): return "OpenSubtitles has no match for \(s)."
        case .http(let c, let m): return "OpenSubtitles answered with error \(c)\(m.isEmpty ? "" : ": \(m)")."
        case .quota(let m): return "OpenSubtitles' daily download limit is used up. \(m)"
        }
    }
}

/// What a title name from AudioVault means: "South Park - Season 28 (2025)", "Dune (2021)".
struct TitleParts {
    let name: String
    let season: Int?
    let year: Int?

    init(_ s: String) {
        var t = s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)   // "[German Description]"
        var year: Int?
        if let r = t.range(of: #"\((\d{4})\)\s*$"#, options: .regularExpression) {
            year = Int(t[r].filter(\.isNumber)); t.removeSubrange(r)
        }
        var season: Int?
        if let r = t.range(of: #"(?i)[\s\-–:]*season\s+(\d+)\s*$"#, options: .regularExpression) {
            season = Int(t[r].filter(\.isNumber)); t.removeSubrange(r)
        }
        name = t.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "-–:")))
        self.season = season; self.year = year
    }
}

/// One version of an episode's subtitles on OpenSubtitles.
struct SubtitleVersion: Identifiable, Sendable, Codable {
    let fileID: Int
    let release: String          // e.g. "South.Park.S28E02.1080p.WEB.H264"
    let downloads: Int
    let hearingImpaired: Bool    // includes sound descriptions ([door slams])
    let trusted: Bool            // uploaded by someone OpenSubtitles trusts
    let uploaded: Date?
    var id: Int { fileID }
}

actor OpenSubtitles {
    static let shared = OpenSubtitles()
    private let api = URL(string: "https://api.opensubtitles.com/api/v1/")!
    private let key: String? = Bundle.main.url(forResource: "opensubtitles_key", withExtension: "txt")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
    private var lastRequest = Date.distantPast

    var hasKey: Bool { key?.isEmpty == false }

    private func request(_ path: String, query: [(String, String)] = [], body: [String: Any]? = nil) async throws -> [String: Any] {
        guard let key, !key.isEmpty else { throw SubtitleError.noKey }
        // At most 4 requests a second (the limit is 5).
        let wait = 0.25 - Date().timeIntervalSince(lastRequest)
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        lastRequest = Date()
        var c = URLComponents(url: api.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        // The docs ask for parameters in alphabetical order, lower case, to avoid redirects.
        if !query.isEmpty { c.queryItems = query.sorted { $0.0 < $1.0 }.map { URLQueryItem(name: $0.0, value: $0.1) } }
        var r = URLRequest(url: c.url!)
        r.setValue(key, forHTTPHeaderField: "Api-Key")
        r.setValue("ADSync v0.1", forHTTPHeaderField: "User-Agent")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        for attempt in 0..<3 {
            let (data, resp) = try await URLSession.shared.data(for: r)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if code == 429 && attempt < 2 { try await Task.sleep(for: .seconds(1.5)); continue }   // too fast: wait and retry
            if code == 406 || (code == 403 && path == "download") { throw SubtitleError.quota(json["message"] as? String ?? "") }
            guard code == 200 else { throw SubtitleError.http(code, json["message"] as? String ?? "") }
            return json
        }
        throw SubtitleError.http(429, "too many requests")
    }

    /// The OpenSubtitles feature (show or film) for a title name.
    func findFeature(_ parts: TitleParts, isShow: Bool) async throws -> (id: Int, imdb: Int?) {
        var q: [(String, String)] = [("query", parts.name.lowercased()), ("type", isShow ? "tvshow" : "movie")]
        if !isShow, let y = parts.year { q.append(("year", "\(y)")) }
        let j = try await request("features", query: q)
        let items = (j["data"] as? [[String: Any]]) ?? []
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let want = norm(parts.name)
        // Prefer an exact title match; otherwise the first result.
        let pick = items.first { norm((($0["attributes"] as? [String: Any])?["title"] as? String) ?? "") == want } ?? items.first
        guard let p = pick, let a = p["attributes"] as? [String: Any] else { throw SubtitleError.notFound(parts.name) }
        let id = Int(p["id"] as? String ?? "") ?? (a["feature_id"] as? Int) ?? 0
        let imdb = a["imdb_id"] as? Int
        return (id, imdb)
    }

    /// Every English version of an episode's (or the film's) subtitles, most downloaded first. Machine
    /// translations and "foreign parts only" files are left out. Searching costs no downloads.
    func versions(feature: (id: Int, imdb: Int?), season: Int?, episode: Int?) async throws -> [SubtitleVersion] {
        var q: [(String, String)] = [("languages", "en")]
        if let season, let episode {
            q += [("parent_feature_id", "\(feature.id)"), ("season_number", "\(season)"), ("episode_number", "\(episode)")]
        } else if let imdb = feature.imdb {
            q.append(("imdb_id", "\(imdb)"))
        } else {
            q.append(("id", "\(feature.id)"))
        }
        let j = try await request("subtitles", query: q)
        let items = ((j["data"] as? [[String: Any]]) ?? []).compactMap { $0["attributes"] as? [String: Any] }
        let iso = ISO8601DateFormatter()
        let out: [SubtitleVersion] = items.compactMap { a in
            guard (a["machine_translated"] as? Bool) != true, (a["ai_translated"] as? Bool) != true,
                  (a["foreign_parts_only"] as? Bool) != true,
                  let file = (a["files"] as? [[String: Any]])?.first?["file_id"] as? Int else { return nil }
            let release = ((a["release"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return SubtitleVersion(fileID: file, release: release.isEmpty ? "Unnamed version" : release,
                                   downloads: a["download_count"] as? Int ?? 0,
                                   hearingImpaired: a["hearing_impaired"] as? Bool ?? false,
                                   trusted: a["from_trusted"] as? Bool ?? false,
                                   uploaded: (a["upload_date"] as? String).flatMap { iso.date(from: $0) })
        }
        return out.sorted { $0.downloads > $1.downloads }
    }

    /// The best English subtitle file for an episode (or the film). Hearing-impaired versions come
    /// first: they mark speech in another language ("[in Sindarin]"), which finds translated subtitles
    /// the describer reads (Translations.swift), and their sound cues are ignored when matching.
    /// Order: trusted hearing-impaired, any hearing-impaired, then the most downloaded.
    func bestFile(feature: (id: Int, imdb: Int?), season: Int?, episode: Int?) async throws -> SubtitleVersion {
        guard let best = Self.preferred(try await versions(feature: feature, season: season, episode: episode))
        else { throw SubtitleError.notFound(episode.map { "episode \($0)" } ?? "this film") }
        return best
    }

    /// From versions sorted most downloaded first, the one to use (see `bestFile`).
    nonisolated static func preferred(_ versions: [SubtitleVersion]) -> SubtitleVersion? {
        versions.first { $0.hearingImpaired && $0.trusted } ?? versions.first { $0.hearingImpaired } ?? versions.first
    }

    /// Download one subtitle file as text. Returns the text and how many downloads remain today.
    func download(fileID: Int) async throws -> (srt: String, remaining: Int?) {
        let j = try await request("download", body: ["file_id": fileID])
        guard let link = (j["link"] as? String).flatMap(URL.init) else { throw SubtitleError.http(200, "no link") }
        let (data, resp) = try await URLSession.shared.data(from: link)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw SubtitleError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, "file") }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return (text, j["remaining"] as? Int)
    }
}
