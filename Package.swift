// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "ProxyRelayKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ProxyRelayKit", targets: ["ProxyRelayKit"])
    ],
    targets: [
        .target(name: "ProxyRelayKit"),
        .testTarget(name: "ProxyRelayKitTests", dependencies: ["ProxyRelayKit"]),
    ]
)
