// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MingaProtocol",
    platforms: [.macOS(.v26)],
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
