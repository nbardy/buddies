// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BuddiesMobile",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "BuddiesWire", targets: ["BuddiesWire"]),
        .library(name: "BuddiesCore", targets: ["BuddiesCore"]),
        .library(name: "BuddiesVoice", targets: ["BuddiesVoice"]),
        .library(name: "BuddiesUI", targets: ["BuddiesUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.8"),
    ],
    targets: [
        .target(
            name: "BuddiesWire",
            dependencies: [],
            path: "Sources/BuddiesWire"
        ),
        .target(
            name: "BuddiesCore",
            dependencies: ["BuddiesWire"],
            path: "Sources/BuddiesCore"
        ),
        .target(
            name: "BuddiesVoice",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/BuddiesVoice"
        ),
        .target(
            name: "BuddiesUI",
            dependencies: [
                "BuddiesWire",
                "BuddiesCore",
                "BuddiesVoice",
            ],
            path: "Sources/BuddiesUI"
        ),
        .testTarget(
            name: "BuddiesWireTests",
            dependencies: ["BuddiesWire"],
            path: "Tests/BuddiesWireTests"
        ),
        .testTarget(
            name: "BuddiesCoreTests",
            dependencies: ["BuddiesWire", "BuddiesCore"],
            path: "Tests/BuddiesCoreTests"
        ),
        .testTarget(
            name: "BuddiesVoiceTests",
            dependencies: ["BuddiesVoice"],
            path: "Tests/BuddiesVoiceTests"
        ),
        .testTarget(
            name: "BuddiesUITests",
            dependencies: ["BuddiesWire", "BuddiesCore", "BuddiesVoice", "BuddiesUI"],
            path: "Tests/BuddiesUITests"
        ),
    ]
)
