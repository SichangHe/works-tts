import Foundation

// Runs `Sources/wtts/Mandarin.swift` over tests/zh-vectors.json (phonemes of the server's `zh_g2p.g2p`); prints only failures.
// Fails too when the first text takes longer than `firstMaxMs`, the tables' loading included: it took 14 s until 2026-12-23, and the Neovim plugin gives up after 8 s.
// usage: zh-test VECTORS.json
struct Vectors: Decodable {
    struct Case: Decodable { let `in`: String; let out: String }
    let cases: [Case]
}
let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
let firstMaxMs = 1000
var failed = 0
func ms(_ body: () -> Void) -> Int { let t = Date(); body(); return Int(Date().timeIntervalSince(t) * 1000) }
let first = ms { _ = mandarin.phonemes("你好。") }, unknown = ms { _ = mandarin.phonemes("魑魅鑫淼燚焱去了犇羴鱻。") }
print("first text \(first) ms, first unknown word \(unknown) ms")
if first + unknown > firstMaxMs { print("too slow: more than \(firstMaxMs) ms"); failed += 1 }
for c in vectors.cases {
    let got = mandarin.phonemes(c.in)
    if got != c.out { print("\(c.in.debugDescription)\n  got  \(got)\n  want \(c.out)"); failed += 1 }
}
print("\(vectors.cases.count) texts, \(failed) failures")
exit(failed == 0 ? 0 : 1)
