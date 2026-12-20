// swift-tools-version: 6.0
import PackageDescription

// Small host-independent contract suite. The Xcode schemes build the production
// libssh2/NIO implementation, iOS services, extensions and connected UI tests.
let package = Package(
    name: "LagoonContracts",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "Lagoon", path: "Lagoon", exclude: [
            "Features", "System", "Storage", "en.lproj", "zh-Hans.lproj",
            "Transport/SSHWebSocket.swift", "Transport/ThirdPartyNotices.txt",
            "Transport/SSHChannel.swift", "Transport/SSHConnection.swift", "Transport/SSHHTTP.swift",
            "Transport/SSHSFTP.swift", "Transport/SSHService.swift", "Transport/SSHTransportPool.swift"
        ], sources: ["Domain", "Native", "Runtime", "Adapters", "Transport/SSHInterfaces.swift", "Transport/SSHRemote.swift"]),
        .testTarget(name: "LagoonTests", dependencies: ["Lagoon"], path: "LagoonTests",
                    exclude: ["Transport", "System"], sources: ["Contracts", "Adapters"])
    ]
)
