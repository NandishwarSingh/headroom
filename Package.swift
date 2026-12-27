// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "headroom",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "HeadroomCore"),
        .executableTarget(name: "headroom", dependencies: ["HeadroomCore"]),
        .testTarget(name: "HeadroomCoreTests", dependencies: ["HeadroomCore"], exclude: ["Fixtures"]),
    ],
    swiftLanguageModes: [.v5]
)
