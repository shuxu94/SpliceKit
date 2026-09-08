// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "whisper-transcriber",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.0"),
    ],
    targets: [
        .target(name: "WhisperTimingCore", path: "Sources/TimingCore"),
        .executableTarget(
            name: "whisper-transcriber",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                "WhisperTimingCore",
            ],
            path: "Sources",
            exclude: ["TimingCore"]
        ),
        // Fast, model-free regression executable for the sample-clock and
        // overlap ownership contracts used by the production helper.
        .executableTarget(
            name: "whisper-timing-tests",
            dependencies: ["WhisperTimingCore"],
            path: "Tests"
        ),
    ]
)
