// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "ProactiveFileCardHost",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "ProactiveFileCardHost", targets: ["ProactiveFileCardHost"]),
    ],
    targets: [
        // Rules without AppKit state: Main's wire, where the card goes, how it
        // enters and leaves, and the glyph a file type draws.
        .target(name: "ProactiveFileCardCore"),
        .executableTarget(
            name: "ProactiveFileCardHost",
            dependencies: ["ProactiveFileCardCore"]
        ),
        .testTarget(
            name: "ProactiveFileCardCoreTests",
            dependencies: ["ProactiveFileCardCore"]
        ),
        .testTarget(
            name: "ProactiveFileCardHostTests",
            dependencies: ["ProactiveFileCardHost"]
        ),
    ]
)
