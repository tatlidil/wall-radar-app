// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RadarKit",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "RadarKit", targets: ["RadarKit"])],
    targets: [
        .target(name: "RadarKit", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RadarKitTests", dependencies: ["RadarKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
