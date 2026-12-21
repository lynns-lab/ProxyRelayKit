// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "ProxyRelayHost",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ProxyRelayHost", targets: ["ProxyRelayHost"]),
        .executable(name: "proxyrelay", targets: ["ProxyRelayCLI"]),
    ],
    dependencies: [.package(name: "ProxyRelayKit", path: "..")],
    targets: [
        .target(
            name: "ProxyRelayHost",
            dependencies: ["ProxyRelayKit"],
            resources: [.process("Resources")]
        ),
        .executableTarget(name: "ProxyRelayCLI", dependencies: ["ProxyRelayHost"]),
        .testTarget(name: "ProxyRelayHostTests", dependencies: ["ProxyRelayHost", "ProxyRelayKit"]),
    ]
)
