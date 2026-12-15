import AVFoundation
import CoreMedia
import SwiftUI
import UIKit
import os

/// Remote desktop pointer position (0...1 of the picture) and CSS cursor shape (`default`, `text`, `pointer`, `crosshair`, `none`).
struct RemoteCursor: Equatable, Sendable { let point: CGPoint; let shape: String }

/// A view of a computer's screen, or of one of its devices, over the mesh: the core's `devices.openScreenView` gives its
/// frames as the call's progress (core screen-views.ts), VideoToolbox decodes them on an `AVSampleBufferDisplayLayer`,
/// and each frame shown is acknowledged, which the station paces the next by. Touches go back as the station's input.
/// Where the mesh does not reach the screen (`unavailable`), the page says the computer is out of reach.
@MainActor @Observable
final class PhoneMeshScreenModel {
    enum Phase: Equatable { case connecting, live, unavailable, failed(String) }

    let core: any CoreAPI
    let workspace: String
    let device: String
    /// `display`, `app`, or a device the station lists (`simulator:<udid>`, `android:<serial>`).
    let target: String
    let instance: String?
    let apps: [String]?
    let maxWidth, maxHeight: Int?
    private(set) var phase: Phase = .connecting
    /// Whether this view drives the screen now.
    private(set) var control: Bool
    /// The picture's size in pixels, once its first config came.
    private(set) var size: CGSize?
    /// How the device stands, in degrees clockwise.
    private(set) var orientation = 0
    /// An agent leases the device; where its finger is, as a share of the picture.
    private(set) var agent = false
    private(set) var agentPointer: CGPoint?
    /// The computer's pointer when the stream leaves it out of video frames.
    private(set) var remoteCursor: RemoteCursor?
    private(set) var refused: String?
    let sink = PhoneScreenSink()
    /// The open view, as the core numbers it.
    private(set) var view: Int?
    private var task: Task<Void, Never>?
    private weak var events: PhoneScreenEvents?
    private var switches = false

    init(core: any CoreAPI, workspace: String, device: String, target: String, instance: String? = nil, control: Bool,
         apps: [String]? = nil, maxWidth: Int? = nil, maxHeight: Int? = nil) {
        self.core = core; self.workspace = workspace; self.device = device; self.target = target
        self.instance = instance; self.control = control
        self.apps = apps; self.maxWidth = maxWidth; self.maxHeight = maxHeight
    }

    var isDevice: Bool { target.hasPrefix("simulator:") || target.hasPrefix("android:") }

    /// The codes that say the mesh did not reach this screen, not that it cannot be shown (meshScreenStream.ts).
    static let notHere: Set<String> = ["unsupported", "unreachable", "unavailable", "timeout", "unknown_call"]

    /// Codes that end a view for good: trying again cannot help (screenFailure.ts `screenFailureRetries`).
    static let refusals: Set<String> = ["forbidden", "unauthorized", "screen_refused", "not_found", "invalid", "cancelled"]
    /// A view that went after it showed comes back after each of these (ms); one the mesh did not reach, after
    /// `unreachedAgainMs`. As the desktop's (meshScreenStream.ts, remoteScreenStream.ts).
    static let againAfterMs = [500, 1000, 2000, 4000, 8000]
    static let unreachedAgainMs = 30_000

    /// Opens the view and keeps it open until `stop`: it comes back by itself after it went, and a refusal ends it.
    func start() {
        guard task == nil else { return }
        phase = .connecting
        #if DEBUG
        watch()
        #endif
        task = Task { [weak self] in
            var tries = 0
            while !Task.isCancelled {
                guard let self, let ended = await self.once() else { return }
                if Self.refusals.contains(ended.code) { self.task = nil; return }
                let wait = Self.notHere.contains(ended.code) && !ended.wasLive
                    ? Self.unreachedAgainMs : Self.againAfterMs[min(tries, Self.againAfterMs.count - 1)]
                tries = ended.wasLive ? 0 : tries + 1
                try? await Task.sleep(for: .milliseconds(wait))
                if Task.isCancelled { return }
                self.phase = .connecting
            }
        }
    }

    private var watching: Task<Void, Never>?

    #if DEBUG
    /// A debug build's measured run: each second while it runs, how many pictures came and how many were drawn, in the
    /// log (`surf.comma.ios`, category `screen`). Started with `-CommaScreenBusy` it also keeps the core busy meanwhile
    /// (a listing of the computer's screens after another), to see whether pictures still come on time.
    private func watch() {
        let sink = self.sink, target = self.target
        let core = self.core, workspace = self.workspace, device = self.device
        watching = Task { [weak self] in
            let busy = ProcessInfo.processInfo.arguments.contains("-CommaScreenBusy")
            let json = ProcessInfo.processInfo.arguments.contains("-CommaScreenJSON")
            let load = busy ? Task {
                while !Task.isCancelled {
                    _ = try? await core.call("devices.listScreens", ["workspace": workspace, "device": device])
                }
            } : nil
            defer { load?.cancel() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled || self == nil { return }
                sink.queue.async {
                    let (received, drawn) = sink.takeCounts()
                    Self.log.info("screen-stats target=\(target, privacy: .public) received=\(received) drawn=\(drawn) busy=\(busy) json=\(json)")
                }
            }
        }
    }
    #endif

    nonisolated static let log = Logger(subsystem: "surf.comma.ios", category: "screen")

    /// One view, until it ends: its code and whether it had shown, or nil when it was stopped.
    private func once() async -> (code: String, wasLive: Bool)? {
        var params: [String: Any] = ["workspace": workspace, "device": device, "target": target,
                                     "codecs": ["h265", "h264"], "control": control]
        if let instance { params["instance"] = instance }
        if target == "app", let apps, !apps.isEmpty { params["apps"] = apps }
        if let maxWidth, maxWidth > 0 { params["maxWidth"] = min(8192, max(64, maxWidth)) }
        if let maxHeight, maxHeight > 0 { params["maxHeight"] = min(8192, max(64, maxHeight)) }
        let sink = self.sink
        let box = PhoneScreenEvents(model: self)
        events = box
        // Pictures straight from the core where it hands them over (no JSON, no base64); else as progress.
        #if DEBUG
        // A measured run started with `-CommaScreenJSON` takes the pictures as progress, as before the core handed them over.
        let asProgress = ProcessInfo.processInfo.arguments.contains("-CommaScreenJSON")
        #else
        let asProgress = false
        #endif
        let token = asProgress ? nil : core.screenSink { frame in box.native(frame) }
        defer { box.close(); if events === box { events = nil }; token?.close() }
        if let token { params["sink"] = token.id }
        var code = "screen_ended"
        do {
            _ = try await core.call("devices.openScreenView", params) { progress in
                // Frames go to the layer off the main thread, in the order they came; the rest to the page.
                let type = progress.object?.string("type")
                if type == "video" || type == "config" {
                    sink.queue.async { box.frame(progress) }
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated { box.page(progress) } }
                    if type == "open", let view = progress.object?.int("view") { box.open(view) }
                }
            }
            let wasLive = phase == .live
            ended(nil, box: box)
            return (code, wasLive)
        } catch is CancellationError {
            return nil
        } catch let error as CoreError {
            if error.code == "cancelled" { return nil }
            code = error.code
            let wasLive = phase == .live
            ended(error, box: box)
            return (code, wasLive)
        } catch {
            code = "failed"
            ended(CoreError(code: code, message: error.localizedDescription), box: box)
        }
        return (code, false)
    }

    func stop() {
        watching?.cancel(); watching = nil
        events?.close(); events = nil
        task?.cancel(); task = nil; view = nil; remoteCursor = nil
        sink.reset()
    }

    private func ended(_ error: CoreError?, box: PhoneScreenEvents) {
        box.close()
        guard events === box else { return }
        events = nil; view = nil; remoteCursor = nil
        sink.reset()
        guard let error else { phase = .failed(String(localized: "The screen stopped.")); return }
        phase = Self.notHere.contains(error.code) && phase != .live ? .unavailable : .failed(error.errorDescription ?? error.code)
    }

    fileprivate func opened(_ view: Int) { self.view = view }

    fileprivate func configured(_ size: CGSize) { self.size = size }

    fileprivate func markLive() {
        if phase != .live { phase = .live }
    }

    fileprivate func keyframe() { send(["keyframe": true]) }

    fileprivate func state(_ state: NSDictionary) {
        if state["switches"] != nil { switches = state.bool("switches") }
        if state["control"] != nil { control = state.bool("control") }
        refused = state.string("refused")
        if let turn = state.int("orientation") { orientation = turn }
        if state["agent"] != nil {
            let leased = state.bool("agent")
            if leased != agent {
                agent = leased
                // As the desktop's panel does: Watch while an agent drives, so its input reaches the device.
                setControl(!leased)
            }
            if !leased { agentPointer = nil }
        }
        if let pointer = state.object("agentPointer"), let x = pointer.double("x"), let y = pointer.double("y") {
            agentPointer = pointer.bool("down") ? CGPoint(x: x, y: y) : nil
        }
        if let rawCursor = state["cursor"] {
            if rawCursor is NSNull {
                remoteCursor = nil
            } else if let cursor = state.object("cursor"),
                      let x = cursor.double("x"), let y = cursor.double("y"),
                      x.isFinite, y.isFinite {
                let point = CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
                remoteCursor = RemoteCursor(point: point, shape: cursor.string("shape") ?? "default")
            }
        }
    }

    /// Watch or Control, on the open view where the station switches it there.
    func setControl(_ on: Bool) {
        guard on != control else { return }
        if switches, view != nil { send(["control": on]) } else { control = on }
    }

    /// A touch at `point` (0...1 of the picture): a finger on a device, the mouse's left button on a computer.
    func touch(_ kind: String, at point: CGPoint) {
        guard control, phase == .live else { return }
        let x = Double(min(1, max(0, point.x))), y = Double(min(1, max(0, point.y)))
        if isDevice {
            send(["input": ["t": "pointer", "kind": kind, "x": x, "y": y, "buttons": kind == "up" ? 0 : 1]])
        } else {
            send(["input": ["type": kind, "x": x, "y": y, "button": 0, "clicks": 1, "mods": [String]()]])
        }
    }

    /// A simulator's Home: Simulator.app's ⌘⇧H (sim-input.ts).
    func home() {
        guard control, target.hasPrefix("simulator:") else { return }
        for kind in ["down", "up"] {
            send(["input": ["t": "key", "kind": kind, "key": "h", "code": "KeyH", "mods": 4 | 8]])
        }
    }

    private func send(_ fields: [String: Any]) {
        guard let view else { return }
        var params = fields
        params["view"] = view
        Task { [core] in _ = try? await core.call("devices.sendToScreenView", params) }
    }
}

/// A frame's block on its way to the sink's queue, which alone touches it from then on.
private struct SendableBlock: @unchecked Sendable {
    let value: CMBlockBuffer?
    init(_ value: CMBlockBuffer?) { self.value = value }
}

/// What the core's progress hands over, to the model on the main thread and to the sink on its queue.
private final class PhoneScreenEvents: @unchecked Sendable {
    private struct State {
        var activeView: Int?; var pendingAckTs: Int64?; var pendingKeyframe = false
        var liveReported = false; var closed = false; var ackRunning = false; var ackTask: Task<Void, Never>?
    }

    private weak var model: PhoneMeshScreenModel?
    private let core: any CoreAPI
    private let sink: PhoneScreenSink
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var isClosed: Bool { state.withLock { $0.closed } }

    @MainActor init(model: PhoneMeshScreenModel) { self.model = model; self.core = model.core; self.sink = model.sink }

    private func flushLocked(_ s: inout State) -> (Bool, Bool, Bool) {
        guard s.activeView != nil, s.pendingAckTs != nil || s.pendingKeyframe else { return (false, false, false) }
        let start = s.pendingAckTs != nil && !s.ackRunning
        if start { s.ackRunning = true }
        let first = !s.liveReported; if first { s.liveReported = true }
        let kf = s.pendingKeyframe; s.pendingKeyframe = false
        return (start, first, kf)
    }

    private func dispatch(_ a: (Bool, Bool, Bool)) {
        if a.0 { startAckLoop() }
        if a.1 || a.2 { notifyMain(markLive: a.1, keyframe: a.2) }
    }

    func open(_ view: Int) {
        dispatch(state.withLock { s in guard !s.closed else { return (false, false, false) }; s.activeView = view; return flushLocked(&s) })
    }

    func close() {
        state.withLock { s -> Task<Void, Never>? in
            s.closed = true; s.activeView = nil; s.pendingAckTs = nil; s.pendingKeyframe = false; s.ackRunning = false
            defer { s.ackTask = nil }; return s.ackTask
        }?.cancel()
    }

    @MainActor func page(_ progress: CoreJSON) {
        guard !isClosed, let model, let event = progress.object else { return }
        switch event.string("type") {
        case "open": if let view = event.int("view") { model.opened(view) }
        case "state": if let state = event.object("state") { model.state(state) }
        default: break
        }
    }

    private func notifyMain(markLive: Bool, keyframe: Bool) {
        DispatchQueue.main.async { MainActor.assumeIsolated {
            guard !self.isClosed else { return }
            if markLive { self.model?.markLive() }
            if keyframe { self.model?.keyframe() }
        } }
    }

    private func startAckLoop() {
        let core = self.core
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            while let self {
                guard let (view, ts) = self.state.withLock({ s -> (Int, Int64)? in
                    guard !s.closed, let view = s.activeView, let ts = s.pendingAckTs else { s.ackRunning = false; s.ackTask = nil; return nil }
                    s.pendingAckTs = nil; return (view, ts)
                }) else { return }
                _ = try? await core.call("devices.sendToScreenView", ["view": view, "ack": NSNumber(value: ts)])
            }
        }
        if state.withLock({ s -> Bool in if s.closed || !s.ackRunning { return true }; s.ackTask = task; return false }) { task.cancel() }
    }

    /// Coalesces and sends ACKs off the main thread; buffers frames arriving before `open`.
    private func acknowledge(ts: Int64, drawn: Bool) {
        dispatch(state.withLock { s in
            guard !s.closed else { return (false, false, false) }
            s.pendingAckTs = s.pendingAckTs.map { max($0, ts) } ?? ts
            if !drawn { s.pendingKeyframe = true }
            return flushLocked(&s)
        })
    }

    /// A picture straight from the core (`ScreenFrame`, no JSON), on the core's thread: copied once, then drawn on the
    /// sink's queue as `frame` draws one.
    func native(_ frame: ScreenFrame) {
        switch frame.kind {
        case 1, 2:
            let description = Data(frame.bytes)
            let codec = frame.kind == 2 ? "h265" : "h264"
            let width = frame.width, height = frame.height
            sink.queue.async { [self] in
                guard !isClosed else { return }
                guard sink.configure(codec: codec, width: width, height: height, description: description) else {
                    notifyMain(markLive: false, keyframe: true); return
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { if !self.isClosed { self.model?.configured(CGSize(width: width, height: height)) } } }
            }
        case 3, 4:
            let ts = Int64(frame.ts)
            let block = SendableBlock(PhoneScreenSink.block(copying: frame.bytes))
            sink.queue.async { [self] in
                guard !isClosed else { return }
                let drawn = block.value.map { sink.enqueue($0) } ?? false
                acknowledge(ts: ts, drawn: drawn)
            }
        default:
            break
        }
    }

    /// On the sink's queue: a config makes the decoder's format, a frame is drawn and then acknowledged. A frame that
    /// could not be drawn is acknowledged too (the station would wait for it), and a key frame asked for.
    func frame(_ progress: CoreJSON) {
        guard !isClosed, let event = progress.object else { return }
        if event.string("type") == "config" {
            guard let codec = event.string("codec"), let width = event.int("width"), let height = event.int("height"),
                  let text = event.string("description"), let description = Data(base64Encoded: text),
                  sink.configure(codec: codec, width: width, height: height, description: description) else {
                notifyMain(markLive: false, keyframe: true); return
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { if !self.isClosed { self.model?.configured(CGSize(width: width, height: height)) } } }
            return
        }
        guard let ts = (event["ts"] as? NSNumber)?.int64Value else { return }
        let bytes = (event["data"] as? NSDictionary)?.string("$bytes").flatMap { Data(base64Encoded: $0) }
        let drawn = bytes.map { sink.enqueue($0) } ?? false
        acknowledge(ts: ts, drawn: drawn)
    }
}

/// The layer the frames are drawn on, and the state of its stream: touched only on `queue`, but for the layer the view
/// shows.
final class PhoneScreenSink: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    let queue = DispatchQueue(label: "comma-screen-frames")
    private var format: CMVideoFormatDescription?

    init() { layer.videoGravity = .resizeAspect }

    /// A stream's config: its codec and its avcC or hvcC. Nil when VideoToolbox cannot take it.
    func configure(codec: String, width: Int, height: Int, description: Data) -> Bool {
        let atom = codec == "h265" ? "hvcC" : "avcC"
        let extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atom: description]] as CFDictionary
        var made: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codec == "h265" ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            width: Int32(width), height: Int32(height), extensions: extensions, formatDescriptionOut: &made)
        guard status == noErr, let made else { format = nil; return false }
        format = made
        layer.sampleBufferRenderer.flush()
        return true
    }

    /// A frame's bytes in a block of their own: the one copy a picture is made of, on whatever thread has them.
    static func block(copying bytes: UnsafeRawBufferPointer) -> CMBlockBuffer? {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block,
              CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) == noErr
        else { return nil }
        return block
    }

    /// One frame, length-prefixed as its config says, shown as soon as it is decoded. False: it could not be.
    func enqueue(_ data: Data) -> Bool {
        guard let block = data.withUnsafeBytes({ Self.block(copying: $0) }) else { return false }
        return enqueue(block)
    }

    /// Pictures that came and were drawn since the last `takeCounts` (on `queue`).
    private var received = 0
    private var drawn = 0

    func takeCounts() -> (Int, Int) {
        defer { received = 0; drawn = 0 }
        return (received, drawn)
    }

    /// One frame already in its block (`block(copying:)`), shown as soon as it is decoded. False: it could not be.
    func enqueue(_ block: CMBlockBuffer) -> Bool {
        received += 1
        let done = draw(block)
        if done { drawn += 1 }
        return done
    }

    private func draw(_ block: CMBlockBuffer) -> Bool {
        guard let format else { return false }
        if layer.sampleBufferRenderer.status == .failed { layer.sampleBufferRenderer.flush(); return false }
        var sample: CMSampleBuffer?
        var size = CMBlockBufferGetDataLength(block)
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { return false }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        layer.sampleBufferRenderer.enqueue(sample)
        return true
    }

    func reset() {
        queue.async { [self] in format = nil; layer.sampleBufferRenderer.flush(removingDisplayedImage: true) }
    }
}

/// The picture with what it says around it: the agent's finger while one drives, and a simulator's Home.
struct PhoneMeshScreenView: View {
    let model: PhoneMeshScreenModel
    /// The stream has one picture layer: of two views of one model, only the one that shows it holds it.
    var shows = true

    var body: some View {
        GeometryReader { geometry in
            let picture = Self.fitted(model.size, in: geometry.size)
            ZStack(alignment: .topLeading) {
                PhoneScreenLayer(model: model, shows: shows).frame(width: geometry.size.width, height: geometry.size.height)
                if !model.isDevice, let cursor = model.remoteCursor, cursor.shape != "none", let picture {
                    RemoteCursorView(cursor: cursor, picture: picture)
                }
                if let pointer = model.agentPointer, let picture {
                    Circle().fill(CommaTheme.textPrimary.opacity(0.35)).frame(width: 28, height: 28)
                        .position(x: picture.minX + pointer.x * picture.width, y: picture.minY + pointer.y * picture.height)
                        .allowsHitTesting(false)
                }
                if model.agent, let picture {
                    RoundedRectangle(cornerRadius: 8).stroke(CommaTheme.textPrimary.opacity(0.5), lineWidth: 2)
                        .frame(width: picture.width, height: picture.height).offset(x: picture.minX, y: picture.minY)
                        .allowsHitTesting(false)
                }
            }
        }
        .accessibilityLabel("Remote screen viewport")
    }

    /// Where a picture of `size` is drawn in `bounds`, as the layer's aspect fit puts it.
    static func fitted(_ size: CGSize?, in bounds: CGSize) -> CGRect? {
        guard let size, size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
    }
}

/// High-contrast desktop cursor (white outline + black fill) aligned by its hotspot to the fitted picture.
private struct RemoteCursorView: View {
    let cursor: RemoteCursor
    let picture: CGRect

    private var hotspot: CGPoint {
        switch cursor.shape {
        case "text", "crosshair", "cell": CGPoint(x: 10, y: 10)
        case "pointer": CGPoint(x: 8, y: 2)
        default: CGPoint(x: 1, y: 1)
        }
    }

    private static func stroke(_ ctx: inout GraphicsContext, _ segs: [(CGFloat, CGFloat, CGFloat, CGFloat)]) {
        var path = Path()
        for (x1, y1, x2, y2) in segs { path.move(to: CGPoint(x: x1, y: y1)); path.addLine(to: CGPoint(x: x2, y: y2)) }
        ctx.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
        ctx.stroke(path, with: .color(.black), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
    }

    private static func filled(_ ctx: inout GraphicsContext, _ pts: [(CGFloat, CGFloat)]) {
        var path = Path(); path.addLines(pts.map { CGPoint(x: $0.0, y: $0.1) }); path.closeSubpath()
        ctx.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
        ctx.fill(path, with: .color(.black))
    }

    var body: some View {
        let x = picture.minX + cursor.point.x * picture.width, y = picture.minY + cursor.point.y * picture.height
        Canvas { ctx, _ in
            switch cursor.shape {
            case "text": Self.stroke(&ctx, [(7, 3, 13, 3), (10, 3, 10, 17), (7, 17, 13, 17)])
            case "crosshair", "cell": Self.stroke(&ctx, [(10, 2, 10, 18), (2, 10, 18, 10)])
            case "pointer": Self.filled(&ctx, [(8, 2), (9.6, 2), (9.6, 8.5), (15.8, 9.5), (15.8, 15), (14, 18), (7.5, 18), (4.5, 13.5), (4.5, 11), (6.4, 11), (6.4, 2)])
            default: Self.filled(&ctx, [(1, 1), (1, 16), (4.8, 12.6), (7.6, 18.2), (9.8, 17.1), (7.0, 11.6), (12.2, 11.6)])
            }
        }
        .frame(width: 20, height: 20)
        .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
        .position(x: x + (10 - hotspot.x), y: y + (10 - hotspot.y))
        .allowsHitTesting(false)
    }
}

/// The sink's layer in a view that turns its touches into the picture's shares.
private struct PhoneScreenLayer: UIViewRepresentable {
    let model: PhoneMeshScreenModel
    let shows: Bool

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.model = model
        if shows { view.hold() }
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        view.model = model
        if shows { view.hold() }
    }

    /// The sink's layer leaves with its view, so it can be shown again elsewhere and never lingers off screen.
    static func dismantleUIView(_ view: TouchView, coordinator: ()) {
        if let picture = view.picture, picture.superlayer === view.layer { picture.removeFromSuperlayer() }
    }

    final class TouchView: UIView {
        /// A view holds at most its own model's picture: another computer's goes when the model changes.
        weak var model: PhoneMeshScreenModel? {
            didSet {
                guard let picture, picture !== model?.sink.layer else { return }
                if picture.superlayer === layer { picture.removeFromSuperlayer() }
                self.picture = nil
            }
        }
        /// The layer this view shows, kept to take it out when the view goes.
        var picture: CALayer?

        /// Takes the picture from wherever it is shown now.
        func hold() {
            guard let layer = model?.sink.layer, layer.superlayer !== self.layer else { return }
            picture = layer
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.layer.addSublayer(layer)
            layer.frame = bounds
            CATransaction.commit()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if let picture, picture.superlayer === layer { picture.frame = bounds }
        }

        private func share(_ touches: Set<UITouch>) -> CGPoint? {
            guard let touch = touches.first, let model,
                  let picture = PhoneMeshScreenView.fitted(model.size, in: bounds.size) else { return nil }
            let at = touch.location(in: self)
            return CGPoint(x: (at.x - picture.minX) / picture.width, y: (at.y - picture.minY) / picture.height)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let point = share(touches) { model?.touch("down", at: point) }
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let point = share(touches) { model?.touch("move", at: point) }
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let point = share(touches) { model?.touch("up", at: point) }
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let point = share(touches) { model?.touch("up", at: point) }
        }
    }
}
