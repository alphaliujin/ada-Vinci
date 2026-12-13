// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AdaCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AdaProtocol", targets: ["AdaProtocol"]),
        .library(name: "AdaTransport", targets: ["AdaTransport"]),
        .library(name: "AgentMac", targets: ["AgentMac"]),
        .library(name: "AdaClient", targets: ["AdaClient"]),
        .executable(name: "agent-mac-cli", targets: ["agent-mac-cli"]),
    ],
    targets: [
        .target(name: "AdaProtocol"),
        .target(name: "AdaTransport", dependencies: ["AdaProtocol"]),
        .target(name: "AgentMac", dependencies: ["AdaProtocol", "AdaTransport"]),
        .target(name: "AdaClient", dependencies: ["AdaProtocol", "AdaTransport"]),
        .executableTarget(name: "agent-mac-cli", dependencies: ["AgentMac", "AdaProtocol"]),
        .target(name: "TestSupport", dependencies: ["AdaProtocol"], path: "Tests/TestSupport"),
        .testTarget(name: "AdaProtocolTests", dependencies: ["AdaProtocol", "TestSupport"]),
        .testTarget(name: "AdaTransportTests", dependencies: ["AdaTransport", "TestSupport"]),
        .testTarget(name: "AgentMacTests", dependencies: ["AgentMac", "TestSupport"]),
        .testTarget(name: "AdaClientTests", dependencies: ["AdaClient", "TestSupport"]),
    ],
    swiftLanguageModes: [.v5]
)
