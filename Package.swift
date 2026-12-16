// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Mac-Volume",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Mac-Volume", targets: ["Mac-Volume"]),
        .executable(name: "Mac-Volume-diag", targets: ["Mac-Volume-diag"]),
        .executable(name: "vd-tone", targets: ["TonePlayer"]),
        .library(name: "MacVolumeCore", targets: ["MacVolumeCore"]),
    ],
    targets: [
        .target(name: "MacVolumeCore"),
        .target(name: "MacVolumeAudio", dependencies: ["MacVolumeCore"]),
        .target(name: "MacVolumeControl", dependencies: ["MacVolumeCore", "MacVolumeAudio"]),
        .executableTarget(name: "Mac-Volume", dependencies: ["MacVolumeCore", "MacVolumeAudio", "MacVolumeControl"]),
        .executableTarget(name: "Mac-Volume-diag", dependencies: ["MacVolumeCore", "MacVolumeAudio", "MacVolumeControl"]),
        .executableTarget(name: "TonePlayer"),
        .testTarget(name: "MacVolumeCoreTests", dependencies: ["MacVolumeCore", "MacVolumeAudio", "MacVolumeControl"]),
    ]
)
