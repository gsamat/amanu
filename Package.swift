// swift-tools-version:6.0
import Foundation
import PackageDescription

let tinyASR = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/tinyasr").path

let package = Package(
    name: "amanu",
    platforms: [.macOS("14.2")],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.7.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "amanu",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Sparkle", package: "Sparkle"),
                "WhisperFramework",
                "TranscribeCppFramework",
                "AmanuObjC",
                "CTinyASR",
            ],
            // Sparkle is a framework, and `make app` puts it in
            // Contents/Frameworks. SwiftPM builds a bare executable and has no
            // idea a bundle is coming, so the search path it would need at
            // runtime has to be stated here.
            linkerSettings: [
                .unsafeFlags(["-L", tinyASR]),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        // Stable v1.9.4 and nightly b5130 are the same signed upstream commit
        // (927cfce), but the stable release was published without artifacts.
        // b5130 is therefore the official universal XCFramework for v1.9.4.
        .binaryTarget(
            name: "WhisperFramework",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5130/whisper-b5130-xcframework.zip",
            checksum: "033a43b0174e8cf9b366f72e4a428cdcf126f93ad1c87d3fa119a96bed6f231a"
        ),
        // Handy's native ggml runtime. It supports GigaAM-v4 (Zapformer) GGUF
        // models and native long-form chunking on Metal and CPU without
        // embedding Python, PyTorch or ONNX Runtime.
        .binaryTarget(
            name: "TranscribeCppFramework",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/TranscribeCpp.xcframework.zip",
            checksum: "f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd"
        ),
        .systemLibrary(name: "CTinyASR"),
        // Objective-C only because Swift cannot catch an NSException; see
        // AmanuObjC.h.
        .target(name: "AmanuObjC"),
        .testTarget(
            name: "amanuTests",
            dependencies: ["amanu"]
        ),
    ]
)
