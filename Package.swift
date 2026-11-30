// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Maccer",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "Maccer", targets: ["Maccer"])],
    targets: [
        .target(name: "MaccerCore"),
        .executableTarget(name: "Maccer", dependencies: ["MaccerCore"]),
        .testTarget(name: "MaccerCoreTests", dependencies: ["MaccerCore"])
    ]
)
