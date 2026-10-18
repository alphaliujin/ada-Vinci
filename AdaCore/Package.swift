// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AdaCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AdaProtocol", targets: ["AdaProtocol"]),
        .library(name: "AdaTransport", targets: ["AdaTransport"]),
        .library(name: "AdaAgent", targets: ["AdaAgent"]),
        .library(name: "AdaClient", targets: ["AdaClient"]),
        .executable(name: "adacore-agent", targets: ["adacore-agent"]),
    ],
    targets: [
        .target(name: "AdaProtocol"),
        .target(name: "AdaTransport", dependencies: ["AdaProtocol"]),
        .target(name: "AdaAgent", dependencies: ["AdaProtocol", "AdaTransport"]),
        .target(name: "AdaClient", dependencies: ["AdaProtocol", "AdaTransport"]),
        .executableTarget(name: "adacore-agent", dependencies: ["AdaAgent"]),
        .target(name: "TestSupport", dependencies: ["AdaProtocol"], path: "Tests/TestSupport"),
        .testTarget(name: "AdaProtocolTests", dependencies: ["AdaProtocol", "TestSupport"]),
        .testTarget(name: "AdaTransportTests", dependencies: ["AdaTransport", "TestSupport"]),
        .testTarget(name: "AdaAgentTests", dependencies: ["AdaAgent", "TestSupport"]),
        .testTarget(name: "AdaClientTests", dependencies: ["AdaClient", "TestSupport"]),
    ],
    swiftLanguageModes: [.v5]
)
