// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "ProactiveFileCardHost",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "ProactiveFileCardHost", targets: ["ProactiveFileCardHost"]),
        .executable(name: "ProactiveFileCardSnapshots", targets: ["ProactiveFileCardSnapshots"]),
    ],
    targets: [
        // Rules without AppKit state: Main's wire, where the card goes, how it
        // enters and leaves, and the glyph a file type draws.
        .target(name: "ProactiveFileCardCore"),
        // Shared AppKit panel, views, and controllers used by the production host
        // and the dev-only snapshot helper.
        .target(
            name: "ProactiveFileCardUI",
            dependencies: ["ProactiveFileCardCore"]
        ),
        .executableTarget(
            name: "ProactiveFileCardHost",
            dependencies: ["ProactiveFileCardCore", "ProactiveFileCardUI"],
            linkerSettings: [.linkedFramework("Vision")]
        ),
        .executableTarget(
            name: "ProactiveFileCardSnapshots",
            dependencies: ["ProactiveFileCardCore", "ProactiveFileCardUI"]
        ),
        .testTarget(
            name: "ProactiveFileCardCoreTests",
            dependencies: ["ProactiveFileCardCore"]
        ),
        .testTarget(
            name: "ProactiveFileCardHostTests",
            dependencies: [
                "ProactiveFileCardCore",
                "ProactiveFileCardUI",
                "ProactiveFileCardSnapshots",
            ]
        ),
    ]
)
