import AppKit
import Foundation
import ProactiveFileCardCore
import SwiftUI
import Testing
@testable import ProactiveFileCardSnapshots
@testable import ProactiveFileCardUI

// Renders the proposal rows as @2x PNGs for review when PROPOSAL_SNAPSHOT_DIR names a
// folder; otherwise it does nothing:
//
//   PROPOSAL_SNAPSHOT_DIR=<dir> swift test --filter ProposalSnapshots
//
// The surface is drawn by the views the panel shows (ProposalStackView: the solid plate,
// its shadows, the rows, the preview and the menu), with the panel's own room around it
// (ProposalField), rendered offscreen by CARenderer over a drawn browser window, 16pt inside
// its bottom-right corner (or below a selection) as ProposalPlacementSolver puts it.
//
// What the rows say is Main's: each scene is one `showProposals` line Main itself wrote
// (Tests/Fixtures/show-proposals.golden.jsonl, kept by Main's own test through the real
// orchestrator, proposal-labels.ts and FileCardHostBridge). No row's words are written here.

private let snapshotDirectory = ProcessInfo.processInfo.environment["PROPOSAL_SNAPSHOT_DIR"]

/// Main's `showProposals` lines, by the name Main's test gave each.
enum ProposalGolden {
    struct Scenario {
        let name: String
        let content: ProposalsContent
    }

    struct Malformed: Error {
        let line: String
    }

    static let file = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/show-proposals.golden.jsonl")

    static func scenarios() throws -> [Scenario] {
        let text = try String(contentsOf: file, encoding: .utf8)
        return try text.split(separator: "\n").map { line in
            guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let name = object["name"] as? String, let message = object["message"]
            else { throw Malformed(line: String(line)) }
            let data = try JSONSerialization.data(withJSONObject: message)
            guard case let .proposals(.show(content)) = try JSONDecoder().decode(HostCommand.self, from: data) else {
                throw Malformed(line: String(line))
            }
            return Scenario(name: name, content: content)
        }
    }

    static func scenario(_ name: String) throws -> Scenario {
        guard let found = try scenarios().first(where: { $0.name == name }) else { throw Malformed(line: name) }
        return found
    }

    /// `en: one T row` → `en-one-t-row`.
    static func slug(_ name: String) -> String {
        let lowered = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(lowered).split(separator: "-").joined(separator: "-")
    }
}

@Suite(.serialized) @MainActor struct ProposalSnapshots {
    /// The scene's size (a taller one for the flow film, which needs room under its selection).
    nonisolated(unsafe) static var canvas = CGSize(width: 1000, height: 640)
    /// The focused window, in the canvas's top-left terms.
    nonisolated(unsafe) static var window = CGRect(x: 24, y: 24, width: 952, height: 592)
    static let now = Date(timeIntervalSince1970: 1_796_907_000)

    struct Scene {
        let name: String
        let dark: Bool
        let chinese: Bool
        let content: ProposalsContent
        var hovered: ProposalTarget?
    }

    /// Every golden line, light and dark, and the first row's action under the pointer.
    static func scenes() throws -> [Scene] {
        var scenes: [Scene] = []
        for scenario in try ProposalGolden.scenarios() {
            let chinese = scenario.name.hasPrefix("zh")
            for dark in [false, true] {
                let theme = dark ? "dark" : "light"
                let slug = ProposalGolden.slug(scenario.name)
                scenes.append(Scene(name: "float-\(slug)-\(theme)@2x", dark: dark, chinese: chinese, content: scenario.content))
                if scenario.name.hasSuffix("one T row"), let first = scenario.content.items.first {
                    scenes.append(Scene(
                        name: "float-\(slug)-hovered-\(theme)@2x", dark: dark, chinese: chinese,
                        content: scenario.content, hovered: .primary(first.id)
                    ))
                }
            }
        }
        return scenes
    }

    @Test(.enabled(if: snapshotDirectory != nil))
    func render() throws {
        let directory = URL(fileURLWithPath: try #require(snapshotDirectory), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let scenes = try Self.scenes()
        for scene in scenes {
            let image = try #require(Self.image(scene), "\(scene.name) did not render")
            try SnapshotRenderer.writePNG(image, to: directory.appendingPathComponent("\(scene.name).png"))
        }
        // A row on screen whose Task was made or failed: its action changes or leaves, and the row keeps its
        // width, its mark and title where they were.
        for language in ["en", "zh-CN"] {
            let offered = try ProposalGolden.scenario("\(language): one T row").content
            let transitions = [
                ("2-made", try ProposalGolden.scenario("\(language): a row whose Task was made").content),
                ("2-failed", try ProposalGolden.scenario("\(language): a row whose Apply failed").content),
            ]
            for (endStep, endContent) in transitions {
                for dark in [false, true] {
                    let model = ProposalModel()
                    for (step, content) in [("1-offered", offered), (endStep, endContent)] {
                        let scene = Scene(
                            name: "float-\(ProposalGolden.slug(language))-state-change-\(step)-\(dark ? "dark" : "light")@2x",
                            dark: dark, chinese: language != "en", content: content
                        )
                        let image = try #require(Self.image(scene, model: model), "\(scene.name) did not render")
                        try SnapshotRenderer.writePNG(image, to: directory.appendingPathComponent("\(scene.name).png"))
                    }
                }
            }
        }
        // Narrow windows: the rows stay 16pt inside both of their edges (the 260pt one at the
        // rows' least width), in English and in Chinese.
        for language in ["en", "zh-CN"] {
            let longest = try ProposalGolden.scenario("\(language): a row with the longest title").content
            for width in [440.0, 260.0] {
                let narrow = CGRect(x: Self.canvas.width - 24 - width, y: 24, width: width, height: 592)
                for dark in [false, true] {
                    let scene = Scene(
                        name: "float-\(ProposalGolden.slug(language))-longest-title-in-a-\(Int(width))pt-window-\(dark ? "dark" : "light")@2x",
                        dark: dark, chinese: language != "en", content: longest
                    )
                    let image = try #require(Self.image(scene, window: narrow), "\(scene.name) did not render")
                    try SnapshotRenderer.writePNG(image, to: directory.appendingPathComponent("\(scene.name).png"))
                }
            }
        }
    }

    /// A line of the page 4–14pt above the surface's top edge: the solid plate blurs nothing
    /// behind it, so the line keeps its contrast from its top pixel rows to its bottom ones
    /// (only the plate's soft shadow may touch it). For each of light and dark, English and
    /// Chinese, that contrast is measured (top-edge.json) and held to 1.25:1.
    @Test(.enabled(if: snapshotDirectory != nil))
    func topEdge() throws {
        let directory = URL(fileURLWithPath: try #require(snapshotDirectory), isDirectory: true)
            .appendingPathComponent("measure", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        var results: [[String: Any]] = []
        for (dark, chinese) in [(false, false), (true, false), (false, true), (true, true)] {
            let golden = try ProposalGolden.scenario(chinese ? "zh-CN: one T row" : "en: one T row").content
            let model = ProposalModel()
            model.frozenNow = Self.now
            var shown = golden
            shown.appearance = dark ? .dark : .light
            model.load(shown, now: Self.now)
            let size = model.contentSize
            let canvas = CGSize(width: size.width + 120, height: size.height + 90)
            let content = CGRect(x: 60, y: 60, width: size.width, height: size.height)
            let line = chinese ? "暂无分支或拉取请求，等待指派负责人" : "No branches or pull requests, waiting on an owner"
            let stage = TopEdgeStage(dark: dark, line: line, canvas: canvas, lineTop: content.minY - 17.5, lineLeft: content.minX - 30)
            let plain = try #require(Self.probe(stage: stage, model: model, dark: dark, canvas: canvas, content: content, field: false))
            let covered = try #require(Self.probe(stage: stage, model: model, dark: dark, canvas: canvas, content: content, field: true))
            let name = "top-edge-\(dark ? "dark" : "light")\(chinese ? "-zh" : "")"
            try SnapshotRenderer.writePNG(covered, to: directory.appendingPathComponent("\(name)@2x.png"))
            let measured = try #require(TopEdgeMeasure.ratio(
                plain: plain, covered: covered, scale: 2,
                band: (content.minY - 20, content.minY), columns: (content.minX + 16, content.maxX - 16)
            ))
            results.append([
                "scene": name, "topContrast": measured.top, "bottomContrast": measured.bottom, "ratio": measured.ratio,
                "inkFromPt": measured.inkAbove.top, "inkToPt": measured.inkAbove.bottom,
            ])
            #expect(measured.ratio <= 1.25, "\(name): \(measured)")
        }
        let json = try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: directory.appendingPathComponent("top-edge.json"))
    }

    /// The surface over `stage`, or the stage alone.
    static func probe(
        stage: some View, model: ProposalModel, dark: Bool, canvas: CGSize, content: CGRect, field withSurface: Bool
    ) -> CGImage? {
        let stageRenderer = ImageRenderer(content: stage)
        stageRenderer.scale = 2
        guard let background = stageRenderer.cgImage else { return nil }
        let root = CALayer()
        root.anchorPoint = .zero
        root.frame = CGRect(origin: .zero, size: canvas)
        let backgroundLayer = CALayer()
        backgroundLayer.frame = root.bounds
        backgroundLayer.contents = background
        root.addSublayer(backgroundLayer)
        if withSurface, let surface = surfaceLayer(model: model, dark: dark, content: content, canvas: canvas) {
            root.addSublayer(surface)
        }
        return OffscreenRender.image(of: root, size: canvas, scale: 2, at: CACurrentMediaTime())
    }

    /// The panel's content as a layer: the surface with its shadows' and menu's room around it,
    /// placed so the surface's own frame is `content` (top-left terms of `canvas`).
    static func surfaceLayer(model: ProposalModel, dark: Bool, content: CGRect, canvas: CGSize) -> CALayer? {
        let scheme: ColorScheme = dark ? .dark : .light
        let insets = model.insets
        let renderer = ImageRenderer(
            content: ProposalStackView(model: model)
                .padding(EdgeInsets(top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right))
                .environment(\.colorScheme, scheme)
        )
        renderer.scale = 2
        renderer.isOpaque = false
        guard let image = renderer.cgImage else { return nil }
        let size = CGSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)
        // The surface is pinned to the image's corner it keeps (`SurfacePin`), inside the room.
        let x = model.pin.leading ? content.minX - insets.left : content.maxX + insets.right - size.width
        let y = model.pin.top ? content.minY - insets.top : content.maxY + insets.bottom - size.height
        let rect = CGRect(x: x, y: y, width: size.width, height: size.height)
        let layer = CALayer()
        layer.frame = CGRect(x: rect.minX, y: canvas.height - rect.maxY, width: rect.width, height: rect.height)
        layer.contents = image
        layer.contentsScale = 2
        layer.contentsGravity = .topLeft
        return layer
    }

    /// The rows following their window through a drag that also resizes it: each frame,
    /// the window moves, ProposalController.reposition puts the rows (as it does on
    /// screen, the same call), and the frame is drawn with the rows where the controller
    /// put them. follow.json lists both corners per frame.
    @Test(.enabled(if: snapshotDirectory != nil))
    func follow() throws {
        let directory = URL(fileURLWithPath: try #require(snapshotDirectory), isDirectory: true)
            .appendingPathComponent("follow", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let controller = ProposalController(emit: { _ in })
        controller.screens = { [(CGRect(origin: .zero, size: Self.canvas), CGRect(origin: .zero, size: Self.canvas))] }
        controller.primaryScreenHeight = { Self.canvas.height }
        controller.wallClock = { Self.now }
        controller.after = { _, _ in DispatchWorkItem {} }
        controller.canPostEvents = { true }
        controller.pointerLocation = { NSPoint(x: -500, y: -500) }
        let golden = try ProposalGolden.scenario("en: an R and a T row, with a discard's undo").content
        let scene = Scene(name: "follow", dark: false, chinese: false, content: golden)
        func anchor(_ rect: CGRect) -> AnchorRect {
            AnchorRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
        }
        var shown = golden
        shown.anchorRect = anchor(Self.window)
        shown.appearance = .light
        controller.handle(.show(shown))
        var log: [[String: Any]] = []
        for frame in 0..<10 {
            // Dragged up and left, a little narrower each frame.
            let moved = CGRect(
                x: Self.window.minX + CGFloat(frame) * 4, y: Self.window.minY + CGFloat(frame) * 2,
                width: Self.window.width - CGFloat(frame) * 22, height: Self.window.height - CGFloat(frame) * 14
            )
            controller.handle(.reposition(anchorRect: anchor(moved), targetWindowNumber: nil))
            let placed = try #require(controller.contentFrame)
            // AppKit (y up) to the canvas (y down).
            let content = CGRect(x: placed.minX, y: Self.canvas.height - placed.maxY, width: placed.width, height: placed.height)
            let image = try #require(Self.image(scene, window: moved, content: content))
            let file = String(format: "follow-%02d@2x.png", frame)
            try SnapshotRenderer.writePNG(image, to: directory.appendingPathComponent(file))
            log.append([
                "frame": frame, "file": file,
                "windowCorner": [moved.maxX, moved.maxY].map(Double.init),
                "rowsCorner": [content.maxX, content.maxY].map(Double.init),
                "insetFromCorner": [moved.maxX - content.maxX, moved.maxY - content.maxY].map(Double.init),
            ])
        }
        controller.closeNow()
        let json = try JSONSerialization.data(withJSONObject: log, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: directory.appendingPathComponent("follow.json"))
    }

    /// The rows' content frame in the canvas: 16pt inside the window's bottom-right corner.
    static func contentRect(_ size: CGSize, window: CGRect = window) -> CGRect {
        let inset = ProposalPlacementSolver.windowInset
        return CGRect(x: window.maxX - inset - size.width, y: window.maxY - inset - size.height,
                      width: size.width, height: size.height)
    }

    /// A rect from the top-left in the layer tree's terms (y up).
    static func layerFrame(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: canvas.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// `scene` drawn over its window; into `model` when given (the rows already on screen).
    /// `prepare` changes the model after Main's list loads (a preview, a menu, a morph frame).
    static func image(
        _ scene: Scene, window: CGRect = window, content placed: CGRect? = nil, model given: ProposalModel? = nil,
        stage stageOverride: AnyView? = nil, background drawn: CGImage? = nil, opacity: Float = 1,
        prepare: ((ProposalModel) -> Void)? = nil
    ) -> CGImage? {
        let model = given ?? ProposalModel()
        model.frozenNow = now
        var shown = scene.content
        shown.anchorRect = AnchorRect(x: window.minX, y: window.minY, width: window.width, height: window.height)
        shown.appearance = scene.dark ? .dark : .light
        model.load(shown, now: now)
        model.hovered = scene.hovered
        prepare?(model)

        let background: CGImage
        if let drawn {
            background = drawn
        } else {
            let stage = ImageRenderer(
                content: stageOverride ?? AnyView(BrowserWindowStage(dark: scene.dark, chinese: scene.chinese, window: window))
            )
            stage.scale = 2
            guard let image = stage.cgImage else { return nil }
            background = image
        }

        let root = CALayer()
        root.anchorPoint = .zero
        root.frame = CGRect(origin: .zero, size: canvas)
        let backgroundLayer = CALayer()
        backgroundLayer.frame = root.bounds
        backgroundLayer.contents = background
        root.addSublayer(backgroundLayer)

        let content = placed ?? contentRect(model.contentSize, window: window)
        guard let surface = surfaceLayer(model: model, dark: scene.dark, content: content, canvas: canvas) else { return nil }
        surface.opacity = opacity
        root.addSublayer(surface)
        return OffscreenRender.image(of: root, size: canvas, scale: 2, at: CACurrentMediaTime())
    }
}

/// A browser window on a desktop, showing an issue page: the window the rows are
/// on. Generic: no product's marks.
struct BrowserWindowStage: View {
    let dark: Bool
    let chinese: Bool
    var window: CGRect = ProposalSnapshots.window

    private var page: Color { dark ? Color(red: 0.05, green: 0.07, blue: 0.09) : .white }
    private var ink: Color { dark ? Color(white: 0.9) : Color(red: 0.12, green: 0.14, blue: 0.16) }
    private var quiet: Color { dark ? Color(white: 0.58) : Color(red: 0.36, green: 0.4, blue: 0.44) }
    private var line: Color { dark ? Color.white.opacity(0.12) : Color.black.opacity(0.1) }
    private var panel: Color { dark ? Color(red: 0.09, green: 0.11, blue: 0.13) : Color(red: 0.965, green: 0.97, blue: 0.976) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: dark
                    ? [Color(red: 0.13, green: 0.15, blue: 0.19), Color(red: 0.07, green: 0.08, blue: 0.11)]
                    : [Color(red: 0.84, green: 0.87, blue: 0.91), Color(red: 0.74, green: 0.79, blue: 0.85)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            windowBody
                .frame(width: window.width, height: window.height, alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.16), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(dark ? 0.5 : 0.22), radius: 18, y: 8)
                .offset(x: window.minX, y: window.minY)
        }
        .frame(width: ProposalSnapshots.canvas.width, height: ProposalSnapshots.canvas.height, alignment: .topLeading)
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    @ViewBuilder
    private var windowBody: some View {
        if window.width < 500 { narrowBody } else { wideBody }
    }

    /// The same issue laid out for a narrow window: its title bar with the lights, and the page wrapping in it.
    private var narrowBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18),
                         Color(red: 0.16, green: 0.79, blue: 0.25)], id: \.self) { color in
                    Circle().fill(color).frame(width: 12, height: 12)
                }
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill").font(.system(size: 9, weight: .semibold)).foregroundStyle(quiet)
                    Text("github.com/acme/web").font(.system(size: 12)).foregroundStyle(quiet).lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(dark ? Color(red: 0.12, green: 0.13, blue: 0.15) : Color(red: 0.93, green: 0.935, blue: 0.94))
            Rectangle().fill(line).frame(height: 0.5)
            VStack(alignment: .leading, spacing: 14) {
                Text(chinese ? "Q4 复盘：硬件毛利缺口卡住了 PDF 导出 #7102" : "Q4 review: hardware margin gap blocks the PDF export #7102")
                    .font(.system(size: 18)).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
                Text(chinese ? "陈琳 两小时前开启" : "Lin Chen opened this 2 hours ago").font(.system(size: 12)).foregroundStyle(quiet)
                Rectangle().fill(line).frame(height: 0.5)
                Text(chinese
                    ? "财务刚标出硬件毛利比预测高了 3.4 个点。三点同步会前要把 Q4 复盘做成一份 PDF。"
                    : "Finance flagged hardware margins 3.4 points above the forecast. We need the Q4 review as one PDF before the 3pm sync.")
                    .font(.system(size: 13)).foregroundStyle(ink).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                Text(chinese
                    ? "我把共享表格里的毛利表更新了。还缺：预测基线用哪一版？"
                    : "I updated the margin table in the shared sheet. Still open: which forecast baseline do we use?")
                    .font(.system(size: 13)).foregroundStyle(ink).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(page)
        }
    }

    private var wideBody: some View {
        VStack(spacing: 0) {
            titleBar
            Rectangle().fill(line).frame(height: 0.5)
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    repoHeader
                    issueHeader.padding(.top, 22)
                    Rectangle().fill(line).frame(height: 0.5).padding(.top, 16)
                    comments.padding(.top, 18)
                }
                .frame(width: 620, alignment: .leading)
                .padding(.leading, 32)
                sidebar
                    .padding(.leading, 28)
                    .padding(.top, 150)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(page)
        }
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18),
                     Color(red: 0.16, green: 0.79, blue: 0.25)], id: \.self) { color in
                Circle().fill(color).frame(width: 12, height: 12)
            }
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "lock.fill").font(.system(size: 9, weight: .semibold)).foregroundStyle(quiet)
                Text("github.com/acme/web/issues/7102").font(.system(size: 12)).foregroundStyle(quiet)
            }
            .frame(width: 360, height: 24)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
            Spacer()
            Color.clear.frame(width: 52, height: 12)
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(dark ? Color(red: 0.12, green: 0.13, blue: 0.15) : Color(red: 0.93, green: 0.935, blue: 0.94))
    }

    private var repoHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "book.closed").font(.system(size: 13)).foregroundStyle(quiet)
                Text("acme").font(.system(size: 15)).foregroundStyle(ink)
                Text("/").font(.system(size: 15)).foregroundStyle(quiet)
                Text("web").font(.system(size: 15, weight: .semibold)).foregroundStyle(ink)
            }
            HStack(spacing: 22) {
                tab(chinese ? "代码" : "Code", count: nil, selected: false)
                tab(chinese ? "议题" : "Issues", count: "12", selected: true)
                tab(chinese ? "拉取请求" : "Pull requests", count: "4", selected: false)
                tab(chinese ? "工作流" : "Actions", count: nil, selected: false)
            }
        }
        .padding(.top, 18)
    }

    private func tab(_ title: String, count: String?, selected: Bool) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 13, weight: selected ? .semibold : .regular)).foregroundStyle(ink)
                if let count {
                    Text(count).font(.system(size: 11, weight: .medium)).foregroundStyle(ink)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)))
                }
            }
            Rectangle().fill(selected ? Color(red: 0.98, green: 0.5, blue: 0.3) : .clear).frame(height: 2)
        }
        .fixedSize()
    }

    private var issueHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            (Text(chinese ? "Q4 复盘：硬件毛利缺口卡住了 PDF 导出 " : "Q4 review: hardware margin gap blocks the PDF export ")
                .foregroundStyle(ink)
             + Text("#7102").foregroundStyle(quiet))
                .font(.system(size: 24, weight: .regular))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "smallcircle.filled.circle").font(.system(size: 11, weight: .semibold))
                    Text(chinese ? "开启" : "Open").font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color(red: 0.12, green: 0.53, blue: 0.24)))
                Text(chinese ? "陈琳 两小时前开启 · 3 条评论" : "Lin Chen opened this issue 2 hours ago · 3 comments")
                    .font(.system(size: 13)).foregroundStyle(quiet)
            }
        }
    }

    private var comments: some View {
        VStack(alignment: .leading, spacing: 18) {
            comment(
                "LC", color: Color(red: 0.55, green: 0.35, blue: 0.65),
                header: chinese ? "陈琳 评论于两小时前" : "Lin Chen commented 2 hours ago",
                body: chinese
                    ? "财务刚标出硬件毛利比预测高了 3.4 个点。三点同步会前要把 Q4 复盘做成一份 PDF，CSV 这次先不做。"
                    : "Finance flagged hardware margins 3.4 points above the forecast. We need the Q4 review as one PDF before the 3pm sync; CSV can wait for Q1."
            )
            comment(
                "MI", color: Color(red: 0.8, green: 0.55, blue: 0.2),
                header: chinese ? "Maya Ito 评论于一小时前" : "Maya Ito commented 1 hour ago",
                body: chinese
                    ? "我把共享表格里的毛利表更新了。还缺：预测基线用哪一版？导出脚本那边上传测试还在随机失败。"
                    : "I updated the margin table in the shared sheet. Still open: which forecast baseline do we use? The export job's upload test is flaky again too."
            )
            comment(
                "SP", color: Color(red: 0.2, green: 0.55, blue: 0.4),
                header: chinese ? "Sam Park 评论于 20 分钟前" : "Sam Park commented 20 minutes ago",
                body: chinese
                    ? "上传测试的重试已经加上，CI 在 main 上又绿了。PDF 模板我下午能看。"
                    : "Added a retry to the upload test, CI is green again on main. I can look at the PDF template this afternoon."
            )
        }
    }

    private func comment(_ initials: String, color: Color, header: String, body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(initials).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 36, height: 36).background(Circle().fill(color))
            VStack(alignment: .leading, spacing: 0) {
                Text(header).font(.system(size: 13, weight: .medium)).foregroundStyle(ink)
                    .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .background(panel)
                Rectangle().fill(line).frame(height: 0.5)
                Text(body).font(.system(size: 14)).foregroundStyle(ink).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(page)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(line, lineWidth: 1))
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            sidebarSection(chinese ? "负责人" : "Assignees") {
                Text(chinese ? "陈琳" : "Lin Chen").font(.system(size: 13)).foregroundStyle(ink)
            }
            sidebarSection(chinese ? "标签" : "Labels") {
                HStack(spacing: 6) {
                    label("finance", Color(red: 0.98, green: 0.8, blue: 0.2))
                    label("Q4", Color(red: 0.3, green: 0.6, blue: 1))
                    label("export", Color(red: 0.62, green: 0.42, blue: 0.95))
                }
            }
            sidebarSection(chinese ? "里程碑" : "Milestone") {
                Text(chinese ? "Q4 关账" : "Q4 close").font(.system(size: 13)).foregroundStyle(ink)
            }
            sidebarSection(chinese ? "开发" : "Development") {
                Text(chinese ? "暂无分支或拉取请求" : "No branches or pull requests").font(.system(size: 13)).foregroundStyle(quiet)
            }
            sidebarSection(chinese ? "通知" : "Notifications") {
                Text(chinese ? "你正在关注此议题" : "You’re receiving notifications").font(.system(size: 13)).foregroundStyle(quiet)
            }
        }
        .frame(width: 230, alignment: .leading)
    }

    private func sidebarSection(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(quiet)
            content()
            Rectangle().fill(line).frame(height: 0.5).padding(.top, 8)
        }
    }

    private func label(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(dark ? color : color.opacity(0.95))
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(dark ? 0.18 : 0.2)))
            .overlay(Capsule().strokeBorder(color.opacity(0.45), lineWidth: 0.5))
    }
}

/// A plain page with one line of words at a given place: what the top-edge probe covers.
struct TopEdgeStage: View {
    let dark: Bool
    let line: String
    let canvas: CGSize
    let lineTop: CGFloat
    let lineLeft: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            (dark ? Color(red: 0.05, green: 0.07, blue: 0.09) : Color.white)
            Text(line)
                .font(.system(size: 12))
                .foregroundStyle(dark ? Color(white: 0.9) : Color(red: 0.12, green: 0.14, blue: 0.16))
                .fixedSize()
                .frame(height: 14, alignment: .bottom)
                .offset(x: lineLeft, y: lineTop)
        }
        .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
    }
}

/// How the line's contrast holds from its top pixel rows to its bottom ones: the share of
/// each row's contrast on the plain page that is left under the field, in columns where the
/// field is at full width (away from its left fade).
enum TopEdgeMeasure {
    struct Result: CustomStringConvertible {
        let top: Double
        let bottom: Double
        /// The line's ink, in points above the band's lower edge (the rows' top).
        var inkAbove: (top: Double, bottom: Double) = (0, 0)
        var ratio: Double { max(top, bottom) / max(min(top, bottom), 0.0001) }
        var description: String { String(format: "top %.4f bottom %.4f ratio %.2f", top, bottom, ratio) }
    }

    /// Luminance rows of an image (0…1), top first.
    static func luminance(_ image: CGImage) -> (width: Int, height: Int, values: [Double])? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var values = [Double](repeating: 0, count: width * height)
        for index in 0..<(width * height) {
            let r = Double(bytes[index * 4]) / 255, g = Double(bytes[index * 4 + 1]) / 255
            let b = Double(bytes[index * 4 + 2]) / 255
            values[index] = 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return (width, height, values)
    }

    /// The line's ink rows in the plain page; their spread of luminance in the covered one,
    /// over the columns given (points), within the band given (points, top-left origin).
    static func ratio(
        plain: CGImage, covered: CGImage, scale: CGFloat, band: (CGFloat, CGFloat), columns: (CGFloat, CGFloat)
    ) -> Result? {
        guard let p = luminance(plain), let c = luminance(covered), p.width == c.width, p.height == c.height else {
            return nil
        }
        // The rendered images carry one marker row above the scene (OffscreenRender): the scene is the last rows.
        let offset = p.height - Int((CGFloat(p.height) / scale).rounded(.down) * scale)
        let x0 = max(0, Int(columns.0 * scale)), x1 = min(p.width, Int(columns.1 * scale))
        let y0 = max(0, Int(band.0 * scale)) + offset, y1 = min(p.height, Int(band.1 * scale) + offset)
        func spread(_ values: [Double], _ row: Int) -> Double {
            var low = 1.0, high = 0.0
            for x in x0..<x1 {
                let v = values[row * p.width + x]
                low = min(low, v)
                high = max(high, v)
            }
            return high - low
        }
        let ink = (y0..<y1).filter { spread(p.values, $0) > 0.25 }
        guard ink.count >= 6, let first = ink.first, let last = ink.last else { return nil }
        // How much of each row's own contrast the field leaves, so thin and thick strokes weigh the same.
        func kept(_ row: Int) -> Double { spread(c.values, row) / max(spread(p.values, row), 0.0001) }
        let top = (first..<(first + 3)).map(kept).reduce(0, +) / 3
        let bottom = ((last - 2)...last).map(kept).reduce(0, +) / 3
        var result = Result(top: top, bottom: bottom)
        let edge = Double(band.1 * scale) + Double(offset)
        result.inkAbove = ((edge - Double(first)) / Double(scale), (edge - Double(last + 1)) / Double(scale))
        return result
    }
}
