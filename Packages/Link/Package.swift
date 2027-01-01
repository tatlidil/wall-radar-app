// swift-tools-version: 6.0
import PackageDescription

// LinkCore: pure Swift, runs and is tested on macOS. LinkUI: iOS only (wrap files in #if os(iOS)).
let package = Package(
    name: "Link",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "LinkCore", targets: ["LinkCore"]),
        .library(name: "LinkUI", targets: ["LinkUI"]),
    ],
    dependencies: [.package(path: "../RadarKit")],
    targets: [
        .target(name: "LinkCore", dependencies: ["RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "LinkUI", dependencies: ["LinkCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "LinkCoreTests", dependencies: ["LinkCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
