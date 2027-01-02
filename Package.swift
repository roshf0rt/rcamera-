// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "LumaKit", products: [.library(name: "LumaCore",targets:["LumaCore"])],
    targets: [.target(name: "LumaCore"), .testTarget(name: "LumaCoreTests",dependencies: ["LumaCore"])])
