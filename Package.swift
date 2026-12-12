// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Maccer",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "Maccer", targets: ["Maccer"])],
    targets: [
        .target(name: "MaccerCore"),
        .target(name: "MaccerUserActions", dependencies: ["MaccerCore"]),
        .executableTarget(name: "Maccer", dependencies: ["MaccerCore", "MaccerUserActions"]),
        .testTarget(name: "MaccerCoreTests", dependencies: ["MaccerCore", "MaccerUserActions"])
    ]
)
