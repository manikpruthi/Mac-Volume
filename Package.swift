// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Mac-Volume",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Mac-Volume", targets: ["MacVolume"]),
        .executable(name: "macvolume-diag", targets: ["MacVolumeDiag"]),
        .executable(name: "vd-tone", targets: ["TonePlayer"]),
        .library(name: "MacVolumeCore", targets: ["MacVolumeCore"]),
    ],
    targets: [
        .target(name: "MacVolumeCore"),
        .target(name: "MacVolumeAudio", dependencies: ["MacVolumeCore"]),
        .target(name: "MacVolumeControl", dependencies: ["MacVolumeCore", "MacVolumeAudio"]),
        .executableTarget(name: "MacVolume", dependencies: ["MacVolumeCore", "MacVolumeAudio", "MacVolumeControl"]),
        .executableTarget(name: "MacVolumeDiag", dependencies: ["MacVolumeCore", "MacVolumeAudio", "MacVolumeControl"]),
        .executableTarget(name: "TonePlayer"),
        .testTarget(name: "MacVolumeCoreTests", dependencies: ["MacVolumeCore", "MacVolumeAudio", "MacVolumeControl"]),
    ]
)
