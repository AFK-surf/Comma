import Foundation
import Testing
@testable import ProactiveFileCardCore

struct HostWireTests {
    private func decode(_ line: String) throws -> CardCommand {
        try JSONDecoder().decode(CardCommand.self, from: Data(line.utf8))
    }

    private let show = #"""
    {"type":"show","cardId":"c1","fileName":"Q4 Review.pdf","fileExtension":"PDF","fileKind":"file",
     "filePath":"/Users/lin/Downloads/Q4 Review.pdf","reason":"Downloaded just now","sourceLabel":"Downloads",
     "ageLabel":"12s ago","thumbnailPngBase64":null,"actionMode":"attach","primaryActionLabel":"Attach",
     "anchorRect":{"x":120,"y":640,"width":520,"height":40},"targetWindowNumber":4211,"appearance":"dark",
     "dismissLabel":"Dismiss","autoDismissMs":10000}
    """#

    @Test func aShowCarriesTheWholeSuggestion() throws {
        guard case let .show(card) = try decode(show) else { Issue.record(); return }
        #expect(card == CardContent(
            cardId: "c1", fileName: "Q4 Review.pdf", fileExtension: "PDF", fileKind: .file,
            filePath: "/Users/lin/Downloads/Q4 Review.pdf", reason: "Downloaded just now",
            sourceLabel: "Downloads", ageLabel: "12s ago", thumbnailPNG: nil,
            actionMode: .attach, primaryActionLabel: "Attach",
            anchorRect: AnchorRect(x: 120, y: 640, width: 520, height: 40),
            targetWindowNumber: 4211, appearance: .dark, preview: false, autoDismissMs: 10_000, dismissLabel: "Dismiss"
        ))
        #expect(card.canDrag)
    }

    @Test func aPicturesPreviewArrivesAsBytes() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let line = show
            .replacingOccurrences(of: #""thumbnailPngBase64":null"#, with: #""thumbnailPngBase64":"\#(png.base64EncodedString())""#)
            .replacingOccurrences(of: #""fileKind":"file""#, with: #""fileKind":"image""#)
        guard case let .show(card) = try decode(line) else { Issue.record(); return }
        #expect(card.thumbnailPNG == png)
        #expect(card.fileKind == .image)
    }

    @Test func aPreviewThatIsNotBase64DrawsThePaperInstead() throws {
        let line = show.replacingOccurrences(of: #""thumbnailPngBase64":null"#, with: #""thumbnailPngBase64":"%%%""#)
        guard case let .show(card) = try decode(line) else { Issue.record(); return }
        #expect(card.thumbnailPNG == nil)
    }

    @Test func aMinimalShowStaysUntilHiddenAndFollowsTheSystem() throws {
        let line = #"""
        {"type":"show","cardId":"c2","fileName":"a.png","filePath":"/tmp/a.png","actionMode":"copy_or_drag",
         "primaryActionLabel":"Copy","anchorRect":{"x":0,"y":0,"width":300,"height":36}}
        """#
        guard case let .show(card) = try decode(line) else { Issue.record(); return }
        #expect(card.appearance == .system)
        #expect(card.placementSpec == .anchored(
            anchorRect: AnchorRect(x: 0, y: 0, width: 300, height: 36), placement: .outside, targetWindowNumber: 0
        ))
        #expect(card.actionMode == .copyOrDrag)
        #expect(card.fileKind == .file)
        #expect(card.autoDismissMs == 0)
        #expect(!card.preview)
        #expect(card.dismissLabel.isEmpty)
    }

    /// Settings' sample card names no file: it can never be dragged, and
    /// neither can any card whose path is empty.
    @Test func aPreviewOrAnEmptyPathIsNeverDraggable() throws {
        let preview = show.replacingOccurrences(of: #""appearance":"dark","#, with: #""appearance":"dark","preview":true,"#)
        guard case let .show(card) = try decode(preview) else { Issue.record(); return }
        #expect(card.preview)
        #expect(!card.canDrag)
        let empty = show.replacingOccurrences(of: #""filePath":"/Users/lin/Downloads/Q4 Review.pdf""#, with: #""filePath":"""#)
        guard case let .show(pathless) = try decode(empty) else { Issue.record(); return }
        #expect(!pathless.canDrag)
    }

    @Test func aMailBodysCardIsPlacedInsideItClearOfItsText() throws {
        let line = show.replacingOccurrences(
            of: #""targetWindowNumber":4211"#,
            with: #""placement":{"kind":"inside","avoidRect":{"x":130,"y":650,"width":200,"height":14}},"targetWindowNumber":4211"#
        )
        guard case let .show(card) = try decode(line) else { Issue.record(); return }
        #expect(card.placementSpec == .anchored(
            anchorRect: AnchorRect(x: 120, y: 640, width: 520, height: 40),
            placement: .inside(avoid: AnchorRect(x: 130, y: 650, width: 200, height: 14)),
            targetWindowNumber: 4211
        ))
        guard case let .show(chat) = try decode(show) else { Issue.record(); return }
        #expect(chat.placementSpec == .anchored(
            anchorRect: AnchorRect(x: 120, y: 640, width: 520, height: 40),
            placement: .outside,
            targetWindowNumber: 4211
        ))
        #expect(try decode(
            #"{"type":"reposition","cardId":"c1","anchorRect":{"x":1,"y":2,"width":3,"height":4},"placement":{"kind":"inside","avoidRect":null}}"#
        ) == .reposition(cardId: "c1", anchorRect: AnchorRect(x: 1, y: 2, width: 3, height: 4), anchoring: .inside(avoid: nil)))
    }

    @Test func repositionUpdateModeHideAndQuitDecode() throws {
        #expect(try decode(#"{"type":"reposition","cardId":"c1","anchorRect":{"x":1,"y":2,"width":3,"height":4}}"#)
            == .reposition(cardId: "c1", anchorRect: AnchorRect(x: 1, y: 2, width: 3, height: 4)))
        let update = try decode(
            #"{"type":"updateMode","cardId":"c1","actionMode":"copy_or_drag","primaryActionLabel":"Copy","notice":"Changed — copy or drag in"}"#
        )
        #expect(update == .updateMode(cardId: "c1", actionMode: .copyOrDrag, primaryActionLabel: "Copy", notice: "Changed — copy or drag in"))
        #expect(try decode(#"{"type":"hide","cardId":"c1"}"#) == .hide(cardId: "c1", immediate: false))
        #expect(try decode(#"{"type":"hide","cardId":"c1","immediate":true}"#) == .hide(cardId: "c1", immediate: true))
        #expect(try decode(#"{"type":"quit"}"#) == .quit)
    }

    @Test func windowCornerDecodesWithoutAnchorRectAndAnchoredStillRequiresAnchorRect() throws {
        let cornerLine = #"""
        {"type":"show","cardId":"wc1","fileName":"report.pdf","fileExtension":"PDF","fileKind":"file",
         "filePath":"/Users/lin/Downloads/report.pdf","reason":"Ready to drop","actionMode":"copy_or_drag",
         "primaryActionLabel":"Copy","placement":"windowCorner","appearance":"system"}
        """#
        guard case let .show(card) = try decode(cornerLine) else { Issue.record(); return }
        #expect(card.placementSpec == .windowCorner)
        #expect(card.canDrag)

        let objectFormLine = cornerLine.replacingOccurrences(
            of: #""placement":"windowCorner""#,
            with: #""placement":{"kind":"windowCorner"}"#
        )
        guard case let .show(objCard) = try decode(objectFormLine) else { Issue.record(); return }
        #expect(objCard.placementSpec == .windowCorner)

        #expect(try decode(#"{"type":"reposition","cardId":"wc1","placement":"windowCorner"}"#)
            == .reposition(cardId: "wc1", target: .windowCorner))

        // Fail-closed: anchored show/reposition without anchorRect must fail to decode.
        let missingAnchor = #"""
        {"type":"show","cardId":"c3","fileName":"a.pdf","filePath":"/tmp/a.pdf",
         "actionMode":"copy_or_drag","primaryActionLabel":"Copy"}
        """#
        #expect(throws: DecodingError.self) { try decode(missingAnchor) }
        let insideMissingAnchor = #"""
        {"type":"show","cardId":"c4","fileName":"a.pdf","filePath":"/tmp/a.pdf",
         "actionMode":"copy_or_drag","primaryActionLabel":"Copy","placement":{"kind":"inside","avoidRect":null}}
        """#
        #expect(throws: DecodingError.self) { try decode(insideMissingAnchor) }
        #expect(throws: DecodingError.self) { try decode(#"{"type":"reposition","cardId":"c1"}"#) }
        #expect(throws: DecodingError.self) {
            try decode(#"{"type":"reposition","cardId":"c1","placement":"bogus"}"#)
        }
    }

    @Test func anUnknownCommandIsRefused() {
        #expect(throws: DecodingError.self) { try decode(#"{"type":"paste","cardId":"c1"}"#) }
    }

    @Test func updateThumbnailDecodesValidBase64AndRejectsInvalid() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let ok = try decode(#"{"type":"updateThumbnail","cardId":"c1","thumbnailPngBase64":"\#(png.base64EncodedString())"}"#)
        #expect(ok == .updateThumbnail(cardId: "c1", thumbnailPNG: png))
        #expect(throws: DecodingError.self) {
            try decode(#"{"type":"updateThumbnail","cardId":"c1","thumbnailPngBase64":"%%%"}"#)
        }
        #expect(throws: DecodingError.self) {
            try decode(#"{"type":"updateThumbnail","cardId":"c1"}"#)
        }
        #expect(throws: DecodingError.self) {
            try decode(#"{"type":"updateThumbnail","cardId":"","thumbnailPngBase64":"\#(png.base64EncodedString())"}"#)
        }
    }

    @Test func eventsAreOneLineEachAsMainParsesThem() {
        #expect(CardEvent.ready.line == #"{"type":"ready"}"#)
        #expect(CardEvent.shown(cardId: "c1").line == #"{"cardId":"c1","type":"shown"}"#)
        #expect(CardEvent.skipped(cardId: "c1", reason: .noRoom).line == #"{"cardId":"c1","reason":"no_room","type":"skipped"}"#)
        #expect(CardEvent.skipped(cardId: "c1", reason: .noScreen).line == #"{"cardId":"c1","reason":"no_screen","type":"skipped"}"#)
        #expect(CardEvent.closed(cardId: "c1", reason: .timeout).line == #"{"cardId":"c1","reason":"timeout","type":"closed"}"#)
        #expect(CardEvent.closed(cardId: "c1", reason: .noRoom).line == #"{"cardId":"c1","reason":"no_room","type":"closed"}"#)
        #expect(CardEvent.action(cardId: "c1", action: .dragStarted).line == #"{"action":"drag_started","cardId":"c1","type":"action"}"#)
        #expect(CardEvent.ocrResult(requestId: "o1", text: "ECONNREFUSED").line == #"{"requestId":"o1","text":"ECONNREFUSED","type":"ocrResult"}"#)
        #expect(CardEvent.ocrResult(requestId: "o2", text: nil).line == #"{"requestId":"o2","text":null,"type":"ocrResult"}"#)
    }

    @Test func ocrCommandAndTextNormalizationWork() throws {
        let cmd = try JSONDecoder().decode(
            HostCommand.self,
            from: Data(#"{"type":"ocrImage","requestId":"ocr-1","path":"/Users/lin/Desktop/shot.png"}"#.utf8)
        )
        #expect(cmd == .ocrImage(requestId: "ocr-1", path: "/Users/lin/Desktop/shot.png"))
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(HostCommand.self, from: Data(#"{"type":"ocrImage","requestId":"ocr-1","path":""}"#.utf8))
        }
        let normalized = ProactivityOcrText.normalize(["  OK\t\u{0007} ", "OK", "TypeError:   cannot read\nproperty", "   ", "OK"])
        #expect(normalized == "OK TypeError: cannot read property")
        #expect(ProactivityOcrText.normalize([String(repeating: "a", count: 300)]).count == 240)
    }
}
