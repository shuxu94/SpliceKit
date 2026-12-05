// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "parakeet-transcriber",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "parakeet-transcriber", targets: ["parakeet-transcriber"]),
        .executable(name: "voice-activity-detector", targets: ["voice-activity-detector"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.12.0"),
    ],
    targets: [
        .target(name: "ParakeetTimingCore", path: "TimingCore"),
        .executableTarget(
            name: "parakeet-transcriber",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                "ParakeetTimingCore",
            ],
            path: "Sources"
        ),
        .executableTarget(name: "parakeet-timing-tests", dependencies: ["ParakeetTimingCore"],
                          path: "Tests", resources: [.copy("Fixtures")]),
        .executableTarget(
            name: "voice-activity-detector",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "VADSources",
            swiftSettings: [.unsafeFlags(["-parse-as-library"])]
        ),
    ]
)
