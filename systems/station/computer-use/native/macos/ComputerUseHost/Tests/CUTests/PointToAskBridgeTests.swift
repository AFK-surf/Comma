import CUBackground
import CUShared
import Darwin
import Foundation
import XCTest

private final class TestPointToAskUnixServer: @unchecked Sendable {
    let socketPath: String
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "test.point-to-ask.server")
    private let lock = NSLock()
    private var stopped = false
    private let handler: (String) -> String?
    private let holdGate: DispatchSemaphore?

    init(
        socketPath: String,
        holdOpenUntilStop: Bool = false,
        handler: @escaping (String) -> String?
    ) throws {
        self.socketPath = socketPath
        self.holdGate = holdOpenUntilStop ? DispatchSemaphore(value: 0) : nil
        self.handler = handler
        _ = Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() {
                buf[i] = b
            }
        }
        let len = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, len)
            }
        }
        guard bindRC == 0, Darwin.listen(fd, 4) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        _ = Darwin.chmod(socketPath, 0o600)
        listenFD = fd
        startAccepting()
    }

    private func startAccepting() {
        queue.async { [weak self] in
            guard let self else { return }
            while true {
                let clientFD = Darwin.accept(self.listenFD, nil, nil)
                if clientFD < 0 {
                    if self.isStopped { return }
                    continue
                }
                var noSigPipe: Int32 = 1
                _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.read(clientFD, &buf, buf.count)
                    if n <= 0 { break }
                    if let nl = buf[0 ..< n].firstIndex(of: 0x0A) {
                        data.append(contentsOf: buf[0 ..< nl])
                        break
                    }
                    data.append(contentsOf: buf[0 ..< n])
                }
                if let gate = self.holdGate {
                    gate.wait()
                }
                if !self.isStopped {
                    let line = String(data: data, encoding: .utf8) ?? ""
                    if let reply = self.handler(line) {
                        let out = Data((reply + "\n").utf8)
                        out.withUnsafeBytes { raw in
                            if let base = raw.baseAddress {
                                _ = Darwin.write(clientFD, base, raw.count)
                            }
                        }
                    }
                }
                _ = Darwin.close(clientFD)
            }
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        holdGate?.signal()
        _ = Darwin.close(listenFD)
        _ = Darwin.unlink(socketPath)
    }

    deinit {
        stop()
    }
}

final class PointToAskBridgeTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("pta-swift-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testBridgeClientRoundTripAndSecurityChecks() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("point-to-ask.sock").path
        let pairingURL = dir.appendingPathComponent("point-to-ask-bridge.json")
        let token = "secret-token-123"
        let server = try TestPointToAskUnixServer(socketPath: socketPath) { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["token"] as? String == token,
                  obj["op"] as? String == "hover",
                  let x = obj["x"] as? Double,
                  let y = obj["y"] as? Double
            else {
                return #"{"ok":false,"error":"bad_request"}"#
            }
            return #"{"ok":true,"state":{"active":true,"enabled":true,"mode":"picking","found":true,"appName":"Notes","summary":"Revenue","bounds":{"x":\#(x),"y":\#(y),"w":120,"h":40},"messagesCount":0}}"#
        }
        defer { server.stop() }

        let config = PointToAskBridgePairingConfig(
            socketPath: socketPath,
            token: token,
            pid: getpid()
        )
        let encoded = try JSONEncoder().encode(config)
        try encoded.write(to: pairingURL)

        let client = PointToAskBridgeClient(pairingURL: pairingURL, timeoutSeconds: 2.0)
        let response = try client.send(op: "hover", x: 320, y: 480)
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.state?.appName, "Notes")
        XCTAssertEqual(response.state?.summary, "Revenue")
        XCTAssertEqual(response.state?.bounds, PointToAskBridgeBounds(x: 320, y: 480, w: 120, h: 40))

        // Symlink pairing file must be rejected.
        let symlinkURL = dir.appendingPathComponent("symlink-bridge.json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: pairingURL)
        XCTAssertThrowsError(try PointToAskBridgePairingConfig.loadValidated(from: symlinkURL)) { error in
            guard case PointToAskBridgeError.invalidPairing = error else {
                return XCTFail("Expected invalidPairing, got \(error)")
            }
        }

        // Dead PID must be rejected.
        let deadConfig = PointToAskBridgePairingConfig(
            socketPath: socketPath,
            token: token,
            pid: 999_999
        )
        let deadURL = dir.appendingPathComponent("dead-bridge.json")
        try JSONEncoder().encode(deadConfig).write(to: deadURL)
        XCTAssertThrowsError(try PointToAskBridgePairingConfig.loadValidated(from: deadURL)) { error in
            guard case PointToAskBridgeError.unavailable = error else {
                return XCTFail("Expected unavailable, got \(error)")
            }
        }
    }

    func testBridgeClientTimeoutAndAbruptDisconnect() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Timeout case: server holds connection open without replying until stop().
        let slowSocket = dir.appendingPathComponent("slow.sock").path
        let slowPairing = dir.appendingPathComponent("slow.json")
        let slowServer = try TestPointToAskUnixServer(socketPath: slowSocket, holdOpenUntilStop: true) { _ in
            #"{"ok":true,"state":{"active":false,"enabled":true,"messagesCount":0}}"#
        }
        defer { slowServer.stop() }
        try JSONEncoder().encode(
            PointToAskBridgePairingConfig(socketPath: slowSocket, token: "tok", pid: getpid())
        ).write(to: slowPairing)
        let slowClient = PointToAskBridgeClient(pairingURL: slowPairing, timeoutSeconds: 0.15)
        XCTAssertThrowsError(try slowClient.send(op: "state")) { error in
            guard case PointToAskBridgeError.timeout = error else {
                return XCTFail("Expected timeout, got \(error)")
            }
        }
        // Submit read timeout must warn that outcome is unknown.
        XCTAssertThrowsError(try slowClient.send(op: "submit", text: "Hello")) { error in
            guard case let PointToAskBridgeError.timeout(message) = error else {
                return XCTFail("Expected timeout, got \(error)")
            }
            XCTAssertTrue(message.contains("submit timed out after sending"))
        }

        // Disconnect without response case.
        let dropSocket = dir.appendingPathComponent("drop.sock").path
        let dropPairing = dir.appendingPathComponent("drop.json")
        let dropServer = try TestPointToAskUnixServer(socketPath: dropSocket) { _ in nil }
        defer { dropServer.stop() }
        try JSONEncoder().encode(
            PointToAskBridgePairingConfig(socketPath: dropSocket, token: "tok", pid: getpid())
        ).write(to: dropPairing)
        let dropClient = PointToAskBridgeClient(pairingURL: dropPairing, timeoutSeconds: 2.0)
        XCTAssertThrowsError(try dropClient.send(op: "state")) { error in
            guard case PointToAskBridgeError.protocolError = error else {
                return XCTFail("Expected protocolError, got \(error)")
            }
        }
    }

    func testCLIParsingForPointToAskOpsAndInvalidArgs() throws {
        XCTAssertEqual(
            try ComputerUseCLI.parse(arguments: ["point-to-ask", "--op", "open"]),
            .pointToAsk(op: .open, snapshotID: nil, elementIndex: nil, x: nil, y: nil, w: nil, h: nil, text: nil)
        )
        XCTAssertEqual(
            try ComputerUseCLI.parse(arguments: [
                "point-to-ask", "--op", "hover", "--snapshot-id", "snap-1", "--element-index", "7",
            ]),
            .pointToAsk(op: .hover, snapshotID: "snap-1", elementIndex: 7, x: nil, y: nil, w: nil, h: nil, text: nil)
        )
        XCTAssertEqual(
            try ComputerUseCLI.parse(arguments: [
                "point-to-ask", "--op", "select-region", "--x", "10", "--y", "20", "--w", "300", "--h", "200",
            ]),
            .pointToAsk(op: .selectRegion, snapshotID: nil, elementIndex: nil, x: 10, y: 20, w: 300, h: 200, text: nil)
        )
        XCTAssertEqual(
            try ComputerUseCLI.parse(arguments: [
                "point-to-ask", "--op", "select", "--snapshot-id", "snap-2",
            ]),
            .pointToAsk(op: .select, snapshotID: "snap-2", elementIndex: nil, x: nil, y: nil, w: nil, h: nil, text: nil)
        )
        XCTAssertEqual(
            try ComputerUseCLI.parse(arguments: [
                "point-to-ask", "--op", "submit", "--text", "What is this?",
            ]),
            .pointToAsk(op: .submit, snapshotID: nil, elementIndex: nil, x: nil, y: nil, w: nil, h: nil, text: "What is this?")
        )

        // Invalid args.
        XCTAssertThrowsError(try ComputerUseCLI.parse(arguments: ["point-to-ask", "--op", "bogus"]))
        XCTAssertThrowsError(try ComputerUseCLI.parse(arguments: ["point-to-ask", "--op", "hover"]))
        XCTAssertThrowsError(try ComputerUseCLI.parse(arguments: ["point-to-ask", "--op", "hover", "--element-index", "3"]))
        XCTAssertThrowsError(try ComputerUseCLI.parse(arguments: ["point-to-ask", "--op", "hover", "--x", "10"]))
        XCTAssertThrowsError(try ComputerUseCLI.parse(arguments: ["point-to-ask", "--op", "select_region", "--x", "10", "--y", "20", "--w", "0", "--h", "50"]))
        XCTAssertThrowsError(try ComputerUseCLI.parse(arguments: ["point-to-ask", "--op", "submit", "--text", "   "]))
    }

    func testPhysicalScreenGuardAndSnapshotCoordinateMapping() throws {
        // Physical-screen guard rejects virtual desktop mode and allows physical mode.
        XCTAssertNoThrow(try BackgroundModeRuntime.validatePointToAskMode(virtualDesktopActive: false))
        XCTAssertThrowsError(try BackgroundModeRuntime.validatePointToAskMode(virtualDesktopActive: true)) { error in
            XCTAssertTrue("\(error)".contains("virtual_desktop: false"))
        }

        // Retina 2x screenshot point -> global AX screen point (including negative secondary display origin).
        let windowFrame = CGRect(x: -1000, y: 120, width: 600, height: 400)
        let screenshotSize = CGSize(width: 1200, height: 800)
        let pt = ComputerUseAction.resolveScreenshotScreenPoint(
            screenshotSize: screenshotSize,
            windowFrame: windowFrame,
            x: 300,
            y: 200
        )
        XCTAssertEqual(pt.x, -850, accuracy: 0.01)
        XCTAssertEqual(pt.y, 220, accuracy: 0.01)

        let rect = ComputerUseAction.resolveScreenshotScreenRect(
            screenshotSize: screenshotSize,
            windowFrame: windowFrame,
            x: 200,
            y: 100,
            w: 400,
            h: 200
        )
        XCTAssertEqual(rect.origin.x, -900, accuracy: 0.01)
        XCTAssertEqual(rect.origin.y, 170, accuracy: 0.01)
        XCTAssertEqual(rect.width, 200, accuracy: 0.01)
        XCTAssertEqual(rect.height, 100, accuracy: 0.01)
    }

    @MainActor
    func testPointToAskActionRespectsInterruptionAndFormatsOutput() async throws {
        // Interruption (user takeover) blocks bridge call immediately.
        let calledBox = LockedFlag()
        do {
            _ = try await ComputerUseAction.pointToAsk(
                op: .open,
                interruption: { .pausedByUser("user took control") },
                moveCursor: nil,
                send: { _, _, _, _, _, _, _ in
                    calledBox.set(true)
                    return PointToAskBridgeResponse(ok: true)
                }
            )
            XCTFail("Expected interruption error")
        } catch {
            XCTAssertFalse(calledBox.get())
        }

        // Happy path passes coordinates, calls moveCursor callback, and formats state.
        var movedTo: CGPoint?
        let out = try await ComputerUseAction.pointToAsk(
            op: .hover,
            x: 420,
            y: 310,
            interruption: { nil },
            moveCursor: { movedTo = $0 },
            send: { op, x, y, _, _, _, expectedWindowId in
                XCTAssertEqual(op, "hover")
                XCTAssertEqual(x, 420)
                XCTAssertEqual(y, 310)
                XCTAssertNil(expectedWindowId)
                return PointToAskBridgeResponse(
                    ok: true,
                    state: PointToAskBridgeState(
                        active: true,
                        enabled: true,
                        mode: "picking",
                        appName: "Safari",
                        bundleId: "com.apple.Safari",
                        summary: "Search bar",
                        bounds: PointToAskBridgeBounds(x: 400, y: 300, w: 200, h: 32),
                        status: "ready",
                        messagesCount: 0,
                        found: true
                    )
                )
            }
        )
        XCTAssertEqual(movedTo, CGPoint(x: 420, y: 310))
        XCTAssertTrue(out.text.contains("Point to Ask (hover)"))
        XCTAssertTrue(out.text.contains("Safari (com.apple.Safari)"))
        XCTAssertTrue(out.text.contains("Search bar"))
    }

    @MainActor
    func testPointToAskRejectsTakeoverCycleDuringAsyncBridgeWait() async throws {
        SessionRegistry.shared.setRemoteUserHold(false)
        let startGeneration = SessionRegistry.shared.takeoverGeneration
        let interruption = ComputerUseAction.interruptionCheck(since: startGeneration)

        do {
            _ = try await ComputerUseAction.pointToAsk(
                op: .state,
                interruption: interruption,
                moveCursor: nil,
                send: { _, _, _, _, _, _, _ in
                    // Simulate user taking control and releasing while async socket I/O is in flight.
                    await MainActor.run {
                        SessionRegistry.shared.setRemoteUserHold(true)
                        SessionRegistry.shared.setRemoteUserHold(false)
                    }
                    return PointToAskBridgeResponse(
                        ok: true,
                        state: PointToAskBridgeState(active: true, enabled: true, mode: "picking", messagesCount: 0)
                    )
                }
            )
            XCTFail("Expected pausedByUser after takeoverGeneration changed during async bridge wait")
        } catch let error as ComputerUseError {
            if case .pausedByUser = error {
                // Expected.
            } else {
                XCTFail("Expected pausedByUser, got \(error)")
            }
        }
        SessionRegistry.shared.setRemoteUserHold(false)

        // Error path: takeover -> release -> bridgeSend throws socket error must still surface pausedByUser.
        let errStartGen = SessionRegistry.shared.takeoverGeneration
        let errInterruption = ComputerUseAction.interruptionCheck(since: errStartGen)
        do {
            _ = try await ComputerUseAction.pointToAsk(
                op: .state,
                interruption: errInterruption,
                moveCursor: nil,
                send: { _, _, _, _, _, _, _ in
                    await MainActor.run {
                        SessionRegistry.shared.setRemoteUserHold(true)
                        SessionRegistry.shared.setRemoteUserHold(false)
                    }
                    throw PointToAskBridgeError.socketError("broken pipe")
                }
            )
            XCTFail("Expected pausedByUser even when bridgeSend throws")
        } catch let error as ComputerUseError {
            if case .pausedByUser = error {
                // Expected.
            } else {
                XCTFail("Expected pausedByUser, got \(error)")
            }
        }
        SessionRegistry.shared.setRemoteUserHold(false)
    }

    func testBridgeClientSendAsyncForwardsExpectedWindowId() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("async.sock").path
        let pairingURL = dir.appendingPathComponent("async-bridge.json")
        let server = try TestPointToAskUnixServer(socketPath: socketPath) { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["expectedWindowId"] as? Int == 77
            else {
                return #"{"ok":false,"error":"missing_window_id"}"#
            }
            return #"{"ok":true,"state":{"active":true,"enabled":true,"mode":"picking","messagesCount":0}}"#
        }
        defer { server.stop() }

        try JSONEncoder().encode(
            PointToAskBridgePairingConfig(socketPath: socketPath, token: "tok", pid: getpid())
        ).write(to: pairingURL)

        let client = PointToAskBridgeClient(pairingURL: pairingURL, timeoutSeconds: 2.0)
        let response = try await client.sendAsync(op: "hover", x: 10, y: 20, expectedWindowId: 77)
        XCTAssertTrue(response.ok)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
