import Foundation
@preconcurrency import MLX
@preconcurrency import MLXAudioCore
import MLXAudioTTS

let usage = """
    usage: wtts [-o FILE.wav] [TEXT...]   speak TEXT (or stdin) aloud, or write it to FILE.wav
           wtts --lines DIR               keep the model loaded; each stdin line becomes DIR/N.wav, whose path is printed
           wtts --clean                   print the text each stdin line is spoken as
           wtts --play                    play the WAV file on stdin (16-bit or 32-bit float); told to stop (SIGTERM), it fades out instead of cutting the sound
    Kokoro-82M on the GPU through MLX/Metal; English voice `af_heart`, Mandarin runs voice `zf_xiaoxiao`, phonemized as the server does (`Mandarin.swift`).
    Cost: 0.3 to 0.8 GB of memory, short peaks up to 3.2 GB while it speaks (v0.4.9 on an M3); `--lines` holds the loaded model until its input ends.
    `--clean` and `--play` load no model.
    """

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

/// Kokoro without its text processor, so that it takes phonemes, and that processor, ready for English.
/// Heavy: loads the whole model into memory (the first time it also downloads it); call it once per process.
/// Left inside the model, the processor looks up its files again for every sentence, which can move the work to another thread (see `speakLines`).
func loadKokoro() async throws -> (KokoroModel, KokoroMultilingualProcessor) {
    guard let kokoro = try await TTS.loadModel(modelRepo: "mlx-community/Kokoro-82M-bf16") as? KokoroModel,
        let english = kokoro.textProcessor as? KokoroMultilingualProcessor
    else { throw AudioGenerationError.invalidInput("wtts needs a Kokoro model") }
    try await english.prepare(for: "en-us")
    kokoro.setTextProcessor(nil)
    return (kokoro, english)
}

// 🧑 "use pretty much the same thing as the server currently uses"
/// Speak `text` into one 24 kHz mono waveform, like the server's `speak`.
/// Heavy: runs the model on the GPU once per sentence; memory peaked at 3.2 GB (v0.4.9 on an M3).
func synthesize(_ model: KokoroModel, _ english: KokoroMultilingualProcessor, _ raw: String) async throws -> [Float] {
    let (text, paragraph) = splitParagraphMark(raw)
    let (joiner, steps) = try autoreleasepool {
        let rules = currentCleaner()
        return (rules.joiner(rate: model.sampleRate), try rules.steps(text).map { step in
            // Chinese needs a natural accent: Kokoro's own `zh` G2P is a per-character neural model without tones sandhi or phrases; feed it the server's phonemes instead.
            (step, try sentences(step.text, limit: step.chinese ? 60 : 200).map { piece in
                (piece, try step.chinese ? mandarin.phonemes(piece) : english.process(text: piece, language: "en-us"))
            })
        })
    }
    for (step, pieces) in steps {
        for (piece, phonemes) in pieces {
            let audio = try await model.generate(text: phonemes, voice: step.chinese ? "zf_xiaoxiao" : "af_heart", refAudio: nil, refText: nil,
                language: nil, generationParameters: model.defaultGenerationParameters)
            joiner.sentence(audio.asArray(Float.self), text: piece)
        }
        if let pause = step.pauseMs { joiner.endPart(pauseMs: pause) }
    }
    return joiner.finish(paragraph: paragraph)
}

/// Each stdin line becomes `dir`/N.wav, whose path is printed.
/// MLX leaves GPU queues and buffers behind for every thread it ran on. `main` waits for input on the main thread while speech runs on a pool thread,
/// which ends when idle, so each pause could leak some. This function waits and speaks on one pool thread. That thread never finishes, so Foundation's
/// temporary objects need the explicit `autoreleasepool`s here and in `synthesize`.
func speakLines(_ model: KokoroModel, _ english: KokoroMultilingualProcessor, to dir: URL) async throws {
    print("ready"); fflush(stdout)
    var n = 0
    while let line = readLine() {
        let samples = try await synthesize(model, english, line)
        try autoreleasepool {
            let out = dir.appendingPathComponent("\(n).wav")
            try AudioUtils.writeWavFile(samples: samples, sampleRate: model.sampleRate, fileURL: out)
            print(out.path); fflush(stdout)
        }
        n += 1
    }
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("wtts: \(msg)\n".utf8))
    exit(2)
}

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
        if args.first == "--play" {
            do { try playAndExit(FileHandle.standardInput.readDataToEndOfFile()) } catch { fail(error.localizedDescription) }
        }
        do {
            Memory.cacheLimit = cacheLimitBytes
            let (model, english) = try await loadKokoro()
            if args.first == "--lines" {
                guard args.count == 2 else { fail("--lines takes one DIR") }
                let dir = URL(fileURLWithPath: args[1])
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try await speakLines(model, english, to: dir)
            } else {
                var out: URL?
                if args.first == "-o" {
                    guard args.count >= 2 else { fail("-o takes FILE.wav") }
                    out = URL(fileURLWithPath: args[1])
                    args.removeFirst(2)
                }
                let text = args.isEmpty ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : args.joined(separator: " ")
                let samples = try await synthesize(model, english, text)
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
