import CSpeechClean
import Foundation

// The text cleanup and its config: one Rust library shared with the server of the voice web app (SichangHe/agent_manager zulip-voice/speech-clean),
// its built-in defaults overlaid with the user's `~/.config/wtts/config.toml` (or `$WTTS_CONFIG`).
// 🧑 "Mac TTS should share some sort of. Dot file config file with AMH in some way to configure how to pre process. The. Text before sending them to the TTS model."

func warn(_ msg: String) { FileHandle.standardError.write(Data("wtts: \(msg)\n".utf8)) }

/// Marks the end of a paragraph or bullet at the end of a text: callers (nvim_zulip, the server's relay) append it to the last chunk of each block,
/// since a `--lines` line cannot hold a newline. U+2029 PARAGRAPH SEPARATOR.
let paragraphMark: Character = "\u{2029}"

/// `text` without trailing paragraph marks (and spaces around them), and whether there were any.
func splitParagraphMark(_ text: String) -> (text: String, paragraph: Bool) {
    var t = Substring(text), found = false
    while let last = t.last, last == paragraphMark || last.isWhitespace {
        if last == paragraphMark { found = true }
        t = t.dropLast()
    }
    return (found ? String(t) : text, found)
}

/// Whether the sentence `text` ends with a question mark (closing brackets and quotes may follow).
func endsWithQuestion(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: CharacterSet(charactersIn: ")]）】\"'”’」』»›").union(.whitespacesAndNewlines))
    return t.hasSuffix("?") || t.hasSuffix("？")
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
    var questionMs: Int { Int(sc_question_ms(handle)) }
    var paragraphMs: Int { Int(sc_paragraph_ms(handle)) }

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
