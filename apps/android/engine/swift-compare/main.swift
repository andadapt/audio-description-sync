// Runs the iPhone app's own engine files on sound made by the Java tests, and writes what it finds for
// SwiftCompare.java to check. Built by test.sh together with the originals in apps/ios/Shared.
// usage: swift-compare <folder>
import Foundation

/// The one value the engine files take from Narration.swift, which needs Apple's language model tools to
/// compile. Nothing compared here uses it.
let NARRATION_MIN_TAIL = 0.25

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
func floats(_ name: String) throws -> [Float] {
    let d = try Data(contentsOf: dir.appendingPathComponent(name))
    return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}
func lines(_ name: String) throws -> [String] {
    try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8).split(separator: "\n").map(String.init)
}
func write(_ out: [String], _ name: String) throws {
    try (out.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
}
func num(_ v: Double?) -> String { v.map { String(format: "%.9f", $0) } ?? "-" }

// 1. Fingerprints: the files as the app saves them, and look-ups.
let sources = ["E01", "E02", "E03"].map { dir.appendingPathComponent("season/\($0).wav") }
let javaDir = dir.appendingPathComponent("java-fp")
let readable = FingerprintCatalog.isSaved(files: sources, dir: javaDir)
let (cat, _) = try await FingerprintCatalog.loadOrBuild(files: sources, dir: dir.appendingPathComponent("swift-fp"))
let (fromJava, rebuilt) = try await FingerprintCatalog.loadOrBuild(files: sources, dir: javaDir)
try write(["\(readable && !rebuilt)", "\(cat.hashCount)", "\(fromJava.hashCount)"], "swift-files.txt")
var found: [String] = []
for name in try lines("queries.txt") {
    if let m = cat.query(try floats(name)) {
        found.append("\(name) \(m.episode) \(num(m.time)) \(m.votes) \(num(m.verify)) \(m.runnerUp)")
    } else { found.append("\(name) -") }
}
try write(found, "swift-queries.txt")

// 2 and 3. Viewings, replayed through the sync engine, and the speed conversion on its own.
let chunk = Int(0.1 * SR)
let spoken = try lines("narration.txt").map { l in let f = l.split(separator: " ").map { Double($0)! }; return (start: f[0], end: f[1]) }
for i in 0..<Int(try lines("scenarios.txt")[0])! {
    let engine = SyncEngine(catalog: cat)
    var log: [String] = []
    engine.onEvent = { e in
        log.append([e.kind, e.state, "\(e.confident ?? false)", e.episode ?? "-", num(e.micTime), num(e.wall), num(e.position)].joined(separator: "|"))
    }
    for o in try lines("s\(i)-options.txt") {
        switch o {
        case "settle": engine.settleSeconds = SETTLE_S
        case "adverts": engine.detectAdverts = true
        case "speed": engine.matchSpeed = true
        case "narration": engine.narration = [spoken, spoken, spoken]
        case _ where o.hasPrefix("only "): engine.onlyEpisode = Int(o.dropFirst(5))
        case _ where o.hasPrefix("start "): engine.startVariant(.named(String(o.dropFirst(6))))
        default: fatalError(o)
        }
    }
    let x = try floats("s\(i).f32")
    var actions = try lines("s\(i)-actions.txt").map { $0.split(separator: " ").map(String.init) }
    for a in stride(from: 0, to: x.count, by: chunk) {
        while let next = actions.first, Double(next[0])! <= Double(a) / SR + 1e-9 {
            switch next[1] {
            case "pause": engine.pause()
            case "resume": engine.resync(nearLast: true)
            case "resync": engine.resync(nearLast: false)
            default: engine.noteGap(seconds: Double(next[2])!)
            }
            actions.removeFirst()
        }
        let b = min(x.count, a + chunk)
        engine.append(Array(x[a..<b]), wallAtEnd: Double(b) / SR)
    }
    try write(log, "swift-s\(i).txt")
}
let heard = try floats("warp.f32")
for (v, variant) in SpeedVariant.all.enumerated() where v > 0 {
    let w = SpeedWarp(variant)
    var out: [Float] = []
    for a in stride(from: 0, to: heard.count, by: 1600) { out += w.process(Array(heard[a..<min(heard.count, a + 1600)])) }
    try out.withUnsafeBytes { Data($0) }.write(to: dir.appendingPathComponent("swift-warp\(v).f32"))
}

// 4. Subtitles.
for i in 0..<6 {
    let srt = try String(contentsOf: dir.appendingPathComponent("t\(i).srt"), encoding: .utf8)
    let phrases = try lines("t\(i)-phrases.txt").map { p in
        TranscriptSegment(text: p, start: 0, end: 0, words: p.split(separator: " ").map { TimedWord(text: String($0), start: 0, end: 0) })
    }
    try write(subtitleTokens(srt: srt), "swift-t\(i)-words.txt")
    try write(subtitleMatchFractions(segments: phrases, srt: srt).map { num($0) }, "swift-t\(i)-shares.txt")
}
