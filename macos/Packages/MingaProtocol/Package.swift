// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MingaProtocol",
    platforms: [.macOS(.v15)],
    products: [
        .library(
            name: "MingaProtocol",
            type: .dynamic,
            targets: ["MingaProtocol"]
        )
    ],
    targets: [
        .target(
            name: "MingaProtocol"
        ),
        .testTarget(
            name: "MingaProtocolTests",
            dependencies: ["MingaProtocol"]
        )
    ]
)
