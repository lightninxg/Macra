// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Macra",
    platforms: [.macOS("26.0")],
    targets: [
        // The frame-generation engine: GPU kernels, Apple VideoToolbox sessions, interpolation pipelines.
        .target(name: "MacraCore", path: "Sources/MacraCore"),
        // Measures speed and picture quality of each pipeline against real 60 fps footage.
        .executableTarget(name: "macra-eval", dependencies: ["MacraCore"], path: "Sources/macra-eval"),
        // The app: captures a window, generates in-between frames, and shows the result in an overlay.
        .executableTarget(name: "Macra", dependencies: ["MacraCore"], path: "Sources/Macra"),
    ]
)
