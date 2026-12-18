// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SpatialBridge",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SpatialBridge", targets: ["SpatialBridge"]),
        .executable(name: "sbctl", targets: ["sbctl"]),
        .library(name: "SpatialBridgeCore", targets: ["SpatialBridgeCore"]),
    ],
    targets: [
        .target(
            name: "SpatialBridgeCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("IOKit"),
            ]
        ),
        .executableTarget(
            name: "SpatialBridge",
            dependencies: ["SpatialBridgeCore"],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
        .executableTarget(name: "sbctl", dependencies: ["SpatialBridgeCore"]),
    ],
    swiftLanguageModes: [.v5]
)
