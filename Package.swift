// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Voxwing",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Voxwing", targets: ["Voxwing"]),
        .executable(name: "voxwing-mcp", targets: ["FinchBridge"]),
        .library(name: "FinchEngine", targets: ["FinchEngine"]),
        .library(name: "VoxwingKit", targets: ["VoxwingKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: ["Diarizer"]),
    ],
    targets: [
        .target(name: "FinchAudio"),
        .target(name: "FinchIntelligence"),
        .target(name: "VoiceRuntime"),
        .target(name: "FinchVoices", dependencies: ["VoiceRuntime", .product(name: "FluidAudio", package: "FluidAudio")]),
        .target(name: "VoxwingKit"),
        .target(name: "FinchEngine", dependencies: ["VoxwingKit", "FinchAudio", "FinchIntelligence", "FinchVoices"]),
        .executableTarget(name: "Voxwing", dependencies: ["FinchEngine", "VoxwingKit", "FinchAudio", "FinchVoices", "FinchIntelligence"]),
        .executableTarget(name: "FinchBridge", dependencies: ["VoxwingKit"]),
        .testTarget(name: "FinchAudioTests", dependencies: ["FinchAudio"]),
        .testTarget(name: "FinchIntelligenceTests", dependencies: ["FinchIntelligence"]),
        .testTarget(name: "FinchVoicesTests", dependencies: ["FinchVoices"]),
        .testTarget(name: "VoxwingKitTests", dependencies: ["VoxwingKit"]),
        .testTarget(name: "VoxwingTests", dependencies: ["Voxwing", "FinchEngine", "FinchAudio"]),
        .testTarget(name: "FinchEngineTests", dependencies: ["FinchEngine", "VoxwingKit", "FinchIntelligence", "FinchAudio", "FinchVoices"]),
    ],
    swiftLanguageModes: [.v6]
)
