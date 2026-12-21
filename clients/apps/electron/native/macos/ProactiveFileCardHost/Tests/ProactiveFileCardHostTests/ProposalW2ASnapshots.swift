import AppKit
import Foundation
import ProactiveFileCardCore
import SwiftUI
import Testing
@testable import ProactiveFileCardSnapshots
@testable import ProactiveFileCardUI

// Renders the Wave 2a review scenes as @2x PNGs when W2A_SNAPSHOT_DIR names a folder:
//
//   W2A_SNAPSHOT_DIR=<dir> swift test --filter ProposalW2ASnapshots
//
// The first row is a comparison drafted from a note (made-up words, no real names or numbers); the image and
// demo rows are Main's own golden lines. (The "before" pictures were rendered once from the code before this
// change; nothing here writes them.)
//
// W2A_VIDEO=1 also writes the whole flow at 60 fps (flow-light/, flow-dark/): each frame is the same views with
// the state the panel would be in at that frame's time, the morph read off the panel's own spring
// (ProposalController.expandResponse / expandDamping, back on its collapse ease out).

private let w2aDirectory = ProcessInfo.processInfo.environment["W2A_SNAPSHOT_DIR"]

@Suite(.serialized) @MainActor struct ProposalW2ASnapshots {
    static let comparisonRow = ProposalItem(
        id: "r-cmp#1", mailKey: "r-cmp", lane: .result, title: "Q4 export options", subtitle: "Comparison from your note",
        primaryActionLabel: "Preview", dismissLabel: "Dismiss", draftId: "draft-cmp", draftRev: 1, deliverableFormat: "comparison",
        intentEpoch: "ie-1", sourceKind: "desktop_note", autoDismissMs: 30_000, siteHost: "docs.example.com"
    )

    /// The comparison row, then Main's image and demo rows.
    static func threeRows() throws -> ProposalsContent {
        let base = try ProposalGolden.scenario("en: an R and a T row, with a discard's undo").content
        let image = try ProposalGolden.scenario("en: an image R row").content.items
        let demo = try ProposalGolden.scenario("en: a demo R row").content.items
        return ProposalsContent(
            items: [comparisonRow] + image + demo, anchorRect: base.anchorRect,
            targetWindowNumber: base.targetWindowNumber, appearance: base.appearance, canPause: true
        )
    }

    static let comparison = """
    | Option | Effort | Risk | Ready by |
    |---|---|---|---|
    | PDF only | 2 days | Low | Fri |
    | PDF and CSV | 4 days | Medium | Next Wed |
    | Shared sheet link | 1 day | High | Thu |

    - **Recommend** PDF only for the 3pm sync; CSV waits for Q1.
    - The margin table stays the source of truth.
    """

    /// The comparison after "Keep only PDF & CSV".
    static let refined = """
    | Option | Effort | Risk | Ready by |
    |---|---|---|---|
    | PDF only | 2 days | Low | Fri |
    | PDF and CSV | 4 days | Medium | Next Wed |

    - **Recommend** PDF only for the 3pm sync; CSV waits for Q1.
    """

    static func preview(_ body: String = comparison, rev: Int = 1, streaming: Bool = false, verified: Bool = true, steerBusy: Bool = false)
        -> ProposalExpandedPreview
    {
        ProposalExpandedPreview(
            itemId: comparisonRow.id, mailKey: comparisonRow.mailKey, draftId: comparisonRow.draftId, draftRev: rev,
            title: comparisonRow.title, deliverableFormat: "comparison", siteHost: "docs.example.com",
            bodyMarkdown: body, streaming: streaming, verified: verified, steerBusy: steerBusy
        )
    }

    static func write(_ image: CGImage?, _ name: String, _ directory: URL) throws {
        try SnapshotRenderer.writePNG(try #require(image, "\(name) did not render"), to: directory.appendingPathComponent(name))
    }

    /// A two-line selection in the first comment: from "hardware" to the end of the sentence on the next line.
    /// Its rectangle is both lines' bounds, as Accessibility reports it.
    static let selectionLines = [
        CGRect(x: 260, y: 338, width: 384, height: 22),
        CGRect(x: 118, y: 360, width: 396, height: 22),
    ]
    static var selection: CGRect { selectionLines[0].union(selectionLines[1]) }


    static func selectionStage(dark: Bool, lines selectionLines: [CGRect] = selectionLines) -> AnyView {
        let highlight = Color(.sRGB, red: 0.26, green: 0.52, blue: 0.96, opacity: dark ? 0.45 : 0.28)
        return AnyView(ZStack(alignment: .topLeading) {
            BrowserWindowStage(dark: dark, chinese: false)
            ForEach(0..<selectionLines.count, id: \.self) { i in
                Rectangle()
                    .fill(highlight)
                    .frame(width: selectionLines[i].width, height: selectionLines[i].height)
                    .offset(x: selectionLines[i].minX, y: selectionLines[i].minY)
            }
        })
    }

    /// The surface's frame for the selection (canvas terms, top-left origin), as the panel places it, and the
    /// corner it keeps.
    static func placed(
        size: CGSize, window: CGRect? = nil, selection: CGRect, near: Bool = false, side: SelectionSide? = nil
    ) throws -> (CGRect, SurfacePin) {
        let window = window ?? ProposalSnapshots.window
        let h = ProposalSnapshots.canvas.height
        func up(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height) }
        let screen = CGRect(origin: .zero, size: ProposalSnapshots.canvas)
        let frame = try ProposalPlacementSolver.place(
            stackSize: size, window: up(window), selection: up(selection), stayNearSelection: near, lockedSide: side,
            screens: [(screen, screen)]
        ).get()
        let above = up(frame).maxY <= selection.minY
        return (up(frame), above ? .aboveSelection : .belowSelection)
    }

    @Test(.enabled(if: w2aDirectory != nil))
    func firstPrinciples() throws {
        let directory = URL(fileURLWithPath: try #require(w2aDirectory), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let content = try Self.threeRows()
        let row = content.items[0]
        for dark in [false, true] {
            let theme = dark ? "dark" : "light"
            let scene = ProposalSnapshots.Scene(name: theme, dark: dark, chinese: false, content: content)

            // The corner's deck at rest: the first card whole, two tucked behind it.
            try Self.write(ProposalSnapshots.image(scene), "w2a-fp-stack-\(theme)@2x.png", directory)

            // The sheet: the comparison whole and checked.
            try Self.write(
                ProposalSnapshots.image(scene) { model in
                    model.expand(Self.preview())
                    model.morph = 1
                },
                "w2a-fp-sheet-\(theme)@2x.png", directory
            )

            if dark {
                // The pointer on the deck: spread, the first card's `···` menu open, Pause pointed at.
                try Self.write(
                    ProposalSnapshots.image(scene) { model in
                        model.openMenu(row.id)
                        // At the screen's foot there is no room below: it opens up, as the panel decides.
                        model.menuOpensUp = true
                        model.hovered = .menuChoice(.pause)
                    },
                    "w2a-fp-stack-hover-dark@2x.png", directory
                )
                continue
            }

            // The pill, just below the person's two-line selection.
            var selected = content
            let selection = Self.selection
            selected.selectionRect = AnchorRect(x: selection.minX, y: selection.minY, width: selection.width, height: selection.height)
            let selectedScene = ProposalSnapshots.Scene(name: theme, dark: dark, chinese: false, content: selected)
            var size = CGSize.zero
            _ = ProposalSnapshots.image(selectedScene) { size = $0.contentSize }
            let (frame, pin) = try Self.placed(size: size, selection: selection)
            try Self.write(
                ProposalSnapshots.image(selectedScene, content: frame, stage: Self.selectionStage(dark: dark)) { $0.pin = pin },
                "w2a-fp-selection-light@2x.png", directory
            )

            // Refine: the bar is the field, the words typed, ↵ ready.
            try Self.write(
                ProposalSnapshots.image(scene) { model in
                    model.expand(Self.preview())
                    model.morph = 1
                    model.refining = true
                    model.inputFocused = true
                    model.inputText = "Keep only PDF & CSV"
                    model.hovered = .preview(.send)
                },
                "w2a-fp-refine-light@2x.png", directory
            )

            // A 260pt window: the sheet fits it, Refine a glyph, nothing cut.
            let narrow = CGRect(x: ProposalSnapshots.canvas.width - 24 - 260, y: 24, width: 260, height: 592)
            try Self.write(
                ProposalSnapshots.image(scene, window: narrow) { model in
                    model.expand(Self.preview())
                    model.morph = 1
                },
                "w2a-fp-narrow-light@2x.png", directory
            )
        }
    }

    /// The whole flow at 60 fps, about 9.5 s, as Main's lines come: the pill comes in under a two-line selection;
    /// the pointer on it brings its `···` and ×, the `···` opens the short menu (Pause, Mute; no Dismiss); a click
    /// grows the pill into a compact sheet, Drafting…, until the checked table comes and it springs taller;
    /// Refine… turns the bar into the field, "Keep only PDF & CSV" goes, and the two-row table comes back with the
    /// bar's actions; Copy says Copied; × takes it back into the pill. One model all along, changed only as the
    /// panel changes it.
    @Test(.enabled(if: w2aDirectory != nil && ProcessInfo.processInfo.environment["W2A_VIDEO"] != nil))
    func flowFrames() throws {
        let root = URL(fileURLWithPath: try #require(w2aDirectory), isDirectory: true)
        _ = NSApplication.shared
        // A taller scene, so the sheet has room under the selection.
        let (canvas, window) = (ProposalSnapshots.canvas, ProposalSnapshots.window)
        ProposalSnapshots.canvas = CGSize(width: 1000, height: 820)
        ProposalSnapshots.window = CGRect(x: 24, y: 24, width: 952, height: 772)
        defer {
            ProposalSnapshots.canvas = canvas
            ProposalSnapshots.window = window
        }
        var content = try Self.threeRows()
        let selection = Self.selection
        content.selectionRect = AnchorRect(x: selection.minX, y: selection.minY, width: selection.width, height: selection.height)
        let row = content.items[0]
        let fps = 60.0
        let spring = Spring(response: ProposalController.expandResponse, dampingRatio: ProposalController.expandDamping)
        let enter = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.23, y: 1), endControlPoint: UnitPoint(x: 0.32, y: 1))
        let typed = "Keep only PDF & CSV"
        // W2A_THEME=light or dark renders one theme alone (two processes render both at once).
        let only = ProcessInfo.processInfo.environment["W2A_THEME"]
        for dark in [false, true] where only == nil || only == (dark ? "dark" : "light") {
            let directory = root.appendingPathComponent("flow-\(dark ? "dark" : "light")", isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let scene = ProposalSnapshots.Scene(name: "flow", dark: dark, chinese: false, content: content)
            let stage = ImageRenderer(content: Self.selectionStage(dark: dark))
            stage.scale = 2
            let background = try #require(stage.cgImage)
            let model = ProposalModel()
            var hovered: ProposalTarget?
            var frame = 0
            func shot(opacity: Float = 1) throws {
                // Where the panel stands for this frame's surface, on the side the sheet keeps.
                let previewing = model.expanded && model.preview != nil
                let (rect, pin) = try Self.placed(
                    size: model.contentSize, selection: selection, near: previewing,
                    side: previewing ? model.lockedSide : nil
                )
                let image = ProposalSnapshots.image(
                    scene, content: rect, model: model, background: background, opacity: opacity
                ) { model in
                    model.pin = pin
                    model.hovered = hovered
                }
                try Self.write(image, String(format: "f%04d.png", frame), directory)
                frame += 1
            }
            func frames(_ seconds: Double) -> Int { Int((seconds * fps).rounded()) }
            func hold(_ seconds: Double, _ on: ProposalTarget? = nil) throws {
                hovered = on
                for _ in 0..<frames(seconds) { try shot() }
            }

            // 1. The pill comes in under the selection, quiet.
            let entrance = frames(CardMotion.enterDuration)
            for i in 0..<frames(1.0) {
                try shot(opacity: Float(enter.value(at: min(1, Double(i + 1) / Double(entrance)))))
            }
            // 2. The pointer on it: `···` and × come; `···` opens the short menu; Pause pointed at; it closes.
            try hold(0.45, .primary(row.id))
            try hold(0.25, .menu(row.id))
            model.openMenu(row.id)
            try hold(0.3, .menu(row.id))
            try hold(0.5, .menuChoice(.pause))
            model.openMenu(nil)
            try hold(0.3, .primary(row.id))
            // 3. A click: the pill grows into a compact sheet, Drafting….
            hovered = nil
            model.lockedSide = .below
            model.expand(Self.preview("", streaming: true, verified: false))
            for i in 0..<frames(0.45) {
                model.morph = spring.value(target: 1.0, time: Double(i + 1) / fps)
                try shot()
            }
            model.morph = 1
            try hold(0.7)
            // The checked table comes: the sheet springs taller and its actions unlock.
            let compact = model.previewSize.height
            model.updatePreview(ProposalPreviewPatch(
                itemId: row.id, draftRev: 1, bodyMarkdown: Self.comparison, streaming: false, verified: true
            ))
            let full = model.previewSize.height
            for i in 0..<frames(0.45) {
                let t = spring.value(target: 1.0, time: Double(i + 1) / fps)
                model.previewHeightCap = compact + (full - compact) * CGFloat(t)
                try shot()
            }
            model.previewHeightCap = nil
            try hold(0.5)
            // 4. Refine…: the bar is the field; the words; ↵; Refining…; the two-row table, the bar's actions back.
            try hold(0.35, .preview(.input))
            model.refining = true
            model.inputFocused = true
            try hold(0.15)
            let typing = frames(0.9)
            for i in 0..<typing {
                model.inputText = String(typed.prefix(min(typed.count, Int(Double(typed.count) * Double(i + 1) / Double(typing)))))
                try shot()
            }
            try hold(0.25, .preview(.send))
            model.inputText = ""
            model.inputFocused = false
            model.refining = false
            model.updatePreview(ProposalPreviewPatch(itemId: row.id, steerBusy: true))
            try hold(0.6)
            // The two-row table settles: the sheet springs down to fit it, no empty foot.
            let held = model.previewSize.height
            model.updatePreview(ProposalPreviewPatch(itemId: row.id, draftRev: 2, bodyMarkdown: Self.refined, steerBusy: false))
            let fitted = model.previewSize.height
            let settle = Spring(response: 0.3, dampingRatio: 1)
            for i in 0..<frames(0.4) {
                let t = settle.value(target: 1.0, time: Double(i + 1) / fps)
                model.keptPreviewHeight = held + (fitted - held) * CGFloat(t)
                try shot()
            }
            model.keptPreviewHeight = fitted
            try hold(0.3)
            // 5. Copy: Copied, for a moment.
            try hold(0.3, .preview(.copy))
            model.copied = true
            try hold(0.9, .preview(.copy))
            try hold(0.6)
            model.copied = false
            // 6. ×: back into the pill, still.
            try hold(0.35, .preview(.close))
            hovered = nil
            model.collapse()
            for i in 0..<frames(ProposalController.collapseDuration) {
                let t = min(1, Double(i + 1) / fps / ProposalController.collapseDuration)
                model.morph = 1 - UnitCurve.easeOut.value(at: t)
                try shot()
            }
            model.morph = 0
            model.dropPreview()
            try hold(1.0)
        }
    }
}
