// Development-only offscreen snapshot renderer for ProactiveFileCardUI.
// Not shipped in the production ProactiveFileCardHost binary.
//
// Usage:
//   swift run ProactiveFileCardSnapshots --render-snapshots <dir> [--only <name prefix>]

import AppKit
import Foundation

let arguments = CommandLine.arguments
let directory: String
if let index = arguments.firstIndex(of: "--render-snapshots") {
    directory = index + 1 < arguments.count ? arguments[index + 1] : "snapshots"
} else {
    directory = arguments.count > 1 && !arguments[1].hasPrefix("--") ? arguments[1] : "snapshots"
}
let only = arguments.firstIndex(of: "--only").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
_ = NSApplication.shared
exit(SnapshotRenderer.renderAll(to: URL(fileURLWithPath: directory, isDirectory: true), only: only) ? 0 : 1)
