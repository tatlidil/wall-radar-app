// swift-tools-version: 6.0
import PackageDescription

// ContactCore: pure Swift, runs and is tested on macOS. ContactUI: iOS only (wrap files in #if os(iOS)).
let package = Package(
    name: "Contact",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "ContactCore", targets: ["ContactCore"]),
        .library(name: "ContactUI", targets: ["ContactUI"]),
    ],
    dependencies: [.package(path: "../RadarKit")],
    targets: [
        .target(name: "ContactCore", dependencies: ["RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "ContactUI", dependencies: ["ContactCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Empty on macOS; run it on a simulator.
        .testTarget(name: "ContactUITests", dependencies: ["ContactUI", "ContactCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "ContactCoreTests", dependencies: ["ContactCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
