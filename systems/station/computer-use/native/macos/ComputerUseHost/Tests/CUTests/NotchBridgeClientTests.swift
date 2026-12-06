import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
@testable import CUBackground

/// Event-driven signal helper (no polling, no wall-clock reads, no sleeps).
private actor EventSignal {
    private var count = 0
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func fire() {
        count += 1
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if count >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    func wait(untilAtLeast target: Int = 1) async {
        if count >= target { return }
        await withCheckedContinuation { continuation in
            waiters.append((target, continuation))
        }
    }
}

/// Minimal mock `NotchHost` Unix socket server to verify real wire compatibility,
/// pairing auth, visibility-gated JPEG encoding, action dispatch, and crash fallback.
private final class MockNotchBridgeServer: @unchecked Sendable {
    let socketPath: String
    let serverToken: String
    private let lock = NSLock()
    private var serverFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var stopped = false

    private(set) var receivedStates: [NotchBridgeComputerUseState] = []
    private(set) var receivedJPEGFrames: [Data] = []
    private(set) var receivedAuthEnvelopes: [[String: Any]] = []
    private(set) var authenticatedCount = 0

    let stateSignal = EventSignal()
    let frameSignal = EventSignal()
    let authSignal = EventSignal()

    init(socketPath: String, expectedToken: String) {
        self.socketPath = socketPath
        self.serverToken = expectedToken
    }

    func start() throws {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "MockNotchBridgeServer", code: 1) }
        var noSig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            bytes.withUnsafeBufferPointer { buf in
                raw.copyMemory(from: buf.baseAddress!, byteCount: buf.count)
            }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
        guard bound, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "MockNotchBridgeServer", code: 2)
        }
        lock.withLock {
            serverFD = fd
            stopped = false
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func sendJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let fd = lock.withLock { clientFD }
        guard fd >= 0 else { return }
        _ = Self.writeFrame(fd: fd, tag: 0x01, payload: data)
    }

    func dropClient() {
        let fd = lock.withLock { () -> Int32 in
            let c = clientFD
            clientFD = -1
            return c
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    func snapshotFrames() -> [Data] {
        lock.withLock { receivedJPEGFrames }
    }

    func stop() {
        let (sfd, cfd): (Int32, Int32) = lock.withLock {
            stopped = true
            let s = serverFD
            let c = clientFD
            serverFD = -1
            clientFD = -1
            return (s, c)
        }
        if cfd >= 0 {
            Darwin.shutdown(cfd, SHUT_RDWR)
            Darwin.close(cfd)
        }
        if sfd >= 0 {
            Darwin.shutdown(sfd, SHUT_RDWR)
            Darwin.close(sfd)
        }
        unlink(socketPath)
    }

    func snapshotCounts() -> (auth: Int, states: [NotchBridgeComputerUseState], frames: Int) {
        lock.withLock { (authenticatedCount, receivedStates, receivedJPEGFrames.count) }
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let cfd = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &len)
                }
            }
            if cfd < 0 { return }
            var noSig: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))

            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handleClient(fd: cfd)
            }
        }
    }

    private func handleClient(fd: Int32) {
        guard let (tag, payload) = Self.readFrame(fd: fd),
              tag == 0x01,
              let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              json["type"] as? String == "auth",
              let clientNonce = json["clientNonce"] as? String,
              !clientNonce.isEmpty
        else {
            Darwin.close(fd)
            return
        }
        lock.withLock {
            receivedAuthEnvelopes.append(json)
        }

        let serverNonce = "mock-server-nonce-\(UUID().uuidString)"
        let serverProof = NotchBridgeClient.computeServerProof(
            token: serverToken,
            clientNonce: clientNonce,
            serverNonce: serverNonce
        )
        let challengeDict: [String: Any] = [
            "type": "challenge",
            "protocolVersion": 1,
            "hostPid": 1,
            "serverNonce": serverNonce,
            "serverProof": serverProof,
        ]
        guard let challengeData = try? JSONSerialization.data(withJSONObject: challengeDict),
              Self.writeFrame(fd: fd, tag: 0x01, payload: challengeData)
        else {
            Darwin.close(fd)
            return
        }

        let expectedClientProof = NotchBridgeClient.computeClientProof(
            token: serverToken,
            clientNonce: clientNonce,
            serverNonce: serverNonce
        )
        guard let (verifyTag, verifyPayload) = Self.readFrame(fd: fd),
              verifyTag == 0x01,
              let verifyJSON = try? JSONSerialization.jsonObject(with: verifyPayload) as? [String: Any],
              verifyJSON["type"] as? String == "verify",
              verifyJSON["clientProof"] as? String == expectedClientProof
        else {
            Darwin.close(fd)
            return
        }

        lock.withLock {
            clientFD = fd
            authenticatedCount += 1
        }
        let hello = #"{"type":"hello","protocolVersion":1,"hostPid":1}"#.data(using: .utf8)!
        _ = Self.writeFrame(fd: fd, tag: 0x01, payload: hello)
        Task { await authSignal.fire() }

        while let (t, data) = Self.readFrame(fd: fd) {
            if t == 0x01 {
                struct Env: Decodable {
                    var type: String
                    var state: NotchBridgeComputerUseState?
                }
                if let env = try? JSONDecoder().decode(Env.self, from: data),
                   env.type == "state",
                   let state = env.state
                {
                    lock.withLock { receivedStates.append(state) }
                    Task { await stateSignal.fire() }
                }
            } else if t == 0x02 {
                lock.withLock { receivedJPEGFrames.append(data) }
                Task { await frameSignal.fire() }
            }
        }

        lock.withLock {
            if clientFD == fd { clientFD = -1 }
        }
        Darwin.close(fd)
    }

    private static func readFrame(fd: Int32) -> (UInt8, Data)? {
        var header = [UInt8](repeating: 0, count: 5)
        let ok = header.withUnsafeMutableBytes { raw -> Bool in
            var off = 0
            while off < 5 {
                let n = Darwin.read(fd, raw.baseAddress!.advanced(by: off), 5 - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        guard ok else { return nil }
        let len = Int((UInt32(header[0]) << 24) | (UInt32(header[1]) << 16) | (UInt32(header[2]) << 8) | UInt32(header[3]))
        var payload = Data(count: len)
        if len > 0 {
            let got = payload.withUnsafeMutableBytes { raw -> Bool in
                var off = 0
                while off < len {
                    let n = Darwin.read(fd, raw.baseAddress!.advanced(by: off), len - off)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
            guard got else { return nil }
        }
        return (header[4], payload)
    }

    private static func writeFrame(fd: Int32, tag: UInt8, payload: Data) -> Bool {
        var header = [UInt8](repeating: 0, count: 5)
        let len = UInt32(payload.count)
        header[0] = UInt8((len >> 24) & 0xFF)
        header[1] = UInt8((len >> 16) & 0xFF)
        header[2] = UInt8((len >> 8) & 0xFF)
        header[3] = UInt8(len & 0xFF)
        header[4] = tag
        let wroteHeader = header.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < 5 {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), 5 - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        guard wroteHeader else { return false }
        if payload.isEmpty { return true }
        return payload.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < payload.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), payload.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }
}

private func makeSyntheticCGImage(width: Int = 200, height: Int = 125) throws -> CGImage {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
}

@Suite("NotchBridgeClientTests")
struct NotchBridgeClientTests {
    @Test func pairingConfigRejectsSymlinksAndLoadsValidRegularFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cu-pairing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let realFile = dir.appendingPathComponent("real.json")
        let linkFile = dir.appendingPathComponent("link.json")
        let config = NotchBridgePairingConfig(socketPath: "/tmp/test.sock", token: "tok-1")
        try JSONEncoder().encode(config).write(to: realFile)
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)

        #expect(NotchBridgePairingConfig.load(from: realFile) == config)
        #expect(NotchBridgePairingConfig.load(from: linkFile) == nil)
    }

    @Test func clientAuthenticatesGatesEncodingOnVisibilityDispatchesActionsAndReportsDisconnect() async throws {
        let dir = "/tmp/cu-bc-\(getpid())-\(UInt32.random(in: 1 ... 999_999))"
        let socketPath = "\(dir)/b.sock"
        let pairingURL = URL(fileURLWithPath: "\(dir)/notch-bridge.json")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let token = "bridge-secret-xyz"
        let server = MockNotchBridgeServer(socketPath: socketPath, expectedToken: token)
        try server.start()
        defer { server.stop() }

        try JSONEncoder()
            .encode(NotchBridgePairingConfig(socketPath: socketPath, token: token))
            .write(to: pairingURL)

        let client = NotchBridgeClient(
            pairingURL: pairingURL,
            observeAvailabilityNotification: false
        )
        defer { client.stop(sendInactive: false) }

        let actionSignal = EventSignal()
        let disconnectSignal = EventSignal()
        final class ActionCollector: @unchecked Sendable {
            private let lock = NSLock()
            var actions: [NotchBridgeActionKind] = []
            func record(_ a: NotchBridgeActionKind) { lock.withLock { actions.append(a) } }
            func snapshot() -> [NotchBridgeActionKind] { lock.withLock { actions } }
        }
        let collector = ActionCollector()
        client.onAction = { action in
            collector.record(action)
            Task { await actionSignal.fire() }
        }
        client.onDisconnected = {
            Task { await disconnectSignal.fire() }
        }

        let initial = NotchBridgeComputerUseState(
            sessionId: "sess-alpha",
            active: true,
            taskTitle: "Build app",
            activeAppName: "Xcode",
            statusLine: "Compiling",
            playEntrance: true
        )
        #expect(client.start(initialState: initial, handshakeTimeout: 1.0))

        await server.stateSignal.wait(untilAtLeast: 1)
        #expect(server.snapshotCounts().states.contains(where: { $0.sessionId == "sess-alpha" && $0.active }))

        // Actions are fenced by sessionId; sending visibility(expanded) + action in order
        // guarantees visibility has been processed by readLoop when the action callback fires.
        server.sendJSON(["type": "visibility", "mode": "expanded"])
        server.sendJSON(["type": "action", "sessionId": "stale-session", "action": "stop"])
        server.sendJSON(["type": "action", "sessionId": "sess-alpha", "action": "checkComputer"])
        await actionSignal.wait(untilAtLeast: 1)
        #expect(collector.snapshot() == [.checkComputer])

        // Expanded visibility enables JPEG thumbnail delivery.
        let img = try makeSyntheticCGImage()
        client.submitCGImage(img)
        await server.frameSignal.wait(untilAtLeast: 1)
        #expect(server.snapshotCounts().frames == 1)

        // Switching visibility to hidden gates out further encoding (synchronized by a subsequent action).
        server.sendJSON(["type": "visibility", "mode": "hidden"])
        server.sendJSON(["type": "action", "sessionId": "sess-alpha", "action": "pause"])
        await actionSignal.wait(untilAtLeast: 2)
        client.submitCGImage(img)
        // Push a state update afterwards so outbound writeQueue drains any frame if one were wrongly encoded.
        var updated = initial
        updated.statusLine = "Idle"
        client.updateState(updated)
        await server.stateSignal.wait(untilAtLeast: 2)
        #expect(server.snapshotCounts().frames == 1)

        // Dropping server socket fires disconnect fallback immediately.
        server.dropClient()
        await disconnectSignal.wait(untilAtLeast: 1)
        #expect(!client.isConnected)
    }

    @Test @MainActor
    func overlayControllerSuppressesStandalonePanelWhenBridgedAndFallsBackWithoutClosingViewer() async throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }

        let dir = "/tmp/cu-ov-\(getpid())-\(UInt32.random(in: 1 ... 999_999))"
        let socketPath = "\(dir)/b.sock"
        let pairingURL = URL(fileURLWithPath: "\(dir)/notch-bridge.json")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let token = "overlay-bridge-token"
        let server = MockNotchBridgeServer(socketPath: socketPath, expectedToken: token)
        try server.start()
        defer { server.stop() }

        try JSONEncoder()
            .encode(NotchBridgePairingConfig(socketPath: socketPath, token: token))
            .write(to: pairingURL)

        let fallbackSignal = EventSignal()
        let reconnectSignal = EventSignal()
        let controller = NotchOverlayController(bridgePairingURL: pairingURL, enableBridge: true)
        controller.onBridgeStateChangedForTesting = { bridged in
            Task {
                if bridged {
                    await reconnectSignal.fire()
                } else {
                    await fallbackSignal.fire()
                }
            }
        }
        let stream = VirtualDesktopStream()
        defer { controller.tearDown() }

        controller.show(
            stream: stream,
            virtualDisplayID: nil,
            virtualDisplayBounds: CGRect(x: 1920, y: 0, width: 1440, height: 900),
            taskTitle: "Inspect Figma",
            activeAppName: "Figma",
            playEntrance: false
        )

        // Bridged immediately: standalone panel must NOT appear (zero overlap).
        #expect(controller.isBridgedToNotchHost)
        #expect(!controller.isStandalonePanelVisible)

        // Open the viewer while bridged.
        controller.openViewer(
            stream: stream,
            virtualDisplayBounds: CGRect(x: 1920, y: 0, width: 1440, height: 900)
        )
        #expect(controller.isViewerOpen)

        // Simulate NotchHost crash: standalone panel must fall back while viewer stays open.
        server.dropClient()
        await fallbackSignal.wait(untilAtLeast: 1)
        #expect(!controller.isBridgedToNotchHost)
        #expect(controller.isStandalonePanelVisible)
        #expect(controller.isViewerOpen)

        // Simulate NotchHost restart announcing availability: dynamic re-takeover without closing viewer.
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("surf.comma.notch.bridgeAvailable"),
            object: socketPath,
            userInfo: nil,
            deliverImmediately: true
        )
        await reconnectSignal.wait(untilAtLeast: 2)
        #expect(controller.isBridgedToNotchHost)
        #expect(!controller.isStandalonePanelVisible)
        #expect(controller.isViewerOpen)
    }

    @Test func clientRejectsRogueServerThatDoesNotKnowPairingToken() throws {
        let dir = "/tmp/cu-rogue-\(getpid())-\(UInt32.random(in: 1 ... 999_999))"
        let socketPath = "\(dir)/b.sock"
        let pairingURL = URL(fileURLWithPath: "\(dir)/notch-bridge.json")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let realToken = "mutual-auth-secret"
        // Rogue listener has a different key and never receives `realToken` from the client.
        let rogueServer = MockNotchBridgeServer(socketPath: socketPath, expectedToken: "unknown-key")
        try rogueServer.start()
        defer { rogueServer.stop() }

        try JSONEncoder()
            .encode(NotchBridgePairingConfig(socketPath: socketPath, token: realToken))
            .write(to: pairingURL)

        let client = NotchBridgeClient(
            pairingURL: pairingURL,
            observeAvailabilityNotification: false
        )
        defer { client.stop(sendInactive: false) }

        let initial = NotchBridgeComputerUseState(
            sessionId: "sess-rogue",
            active: true,
            taskTitle: "Private doc"
        )
        #expect(!client.start(initialState: initial, handshakeTimeout: 0.5))
        #expect(!client.isConnected)
        // Client must never have sent the plaintext pairing token in its auth message.
        #expect(rogueServer.receivedAuthEnvelopes.count == 1)
        for env in rogueServer.receivedAuthEnvelopes {
            #expect(env["token"] == nil)
        }
        #expect(rogueServer.snapshotCounts().states.isEmpty)
        #expect(rogueServer.snapshotCounts().frames == 0)
    }

    @Test @MainActor
    func stopClickedOnStandalonePanelIsNotDroppedWhenNotchHostTakesOverMidExit() throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }

        let controller = NotchOverlayController(enableBridge: false)
        let stream = VirtualDesktopStream()
        defer { controller.tearDown() }

        var stopCount = 0
        controller.onStopRequested = { stopCount += 1 }

        controller.show(
            stream: stream,
            virtualDisplayID: nil,
            virtualDisplayBounds: CGRect(x: 1920, y: 0, width: 1440, height: 900),
            taskTitle: "Stop handoff",
            playEntrance: false
        )

        let vm = try #require(controller.viewModel)
        vm.requestStop()
        #expect(vm.isStopping)
        #expect(stopCount == 0)

        // NotchHost takes over during the 340ms exit animation: stop must fire exactly once.
        controller.suspendStandalonePanel()
        #expect(stopCount == 1)

        // Calling suspendStandalonePanel or tearDown again must not double-dispatch stop.
        controller.suspendStandalonePanel()
        controller.tearDown()
        #expect(stopCount == 1)
    }

    @Test func clientReencodesCachedStaticFrameWhenVisibilityUpgrades() async throws {
        let dir = "/tmp/cu-vis-\(getpid())-\(UInt32.random(in: 1 ... 999_999))"
        let socketPath = "\(dir)/b.sock"
        let pairingURL = URL(fileURLWithPath: "\(dir)/notch-bridge.json")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let token = "vis-reencode-secret"
        let server = MockNotchBridgeServer(socketPath: socketPath, expectedToken: token)
        try server.start()
        defer { server.stop() }

        try JSONEncoder()
            .encode(NotchBridgePairingConfig(socketPath: socketPath, token: token))
            .write(to: pairingURL)

        let client = NotchBridgeClient(
            pairingURL: pairingURL,
            observeAvailabilityNotification: false
        )
        defer { client.stop(sendInactive: false) }

        let actionSignal = EventSignal()
        client.onAction = { _ in
            Task { await actionSignal.fire() }
        }

        let initial = NotchBridgeComputerUseState(
            sessionId: "sess-static",
            active: true,
            taskTitle: "Reading docs"
        )
        #expect(client.start(initialState: initial, handshakeTimeout: 1.0))
        await server.stateSignal.wait(untilAtLeast: 1)

        // Put client into hidden visibility first, then submit a static desktop image.
        server.sendJSON(["type": "visibility", "mode": "hidden"])
        server.sendJSON(["type": "action", "sessionId": "sess-static", "action": "pause"])
        await actionSignal.wait(untilAtLeast: 1)

        let staticDesktop = try makeSyntheticCGImage(width: 640, height: 400)
        client.submitCGImage(staticDesktop)

        // Switching hidden -> compact must immediately re-encode the cached static image.
        server.sendJSON(["type": "visibility", "mode": "compact"])
        await server.frameSignal.wait(untilAtLeast: 1)
        let compactCount = server.snapshotCounts().frames
        #expect(compactCount == 1)

        // Switching compact -> expanded must immediately re-encode a sharp higher-res frame.
        server.sendJSON(["type": "visibility", "mode": "expanded"])
        await server.frameSignal.wait(untilAtLeast: 2)
        let expandedFrames = server.snapshotFrames()
        #expect(expandedFrames.count >= 2)
        let expandedSource = try #require(CGImageSourceCreateWithData(expandedFrames.last! as CFData, nil))
        let expandedProps = try #require(CGImageSourceCopyPropertiesAtIndex(expandedSource, 0, nil) as? [CFString: Any])
        let expandedWidth = (expandedProps[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        #expect(expandedWidth > 112)
    }

    @Test @MainActor
    func overlayControllerBridgesPauseResumeStateAndActions() async throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }

        let dir = "/tmp/cu-pr-\(getpid())-\(UInt32.random(in: 1 ... 999_999))"
        let socketPath = "\(dir)/b.sock"
        let pairingURL = URL(fileURLWithPath: "\(dir)/notch-bridge.json")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let token = "pause-resume-bridge-token"
        let server = MockNotchBridgeServer(socketPath: socketPath, expectedToken: token)
        try server.start()
        defer { server.stop() }

        try JSONEncoder()
            .encode(NotchBridgePairingConfig(socketPath: socketPath, token: token))
            .write(to: pairingURL)

        let pauseSignal = EventSignal()
        let resumeSignal = EventSignal()
        let controller = NotchOverlayController(bridgePairingURL: pairingURL, enableBridge: true)
        controller.onPauseRequested = { Task { await pauseSignal.fire() } }
        controller.onResumeRequested = { Task { await resumeSignal.fire() } }
        let stream = VirtualDesktopStream()
        defer { controller.tearDown() }

        controller.show(
            stream: stream,
            virtualDisplayID: nil,
            virtualDisplayBounds: CGRect(x: 1920, y: 0, width: 1440, height: 900),
            taskTitle: "Edit keynote",
            playEntrance: false
        )
        #expect(controller.isBridgedToNotchHost)
        await server.stateSignal.wait(untilAtLeast: 1)
        let first = try #require(server.snapshotCounts().states.last)
        #expect(first.pauseState == "running")
        #expect(first.canPause)
        #expect(!first.canResume)

        // NotchHost Pause action reaches controller; setPauseState(.localPaused) syncs Resume button.
        server.sendJSON(["type": "action", "sessionId": first.sessionId, "action": "pause"])
        await pauseSignal.wait(untilAtLeast: 1)
        controller.setPauseState(.localPaused)
        await server.stateSignal.wait(untilAtLeast: 2)
        let paused = try #require(server.snapshotCounts().states.last)
        #expect(paused.pauseState == "localPaused")
        #expect(!paused.isShowingActiveSpinner)
        #expect(!paused.canPause)
        #expect(paused.canResume)

        // NotchHost Resume action reaches controller; remoteHeld hides both Pause and Resume.
        server.sendJSON(["type": "action", "sessionId": first.sessionId, "action": "resume"])
        await resumeSignal.wait(untilAtLeast: 1)
        controller.setPauseState(.remoteHeld)
        await server.stateSignal.wait(untilAtLeast: 3)
        let remoteHeld = try #require(server.snapshotCounts().states.last)
        #expect(remoteHeld.pauseState == "remoteHeld")
        #expect(!remoteHeld.canPause)
        #expect(!remoteHeld.canResume)
    }
}
