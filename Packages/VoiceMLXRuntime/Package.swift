// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "VoiceMLXRuntime",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "VoiceMLXRuntime", targets: ["VoiceMLXRuntime"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/Neywa-Labs/mlx-audio-swift.git",
            exact: "0.2.2"
        ),
        // Not 0.33.1: its release builds run MLX's debug-only graph checks, which
        // nearly doubles Qwen3-TTS synthesis time. Fixed upstream after 0.33.1 by
        // ml-explore/mlx-swift#537, so take the next release that includes it.
        .package(
            url: "https://github.com/ml-explore/mlx-swift.git",
            exact: "0.33.0"
        ),
        .package(
            url: "https://github.com/huggingface/swift-huggingface.git",
            exact: "1.0.2"
        ),
        .package(
            url: "https://github.com/huggingface/swift-transformers.git",
            exact: "1.4.0"
        ),
    ],
    targets: [
        .target(
            name: "VoiceMLXRuntime",
            dependencies: [
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLXAudioTTS", package: "mlx-audio-swift"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Hub", package: "swift-transformers"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            swiftSettings: [
                .unsafeFlags(["-enable-library-evolution"]),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ]
        ),
        .testTarget(
            name: "VoiceMLXRuntimeTests",
            dependencies: [
                "VoiceMLXRuntime",
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
            ]
        ),
    ]
)
