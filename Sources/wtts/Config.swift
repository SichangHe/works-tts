import CSpeechClean
import Foundation

// The text cleanup and its config: one Rust library shared with the server of the voice web app (SichangHe/agent_manager zulip-voice/speech-clean),
// its built-in defaults overlaid with the user's `~/.config/wtts/config.toml` (or `$WTTS_CONFIG`).
// 🧑 "Mac TTS should share some sort of. Dot file config file with AMH in some way to configure how to pre process. The. Text before sending them to the TTS model."

func warn(_ msg: String) { FileHandle.standardError.write(Data("wtts: \(msg)\n".utf8)) }

/// `text` without trailing paragraph marks (U+2029, and spaces around them), and whether there were any. Callers (nvim_zulip, the server's relay) append one
/// to the last chunk of each paragraph or bullet, since a `--lines` line cannot hold a newline.
func splitParagraphMark(_ text: String) -> (text: String, paragraph: Bool) {
    let bytes = Array(text.utf8), kept = sc_before_paragraph_mark(bytes, bytes.count)
    return kept < 0 ? (text, false) : (String(decoding: bytes[..<kept], as: UTF8.self), true)
}

/// One text for the engine; `pauseMs` on the last step of a run or clause.
struct Step {
    let chinese: Bool, text: String, pauseMs: UInt32?
}

/// The library's text given back and copied.
private func take(_ text: UnsafeMutablePointer<CChar>?) -> String {
    guard let text else { return "" }
    defer { sc_free_text(text) }
    return String(cString: text)
}

/// The cleanup rules of one state of the config file.
final class Cleaner {
    private let handle: OpaquePointer

    init(user: String, path: String) {
        var problems: UnsafeMutablePointer<CChar>?
        let bytes = Array(user.utf8)
        handle = sc_new(bytes, bytes.count, &problems)
        for line in take(problems).split(separator: "\n") { warn("\(path): \(line)") }
    }

    deinit { sc_free(handle) }

    func clean(_ text: String) -> String {
        let bytes = Array(text.utf8)
        return take(sc_clean(handle, bytes, bytes.count))
    }

    /// What the engine is asked to speak for `text`: language runs, Chinese clauses and questions apart (the library's `pace.rs`).
    func steps(_ text: String) -> [Step] {
        let bytes = Array(clean(text).utf8)
        return take(sc_steps(handle, bytes, bytes.count)).split(separator: "\u{1e}").compactMap { step in
            guard let cut = step.firstIndex(of: "\u{1f}") else { return nil }
            let head = step[..<cut]
            return Step(chinese: head.first == "z", text: String(step[step.index(after: cut)...]), pauseMs: UInt32(head.dropFirst()))
        }
    }

    func joiner(rate: Int) -> SpeechJoiner { SpeechJoiner(sc_join_new(handle, UInt32(rate))) }
}

/// Joins the engine's audio of one text: silence trimmed, the server's pauses between.
final class SpeechJoiner {
    private var handle: OpaquePointer?

    fileprivate init(_ handle: OpaquePointer?) { self.handle = handle }

    deinit { if handle != nil { _ = finish(paragraph: false) } }

    func sentence(_ audio: [Float], text: String) {
        let bytes = Array(text.utf8)
        sc_join_sentence(handle, audio, audio.count, bytes, bytes.count)
    }

    func endPart(pauseMs: UInt32) { sc_join_end_part(handle, pauseMs) }

    /// The joined audio, empty when there was nothing to speak. The joiner is used up.
    func finish(paragraph: Bool) -> [Float] {
        guard let joiner = handle else { return [] }
        handle = nil
        var n = 0
        guard let audio = sc_join_finish(joiner, paragraph, &n) else { return [] }
        defer { sc_free_audio(audio, n) }
        return Array(UnsafeBufferPointer(start: audio, count: n))
    }
}

func configPath() -> String {
    ProcessInfo.processInfo.environment["WTTS_CONFIG"].flatMap { $0.isEmpty ? nil : $0 }
        ?? NSHomeDirectory() + "/.config/wtts/config.toml"
}

nonisolated(unsafe) private var cleanerCache: (key: String, cleaner: Cleaner)?

/// The rules in effect now; re-read whenever the user file's modification time changes, so edits apply to the next call.
func currentCleaner() -> Cleaner {
    let path = configPath()
    let mtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?.timeIntervalSince1970
    let key = path + "@" + (mtime.map { String($0) } ?? "none")
    if let c = cleanerCache, c.key == key { return c.cleaner }
    var user = ""
    if mtime != nil {
        do { user = try String(contentsOfFile: path, encoding: .utf8) } catch { warn("\(path): \(error); using the default cleanup rules") }
    }
    let cleaner = Cleaner(user: user, path: path)
    cleanerCache = (key, cleaner)
    return cleaner
}
