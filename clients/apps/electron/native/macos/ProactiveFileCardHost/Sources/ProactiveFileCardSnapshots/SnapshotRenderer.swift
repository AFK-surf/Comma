import AppKit
import ProactiveFileCardCore
import ProactiveFileCardUI
import SwiftUI

/// `--render-snapshots <dir>`: the suggestion in its states, as PNGs for
/// review. The content is drawn by the same SwiftUI views the panel shows,
/// and the field by the same Core Animation layers (FieldLayers), rendered
/// offscreen by CARenderer over a drawn scene: there the backdrop samples the
/// scene below it in the same layer tree, where on screen it samples the
/// windows below the panel. Every string is one Main sends
/// (proactivity-labels.ts). Nothing here runs when Main starts the host.
@MainActor
enum SnapshotRenderer {
    enum Backdrop: String, CaseIterable {
        case conversation
        case slackLight = "slack-light"
        case slackDark = "slack-dark"
        case white
        case black
        case gray
        case photo
        case split
        case sky
    }

    struct Scene {
        let name: String
        let backdrop: Backdrop
        /// The conversation's own theme (the app behind), apart from the suggestion's.
        let backdropDark: Bool
        let dark: Bool
        let chinese: Bool
        let content: CardContent
        var mode: (actionMode: ActionMode, label: String, notice: String)?
        var hovered: CardTarget?
        var scale: CGFloat = 2
        var thread: [Message] = []
        var draft = ""
        /// Also writes the background, the field without the content, the
        /// content alone and a JSON of where everything is, for measuring.
        var measure = false
        var increasedContrast = false
    }

    struct Message {
        let author: String
        let text: String
        var mine = false
    }

    /// - Parameter only: renders just the scenes whose names start with it
    ///   ("motion" for the frames alone); nil renders everything.
    static func renderAll(to directory: URL, only: String? = nil) -> Bool {
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for sub in ["field", "motion", "measure"] {
                try fm.createDirectory(at: directory.appendingPathComponent(sub), withIntermediateDirectories: true)
            }
            var manifest: [String] = []
            for scene in scenes() + fieldMatrix() where only.map(scene.name.hasPrefix) ?? true {
                try render(scene, to: directory, manifest: &manifest)
            }
            if only.map("motion".hasPrefix) ?? true {
                try renderMotion(to: directory.appendingPathComponent("motion"), manifest: &manifest)
            }
            for dark in [false, true] {
                let name = dark ? "paper-icons-dark@2x.png" : "paper-icons-light@2x.png"
                try writeSwiftUI(PaperIconSheet(), dark: dark, to: directory.appendingPathComponent(name))
                manifest.append("\(name): every paper glyph at the suggestion's size and twice it (SwiftUI, ImageRenderer).")
            }
            let note = """
            Proactive file suggestion — snapshots

            Rendered offscreen with the host's own code: the content by the SwiftUI views the panel shows
            (ImageRenderer), the field behind it by the same Core Animation layers (FieldLayers:
            CABackdropLayer + variableBlur, a luminance halo through colorMatrix + luminanceMap +
            luminosityBlendMode, and a neutral grey mist, each under its feathered mask) through CARenderer.
            In these images the backdrop samples the drawn scene below it in the same layer tree; on screen
            it samples the other apps' windows below the panel. A capture on a real, unlocked Mac is still to come.
            Every string on the suggestion is one Main sends (proactivity-labels.ts).

            """
            try (note + manifest.sorted().joined(separator: "\n") + "\n")
                .write(to: directory.appendingPathComponent("MANIFEST.txt"), atomically: true, encoding: .utf8)
            return true
        } catch {
            FileHandle.standardError.write(Data("Snapshots failed: \(error)\n".utf8))
            return false
        }
    }

    // MARK: Scenes

    static func file(
        _ id: String, name: String, type: String, kind: FileKind = .file, reason: String,
        label: String, thumbnail: Data? = nil
    ) -> CardContent {
        CardContent(
            cardId: id, fileName: name, fileExtension: type, fileKind: kind,
            filePath: "/Users/lin/Downloads/\(name)", reason: reason,
            sourceLabel: "Downloads", ageLabel: "just now", thumbnailPNG: thumbnail,
            actionMode: .attach, primaryActionLabel: label,
            anchorRect: AnchorRect(x: 0, y: 0, width: 512, height: 44),
            autoDismissMs: 10_000, dismissLabel: label == "添加附件" ? "关闭" : "Dismiss"
        )
    }

    /// The question the suggestion answers stays clear of the field: the two
    /// short messages after it are what the blur passes over.
    static let english: [Message] = [
        Message(author: "Lin Chen", text: "Morning! Did finance send over the Q4 numbers?"),
        Message(author: "You", text: "Yes, the final deck came in last night", mine: true),
        Message(author: "Lin Chen", text: "Can you share the Q4 review before the 3pm sync?"),
        Message(author: "You", text: "Sure, one sec", mine: true),
        Message(author: "Lin Chen", text: "Thanks, no rush"),
    ]
    static let englishImage: [Message] = [
        Message(author: "Lin Chen", text: "The upload keeps failing for me too"),
        Message(author: "You", text: "Same here since this morning", mine: true),
        Message(author: "Lin Chen", text: "What does the error look like on your side?"),
        Message(author: "You", text: "Sure, one sec", mine: true),
        Message(author: "Lin Chen", text: "Thanks, no rush"),
    ]
    static let chinese: [Message] = [
        Message(author: "陈琳", text: "早！财务那边 Q4 的数据发了吗？"),
        Message(author: "你", text: "发了，最终版昨晚到的", mine: true),
        Message(author: "陈琳", text: "三点同步会前能把 Q4 复盘发我吗？"),
        Message(author: "你", text: "好的，马上", mine: true),
        Message(author: "陈琳", text: "谢谢，不急"),
    ]
    static let busy: [Message] = [
        Message(author: "Sam Park", text: "Pushed the fix for the flaky upload test, CI is green again on main"),
        Message(author: "Ava Liu", text: "Thanks! Can someone look at the onboarding copy before Thursday? The second step still says beta"),
        Message(author: "Noah Kim", text: "On it. Also moving the design review to 4pm, the room was double booked"),
        Message(author: "Lin Chen", text: "Reminder that the Q4 review is due today, please add your numbers to the shared sheet"),
        Message(author: "Sam Park", text: "Added mine. Hardware margins came in higher than the forecast"),
        Message(author: "Lin Chen", text: "Can you share the Q4 review before the 3pm sync?"),
    ]

    static func scenes() -> [Scene] {
        let screenshot = SampleScreenshot.png(light: false)
        let whiteShot = SampleScreenshot.png(light: true)
        let review = file("review", name: "Q4 Review.pdf", type: "PDF", reason: "Downloaded just now", label: "Attach")
        let shot = file(
            "image", name: "Screenshot 2026-12-10 at 14.32.png", type: "PNG", kind: .image,
            reason: "Screenshot just taken", label: "Attach", thumbnail: screenshot
        )
        let whiteImage = file(
            "image-white", name: "Screenshot 2026-12-10 at 14.32.png", type: "PNG", kind: .image,
            reason: "Screenshot just taken", label: "Attach", thumbnail: whiteShot
        )
        let notes = file("notes-zh", name: "会议纪要.m4a", type: "M4A", reason: "2 分钟前保存", label: "添加附件")
        let reviewZh = file("review-zh", name: "Q4 复盘.pdf", type: "PDF", reason: "刚下载", label: "添加附件")
        let changed = (ActionMode.copyOrDrag, "Copy file", "Changed — copy or drag in")
        let changedZh = (ActionMode.copyOrDrag, "复制文件", "内容已变，复制或拖入")
        return [
            Scene(name: "card-file-light@2x", backdrop: .conversation, backdropDark: false, dark: false, chinese: false,
                  content: review, thread: english, draft: "Sending you the Q4 review", measure: true),
            Scene(name: "card-file-dark@2x", backdrop: .conversation, backdropDark: true, dark: true, chinese: false,
                  content: review, thread: english, draft: "Sending you the Q4 review", measure: true),
            Scene(name: "card-image-light@2x", backdrop: .conversation, backdropDark: false, dark: false, chinese: false,
                  content: shot, thread: englishImage, draft: "Here’s the screenshot", measure: true),
            Scene(name: "card-image-dark@2x", backdrop: .conversation, backdropDark: true, dark: true, chinese: false,
                  content: shot, thread: englishImage, draft: "Here’s the screenshot", measure: true),
            Scene(name: "card-copy-drag-light@2x", backdrop: .conversation, backdropDark: false, dark: false, chinese: false,
                  content: review, mode: changed, hovered: .visual, thread: english, draft: "Sending you the Q4 review",
                  measure: true),
            Scene(name: "card-image-white-light@2x", backdrop: .conversation, backdropDark: false, dark: false,
                  chinese: false, content: whiteImage, thread: englishImage, draft: "Here’s the screenshot", measure: true),
            Scene(name: "card-file-light-zh@2x", backdrop: .conversation, backdropDark: false, dark: false, chinese: true,
                  content: notes, thread: chinese, draft: "会议纪要发你", measure: true),
            Scene(name: "card-copy-drag-dark-zh@2x", backdrop: .conversation, backdropDark: true, dark: true, chinese: true,
                  content: reviewZh, mode: changedZh, hovered: .visual, thread: chinese, draft: "把 Q4 复盘发你",
                  measure: true),
            Scene(name: "card-hover-primary-light@2x", backdrop: .conversation, backdropDark: false, dark: false,
                  chinese: false, content: review, hovered: .primary, thread: english, draft: "Sending you the Q4 review"),
            Scene(name: "card-hover-dismiss-dark@2x", backdrop: .conversation, backdropDark: true, dark: true,
                  chinese: false, content: review, hovered: .dismiss, thread: english, draft: "Sending you the Q4 review"),
            Scene(name: "card-busy-light@2x", backdrop: .slackLight, backdropDark: false, dark: false, chinese: false,
                  content: review, thread: busy, draft: "Sending you the Q4 review"),
            Scene(name: "card-busy-dark@2x", backdrop: .slackDark, backdropDark: true, dark: true, chinese: false,
                  content: review, thread: busy, draft: "Sending you the Q4 review"),
            Scene(name: "card-sky-light@2x", backdrop: .sky, backdropDark: false, dark: false, chinese: false,
                  content: review, draft: "Sending you the Q4 review"),
            Scene(name: "card-sky-dark@2x", backdrop: .sky, backdropDark: true, dark: true, chinese: false,
                  content: shot, draft: "Here’s the screenshot"),
            Scene(name: "card-increased-contrast-light@2x", backdrop: .conversation, backdropDark: false, dark: false,
                  chinese: false, content: review, thread: english, draft: "Sending you the Q4 review",
                  increasedContrast: true),
            Scene(name: "card-file-light@1x", backdrop: .conversation, backdropDark: false, dark: false, chinese: false,
                  content: review, scale: 1, thread: english, draft: "Sending you the Q4 review"),
            Scene(name: "card-image-dark@1x", backdrop: .conversation, backdropDark: true, dark: true, chinese: false,
                  content: shot, scale: 1, thread: englishImage, draft: "Here’s the screenshot"),
        ]
    }

    /// Every background Fable named, under both appearances, crossed ones
    /// included, with the paper and with a light screenshot's thumbnail.
    static func fieldMatrix() -> [Scene] {
        let review = file("review", name: "Q4 Review.pdf", type: "PDF", reason: "Downloaded just now", label: "Attach")
        let shot = file(
            "image", name: "Screenshot 2026-12-10 at 14.32.png", type: "PNG", kind: .image,
            reason: "Screenshot just taken", label: "Attach", thumbnail: SampleScreenshot.png(light: true)
        )
        var scenes: [Scene] = []
        let backdrops: [(Backdrop, Bool)] = [
            (.white, false), (.black, true), (.gray, false), (.slackLight, false), (.slackDark, true),
            (.photo, false), (.split, false), (.sky, false),
        ]
        for (backdrop, backdropDark) in backdrops {
            for dark in [false, true] {
                for (suffix, content) in [("", review), ("-image", shot)] {
                    scenes.append(Scene(
                        name: "field/\(backdrop.rawValue)-\(dark ? "dark" : "light")\(suffix)@2x", backdrop: backdrop,
                        backdropDark: backdropDark, dark: dark, chinese: false, content: content,
                        thread: backdrop == .slackLight || backdrop == .slackDark ? busy : [],
                        draft: "Sending you the Q4 review", measure: true
                    ))
                }
            }
        }
        return scenes
    }

    // MARK: Rendering

    struct Composition {
        let root: CALayer
        let field: FieldLayers
        let content: CALayer
        let background: CGImage
        let contentImage: CGImage
        let model: CardModel
        let palette: CardPalette
    }

    static func compose(_ scene: Scene) throws -> Composition {
        let model = CardModel()
        model.load(scene.content)
        if let mode = scene.mode {
            model.actionMode = mode.actionMode
            model.primaryActionLabel = mode.label
            model.notice = mode.notice
        }
        // As the panel does: sized for what it says, widened for a mode's words.
        var words = scene.content
        words.reason = model.subtitle
        words.primaryActionLabel = model.primaryActionLabel
        model.contentWidth = max(CardMetrics.width(for: scene.content), CardMetrics.width(for: words))
        model.opensUpward = true
        model.hovered = scene.hovered
        model.increasedContrast = scene.increasedContrast
        let scheme: ColorScheme = scene.dark ? .dark : .light

        let contentRenderer = ImageRenderer(
            content: CardView(model: model).padding(8).environment(\.colorScheme, scheme)
        )
        contentRenderer.scale = scene.scale
        contentRenderer.isOpaque = false
        let stage = ImageRenderer(content: StageView(scene: scene))
        stage.scale = scene.scale
        guard let contentImage = contentRenderer.cgImage, let background = stage.cgImage else {
            throw SnapshotError.render(scene.name)
        }

        let size = Stage.size
        let root = CALayer()
        root.anchorPoint = .zero
        root.frame = CGRect(origin: .zero, size: size)
        let backgroundLayer = CALayer()
        backgroundLayer.frame = root.bounds
        backgroundLayer.contents = background
        root.addSublayer(backgroundLayer)

        let style: FieldStyle = scene.increasedContrast ? .plate : .backdrop
        let field = FieldLayers(style: style)
        let contentRect = Stage.contentRect(width: model.contentWidth)
        let fieldRect = Stage.fieldRect(content: contentRect)
        let insets = FieldMetrics.insets(opensUpward: true)
        let textX = CardMetrics.visualWidth(scene.content) + CardMetrics.visualGap
        field.configure(
            size: fieldRect.size,
            content: CGRect(origin: CGPoint(x: insets.left, y: insets.top), size: contentRect.size),
            masks: FieldMetrics.Masks(
                content: contentRect.size, words: FieldMetrics.Words(textX: textX, width: contentRect.width),
                opensUpward: true, scale: max(scene.scale, 2)
            ),
            tone: FieldTone.of(dark: scene.dark)
        )
        field.root.frame = Stage.layerFrame(fieldRect)
        root.addSublayer(field.root)

        let contentLayer = CALayer()
        contentLayer.frame = Stage.layerFrame(contentRect.insetBy(dx: -8, dy: -8))
        contentLayer.contents = contentImage
        contentLayer.contentsScale = scene.scale
        contentLayer.contentsGravity = .topLeft
        root.addSublayer(contentLayer)
        field.apply(presented: true, content: contentLayer)

        if scene.hovered == .visual,
           let hand = NSCursor.openHand.image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            // The pointer resting on the file, as the person would see it.
            let cursor = CALayer()
            let side: CGFloat = 16
            let visual = CGRect(x: contentRect.minX, y: contentRect.minY + CardMetrics.inset,
                                width: CardMetrics.visualWidth(scene.content), height: CardMetrics.thumbnail)
            cursor.frame = Stage.layerFrame(CGRect(x: visual.midX - side / 2 + 2, y: visual.midY - side / 2 + 3,
                                                   width: side, height: side))
            cursor.contents = hand
            root.addSublayer(cursor)
        }
        let palette = CardPalette.of(scheme, increasedContrast: scene.increasedContrast)
        return Composition(
            root: root, field: field, content: contentLayer, background: background,
            contentImage: contentImage, model: model, palette: palette
        )
    }

    static func render(_ scene: Scene, to directory: URL, manifest: inout [String]) throws {
        let composition = try compose(scene)
        let time = CACurrentMediaTime()
        guard let image = OffscreenRender.image(of: composition.root, size: Stage.size, scale: scene.scale, at: time) else {
            throw SnapshotError.render(scene.name)
        }
        try writePNG(image, to: directory.appendingPathComponent("\(scene.name).png"))
        manifest.append("\(scene.name).png: \(describe(scene)).")
        guard scene.measure else { return }

        let base = directory.appendingPathComponent("measure").appendingPathComponent(
            scene.name.replacingOccurrences(of: "/", with: "-")
        )
        try writePNG(composition.background, to: URL(fileURLWithPath: base.path + ".bg.png"))
        try writePNG(composition.contentImage, to: URL(fileURLWithPath: base.path + ".content.png"))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        composition.content.opacity = 0
        CATransaction.commit()
        if let fieldOnly = OffscreenRender.image(of: composition.root, size: Stage.size, scale: scene.scale, at: time) {
            try writePNG(fieldOnly, to: URL(fileURLWithPath: base.path + ".field.png"))
        }
        // The field's masks, for measuring its shape.
        if scene.name == "card-file-light@2x" {
            let contentSize = CardMetrics.contentSize(width: composition.model.contentWidth)
            let words = FieldMetrics.Words(
                textX: CardMetrics.visualWidth(scene.content) + CardMetrics.visualGap, width: contentSize.width
            )
            let kinds: [(FieldMetrics.Mask, String)] = [(.blur, "blur"), (.halo, "halo"), (.edge, "edge"), (.tint, "tint")]
            for (kind, label) in kinds {
                if let mask = FieldMetrics.mask(kind, content: contentSize, words: words, opensUpward: true, scale: 2) {
                    try writePNG(mask, to: URL(fileURLWithPath: base.path + ".mask-\(label).png"))
                }
            }
        }
        let metrics = metrics(scene, composition)
        let data = try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: base.path + ".json"))
    }

    static func describe(_ scene: Scene) -> String {
        var parts = [
            "\(scene.backdrop.rawValue) behind (\(scene.backdropDark ? "dark" : "light"))",
            "\(scene.dark ? "dark" : "light") suggestion",
            "“\(scene.content.fileName)” · “\(scene.mode?.notice ?? scene.content.reason)” · “\(scene.mode?.label ?? scene.content.primaryActionLabel)”",
        ]
        if let hovered = scene.hovered { parts.append("pointer on \(hovered)") }
        if scene.increasedContrast { parts.append("Increase Contrast (plate)") }
        parts.append("@\(Int(scene.scale))x, offscreen CARenderer")
        return parts.joined(separator: ", ")
    }

    static func metrics(_ scene: Scene, _ composition: Composition) -> [String: Any] {
        let contentRect = Stage.contentRect(width: composition.model.contentWidth)
        let fieldRect = Stage.fieldRect(content: contentRect)
        func rect(_ r: CGRect) -> [Double] { [r.minX, r.minY, r.width, r.height].map { Double($0) } }
        var regions: [String: [Double]] = [:]
        for (part, frame) in composition.model.regions {
            regions["\(part)"] = rect(frame.offsetBy(dx: contentRect.minX, dy: contentRect.minY))
        }
        func rgba(_ color: Color) -> [Double] {
            let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
            return [ns.redComponent, ns.greenComponent, ns.blueComponent, ns.alphaComponent].map { Double($0) }
        }
        let palette = composition.palette
        return [
            "name": scene.name,
            "scale": Double(scene.scale),
            "stage": [Double(Stage.size.width), Double(Stage.size.height)],
            "composer": rect(Stage.composerRect),
            "content": rect(contentRect),
            "field": rect(fieldRect),
            "regions": regions,
            "colors": [
                "title": rgba(palette.title), "subtitle": rgba(palette.subtitle), "action": rgba(palette.action),
                "actionFill": rgba(scene.hovered == .primary ? palette.actionFillHover : palette.actionFill),
                "dismiss": rgba(scene.hovered == .dismiss ? palette.dismissGlyphHover : palette.dismissGlyph),
                "paperGlyph": rgba(palette.paper.glyph), "paperLabel": rgba(palette.paper.label),
                "pageTop": rgba(palette.paper.pageTop), "pageBottom": rgba(palette.paper.pageBottom),
            ],
            "appearance": scene.dark ? "dark" : "light",
            "backdrop": scene.backdrop.rawValue,
            "backdropDark": scene.backdropDark,
            "toneLimit": FieldTone.of(dark: scene.dark).limit,
            "fieldStyle": composition.field.style == .backdrop ? "backdrop" : "plate",
            "visualKind": scene.content.fileKind == .image && scene.content.thumbnailPNG != nil ? "image" : "paper",
        ]
    }

    /// Entering and leaving at 120 frames a second: the very animations the
    /// panel adds (FieldLayers.animate), on a frozen timeline that each frame
    /// sets to its own time, so rendering time never runs them ahead. Each
    /// frame's content opacity is also measured over a flat white page (the
    /// title's ink against its full-opacity ink) and logged beside the curve.
    static func renderMotion(to directory: URL, manifest: inout [String]) throws {
        let review = file("review", name: "Q4 Review.pdf", type: "PDF", reason: "Downloaded just now", label: "Attach")
        for dark in [false, true] {
            let scene = Scene(name: "motion", backdrop: .conversation, backdropDark: dark, dark: dark, chinese: false,
                              content: review, thread: english, draft: "Sending you the Q4 review")
            let composition = try compose(scene)
            let probe = try compose(Scene(name: "probe", backdrop: .white, backdropDark: false, dark: false,
                                          chinese: false, content: review, draft: ""))
            var frames: [CGImage] = []
            var log: [[String: Double]] = []
            let contentRect = Stage.contentRect(width: composition.model.contentWidth)
            let crop = Stage.fieldRect(content: contentRect).insetBy(dx: -8, dy: -8)
            let titleBox = (composition.model.regions[.title] ?? CGRect(x: 38, y: 6, width: 80, height: 16))
                .offsetBy(dx: contentRect.minX, dy: contentRect.minY)
            for c in [composition, probe] {
                c.field.keepsFinishedAnimations = true
                c.root.speed = 0
                c.field.apply(presented: false, content: c.content)
            }
            // Title ink at full opacity on the probe's white page.
            func titleInk(_ image: CGImage) -> Double {
                guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
                let s = 2.0
                var sum = 0.0, count = 0.0
                for y in Int(titleBox.minY * s)..<Int(titleBox.maxY * s) {
                    for x in Int(titleBox.minX * s)..<Int(titleBox.maxX * s) {
                        let o = y * image.bytesPerRow + x * 4
                        sum += 255 - Double(bytes[o + 1])
                        count += 1
                    }
                }
                return count > 0 ? sum / count : 0
            }
            probe.field.apply(presented: true, content: probe.content)
            guard let full = OffscreenRender.image(of: probe.root, size: Stage.size, scale: 2, at: 0) else {
                throw SnapshotError.render("motion probe")
            }
            let fullInk = titleInk(full)
            probe.field.apply(presented: false, content: probe.content)
            func shoot(_ local: CFTimeInterval, _ phase: Double, _ t: Double, _ progress: Double) throws {
                composition.root.timeOffset = local
                probe.root.timeOffset = local
                guard let image = OffscreenRender.image(of: composition.root, size: Stage.size, scale: 2, at: 0),
                      let cropped = image.cropping(to: CGRect(
                        x: crop.minX * 2, y: crop.minY * 2, width: crop.width * 2, height: crop.height * 2
                      )),
                      let probed = OffscreenRender.image(of: probe.root, size: Stage.size, scale: 2, at: 0)
                else { throw SnapshotError.render("motion") }
                frames.append(cropped)
                let measured = fullInk > 0 ? titleInk(probed) / fullInk : 0
                log.append(["phase": phase, "ms": t * 1000, "progress": progress, "measured": measured])
            }
            // Local times on the frozen timelines: enter at 1s, then leave at 3s
            // (added once entering is drawn: it replaces the same key paths).
            let enter: CFTimeInterval = 1, exit: CFTimeInterval = 3
            for c in [composition, probe] {
                c.field.animate(
                    presented: true, content: c.content, duration: CardMotion.enterDuration,
                    curve: CardMotion.enterCurve, beginTime: enter
                )
            }
            let enterFrames = Int((CardMotion.enterDuration * 120).rounded(.up))
            for frame in 0...enterFrames {
                let t = Double(frame) / 120
                try shoot(enter + t, 0, t, CardMotion.progress(at: t / CardMotion.enterDuration, curve: CardMotion.enterCurve))
            }
            for c in [composition, probe] {
                c.field.animate(
                    presented: false, content: c.content, duration: CardMotion.exitDuration,
                    curve: CardMotion.exitCurve, beginTime: exit
                )
            }
            let exitFrames = Int((CardMotion.exitDuration * 120).rounded(.up))
            for frame in 0...exitFrames {
                let t = Double(frame) / 120
                try shoot(exit + t, 1, t, 1 - CardMotion.progress(at: t / CardMotion.exitDuration, curve: CardMotion.exitCurve))
            }
            let name = "motion-\(dark ? "dark" : "light")@2x"
            if let strip = filmstrip(frames, columns: 4) {
                try writePNG(strip, to: directory.appendingPathComponent("\(name).png"))
            }
            for (index, frame) in frames.enumerated() {
                try writePNG(frame, to: directory.appendingPathComponent(String(format: "%@-%03d.png", name, index)))
            }
            let data = try JSONSerialization.data(withJSONObject: log, options: [.prettyPrinted])
            try data.write(to: directory.appendingPathComponent("\(name).json"))
            let worst = log.map { abs(($0["measured"] ?? 0) - ($0["progress"] ?? 0)) }.max() ?? 0
            manifest.append(
                "motion/\(name).png: entering (\(enterFrames + 1) frames, \(Int(CardMotion.enterDuration * 1000)) ms) then leaving (\(exitFrames + 1) frames, \(Int(CardMotion.exitDuration * 1000)) ms) at 120 fps on a frozen timeline, read left to right, top to bottom; one curve drives the blur, the pull, both layers' alpha and the content's opacity. Measured content opacity against the curve: worst difference \(String(format: "%.3f", worst)) (\(name).json)."
            )
        }
    }

    static func filmstrip(_ frames: [CGImage], columns: Int) -> CGImage? {
        guard let first = frames.first else { return nil }
        let gap = 8
        let rows = (frames.count + columns - 1) / columns
        let width = columns * first.width + (columns + 1) * gap
        let height = rows * first.height + (rows + 1) * gap
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (index, frame) in frames.enumerated() {
            let column = index % columns, row = index / columns
            let x = gap + column * (first.width + gap)
            let y = height - (gap + row * (first.height + gap)) - first.height
            context.draw(frame, in: CGRect(x: x, y: y, width: first.width, height: first.height))
        }
        return context.makeImage()
    }

    private static func writeSwiftUI(_ view: some View, dark: Bool, to url: URL) throws {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = 2
        guard let image = renderer.cgImage else { throw SnapshotError.render(url.lastPathComponent) }
        try writePNG(image, to: url)
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw SnapshotError.encode(url.lastPathComponent)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        print(url.path)
    }

    enum SnapshotError: Error {
        case render(String)
        case encode(String)
    }
}

/// The scene's geometry, in points from its top-left corner: the message box
/// along the bottom, the suggestion on its top-right outer corner as the
/// panel places it (10pt above it, right edges flush), the field around it.
enum Stage {
    static let size = CGSize(width: 640, height: 320)
    /// The box's side margins leave room for the field's 36pt to the right.
    static let inset: CGFloat = 56
    static let bottom: CGFloat = 24
    static let composerHeight: CGFloat = 44

    static var composerRect: CGRect {
        CGRect(x: inset, y: size.height - bottom - composerHeight, width: size.width - inset * 2, height: composerHeight)
    }

    /// On the box's top-right outer corner, its right edge on the box's.
    static func contentRect(width: CGFloat) -> CGRect {
        CGRect(
            x: composerRect.maxX - width, y: composerRect.minY - CardPlacementSolver.gap - CardMetrics.height,
            width: width, height: CardMetrics.height
        )
    }

    static func fieldRect(content: CGRect) -> CGRect {
        let insets = FieldMetrics.insets(opensUpward: true)
        return CGRect(
            x: content.minX - insets.left, y: content.minY - insets.top,
            width: content.width + insets.left + insets.right, height: content.height + insets.top + insets.bottom
        )
    }

    /// A rect from the top-left in the layer tree's terms (y up).
    static func layerFrame(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: size.height - rect.maxY, width: rect.width, height: rect.height)
    }
}

/// What is behind the suggestion in a snapshot: a conversation and its
/// message box, or a plain page, a photo, a sky.
private struct StageView: View {
    let scene: SnapshotRenderer.Scene

    private var dark: Bool { scene.backdropDark }
    private var ink: Color { dark ? Color(white: 0.92) : Color(white: 0.1) }
    private var quiet: Color { dark ? Color(white: 0.6) : Color(white: 0.45) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            background
            if !scene.thread.isEmpty {
                thread
                    .frame(width: Stage.size.width - Stage.inset * 2, height: Stage.composerRect.minY - 10, alignment: .bottom)
                    .clipped()
                    .offset(x: Stage.inset)
            }
            composer
                .frame(width: Stage.composerRect.width, height: Stage.composerRect.height)
                .offset(x: Stage.composerRect.minX, y: Stage.composerRect.minY)
        }
        .frame(width: Stage.size.width, height: Stage.size.height, alignment: .topLeading)
        .clipped()
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    @ViewBuilder
    private var background: some View {
        switch scene.backdrop {
        case .conversation, .slackLight, .slackDark:
            dark ? Color(red: 0.11, green: 0.11, blue: 0.118) : Color.white
        case .white:
            Color.white
        case .black:
            Color.black
        case .gray:
            Color(.sRGB, white: 128.0 / 255, opacity: 1)
        case .photo:
            SamplePhoto()
        case .split:
            HStack(spacing: 0) {
                Color.white.frame(width: Stage.contentRect(width: 240).minX + 120)
                Color.black
            }
        case .sky:
            ZStack {
                LinearGradient(
                    colors: dark
                        ? [Color(red: 0.07, green: 0.2, blue: 0.42), Color(red: 0.2, green: 0.42, blue: 0.68)]
                        : [Color(red: 0.2, green: 0.5, blue: 0.86), Color(red: 0.62, green: 0.8, blue: 0.96)],
                    startPoint: .top, endPoint: .bottom
                )
                Ellipse().fill(.white.opacity(dark ? 0.12 : 0.35)).frame(width: 260, height: 70).blur(radius: 26)
                    .offset(x: -110, y: 60)
                Ellipse().fill(.white.opacity(dark ? 0.1 : 0.3)).frame(width: 220, height: 60).blur(radius: 24)
                    .offset(x: 150, y: -70)
            }
        }
    }

    @ViewBuilder
    private var thread: some View {
        if scene.backdrop == .conversation {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(scene.thread.indices, id: \.self) { index in
                    bubble(scene.thread[index])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(scene.thread.indices, id: \.self) { index in
                    row(scene.thread[index])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A chat bubble: theirs on the left in grey, mine on the right in blue.
    private func bubble(_ message: SnapshotRenderer.Message) -> some View {
        Text(message.text)
            .font(.system(size: 13.5))
            .foregroundStyle(message.mine ? Color.white : ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(message.mine
                        ? Color(red: 0.04, green: 0.52, blue: 1)
                        : (dark ? Color(white: 0.22) : Color(white: 0.92)))
            )
            .frame(maxWidth: 360, alignment: message.mine ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: message.mine ? .trailing : .leading)
    }

    /// A row of a team chat: a square avatar, the name and time, the message.
    private func row(_ message: SnapshotRenderer.Message) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(String(message.author.split(separator: " ").compactMap(\.first)))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(avatarColor(message.author)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(message.author).font(.system(size: 13, weight: .bold)).foregroundStyle(ink)
                    Text("14:3\(message.text.count % 10)").font(.system(size: 11)).foregroundStyle(quiet)
                }
                Text(message.text)
                    .font(.system(size: 13.5))
                    .foregroundStyle(ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func avatarColor(_ name: String) -> Color {
        switch name.first {
        case "S": Color(red: 0.2, green: 0.55, blue: 0.4)
        case "A": Color(red: 0.75, green: 0.35, blue: 0.3)
        case "N": Color(red: 0.35, green: 0.4, blue: 0.75)
        default: Color(red: 0.55, green: 0.35, blue: 0.65)
        }
    }

    private var composer: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let night = dark && scene.backdrop != .sky
        return HStack(spacing: 0) {
            Text(scene.draft)
                .font(.system(size: 13.5))
                .foregroundStyle(night ? Color(white: 0.92) : Color(white: 0.1))
            // The caret after the last word.
            RoundedRectangle(cornerRadius: 0.5)
                .fill(Color(red: 0.04, green: 0.52, blue: 1))
                .frame(width: 1.5, height: 17)
                .padding(.leading, 1)
            Spacer(minLength: 8)
            Image(systemName: "arrow.up")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color(red: 0.04, green: 0.52, blue: 1)))
        }
        .padding(.leading, 14)
        .padding(.trailing, 9)
        .frame(maxHeight: .infinity)
        .background(shape.fill(night ? Color(red: 0.17, green: 0.17, blue: 0.18) : Color.white))
        .overlay(shape.strokeBorder(night ? Color.white.opacity(0.14) : Color.black.opacity(0.14), lineWidth: 1))
    }
}

/// A saturated photo to stand for one: a warm sky over a sea, sun and
/// reflections, with fine ripples for detail.
private struct SamplePhoto: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.98, green: 0.45, blue: 0.2), Color(red: 0.92, green: 0.22, blue: 0.45),
                    Color(red: 0.35, green: 0.18, blue: 0.62), Color(red: 0.05, green: 0.35, blue: 0.7),
                ],
                startPoint: .top, endPoint: .bottom
            )
            Circle().fill(Color(red: 1, green: 0.86, blue: 0.3)).frame(width: 120, height: 120).blur(radius: 6)
                .offset(x: 120, y: -40)
            Ellipse().fill(Color(red: 0.1, green: 0.85, blue: 0.75).opacity(0.7)).frame(width: 300, height: 90).blur(radius: 30)
                .offset(x: -140, y: 90)
            VStack(spacing: 5) {
                ForEach(0..<24, id: \.self) { index in
                    Capsule().fill(Color.white.opacity(index % 3 == 0 ? 0.35 : 0.18))
                        .frame(width: CGFloat(60 + (index * 37) % 220), height: 2)
                        .offset(x: CGFloat((index * 53) % 240) - 120)
                }
            }
            .offset(y: 60)
        }
    }
}

/// Every paper glyph at the suggestion's size and at twice it, for reviewing the icon.
private struct PaperIconSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    private let samples: [(FileGlyph, String)] = [
        (.audio, "M4A"), (.document, "PDF"), (.document, "MD"), (.table, "XLSX"), (.slides, "KEY"),
        (.archive, "ZIP"), (.video, "MOV"), (.image, "PNG"), (.design, "FIG"), (.code, "JSON"),
        (.font, "OTF"), (.blank, "DMG"), (.document, FileGlyph.label(forExtension: "markdown")),
        (.table, FileGlyph.label(forExtension: "numbers")),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            ForEach([1.0, 2.0], id: \.self) { factor in
                HStack(alignment: .bottom, spacing: 22 * factor) {
                    ForEach(samples.indices, id: \.self) { index in
                        let sample = samples[index]
                        PaperIcon(
                            glyph: sample.0, label: sample.1,
                            size: CGSize(width: CardMetrics.paperSize.width * factor, height: CardMetrics.paperSize.height * factor)
                        )
                    }
                }
            }
        }
        .padding(32)
        .background(colorScheme == .dark ? Color(white: 0.16) : Color(white: 0.94))
        .fixedSize()
    }
}

/// A screenshot to stand for a picture: a list of tasks, dark or light, drawn
/// at the size a real capture would be.
enum SampleScreenshot {
    @MainActor
    static func png(light: Bool) -> Data? {
        let renderer = ImageRenderer(content: SampleScreenshotView(light: light))
        renderer.scale = 2
        guard let image = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

private struct SampleScreenshotView: View {
    let light: Bool
    private let rows: [(String, String, Color)] = [
        ("Move the repo cache down into core", "In progress", Color(red: 0.98, green: 0.72, blue: 0.27)),
        ("Build the side-by-side compare view", "In progress", Color(red: 0.98, green: 0.72, blue: 0.27)),
        ("Q4 review summary", "Done", Color(red: 0.3, green: 0.8, blue: 0.5)),
        ("Update onboarding copy", "Done", Color(red: 0.3, green: 0.8, blue: 0.5)),
        ("Triage crash reports", "Waiting", Color(white: 0.55)),
    ]

    var body: some View {
        let page = light ? Color.white : Color(red: 0.12, green: 0.12, blue: 0.13)
        let rail = light ? Color(white: 0.965) : Color(red: 0.09, green: 0.09, blue: 0.1)
        let ink = light ? Color.black.opacity(0.85) : Color.white.opacity(0.88)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(0..<6, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 3)
                        .fill((light ? Color.black : Color.white).opacity(index == 1 ? 0.35 : 0.12))
                        .frame(width: index == 1 ? 70 : 56 + CGFloat(index % 3) * 10, height: 7)
                }
            }
            .padding(.top, 40)
            .padding(.horizontal, 18)
            .frame(width: 120, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(rail)

            VStack(alignment: .leading, spacing: 0) {
                Text("Tasks")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(ink)
                    .padding(.bottom, 14)
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    HStack(spacing: 12) {
                        Circle().fill(row.2).frame(width: 9, height: 9)
                        Text(row.0)
                            .font(.system(size: 17, weight: .medium))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(ink)
                        Spacer(minLength: 12)
                        Text(row.1)
                            .font(.system(size: 14))
                            .foregroundStyle(ink.opacity(0.55))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill((light ? Color.black : Color.white).opacity(index == 1 ? 0.06 : 0))
                    )
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 34)
            .padding(.horizontal, 22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(page)
        }
        .frame(width: 560, height: 350)
    }
}
