// swift-tools-version: 6.2
import PackageDescription
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path

let package = Package(
    name: "Altranscribe",
    defaultLocalization: "en",
    // The core also builds for iPhone and iPad, without the engines that only run on a Mac.
    platforms: [.macOS(.v26), .iOS("27.0")],
    products: [.executable(name: "Altranscribe", targets: ["Altranscribe"]),
               .library(name: "AltranscribeCore", targets: ["AltranscribeCore"])],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.7", traits: []),
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", exact: "0.2.2"),
        // Named here as well, because the app uses MLX directly; scripts/build-app.sh compiles its shaders.
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.33.1")
    ],
    targets: [
        .binaryTarget(
            name: "SherpaOnnxMacOS",
            url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v1.13.8-macos-static.xcframework.zip",
            checksum: "93f7a064abe99e0d6185a88c5b36ce18c4bff35cd0d5e4e81f81151de8e3e7e5"
        ),
        .binaryTarget(
            name: "OnnxruntimeMacOS",
            url: "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.1/onnxruntime-macos-static-xcframework-1.28.1.xcframework.zip",
            checksum: "38c9a1e8bcf2497ff5eb721195743e4b4367ade3cd1eb9869c0cfd1bd367c36b"
        ),
        .target(
            name: "WhisperBridge",
            cxxSettings: [.unsafeFlags(["-I\(root)/.build/whisper-src/include", "-I\(root)/.build/whisper-src/ggml/include"])],
            linkerSettings: [
                .unsafeFlags(["\(root)/.build/native/libAltranscribeWhisper.a"]),
                .linkedFramework("Accelerate"), .linkedFramework("Metal"),
                .linkedFramework("MetalKit"), .linkedFramework("Foundation"), .linkedLibrary("c++")
            ]
        ),
        .target(name: "AltranscribeCore", dependencies: [
                    .target(name: "WhisperBridge", condition: .when(platforms: [.macOS])),
                    .target(name: "SherpaOnnxMacOS", condition: .when(platforms: [.macOS])),
                    .target(name: "OnnxruntimeMacOS", condition: .when(platforms: [.macOS])),
                    .product(name: "FluidAudio", package: "FluidAudio", condition: .when(platforms: [.macOS])),
                    .product(name: "MLXAudioSTT", package: "mlx-audio-swift", condition: .when(platforms: [.macOS])),
                    .product(name: "MLX", package: "mlx-swift", condition: .when(platforms: [.macOS]))],
                resources: [.process("Resources")],
                linkerSettings: [.linkedFramework("CoreML")]),
        .executableTarget(name: "Altranscribe", dependencies: ["AltranscribeCore"]),
        .testTarget(name: "AltranscribeCoreTests", dependencies: ["AltranscribeCore"]),
        .testTarget(name: "AltranscribeAppTests", dependencies: ["Altranscribe"])
    ],
    cxxLanguageStandard: .cxx17
)
