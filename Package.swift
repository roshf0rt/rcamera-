// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "RCamera",
    platforms: [.iOS(.v17), .macOS(.v11)],
    products: [
        .library(name: "CameraCore", targets: ["CameraCore"]),
        .executable(name: "luttool", targets: ["luttool"]),
    ],
    targets: [
        .target(name: "CameraCore"),
        .executableTarget(name: "luttool", dependencies: ["CameraCore"]),
        .testTarget(name: "CameraCoreTests", dependencies: ["CameraCore"]),
    ]
)
