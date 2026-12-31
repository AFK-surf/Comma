import AppKit
import Foundation
import ProactiveFileCardCore
import SwiftUI
import Testing
@testable import ProactiveFileCardSnapshots
@testable import ProactiveFileCardUI

private let dragSnapshotDir = ProcessInfo.processInfo.environment["DRAG_SNAPSHOT_DIR"]

@Suite(.serialized) @MainActor struct DragSnapshots {
    @Test(.enabled(if: dragSnapshotDir != nil))
    func renderAfterAndMotion() throws {
        let outDir = URL(fileURLWithPath: try #require(dragSnapshotDir), isDirectory: true)
        let framesDir = outDir.appendingPathComponent("motion-frames", isDirectory: true)
        try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
        _ = NSApplication.shared

        let pdf = SnapshotRenderer.file(
            "pdf-long", name: "Q4 Financial Review & Margin Analysis 2026.pdf", type: "PDF",
            reason: "Downloaded just now", label: "Attach"
        )
        let img = SnapshotRenderer.file(
            "img-shot", name: "Screenshot 2026-12-10 at 14.32.png", type: "PNG", kind: .image,
            reason: "Screenshot just taken", label: "Attach", thumbnail: SampleScreenshot.png(light: false)
        )

        for dark in [false, true] {
            let top = try renderDragPanel(
                content: pdf, thread: SnapshotRenderer.english, draft: "Sending you the Q4 review",
                dark: dark, dragOffset: CGPoint(x: -44, y: -48)
            )
            let bottom = try renderDragPanel(
                content: img, thread: SnapshotRenderer.englishImage, draft: "Here’s the screenshot",
                dark: dark, dragOffset: CGPoint(x: -44, y: -48)
            )
            let combined = try #require(stack(top: top, bottom: bottom, dark: dark))
            let name = dark ? "after-drag-dark.png" : "after-drag-light.png"
            try SnapshotRenderer.writePNG(combined, to: outDir.appendingPathComponent(name))
        }

        try renderMotionFrames(content: pdf, to: framesDir)
    }

    private func makeController(for content: CardContent, lateThumbnail: Data? = nil) -> CardController {
        let controller = CardController(emit: { _ in })
        controller.screens = { [(CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 0, y: 0, width: 1512, height: 949))] }
        controller.primaryScreenHeight = { 982 }
        controller.backingScale = { 2 }
        controller.afterFirstFrame = { $0() }
        controller.isPanelPresented = { panel, _ in panel.isVisible }
        controller.canPostEvents = { true }
        var initial = content
        if lateThumbnail != nil { initial.thumbnailPNG = nil }
        controller.show(initial)
        if let lateThumbnail {
            controller.handle(.updateThumbnail(cardId: content.cardId, thumbnailPNG: lateThumbnail))
        }
        controller.panel.contentView?.layoutSubtreeIfNeeded()
        controller.panel.displayIfNeeded()
        for _ in 0..<50 where controller.model.regions.count < 5 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        if controller.model.regions[.visual] == nil {
            let w = CardMetrics.visualWidth(content)
            controller.model.regions = [
                .visual: CGRect(x: 0, y: 4, width: w, height: 36),
                .title: CGRect(x: w + CardMetrics.visualGap, y: 6.5, width: 140, height: 16),
                .subtitle: CGRect(x: w + CardMetrics.visualGap, y: 23.5, width: 120, height: 14),
            ]
        }
        return controller
    }

    private func addDualComponents(
        to root: CALayer, controller: CardController, contentRect: CGRect, offset: CGPoint, opacity: Float = 1
    ) throws {
        guard let handle = controller.dragHandleFrameInView() else { return }
        let insets = controller.model.insets
        let handleInStage = CGRect(
            x: contentRect.minX + (handle.minX - insets.left) + offset.x,
            y: contentRect.minY + (handle.minY - insets.top) + offset.y,
            width: handle.width,
            height: handle.height
        )
        for comp in controller.dragImageComponents() {
            guard let nsImg = comp.contents as? NSImage,
                  let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil)
            else { continue }
            // NSDraggingImageComponent.frame is unflipped (bottom-left origin) inside draggingFrame.
            let stageRect = CGRect(
                x: handleInStage.minX + comp.frame.minX,
                y: handleInStage.maxY - comp.frame.maxY,
                width: comp.frame.width,
                height: comp.frame.height
            )
            let layer = CALayer()
            layer.frame = Stage.layerFrame(stageRect)
            layer.contents = cgImg
            layer.contentsScale = 2
            layer.opacity = opacity
            root.addSublayer(layer)
        }
    }

    private func renderDragPanel(
        content: CardContent, thread: [SnapshotRenderer.Message], draft: String,
        dark: Bool, dragOffset: CGPoint
    ) throws -> CGImage {
        var shown = content
        shown.appearance = dark ? .dark : .light
        let scene = SnapshotRenderer.Scene(
            name: "after-\(content.cardId)-\(dark ? "dark" : "light")",
            backdrop: .conversation, backdropDark: dark, dark: dark, chinese: false,
            content: shown, thread: thread, draft: draft
        )
        let comp = try SnapshotRenderer.compose(scene)
        comp.model.dragging = true
        let scheme: ColorScheme = dark ? .dark : .light
        let contentRenderer = ImageRenderer(
            content: CardView(model: comp.model).padding(8).environment(\.colorScheme, scheme).environment(\.displayScale, 2)
        )
        contentRenderer.scale = 2
        contentRenderer.isOpaque = false
        comp.content.contents = contentRenderer.cgImage

        let controller = makeController(for: shown, lateThumbnail: shown.thumbnailPNG)
        defer { controller.finishLeaving() }
        let contentRect = Stage.contentRect(width: comp.model.contentWidth)
        try addDualComponents(to: comp.root, controller: controller, contentRect: contentRect, offset: dragOffset)

        if let hand = NSCursor.closedHand.image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let visualW = CardMetrics.visualWidth(shown)
            let titleGrab = CGPoint(
                x: contentRect.minX + visualW + CardMetrics.visualGap + 56 + dragOffset.x,
                y: contentRect.minY + 14 + dragOffset.y
            )
            let cursor = CALayer()
            let side: CGFloat = 18
            cursor.frame = Stage.layerFrame(CGRect(x: titleGrab.x - side / 2, y: titleGrab.y - side / 2, width: side, height: side))
            cursor.contents = hand
            comp.root.addSublayer(cursor)
        }
        return try #require(OffscreenRender.image(of: comp.root, size: Stage.size, scale: 2, at: CACurrentMediaTime()))
    }

    private func renderMotionFrames(content: CardContent, to framesDir: URL) throws {
        var shown = content
        shown.appearance = .light
        let controller = makeController(for: shown, lateThumbnail: shown.thumbnailPNG)
        defer { controller.finishLeaving() }

        let scene = SnapshotRenderer.Scene(
            name: "motion-drag", backdrop: .conversation, backdropDark: false, dark: false, chinese: false,
            content: shown, thread: SnapshotRenderer.english, draft: "Sending you the Q4 review"
        )
        let baseComp = try SnapshotRenderer.compose(scene)
        let contentRect = Stage.contentRect(width: baseComp.model.contentWidth)
        let visualW = CardMetrics.visualWidth(shown)
        let titleRegion = controller.model.regions[.title] ?? CGRect(x: visualW + CardMetrics.visualGap, y: 6.5, width: 140, height: 16)
        // Grab near the right tail of the long filename to verify 0.0 pt horizontal jump on press -> pickup.
        let grabBase = CGPoint(x: contentRect.minX + titleRegion.maxX - 18, y: contentRect.minY + titleRegion.midY)

        func renderCard(hovered: CardTarget?, pressed: CardTarget?, dragging: Bool) -> CGImage? {
            let m = CardModel()
            m.load(shown)
            m.contentWidth = baseComp.model.contentWidth
            m.opensUpward = true
            m.hovered = hovered
            m.pressed = pressed
            m.dragging = dragging
            let r = ImageRenderer(
                content: CardView(model: m).padding(8).environment(\.colorScheme, .light).environment(\.displayScale, 2)
            )
            r.scale = 2
            r.isOpaque = false
            return r.cgImage
        }

        let cardRest = try #require(renderCard(hovered: nil, pressed: nil, dragging: false))
        let cardHover = try #require(renderCard(hovered: .visual, pressed: nil, dragging: false))
        let cardPressed = try #require(renderCard(hovered: .visual, pressed: .visual, dragging: false))
        let cardDimmed = try #require(renderCard(hovered: nil, pressed: nil, dragging: true))
        let openHand = NSCursor.openHand.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let closedHand = NSCursor.closedHand.image.cgImage(forProposedRect: nil, context: nil, hints: nil)

        func easeInOutCubic(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        }
        func easeOutCubic(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            return 1 - pow(1 - t, 3)
        }

        let fps = 60
        let totalFrames = 204 // 3.4s at 60fps
        let apex = CGPoint(x: -108, y: -82)

        for frame in 0..<totalFrames {
            let t = Double(frame) / Double(fps)
            let root = CALayer()
            root.anchorPoint = .zero
            root.frame = CGRect(origin: .zero, size: Stage.size)
            let bg = CALayer()
            bg.frame = root.bounds
            bg.contents = baseComp.background
            root.addSublayer(bg)

            let field = FieldLayers(style: .backdrop)
            let fieldRect = Stage.fieldRect(content: contentRect)
            let insets = FieldMetrics.insets(opensUpward: true)
            let textX = visualW + CardMetrics.visualGap
            field.configure(
                size: fieldRect.size,
                content: CGRect(origin: CGPoint(x: insets.left, y: insets.top), size: contentRect.size),
                masks: FieldMetrics.Masks(
                    content: contentRect.size, words: FieldMetrics.Words(textX: textX, width: contentRect.width),
                    opensUpward: true, scale: 2
                ),
                tone: FieldTone.of(dark: false)
            )
            field.root.frame = Stage.layerFrame(fieldRect)
            root.addSublayer(field.root)

            let cardLayer = CALayer()
            cardLayer.frame = Stage.layerFrame(contentRect.insetBy(dx: -8, dy: -8))
            cardLayer.contentsScale = 2
            cardLayer.contentsGravity = .topLeft
            root.addSublayer(cardLayer)
            field.apply(presented: true, content: cardLayer)

            var cursorImg = openHand
            var cursorPt = grabBase

            if t < 0.20 {
                // Approach hover
                let p = easeOutCubic(t / 0.20)
                cardLayer.contents = p > 0.6 ? cardHover : cardRest
                cursorPt = CGPoint(x: grabBase.x + 26 * (1 - p), y: grabBase.y + 18 * (1 - p))
            } else if t < 0.45 {
                // Hovering over filename
                cardLayer.contents = cardHover
            } else if t < 0.72 {
                // Pressed on filename (icon + title tighten to 0.98)
                cardLayer.contents = cardPressed
                cursorImg = closedHand
            } else if t < 1.75 {
                // Dragging out: smooth dim crossfade (0.15s) + dual components glide with cursor
                let dragP = easeInOutCubic((t - 0.72) / (1.75 - 0.72))
                let dimP = easeOutCubic((t - 0.72) / 0.15)
                cardLayer.contents = cardDimmed
                if dimP < 1 {
                    let fadeOverlay = CALayer()
                    fadeOverlay.frame = cardLayer.frame
                    fadeOverlay.contents = cardRest
                    fadeOverlay.contentsScale = 2
                    fadeOverlay.opacity = Float(1 - dimP)
                    root.addSublayer(fadeOverlay)
                }
                let off = CGPoint(x: apex.x * dragP, y: apex.y * dragP)
                try addDualComponents(to: root, controller: controller, contentRect: contentRect, offset: off)
                cursorImg = closedHand
                cursorPt = CGPoint(x: grabBase.x + off.x, y: grabBase.y + off.y)
            } else if t < 2.10 {
                // Hold at apex
                cardLayer.contents = cardDimmed
                try addDualComponents(to: root, controller: controller, contentRect: contentRect, offset: apex)
                cursorImg = closedHand
                cursorPt = CGPoint(x: grabBase.x + apex.x, y: grabBase.y + apex.y)
            } else if t < 2.65 {
                // Cancel snap-back: ghost flies smoothly back to draggingFrame origin
                let backP = easeOutCubic((t - 2.10) / (2.65 - 2.10))
                let off = CGPoint(x: apex.x * (1 - backP), y: apex.y * (1 - backP))
                cardLayer.contents = cardDimmed
                try addDualComponents(to: root, controller: controller, contentRect: contentRect, offset: off)
                cursorImg = openHand
                cursorPt = CGPoint(x: grabBase.x + apex.x, y: grabBase.y + apex.y)
            } else if t < 2.85 {
                // Arrived: source card icon + title smoothly recover (0.15s easeOut)
                let recP = easeOutCubic((t - 2.65) / 0.15)
                cardLayer.contents = cardRest
                if recP < 1 {
                    let dimOverlay = CALayer()
                    dimOverlay.frame = cardLayer.frame
                    dimOverlay.contents = cardDimmed
                    dimOverlay.contentsScale = 2
                    dimOverlay.opacity = Float(1 - recP)
                    root.addSublayer(dimOverlay)
                }
                cursorImg = openHand
                cursorPt = CGPoint(x: grabBase.x + apex.x, y: grabBase.y + apex.y)
            } else {
                cardLayer.contents = cardRest
                cursorImg = openHand
                cursorPt = CGPoint(x: grabBase.x + apex.x, y: grabBase.y + apex.y)
            }

            if let cursorImg {
                let cursor = CALayer()
                let side: CGFloat = 18
                cursor.frame = Stage.layerFrame(CGRect(x: cursorPt.x - side / 2, y: cursorPt.y - side / 2, width: side, height: side))
                cursor.contents = cursorImg
                root.addSublayer(cursor)
            }

            let img = try #require(OffscreenRender.image(of: root, size: Stage.size, scale: 2, at: 0))
            let url = framesDir.appendingPathComponent(String(format: "frame-%04d.png", frame))
            try SnapshotRenderer.writePNG(img, to: url)
        }
    }

    private func stack(top: CGImage, bottom: CGImage, dark: Bool) -> CGImage? {
        let gap = 4
        let w = top.width
        let h = top.height + bottom.height + gap
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setFillColor(dark ? CGColor(srgbRed: 0.22, green: 0.22, blue: 0.24, alpha: 1) : CGColor(srgbRed: 0.85, green: 0.85, blue: 0.87, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(bottom, in: CGRect(x: 0, y: 0, width: w, height: bottom.height))
        ctx.draw(top, in: CGRect(x: 0, y: bottom.height + gap, width: w, height: top.height))
        return ctx.makeImage()
    }
}
