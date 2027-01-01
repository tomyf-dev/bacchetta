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
        // scripts/bundle.sh installs Info.plist in the app bundle.
        .executableTarget(name: "Menu", dependencies: ["Bridge", "Engine"], exclude: ["Info.plist"]),
        .executableTarget(name: "CLI", dependencies: ["Bridge"]),
        .testTarget(name: "BridgeTests", dependencies: ["Bridge"]),
        .testTarget(name: "EngineTests", dependencies: ["Bridge", "Engine"]),
        .testTarget(name: "MenuTests", dependencies: ["Bridge", "Engine", "Menu"]),
    ]
)
