// swift-tools-version: 6.0
import PackageDescription

// RadioCore: pure Swift, runs and is tested on macOS. RadioUI: iOS only (wrap files in #if os(iOS)).
let package = Package(
    name: "Radio",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "RadioCore", targets: ["RadioCore"]),
        .library(name: "RadioUI", targets: ["RadioUI"]),
    ],
    dependencies: [.package(path: "../RadarKit")],
    targets: [
        .target(name: "RadioCore", dependencies: ["RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "RadioUI", dependencies: ["RadioCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RadioCoreTests", dependencies: ["RadioCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
