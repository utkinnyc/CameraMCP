// swift-tools-version:6.0
import PackageDescription

// CameraMCP's device layer. `DeviceContracts` is the small vocabulary every device speaks; each
// connector (an accessory driver) is its own target that depends on it and nothing else, so the
// compiler keeps vendors out of the core and the camera out of every connector. `CameraHub` is
// the remote door (access policy, one command path, MCP): it too knows only DeviceContracts.
let package = Package(
    name: "CameraMCPKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "DeviceContracts", targets: ["DeviceContracts"]),
        .library(name: "CameraHub", targets: ["CameraHub"]),
        // Test-only: proves a new accessory needs no edits outside its own target.
        .library(name: "DemoLight", targets: ["DemoLight"]),
    ],
    targets: [
        .target(name: "DeviceContracts"),
        // The hub's core: not a connector, so it is listed apart (check_boundaries.sh).
        .target(name: "CameraHub", dependencies: ["DeviceContracts"], path: "Sources/CameraHub"),
        .target(name: "DemoLight", dependencies: ["DeviceContracts"]),
        .testTarget(name: "CameraHubTests", dependencies: ["CameraHub", "DeviceContracts", "DemoLight"]),
    ],
    swiftLanguageModes: [.v5]
)
