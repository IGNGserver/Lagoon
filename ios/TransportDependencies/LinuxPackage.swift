// swift-tools-version: 6.1
import PackageDescription

// Copied into an isolated source snapshot by test-linux.sh. Xcode uses the same pins and module map.
let package = Package(
    name: "LagoonTransport",
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1")
    ],
    targets: [
        .systemLibrary(name: "CLibSSH2", path: "CLibSSH2"),
        .target(name: "Lagoon", dependencies: [
            "CLibSSH2",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOEmbedded", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOWebSocket", package: "swift-nio")
        ], path: "Lagoon"),
        .testTarget(name: "LagoonTests", dependencies: ["Lagoon"], path: "LagoonTests")
    ]
)
