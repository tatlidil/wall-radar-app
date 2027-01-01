// swift-tools-version: 6.0
import PackageDescription

// XrayCore: pure Swift, runs and is tested on macOS. XrayUI: iOS only (wrap files in #if os(iOS)).
let package = Package(
    name: "Xray",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "XrayCore", targets: ["XrayCore"]),
        .library(name: "XrayUI", targets: ["XrayUI"]),
    ],
    dependencies: [.package(path: "../RadarKit")],
    targets: [
        .target(name: "XrayCore", dependencies: ["RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "XrayUI", dependencies: ["XrayCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "XrayCoreTests", dependencies: ["XrayCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // iOS simulator only: draws the sample home off-screen with the real renderer.
        .testTarget(name: "XrayUITests", dependencies: ["XrayUI", "XrayCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
