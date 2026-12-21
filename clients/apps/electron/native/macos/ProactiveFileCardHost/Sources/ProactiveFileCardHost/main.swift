// ProactiveFileCardHost: the suggestion that offers a file beside the message
// box being typed in, on macOS (Proactive suggestions, file lane).
//
// Main decides what to offer and when; the host draws one suggestion (the
// file, its name, why, one action and a ×, over a feathered blur of what is
// behind, with no card around it), places it on the message box's top-right
// outer corner, and reports what happens to it. It never takes the keyboard
// or focus, never touches the clipboard, and only performs read-only on-device
// Vision OCR on Main-checked screenshot paths (never uploading raw images).
//
// Protocol (one JSON object per line):
//   stdin  ← {"type":"show","cardId","fileName","fileExtension","fileKind":"file"|"image","filePath",
//             "reason","sourceLabel","ageLabel","thumbnailPngBase64"?,"actionMode":"attach"|"copy_or_drag",
//             "primaryActionLabel","anchorRect":{"x","y","width","height"},"targetWindowNumber",
//             "appearance":"system"|"light"|"dark","preview"?,"autoDismissMs"?,"dismissLabel"?}
//            {"type":"reposition","cardId","anchorRect"}
//            {"type":"updateMode","cardId","actionMode","primaryActionLabel","notice"?}
//            {"type":"hide","cardId","immediate"?}
//            {"type":"showProposals","items":[{"id","mailKey","lane":"R"|"T","title","subtitle",
//             "primaryActionLabel","dismissLabel","draftId"?,"draftRev"?,"intentEpoch","sourceKind",
//             "state"?:"applying"|"failed"|"created","statusText"?,"autoDismissMs"?,"deliverableFormat"?,
//             "siteHost"?}],"undoBanner"?:{"draftId","draftRev","rowGeneration","label","undoLabel","remainingMs"},
//             "anchorRect","selectionRect"?,"targetWindowNumber","appearance","locale"?}
//            {"type":"repositionProposals","anchorRect","targetWindowNumber"}
//            {"type":"hideProposals","immediate"?}
//            {"type":"showProposalPreview","itemId","mailKey"?,"draftId"?,"draftRev"?,"title"?,"deliverableFormat"?,
//             "artifactKind"?,"siteHost"?,"bodyMarkdown"?,"streaming"?,"verified"?,"steerBusy"?,
//             "steerError"?}
//            {"type":"updateProposalPreview", the same fields, each given one replacing the preview's,
//             "appendMarkdown"? added at the draft's end}
//            {"type":"collapseProposalPreview"}
//            {"type":"proposalCopied","itemId"}: Main put that preview's draft on the clipboard
//            {"type":"ocrImage","requestId","path"}
//            {"type":"quit"}
//   stdout → {"type":"ready"}
//            {"type":"shown","cardId"}
//            {"type":"skipped","cardId","reason":"no_room"|"no_screen"}
//            {"type":"closed","cardId","reason":"hidden"|"replaced"|"dismissed"|"timeout"|"quit"|"no_room"|"no_screen"}
//            {"type":"action","cardId","action":"attach"|"copy"|"drag_started"|"drag_completed"|"drag_cancelled"|"dismiss"}
//            {"type":"proposalAction","action":"preview"|"apply"|"dismiss"|"undo_discard"|"open_task"|"pop_out"|
//             "copy_draft"|"insert_back"|"create_task"|"steer"|"collapse"|"pause_30m"|"mute_site","itemId"?,
//             "mailKey"?,"draftId"?,"draftRev"?,"rowGeneration"?,"instruction"?,"siteHost"?}
//            {"type":"proposalClosed","itemId","mailKey"?,"reason":"timeout"}
//            {"type":"proposalsHeld","items":[{"itemId","mailKey"?,"remainingMs"}]}
//            {"type":"ocrResult","requestId","text":string|null}
// The proposal rows (lanes R and T, and a discarded draft's undo) sit on one solid plate, 8pt below the
// person's selection or 16pt inside the focused window's bottom-right corner, apart from the file card
// (ProposalController). An R row grows in place into its draft's preview; copy, insert and Task wait until
// the draft is whole (`streaming` false) and checked (`verified`).
// Their words are Main's; the host keeps each row's time (`autoDismissMs`), held while the pointer is on
// a control, and says `proposalClosed` when it runs out. While the pointer holds the rows it says
// `proposalsHeld` at once and every 5 s: each timed row and the time it will have when the pointer lets go.
// stdin EOF quits, as `quit` does.

import AppKit
import Darwin
import Foundation
import ProactiveFileCardCore
import ProactiveFileCardUI
import Vision

func write(line: String?) {
    guard let line else { return }
    print(line)
    fflush(stdout)
}

func write(_ event: CardEvent) { write(line: event.line) }

func runOcr(requestId: String, path: String) {
    let reply: @Sendable (String?) -> Void = { text in
        DispatchQueue.main.async { write(.ocrResult(requestId: requestId, text: text)) }
    }
    DispatchQueue.global(qos: .utility).async {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0, st.st_size <= 20 * 1024 * 1024
        else { return reply(nil) }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.automaticallyDetectsLanguage = true
        req.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(url: URL(fileURLWithPath: path)).perform([req])
            let text = ProactivityOcrText.normalize((req.results ?? []).compactMap { $0.topCandidates(1).first?.string })
            reply(text.isEmpty ? nil : text)
        } catch { reply(nil) }
    }
}

NSApplication.shared.setActivationPolicy(.accessory)
let controller = CardController(emit: write)
let proposals = ProposalController(emit: { write(line: $0.line) })

DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine() {
        guard let data = line.data(using: .utf8) else { continue }
        do {
            let command = try JSONDecoder().decode(HostCommand.self, from: data)
            // The main queue keeps Main's order: a hide never overtakes its show.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch command {
                    case let .card(command):
                        if command == .quit { proposals.closeNow() }
                        controller.handle(command)
                    case let .proposals(command):
                        proposals.handle(command)
                    case let .ocrImage(requestId, path):
                        runOcr(requestId: requestId, path: path)
                    }
                }
            }
        } catch {
            FileHandle.standardError.write(Data("ProactiveFileCardHost ignored a command: \(error)\n".utf8))
        }
    }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            proposals.closeNow()
            controller.quit()
        }
    }
}

DispatchQueue.main.async { write(.ready) }
NSApplication.shared.run()
