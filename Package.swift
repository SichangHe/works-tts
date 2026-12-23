// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "wtts",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "wtts", targets: ["wtts"])],
    dependencies: [
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", revision: "e0de9e79d69c24a1277982bb3d8fafc4da5ce035"),
        // mlx-swift 0.33.1 rewrote the kernel the Metal 3.1 build patch (scripts/build) targets: pinned, as in works-stt
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.33.0"),
    ],
    targets: [
        .target(name: "CSpeechClean"),
        .executableTarget(
            name: "wtts",
            dependencies: [
                "CSpeechClean",
                .product(name: "MLXAudioTTS", package: "mlx-audio-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
            ],
            linkerSettings: [.unsafeFlags(["\(Context.packageDirectory)/.speech-clean/libspeech_clean.a"])]   // built by scripts/speech-clean
        ),
    ]
)
