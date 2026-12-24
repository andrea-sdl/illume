// swift-tools-version: 5.10
import PackageDescription

let package = Package(name: "Illume", platforms: [.macOS(.v14)], targets: [
    .target(name: "LumeKit"),
    .executableTarget(name: "illume", dependencies: ["LumeKit"], resources: [.embedInCode("Guide")]),
    .executableTarget(name: "illume-focus"),
    .executableTarget(name: "illume-stabilize"),
    .testTarget(name: "LumeTests", dependencies: ["LumeKit", "illume"])
])
