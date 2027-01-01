// swift-tools-version: 6.0
import PackageDescription

// SonarCore: pure Swift, runs and is tested on macOS. SonarUI: iOS only (wrap files in #if os(iOS)).
let package = Package(
    name: "Sonar",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "SonarCore", targets: ["SonarCore"]),
        .library(name: "SonarUI", targets: ["SonarUI"]),
    ],
    dependencies: [.package(path: "../RadarKit")],
    targets: [
        .target(name: "SonarCore", dependencies: ["RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "SonarUI", dependencies: ["SonarCore", "RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "SonarCoreTests", dependencies: ["SonarCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
