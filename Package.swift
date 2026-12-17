// swift-tools-version: 5.10
import PackageDescription
let package = Package(name: "Lume", platforms: [.macOS(.v14)], targets: [
    .target(name: "LumeKit"),
    .executableTarget(name: "lume", dependencies: ["LumeKit"]),
    .testTarget(name: "LumeTests", dependencies: ["LumeKit"])
])
