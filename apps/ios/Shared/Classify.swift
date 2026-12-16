// Label transcript lines as audio-description narration or programme dialogue
// using Apple's on-device language model (Foundation Models), from wording alone.

import Foundation
import FoundationModels

@Generable
enum LineKind: String, Codable {
    case narration
    case dialogue
}

@Generable
struct LineLabel {
    @Guide(description: "The line number from the input")
    var line: Int
    var kind: LineKind
}

@Generable
struct BatchLabels {
    var labels: [LineLabel]
}

struct ClassifiedLine: Codable {
    let index: Int
    let text: String
    let kind: String   // narration, dialogue, unknown, refused
}

// Examples are invented and belong to no particular show, so the test shows stay unseen
// and the prompt works for any TV show or film.
let classifyInstructions = """
You sort lines from the soundtrack of a TV show or film that has audio description.
narration = the describer telling a blind viewer what is on screen. It is usually short, \
present tense and third person, and names characters or says he/she/they. The describer \
also reads out text that appears on screen: titles, credits, channel or studio cards, \
signs, captions, text messages, letters and warnings.
Examples of narration:
Maya steps inside.
He drops the keys.
Later, at the hospital.
The two friends exchange a look.
She smiles and waves.
A text from Dad reads: running late.
A sign reads: closed for repairs.
Directed by Jane Smith.
Executive producers Tom Reed and Ana Cruz.
A Northwind Studios production.
The following programme contains strong language.
dialogue = words spoken by characters to each other or to the audience: questions, \
opinions, jokes, commands, first or second person, news reports, songs. \
Examples of dialogue:
Okay.
This is ridiculous.
Where are we going?
I told you he'd come back.
Good evening, here is the news.
"""

/// Credit wording that characters almost never say. A phrase with this wording that isn't in
/// the subtitles is the describer reading the credits, whatever the language model thinks.
func isCreditLine(_ text: String) -> Bool {
    text.range(of: #"\b(directed by|written by|produced by|created by|developed by|music by|story by|edited by|casting by|teleplay by|screenplay by|executive producers?|co-executive producers?|associate producers?|supervising producers?|director of photography|animation directors?|starring|in association with|has been described by|audio described by|narrated by)\b"#,
               options: [.regularExpression, .caseInsensitive]) != nil
}

/// Apple's model refuses requests for a while when an app asks too often or from the background.
func isRateLimit(_ error: Error) -> Bool {
    if case LanguageModelError.rateLimited = error { return true }
    return "\(error)".localizedCaseInsensitiveContains("rate limit")
}

/// The language model failed on some lines (anything but a refusal), so an episode's results
/// shouldn't be saved as finished.
struct LanguageModelFailure: LocalizedError {
    let count: Int, sample: String
    var errorDescription: String? { "Apple Intelligence couldn't label \(count) phrase\(count == 1 ? "" : "s") (\(sample))" }
}

func languageModelStatus() -> String {
    switch SystemLanguageModel.default.availability {
    case .available: return "available"
    case .unavailable(let reason): return "unavailable: \(reason)"
    }
}

/// Classify lines in batches. Returns one label per input line.
let textAnswerFormat = """

Reply with one line per input line, exactly in the form "<number> narration" or \
"<number> dialogue", and nothing else.
"""

/// `stopOnError`: after a line fails (other than a refusal or rate limit, which wait), leave the rest
/// unasked, marked as errors: the whole episode is redone anyway, and each further line would retry
/// and fail in turn (with the model unavailable, about 2 s a line: a quarter of an hour for 500 lines).
func classifyLines(_ lines: [String], batchSize: Int = 12, structured: Bool = false, stopOnError: Bool = false,
                   progress: (@Sendable (Int) -> Void)? = nil,
                   waiting: (@Sendable (Bool) -> Void)? = nil) async -> [ClassifiedLine] {
    var out: [ClassifiedLine] = []
    let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
    var start = 0
    var waits = 0, failures = 0
    while start < lines.count {
        let end = min(lines.count, start + batchSize)
        let prompt = (start..<end).map { "\($0 - start + 1). \(lines[$0])" }.joined(separator: "\n")
        var kinds = [String](repeating: "unknown", count: end - start)
        do {
            let session = LanguageModelSession(model: model, instructions: classifyInstructions + textAnswerFormat)
            if structured {
                let r = try await session.respond(to: "Label these lines:\n" + prompt, generating: BatchLabels.self)
                for l in r.content.labels where l.line >= 1 && l.line <= end - start {
                    kinds[l.line - 1] = l.kind.rawValue
                }
            } else {
                // Plain-text answers: the permissive guardrail applies to String responses.
                let r = try await session.respond(to: "Label these lines:\n" + prompt)
                for row in r.content.split(whereSeparator: \.isNewline) {
                    let parts = row.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    guard parts.count >= 2, let n = Int(parts[0]), n >= 1, n <= end - start else { continue }
                    let k = parts[1].lowercased()
                    if k.hasPrefix("n") { kinds[n - 1] = "narration" } else if k.hasPrefix("d") { kinds[n - 1] = "dialogue" }
                }
            }
        } catch LanguageModelError.guardrailViolation {
            kinds = kinds.map { _ in "refused" }
        } catch LanguageModelError.refusal {
            kinds = kinds.map { _ in "refused" }
        } catch {
            if Task.isCancelled { kinds = kinds.map { _ in "error: cancelled" } }
            else if isRateLimit(error) {
                processingLog("rate limited (wait \(waits)): \(error)")
                // Apple rate-limits the model while the app isn't on screen. Wait (2 s, doubling to
                // 30 s) and ask again, for as long as it takes; never record it as an answer.
                waiting?(true)
                try? await Task.sleep(for: .seconds(min(30, 2 << min(waits, 4))))
                waits += 1
                continue
            } else if failures < 2 {
                processingLog("language model error (try \(failures + 1)): \(error)")
                failures += 1
                try? await Task.sleep(for: .seconds(1))
                continue
            } else {
                kinds = kinds.map { _ in "error: \(error)" }
            }
        }
        if waits > 0 { waiting?(false) }
        waits = 0; failures = 0
        for i in start..<end { out.append(ClassifiedLine(index: i, text: lines[i], kind: kinds[i - start])) }
        progress?(end)
        start = end
        if stopOnError, let e = kinds.first(where: { $0.hasPrefix("error") }) {
            for i in start..<lines.count { out.append(ClassifiedLine(index: i, text: lines[i], kind: e)) }
            break
        }
    }
    return out
}

/// Diagnostics: a line with the time appended to Documents/processing_log.txt (read it from the Mac
/// with devicectl). Kept under 1 MB.
func processingLog(_ msg: String) {
    let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("processing_log.txt")
    let line = ISO8601DateFormatter().string(from: Date()) + " " + msg + "\n"
    if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
        try? FileManager.default.removeItem(at: url)
    }
    if let fh = try? FileHandle(forWritingTo: url) {
        _ = try? fh.seekToEnd(); try? fh.write(contentsOf: Data(line.utf8)); try? fh.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}
