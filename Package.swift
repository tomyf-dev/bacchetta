// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bacchetta",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "BacchettaMenu", targets: ["Menu"]),
        .executable(name: "bacchetta", targets: ["CLI"]),
    ],
    targets: [
        .target(name: "Bridge"),
        .target(name: "Engine", dependencies: ["Bridge"]),
        .executableTarget(name: "Menu", dependencies: ["Bridge", "Engine"]),
        .executableTarget(name: "CLI", dependencies: ["Bridge"]),
        .testTarget(name: "EngineTests", dependencies: ["Bridge", "Engine"]),
        .testTarget(name: "MenuTests", dependencies: ["Bridge", "Engine", "Menu"]),
    ]
)
