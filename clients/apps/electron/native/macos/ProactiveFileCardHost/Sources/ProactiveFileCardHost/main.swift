// ProactiveFileCardHost: the suggestion that offers a file beside the message
// box being typed in, on macOS (Proactive suggestions, file lane).
//
// Main decides what to offer and when; the host draws one suggestion (the
// file, its name, why, one action and a ×, over a feathered blur of what is
// behind, with no card around it), places it on the message box's top-right
// outer corner, and reports what happens to it. It never takes the keyboard
// or focus, never touches the clipboard, and never opens the file: a drag
// carries the file's URL.
//
// Protocol (one JSON object per line):
//   stdin  ← {"type":"show","cardId","fileName","fileExtension","fileKind":"file"|"image","filePath",
//             "reason","sourceLabel","ageLabel","thumbnailPngBase64"?,"actionMode":"attach"|"copy_or_drag",
//             "primaryActionLabel","anchorRect":{"x","y","width","height"},"targetWindowNumber",
//             "appearance":"system"|"light"|"dark","preview"?,"autoDismissMs"?,"dismissLabel"?}
//            {"type":"reposition","cardId","anchorRect"}
//            {"type":"updateMode","cardId","actionMode","primaryActionLabel","notice"?}
//            {"type":"hide","cardId","immediate"?}
//            {"type":"quit"}
//   stdout → {"type":"ready"}
//            {"type":"shown","cardId"}
//            {"type":"skipped","cardId","reason":"no_room"|"no_screen"}
//            {"type":"closed","cardId","reason":"hidden"|"replaced"|"dismissed"|"timeout"|"quit"|"no_room"|"no_screen"}
//            {"type":"action","cardId","action":"attach"|"copy"|"drag_started"|"dismiss"}
// stdin EOF quits, as `quit` does.
//
// `--render-snapshots <dir> [--only <name prefix>]` renders the suggestion's
// states as PNGs (the same Core Animation layers, offscreen) and exits.

import AppKit
import Foundation
import ProactiveFileCardCore

func write(_ event: CardEvent) {
    guard let line = event.line else { return }
    print(line)
    fflush(stdout)
}

let arguments = CommandLine.arguments

if let index = arguments.firstIndex(of: "--render-snapshots") {
    let directory = index + 1 < arguments.count ? arguments[index + 1] : "snapshots"
    let only = arguments.firstIndex(of: "--only").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    _ = NSApplication.shared
    exit(SnapshotRenderer.renderAll(to: URL(fileURLWithPath: directory, isDirectory: true), only: only) ? 0 : 1)
}

NSApplication.shared.setActivationPolicy(.accessory)
let controller = CardController(emit: write)

DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine() {
        guard let data = line.data(using: .utf8) else { continue }
        do {
            let command = try JSONDecoder().decode(CardCommand.self, from: data)
            // The main queue keeps Main's order: a hide never overtakes its show.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { controller.handle(command) }
            }
        } catch {
            FileHandle.standardError.write(Data("ProactiveFileCardHost ignored a command: \(error)\n".utf8))
        }
    }
    DispatchQueue.main.async {
        MainActor.assumeIsolated { controller.quit() }
    }
}

write(.ready)
NSApplication.shared.run()
