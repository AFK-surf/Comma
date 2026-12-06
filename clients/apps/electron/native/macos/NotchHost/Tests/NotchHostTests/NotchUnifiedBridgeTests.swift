import CoreGraphics
import Darwin
import Foundation
import ImageIO
import QuartzCore
import Testing
import UniformTypeIdentifiers
@testable import NotchHost

private actor TestSignal {
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func fire() {
        count += 1
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for (target, cont) in waiters {
            if count >= target {
                cont.resume()
            } else {
                remaining.append((target, cont))
            }
        }
        waiters = remaining
    }

    func wait(untilAtLeast target: Int = 1) async {
        if count >= target { return }
        await withCheckedContinuation { cont in
            waiters.append((target, cont))
        }
    }
}

private func makeTestJPEG(width: Int = 64, height: Int = 40) throws -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(red: 0.12, green: 0.45, blue: 0.88, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = try #require(ctx.makeImage())
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, cgImage, nil)
    #expect(CGImageDestinationFinalize(dest))
    return data as Data
}

private func connectUnixSocket(path: String) -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = path.utf8CString
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        let raw = UnsafeMutableRawPointer(ptr)
        bytes.withUnsafeBufferPointer { buf in
            raw.copyMemory(from: buf.baseAddress!, byteCount: buf.count)
        }
    }
    let ok = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    } == 0
    if !ok {
        Darwin.close(fd)
        return -1
    }
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    return fd
}

private func readTestFrame(fd: Int32) -> (UInt8, Data)? {
    var header = [UInt8](repeating: 0, count: 5)
    let gotHeader = header.withUnsafeMutableBytes { raw -> Bool in
        var off = 0
        while off < 5 {
            let n = Darwin.read(fd, raw.baseAddress!.advanced(by: off), 5 - off)
            if n <= 0 { return false }
            off += n
        }
        return true
    }
    guard gotHeader else { return nil }
    let len = Int((UInt32(header[0]) << 24) | (UInt32(header[1]) << 16) | (UInt32(header[2]) << 8) | UInt32(header[3]))
    var payload = Data(count: len)
    if len > 0 {
        let ok = payload.withUnsafeMutableBytes { raw -> Bool in
            var off = 0
            while off < len {
                let n = Darwin.read(fd, raw.baseAddress!.advanced(by: off), len - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        guard ok else { return nil }
    }
    return (header[4], payload)
}

@Test func unifiedStateEnforcesPriorityFullscreenAndElectronHidePreservesComputerUse() {
    var state = NotchUnifiedState()
    #expect(state.activeSurface == .hidden)
    #expect(!state.effectiveHasActivity)
    #expect(!state.visibleInFullScreen)

    let task = CommaNotchScenePayloadTask(
        conversationId: "c1",
        groupId: "g1",
        id: "t1",
        status: .inProgress,
        subtitle: "Working",
        title: "Ship feature",
        updatedAt: 100,
        workspaceId: "w1"
    )
    state.tasks = [task]
    state.hasElectronActivity = true
    #expect(state.activeSurface == .tasksOnly)
    #expect(!state.visibleInFullScreen)
    #expect(state.desiredBridgeVisibility(isExpanded: true) == .hidden)

    let cu = NotchBridgeComputerUseState(
        sessionId: "sess-1",
        active: true,
        taskTitle: "Design review",
        activeAppName: "Figma",
        statusLine: "Clicking Export",
        pauseState: "running",
        isShowingActiveSpinner: true,
        isStopping: false,
        canCheckComputer: true,
        canPause: false,
        canResume: false,
        canStop: true,
        playEntrance: true,
        virtualDisplayId: 42
    )
    let applied1 = state.applyComputerUseState(cu, generation: 1)
    #expect(applied1)
    #expect(state.activeSurface == .unifiedComputerUseAndTasks)
    #expect(state.visibleInFullScreen)
    #expect(state.excludedDisplayID == 42)
    #expect(state.desiredBridgeVisibility(isExpanded: false) == .compact)
    #expect(state.desiredBridgeVisibility(isExpanded: true) == .expanded)

    // AirDrop takes priority and pauses CU thumbnail encoding while covering it.
    state.hasAirDrop = true
    #expect(state.activeSurface == .airDrop)
    #expect(state.visibleInFullScreen)
    #expect(state.desiredBridgeVisibility(isExpanded: true) == .hidden)
    state.hasAirDrop = false
    #expect(state.activeSurface == .unifiedComputerUseAndTasks)

    // Settings width preview also pauses CU thumbnail encoding while active.
    state.hasPreview = true
    #expect(state.activeSurface == .preview)
    #expect(state.desiredBridgeVisibility(isExpanded: false) == .hidden)
    state.hasPreview = false

    // Electron `hide` clears Tasks and AirDrop without hiding an active CU session.
    state.applyElectronHide()
    #expect(state.tasks.isEmpty)
    #expect(state.activeSurface == .computerUseOnly)
    #expect(state.effectiveHasActivity)
    #expect(state.visibleInFullScreen)

    // Stale disconnect from an older generation is ignored; current generation clears CU.
    let cu2 = NotchBridgeComputerUseState(
        sessionId: "sess-2",
        active: true,
        taskTitle: "Session 2",
        activeAppName: "Safari",
        statusLine: "Scrolling",
        pauseState: "running",
        isShowingActiveSpinner: true,
        isStopping: false,
        canCheckComputer: true,
        canPause: false,
        canResume: false,
        canStop: true,
        playEntrance: false,
        virtualDisplayId: 99
    )
    let applied2 = state.applyComputerUseState(cu2, generation: 2)
    #expect(applied2)
    let ignoredStale = state.applyComputerUseDisconnect(generation: 1)
    #expect(!ignoredStale)
    #expect(state.computerUse?.sessionId == "sess-2")
    // Late status update with isStopping=false must not re-enable Stop for a stopping session.
    state.computerUse?.isStopping = true
    var inFlightStatus = cu2
    inFlightStatus.statusLine = "Still tearing down"
    inFlightStatus.isStopping = false
    state.applyComputerUseState(inFlightStatus, generation: 2)
    #expect(state.computerUse?.isStopping == true)

    let clearedCurrent = state.applyComputerUseDisconnect(generation: 2)
    #expect(clearedCurrent)
    #expect(state.activeSurface == .hidden)
    #expect(!state.visibleInFullScreen)
    #expect(state.excludedDisplayID == nil)
}

@Test func unifiedExpandedMetricsClampHeightAndDetectTaskOverflow() {
    let oneTask = NotchUnifiedMetrics.unifiedExpandedSize(taskCount: 1, notchHeight: 32)
    let twoTasks = NotchUnifiedMetrics.unifiedExpandedSize(taskCount: 2, notchHeight: 32)
    let fiveTasks = NotchUnifiedMetrics.unifiedExpandedSize(taskCount: 5, notchHeight: 32)

    #expect(oneTask.width == 600)
    #expect(twoTasks.width == 600)
    #expect(oneTask.height < twoTasks.height)
    #expect(fiveTasks.height == NotchUnifiedMetrics.maximumUnifiedExpandedHeight)
    #expect(!NotchUnifiedMetrics.unifiedTasksOverflow(taskCount: 1, notchHeight: 32))
    #expect(!NotchUnifiedMetrics.unifiedTasksOverflow(taskCount: 2, notchHeight: 32))
    #expect(NotchUnifiedMetrics.unifiedTasksOverflow(taskCount: 4, notchHeight: 32))
}

private func authenticateTestClient(fd: Int32, token: String, clientNonce: String) throws -> Bool {
    let authData = try JSONSerialization.data(withJSONObject: [
        "type": "auth",
        "protocolVersion": 1,
        "clientNonce": clientNonce,
    ])
    guard NotchBridgeServer.writeFrame(fd: fd, tag: NotchBridgeWire.jsonTag, payload: authData),
          let (challengeTag, challengePayload) = readTestFrame(fd: fd),
          challengeTag == NotchBridgeWire.jsonTag,
          let challenge = try JSONSerialization.jsonObject(with: challengePayload) as? [String: Any],
          challenge["type"] as? String == "challenge",
          let serverNonce = challenge["serverNonce"] as? String,
          let serverProof = challenge["serverProof"] as? String
    else {
        return false
    }
    let expectedServerProof = NotchBridgeServer.computeServerProof(
        token: token,
        clientNonce: clientNonce,
        serverNonce: serverNonce
    )
    let proof = NotchBridgeServer.computeClientProof(
        token: token,
        clientNonce: clientNonce,
        serverNonce: serverNonce
    )
    let verifyData = try JSONSerialization.data(withJSONObject: [
        "type": "verify",
        "clientProof": proof,
    ])
    guard NotchBridgeServer.writeFrame(fd: fd, tag: NotchBridgeWire.jsonTag, payload: verifyData),
          let (helloTag, helloPayload) = readTestFrame(fd: fd),
          helloTag == NotchBridgeWire.jsonTag,
          let hello = try JSONSerialization.jsonObject(with: helloPayload) as? [String: Any],
          hello["type"] as? String == "hello"
    else {
        return false
    }
    #expect(serverProof == expectedServerProof)
    return true
}

@Test @MainActor func bridgeServerAuthenticatesDeliversFramesAndFencesGenerations() async throws {
    let dir = "/tmp/nb-test-\(getpid())-\(UInt32.random(in: 1 ... 999_999))"
    let socketPath = "\(dir)/b.sock"
    defer { try? FileManager.default.removeItem(atPath: dir) }

    let token = "test-bridge-token-12345"
    let server = NotchBridgeServer(
        socketPath: socketPath,
        expectedToken: token,
        postAvailabilityNotification: false
    )
    let previewStore = NotchPreviewFrameStore()
    let layer = CALayer()
    previewStore.register(layer)

    let stateSignal = TestSignal()
    let frameSignal = TestSignal()
    let disconnectSignal = TestSignal()

    var receivedStates: [(NotchBridgeComputerUseState, UInt64)] = []
    var disconnectedGens: [UInt64] = []

    server.onClientAuthenticated = { gen in
        previewStore.setActiveGeneration(gen)
    }
    server.onStateUpdate = { state, gen in
        previewStore.setActiveGeneration(gen)
        receivedStates.append((state, gen))
        Task { await stateSignal.fire() }
    }
    server.onFrameDecoded = { image, gen in
        previewStore.deliver(image, generation: gen)
        Task { await frameSignal.fire() }
    }
    server.onClientDisconnected = { gen in
        disconnectedGens.append(gen)
        Task { await disconnectSignal.fire() }
    }

    try server.start()
    defer { server.stop() }

    // 1. Client with wrong token cannot satisfy mutual challenge-response and gets no hello.
    let badFD = connectUnixSocket(path: socketPath)
    #expect(badFD >= 0)
    #expect(try !authenticateTestClient(fd: badFD, token: "wrong-token", clientNonce: "n0"))
    Darwin.close(badFD)

    // 2. Valid Client A completes zero-disclosure mutual auth, receives visibility, pushes state + JPEG frame.
    let fdA = connectUnixSocket(path: socketPath)
    #expect(fdA >= 0)
    #expect(try authenticateTestClient(fd: fdA, token: token, clientNonce: "nonce-client-a"))

    let visFrame = try #require(readTestFrame(fd: fdA))
    let visJSON = try #require(JSONSerialization.jsonObject(with: visFrame.1) as? [String: Any])
    #expect(visJSON["type"] as? String == "visibility")

    let stateA = NotchBridgeComputerUseState(
        sessionId: "session-A",
        active: true,
        taskTitle: "Edit slides",
        activeAppName: "Keynote",
        statusLine: "Clicking Play",
        pauseState: "running",
        isShowingActiveSpinner: true,
        isStopping: false,
        canCheckComputer: true,
        canPause: false,
        canResume: false,
        canStop: true,
        playEntrance: true,
        virtualDisplayId: 7
    )
    let encodedStateA = try JSONEncoder().encode(StatePushPayload(type: "state", state: stateA))
    #expect(NotchBridgeServer.writeFrame(fd: fdA, tag: NotchBridgeWire.jsonTag, payload: encodedStateA))

    let jpeg = try makeTestJPEG(width: 80, height: 50)
    #expect(NotchBridgeServer.writeFrame(fd: fdA, tag: NotchBridgeWire.jpegFrameTag, payload: jpeg))

    await stateSignal.wait(untilAtLeast: 1)
    #expect(receivedStates.contains(where: { $0.0.sessionId == "session-A" }))
    await frameSignal.wait(untilAtLeast: 1)
    #expect(layer.contents != nil)

    // Monotonic generation fence: older generation cannot regress preview store or wipe frames.
    previewStore.setActiveGeneration(2)
    previewStore.setActiveGeneration(1)
    let staleImg = try #require(NotchBridgeServer.decodeBoundedJPEG(jpeg))
    previewStore.deliver(staleImg, generation: 1)
    #expect(layer.contents == nil)
    previewStore.deliver(staleImg, generation: 2)
    #expect(layer.contents != nil)

    // Action for session-A reaches Client A; action for wrong session is ignored.
    server.sendAction(.stop, sessionId: "wrong-session")
    server.sendAction(.checkComputer, sessionId: "session-A")
    let actionFrame = try #require(readTestFrame(fd: fdA))
    let actionJSON = try #require(JSONSerialization.jsonObject(with: actionFrame.1) as? [String: Any])
    #expect(actionJSON["type"] as? String == "action")
    #expect(actionJSON["action"] as? String == "checkComputer")
    #expect(actionJSON["sessionId"] as? String == "session-A")

    // 3. Replacement Client B connects; Client A's EOF must NOT emit active disconnect for B.
    let fdB = connectUnixSocket(path: socketPath)
    #expect(fdB >= 0)
    #expect(try authenticateTestClient(fd: fdB, token: token, clientNonce: "nonce-client-b"))
    _ = try #require(readTestFrame(fd: fdB)) // visibility

    Darwin.close(fdA)
    let stateB = NotchBridgeComputerUseState(
        sessionId: "session-B",
        active: true,
        taskTitle: "Session B",
        activeAppName: "Safari",
        statusLine: "Ready",
        pauseState: "running",
        isShowingActiveSpinner: true,
        isStopping: false,
        canCheckComputer: true,
        canPause: false,
        canResume: false,
        canStop: true,
        playEntrance: false,
        virtualDisplayId: 9
    )
    let encodedStateB = try JSONEncoder().encode(StatePushPayload(type: "state", state: stateB))
    #expect(NotchBridgeServer.writeFrame(fd: fdB, tag: NotchBridgeWire.jsonTag, payload: encodedStateB))
    await stateSignal.wait(untilAtLeast: 2)
    #expect(disconnectedGens.isEmpty)

    // Closing Client B emits disconnect for generation 2 only.
    Darwin.close(fdB)
    await disconnectSignal.wait(untilAtLeast: 1)
    #expect(disconnectedGens == [2])

    // 4. Re-enabling bridge on a new server instance preserves monotonic generation so session 3 is accepted.
    let nextBase = server.currentGeneration
    #expect(nextBase == 2)
    server.stop()

    let server2 = NotchBridgeServer(
        socketPath: socketPath,
        expectedToken: token,
        initialGeneration: nextBase,
        postAvailabilityNotification: false
    )
    let stateSignal2 = TestSignal()
    var gen3Seen: UInt64 = 0
    server2.onStateUpdate = { _, gen in
        gen3Seen = gen
        Task { await stateSignal2.fire() }
    }
    try server2.start()
    defer { server2.stop() }

    let fdC = connectUnixSocket(path: socketPath)
    #expect(fdC >= 0)
    #expect(try authenticateTestClient(fd: fdC, token: token, clientNonce: "nonce-client-c"))
    _ = try #require(readTestFrame(fd: fdC)) // visibility
    #expect(NotchBridgeServer.writeFrame(fd: fdC, tag: NotchBridgeWire.jsonTag, payload: encodedStateB))
    await stateSignal2.wait(untilAtLeast: 1)
    #expect(gen3Seen == 3)
    Darwin.close(fdC)
}

private struct StatePushPayload: Encodable {
    let type: String
    let state: NotchBridgeComputerUseState
}
