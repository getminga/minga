// swift-tools-version: 6.2
import Foundation
import PackageDescription

let packageDirectory = URL(fileURLWithPath: Context.packageDirectory)
let repoRoot = packageDirectory
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
let rustTargetRelease = repoRoot.appendingPathComponent("rust/target/release").path
let rustTargetDebug = repoRoot.appendingPathComponent("rust/target/debug").path

let package = Package(
    name: "MingaRustCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(
            name: "MingaRustCore",
            targets: ["MingaRustCore"]
        )
    ],
    dependencies: [
        .package(path: "../MingaProtocol")
    ],
    targets: [
        .target(
            name: "CMingaMacosCore",
            path: "Sources/CMingaMacosCore",
            publicHeadersPath: "include"
        ),
        .target(
            name: "MingaRustCore",
            dependencies: ["CMingaMacosCore"],
            linkerSettings: [
                .unsafeFlags(["-L\(rustTargetRelease)", "-L\(rustTargetDebug)"]),
                .linkedLibrary("minga_macos_core"),
            ]
        ),
        .testTarget(
            name: "MingaRustCoreTests",
            dependencies: [
                "MingaRustCore",
                .product(name: "MingaProtocol", package: "MingaProtocol"),
            ]
        ),
    ]
)
