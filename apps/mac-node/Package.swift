// swift-tools-version: 6.3
import PackageDescription

let package = Package(name: "ClawLink", platforms: [.macOS(.v15)], dependencies: [
    .package(path: "../shared/OpenClawKit", traits: [])
], targets: [
    .executableTarget(name: "ClawLink", dependencies: [.product(name: "OpenClawKit", package: "OpenClawKit")]),
    .testTarget(name: "LinkTests", dependencies: ["ClawLink"])
])
