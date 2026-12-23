import Foundation
@preconcurrency import MLX
@preconcurrency import MLXAudioCore
import MLXAudioTTS

let usage = """
    usage: wtts [-o FILE.wav] [TEXT...]   speak TEXT (or stdin) aloud, or write it to FILE.wav
           wtts --lines DIR               keep the model loaded; each stdin line becomes DIR/N.wav, whose path is printed
           wtts --clean                   print the text each stdin line is spoken as
    Kokoro-82M on the GPU through MLX/Metal; English voice `af_heart`, Mandarin runs voice `zf_xiaoxiao`, phonemized as the server does (`Mandarin.swift`).
    """

/// Text cut into `(isChinese, run)` pieces in order, matching `split_chinese` in the server's `audio-service.py`:
/// a Chinese run starts and ends with a Han character and keeps CJK punctuation, digits, and spaces inside it.
func splitChinese(_ text: String) -> [(Bool, String)] {
    let han = "\\p{Script=Han}"
    let inner = "\\x{3000}-\\x{303f}\\x{ff00}-\\x{ffef}"
    let run = try! Regex("[\(han)](?:[\(han)\(inner)0-9\\s]*[\(han)\(inner)])?")
    var pieces: [(Bool, String)] = []
    var at = text.startIndex
    for m in text.matches(of: run) {
        let gap = String(text[at..<m.range.lowerBound])
        if !gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { pieces.append((false, gap)) }
        pieces.append((true, String(text[m.range])))
        at = m.range.upperBound
    }
    let tail = String(text[at...])
    if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { pieces.append((false, tail)) }
    return pieces
}

/// `text` cut at sentence ends (then commas, then spaces) into pieces of at most `limit` characters:
/// Kokoro takes at most 510 phoneme tokens per call, and the server's pipeline splits long text the same way.
/// A `.` ends a sentence only before whitespace or the end, so versions (`0.12.1`), IPs and `v2.0` stay whole.
func sentences(_ text: String, limit: Int = 200) -> [String] {
    var out: [String] = [], cur = ""
    func flush() { let t = cur.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty { out.append(t) }; cur = "" }
    let chars = Array(text)
    for (i, ch) in chars.enumerated() {
        cur.append(ch)
        if ".!?;。！？；\n".contains(ch) && (ch != "." || chars.dropFirst(i + 1).first?.isWhitespace != false) { flush() }
        else if cur.count >= limit, ",，、 ".contains(ch) { flush() }
        else if cur.count >= limit * 2 { flush() }
    }
    flush()
    return out
}

/// Kokoro synthesis of `phonemes` as they are: with no text processor, `KokoroModel` tokenizes its input directly.
func generateFromPhonemes(_ model: SpeechGenerationModel, _ phonemes: String, voice: String) async throws -> MaterializedArray {
    guard let kokoro = model as? KokoroModel else { throw AudioGenerationError.invalidInput("wtts needs a Kokoro model") }
    let processor = kokoro.textProcessor
    kokoro.setTextProcessor(nil)
    defer { kokoro.setTextProcessor(processor) }
    return try await kokoro.generate(text: phonemes, voice: voice, refAudio: nil, refText: nil, language: nil,
        generationParameters: kokoro.defaultGenerationParameters)
}

// 🧑 "use pretty much the same thing as the server currently uses"
/// Speak `text` into one 24 kHz mono waveform, like the server's `speak`.
func synthesize(_ model: SpeechGenerationModel, _ raw: String) async throws -> [Float] {
    let (text, paragraph) = splitParagraphMark(raw)
    let rules = currentCleaner()
    var samples: [Float] = []
    var gapMs = 0  // silence owed after the last sentence: [pauses] question_ms after a question
    func silence(_ ms: Int) { samples += [Float](repeating: 0, count: model.sampleRate * ms / 1000) }
    for (isChinese, run) in splitChinese(rules.clean(text)) {
        for piece in sentences(run, limit: isChinese ? 60 : 200) {
            silence(gapMs)
            // 🧑 "Chinese ... still uses a horrible accent": Kokoro's own `zh` G2P is a per-character neural model without tones sandhi or phrases; feed it the server's phonemes instead.
            let audio = try await isChinese
                ? generateFromPhonemes(model, mandarin.phonemes(piece), voice: "zf_xiaoxiao")
                : model.generate(text: piece, voice: "af_heart", refAudio: nil, refText: nil, language: nil)
            samples += audio.asArray(Float.self)
            gapMs = endsWithQuestion(piece) ? rules.questionMs : 0
        }
    }
    if !samples.isEmpty { silence(paragraph ? max(gapMs, rules.paragraphMs) : gapMs) }  // a question that ends a paragraph gets the longer gap, not both
    return samples
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("wtts: \(msg)\n".utf8))
    exit(2)
}

// 🧑 "Do any of our stuff leak memory? Such as the TTS"
/// Freed GPU buffers MLX may keep for reuse. Its default is near all of RAM, and each sentence length needs new buffer sizes,
/// so a long-lived `--lines` engine grew to 26 GB. On an M3, 256 MB rendered about as fast as 1 GB (`scripts/soak`).
let cacheLimitBytes = 256 << 20

@main
struct WTTS {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        if args.first == "-h" || args.first == "--help" { print(usage); exit(0) }
        if args.first == "--clean" {   // the text each line is spoken as, without the model
            while let line = readLine() { print(currentCleaner().clean(line)) }
            exit(0)
        }
        do {
            Memory.cacheLimit = cacheLimitBytes
            let model = try await TTS.loadModel(modelRepo: "mlx-community/Kokoro-82M-bf16")
            if args.first == "--lines" {
                guard args.count == 2 else { fail("--lines takes one DIR") }
                let dir = URL(fileURLWithPath: args[1])
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                print("ready"); fflush(stdout)
                var n = 0
                while let line = readLine() {
                    let out = dir.appendingPathComponent("\(n).wav")
                    n += 1
                    try AudioUtils.writeWavFile(samples: try await synthesize(model, line), sampleRate: model.sampleRate, fileURL: out)
                    print(out.path); fflush(stdout)
                }
            } else {
                var out: URL?
                if args.first == "-o" {
                    guard args.count >= 2 else { fail("-o takes FILE.wav") }
                    out = URL(fileURLWithPath: args[1])
                    args.removeFirst(2)
                }
                let text = args.isEmpty ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : args.joined(separator: " ")
                let samples = try await synthesize(model, text)
                guard !samples.isEmpty else { fail("no speech produced for this text") }
                let file = out ?? FileManager.default.temporaryDirectory.appendingPathComponent("wtts-\(getpid()).wav")
                try AudioUtils.writeWavFile(samples: samples, sampleRate: model.sampleRate, fileURL: file)
                if out == nil {
                    let player = try Process.run(URL(fileURLWithPath: "/usr/bin/afplay"), arguments: [file.path])
                    player.waitUntilExit()
                    try? FileManager.default.removeItem(at: file)
                }
            }
            // Skip C++ static destructors: works-stt saw MLX's Metal teardown segfault at exit on macOS 15.
            fflush(stdout)
            _exit(0)
        } catch {
            fail(error.localizedDescription)
        }
    }
}
