import Foundation

// Runs `Sources/wtts/Mandarin.swift` over tests/zh-vectors.json (phonemes of the server's `zh_g2p.g2p`); prints only failures.
// usage: zh-test VECTORS.json
struct Vectors: Decodable {
    struct Case: Decodable { let `in`: String; let out: String }
    let cases: [Case]
}
let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
var failed = 0
for c in vectors.cases {
    let got = mandarin.phonemes(c.in)
    if got != c.out { print("\(c.in.debugDescription)\n  got  \(got)\n  want \(c.out)"); failed += 1 }
}
print("\(vectors.cases.count - failed)/\(vectors.cases.count) match")
exit(failed == 0 ? 0 : 1)
