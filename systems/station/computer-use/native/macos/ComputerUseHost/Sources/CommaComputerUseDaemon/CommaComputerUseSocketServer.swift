import CUBackground
import CUShared
import CUStream
import Darwin
import Foundation

@available(macOS 14.0, *)
final class CommaComputerUseSocketServer {
    private var serverSocket: Int32 = -1
    private var isRunning = false
    private let socketPath: String
    private let authToken: String
    private let stopLock = NSLock()
    private let activeConnectionsLock = NSLock()
    private var activeConnections: Set<Int32> = []
    /// The file this server published at `socketPath`, while it is published. Guarded by `stopLock`.
    private var published: (device: dev_t, inode: ino_t)?
    private var ownershipTimer: DispatchSourceTimer?
    private let ownershipInterval: DispatchTimeInterval

    var freshPermission: (PermissionPane) -> Bool? = PermissionStatusProbe.fresh
    var onRequest: (@MainActor (CommaComputerUseRequest) async -> CommaComputerUseResponse)?
    /// Synchronous handler invoked directly on the socket queue for `user-hold`
    /// control messages so remote takeover can abort in-flight `@MainActor`
    /// action batches without waiting for MainActor drain.
    var onRemoteUserHold: ((Bool) -> Void)?
    var onShutdownRequested: (() -> Void)?
    /// The socket path no longer names this server's socket: another daemon took it, or it was removed. No connector
    /// can reach this process again. Called once, off the main thread.
    var onSocketLost: (() -> Void)?

    /// `ownershipInterval`: how often the path is checked (one `stat`), on a utility queue that a busy main thread
    /// does not delay.
    init(socketPath: String, authToken: String, ownershipInterval: DispatchTimeInterval = .seconds(2)) {
        self.socketPath = socketPath
        self.authToken = authToken
        self.ownershipInterval = ownershipInterval
    }

    func start() throws {
        unlink(socketPath)
        let directory = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        // A client connects once the socket path exists. Bind and listen on a
        // private name first, then rename it into place, so the path never
        // names a socket that refuses connections.
        let stagingPath = (directory as NSString).appendingPathComponent(".\(getpid())")
        unlink(stagingPath)
        serverSocket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverSocket >= 0 else {
            throw CommaSocketError("Failed to create socket")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = stagingPath.utf8CString
        guard socketPath.utf8CString.count <= 104, pathBytes.count <= 104 else {
            close(serverSocket)
            serverSocket = -1
            throw CommaSocketError("Socket path is too long")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            pathBytes.withUnsafeBufferPointer { buf in
                raw.copyMemory(from: buf.baseAddress!, byteCount: buf.count)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(serverSocket, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindResult == 0 else {
            let bindError = errno
            close(serverSocket)
            serverSocket = -1
            throw CommaSocketError("Failed to bind socket: \(String(cString: strerror(bindError)))")
        }
        guard chmod(stagingPath, S_IRUSR | S_IWUSR) == 0 else {
            let chmodError = errno
            close(serverSocket)
            serverSocket = -1
            unlink(stagingPath)
            throw CommaSocketError("Failed to chmod socket: \(String(cString: strerror(chmodError)))")
        }

        guard listen(serverSocket, 5) == 0 else {
            close(serverSocket)
            serverSocket = -1
            unlink(stagingPath)
            throw CommaSocketError("Failed to listen on socket")
        }
        // Read the identity from the private name: after the rename, the path can already name another daemon's socket.
        var info = stat()
        guard lstat(stagingPath, &info) == 0 else {
            let statError = errno
            close(serverSocket)
            serverSocket = -1
            unlink(stagingPath)
            throw CommaSocketError("Failed to stat socket: \(String(cString: strerror(statError)))")
        }
        guard rename(stagingPath, socketPath) == 0 else {
            let renameError = errno
            close(serverSocket)
            serverSocket = -1
            unlink(stagingPath)
            throw CommaSocketError("Failed to publish socket: \(String(cString: strerror(renameError)))")
        }

        stopLock.lock()
        published = (info.st_dev, info.st_ino)
        stopLock.unlock()

        isRunning = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
        watchOwnership()
    }

    /// A connector that cannot reach this daemon starts another one, which replaces the socket path. The replaced
    /// daemon must end: otherwise it stays as an orphan with its sessions, overlays and memory.
    private func watchOwnership() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + ownershipInterval, repeating: ownershipInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.checkOwnership() }
        stopLock.lock()
        ownershipTimer = timer
        stopLock.unlock()
        timer.resume()
    }

    /// Calls `onSocketLost` once when the socket path no longer names the socket this server published.
    func checkOwnership() {
        stopLock.lock()
        guard serverSocket >= 0, published != nil, !ownsSocketPath() else {
            stopLock.unlock()
            return
        }
        published = nil
        ownershipTimer?.cancel()
        ownershipTimer = nil
        stopLock.unlock()
        onSocketLost?()
    }

    /// Whether `socketPath` is still the file this server published. Caller holds `stopLock`.
    private func ownsSocketPath() -> Bool {
        guard let published else { return false }
        var info = stat()
        guard lstat(socketPath, &info) == 0 else { return false }
        return info.st_dev == published.device && info.st_ino == published.inode
    }

    func stop() {
        stopAcceptingConnections()
        let connections = snapshotActiveConnections()
        for connection in connections {
            shutdown(connection, SHUT_RDWR)
        }
    }

    private func acceptLoop() {
        while isRunning {
            var clientAddr = sockaddr_un()
            var clientAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientSocket = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(serverSocket, sockPtr, &clientAddrLen)
                }
            }

            guard clientSocket >= 0 else {
                if !isRunning { break }
                continue
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleConnection(clientSocket)
            }
        }
    }

    private func handleConnection(_ clientSocket: Int32) {
        registerConnection(clientSocket)
        defer {
            unregisterConnection(clientSocket)
            close(clientSocket)
        }

        var buffer = [UInt8](repeating: 0, count: 65536)
        var accumulated = Data()

        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(
            clientSocket,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        while true {
            let bytesRead = read(clientSocket, &buffer, buffer.count)
            if bytesRead <= 0 { break }
            accumulated.append(contentsOf: buffer[0..<bytesRead])

            if accumulated.contains(10) {
                break
            }
        }

        guard !accumulated.isEmpty else { return }
        let nl = accumulated.firstIndex(of: 10)
        let firstLineData = nl.map { Data(accumulated[..<$0]) } ?? accumulated
        let trailingData = nl.map { Data(accumulated[accumulated.index(after: $0)...]) } ?? Data()

        guard
            let requestString = String(data: firstLineData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            let requestData = requestString.data(using: .utf8)
        else {
            sendStreamMessage(.final(.failure("Invalid JSON request")), to: clientSocket)
            return
        }

        let request: CommaComputerUseRequest
        do {
            request = try CommaComputerUseRequest(data: requestData, authToken: authToken)
        } catch CommaSocketUnauthorizedError.unauthorized {
            if let raw = (try? JSONSerialization.jsonObject(with: requestData)) as? [String: Any], (raw["control"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "live.control" {
                let err = "{\"ok\":false,\"type\":\"error\",\"code\":\"permission_denied\",\"message\":\"Unauthorized live.control request\"}\n"
                _ = err.withCString { Darwin.write(clientSocket, $0, strlen($0)) }
            } else { sendStreamMessage(.final(.failure("Unauthorized computer_use request")), to: clientSocket) }
            return
        } catch {
            sendStreamMessage(.final(.failure("Invalid JSON request")), to: clientSocket)
            return
        }

        if let viewOptions = request.viewOptions {
            ScreenStreamConnection(socket: clientSocket).run(options: viewOptions) {
                self.beginProcessShutdown(excluding: clientSocket)
            }
            return
        }

        if let liveControlOptions = request.liveControlOptions {
            LiveControlConnection(socket: clientSocket).run(
                options: liveControlOptions, sessionId: request.sessionId, initialPending: trailingData,
                restart: { self.beginProcessShutdown(excluding: clientSocket) }
            )
            return
        }

        // Answer `hello` and `shutdown` on the connection queue once `authToken` matched: `computer-use.ts` gives both
        // a 2 s deadline, so a busy main thread must neither make a connector replace a live daemon nor block shutdown.
        if request.isHelloControl {
            sendStreamMessage(.final(.success(message: "comma-computer-use-daemon")), to: clientSocket)
            return
        }

        if request.isShutdownControl {
            sendStreamMessage(.final(.success()), to: clientSocket)
            beginProcessShutdown(excluding: clientSocket)
            return
        }

        if let held = request.userHoldValue {
            LiveControlTakeoverHub.shared.notifyUserHold(held)
            onRemoteUserHold?(held)
            sendStreamMessage(.final(.success()), to: clientSocket)
            return
        }

        let semaphore = DispatchSemaphore(value: 0)
        let resultStateQueue = DispatchQueue(label: "CommaComputerUse.SocketServer.ResultState")
        var response = CommaComputerUseResponse.failure("No handler")
        var handlerCompleted = false

        Task { @MainActor [weak self] in
            guard let self, let handler = self.onRequest else {
                resultStateQueue.sync {
                    response = .failure("No handler registered")
                    handlerCompleted = true
                }
                semaphore.signal()
                return
            }

            let handledResponse = await handler(request)
            resultStateQueue.sync {
                response = handledResponse
                handlerCompleted = true
            }
            semaphore.signal()
        }

        let deadline: DispatchTime? = request.isWaitAction ? nil : (.now() + 60)
        while true {
            if semaphore.wait(timeout: .now() + 0.25) == .success {
                break
            }

            if let deadline, DispatchTime.now() >= deadline {
                resultStateQueue.sync {
                    if !handlerCompleted {
                        response = .failure("Timed out waiting for command response")
                    }
                }
                break
            }
        }

        var reply = resultStateQueue.sync { response }
        // Probe off the main thread. Release the path before the station sees the restart.
        if reply.deniedPermission == .screenRecording, freshPermission(.screenRecording) == true {
            beginProcessShutdown(excluding: clientSocket)
            reply.error = "Screen Recording granted. Computer Use will restart. Call get_app_state to check the current state."
        }
        reply.deniedPermission = nil
        sendStreamMessage(.final(reply), to: clientSocket)
    }

    private func sendStreamMessage(_ message: CommaComputerUseStreamMessage, to clientSocket: Int32) {
        guard let json = message.toJSON() else { return }
        let data = Array((json + "\n").utf8)
        _ = write(clientSocket, data, data.count)
    }

    private func registerConnection(_ clientSocket: Int32) {
        activeConnectionsLock.lock()
        activeConnections.insert(clientSocket)
        activeConnectionsLock.unlock()
    }

    private func unregisterConnection(_ clientSocket: Int32) {
        activeConnectionsLock.lock()
        activeConnections.remove(clientSocket)
        activeConnectionsLock.unlock()
    }

    private func snapshotActiveConnections() -> [Int32] {
        activeConnectionsLock.lock()
        let snapshot = Array(activeConnections)
        activeConnectionsLock.unlock()
        return snapshot
    }

    private func beginProcessShutdown(excluding clientSocket: Int32) {
        stopAcceptingConnections()

        let connections = snapshotActiveConnections().filter { $0 != clientSocket }
        for connection in connections {
            sendStreamMessage(.final(.failure("Session ended by user")), to: connection)
            shutdown(connection, SHUT_RDWR)
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.onShutdownRequested?()
        }
    }

    private func stopAcceptingConnections() {
        stopLock.lock()
        defer { stopLock.unlock() }
        // Final process cleanup can follow the shutdown response. A replacement
        // may already own this path after the first stop releases it.
        guard serverSocket >= 0 else { return }
        isRunning = false
        ownershipTimer?.cancel()
        ownershipTimer = nil
        shutdown(serverSocket, SHUT_RDWR)
        close(serverSocket)
        serverSocket = -1
        // Only its own socket: a replacement daemon may own the path now.
        if ownsSocketPath() { unlink(socketPath) }
        published = nil
    }
}

struct CommaComputerUseRequest {
    enum Kind {
        case control(String)
        case action(CommaComputerUseAction)
    }

    let kind: Kind
    let display: Int?
    let thinking: String?
    let sessionId: String?
    /// Set for the `screen.view` control: the connection becomes a screen view (ScreenStreamConnection.swift).
    let viewOptions: [String: Any]?
    /// Set for the `live.control` control: persistent NDJSON frame/action channel (LiveControlConnection.swift).
    let liveControlOptions: [String: Any]?
    /// Set for the `user-hold` control: remote Control state toggled in Comma's screen panel.
    let userHoldValue: Bool?

    var isWaitAction: Bool {
        if case let .action(action) = kind {
            return action.name == "wait"
        }
        return false
    }

    var isHelloControl: Bool {
        if case let .control(control) = kind {
            return control.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "hello"
        }
        return false
    }

    var isShutdownControl: Bool {
        if case let .control(control) = kind {
            return control.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "shutdown"
        }
        return false
    }

    init(data: Data, authToken: String) throws {
        guard
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw CommaSocketError("Invalid JSON request")
        }

        guard object["auth_token"] as? String == authToken else {
            throw CommaSocketUnauthorizedError.unauthorized
        }

        display = CommaComputerUseAction.intValue(object["display"])
        thinking = (object["thinking"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSessionId = (object["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionId = (rawSessionId?.isEmpty == false) ? rawSessionId : nil

        let control = (object["control"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        viewOptions = control == "screen.view" ? (object["view"] as? [String: Any] ?? [:]) : nil
        liveControlOptions = control == "live.control" ? (object["options"] as? [String: Any] ?? object) : nil
        userHoldValue = control?.lowercased() == "user-hold" ? (object["held"] as? Bool ?? false) : nil

        if let control = object["control"] as? String,
           !control.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            kind = .control(control)
            return
        }

        guard
            let actionObject = object["action"] as? [String: Any],
            let first = actionObject.first
        else {
            throw CommaSocketError("Missing action")
        }
        let args = first.value as? [String: Any] ?? [:]
        kind = .action(CommaComputerUseAction(name: first.key, args: args))
    }
}

struct CommaComputerUseAction {
    let name: String
    let args: [String: Any]

    init(name: String, args: [String: Any]) {
        self.name = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "_")
        self.args = args
    }

    func requiredString(_ key: String) throws -> String {
        if let value = optionalString(key), !value.isEmpty {
            return value
        }
        throw CommaComputerUseRequestError("'\(key)' is required")
    }

    func optionalString(_ key: String) -> String? {
        guard let value = args[key] else { return nil }
        switch value {
        case let text as String:
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    func bool(_ key: String) -> Bool? {
        args[key] as? Bool
    }

    func string(_ key: String) -> String? {
        optionalString(key)
    }

    /// The string as sent, spaces and newlines kept: text to type or a
    /// field's value.
    func verbatimString(_ key: String) -> String? {
        args[key] as? String
    }

    func stringArray(_ key: String) -> [String] {
        guard let values = args[key] as? [Any] else { return [] }
        return values.compactMap { value in
            (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
    }

    static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let text as String:
            return Int(text)
        default:
            return nil
        }
    }
}

struct CommaComputerUsePermissionInfo: Codable {
    var accessibility: Bool
    var screenRecording: Bool
    /// Only `--permissions-status` says it, and only when true: the user allowed some apps, not full access.
    var chosenAppsOnly: Bool?
}

struct CommaComputerUseResponse: Codable {
    var deniedPermission: PermissionPane?
    var ok: Bool
    var error: String?
    var interrupted: Bool?
    var message: String?
    var text: String?
    var imageData: Data?
    var imageContentType: String?
    var imagePath: String?
    var imageWidth: Int?
    var imageHeight: Int?
    var permissions: CommaComputerUsePermissionInfo?
    var active: Bool?
    var state: String?
    var instructions: String?
    var coordinate: [Int]?
    var resumed: Bool?

    init(
        ok: Bool,
        error: String? = nil,
        interrupted: Bool? = nil,
        message: String? = nil,
        text: String? = nil,
        imageData: Data? = nil,
        imageContentType: String? = nil,
        imagePath: String? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        permissions: CommaComputerUsePermissionInfo? = nil,
        active: Bool? = nil,
        state: String? = nil,
        instructions: String? = nil,
        coordinate: [Int]? = nil,
        resumed: Bool? = nil
    ) {
        self.ok = ok
        self.error = error
        self.interrupted = interrupted
        self.message = message
        self.text = text
        self.imageData = imageData
        self.imageContentType = imageContentType
        self.imagePath = imagePath
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.permissions = permissions
        self.active = active
        self.state = state
        self.instructions = instructions
        self.coordinate = coordinate
        self.resumed = resumed
    }

    static func success(
        message: String? = nil,
        text: String? = nil,
        permissions: CommaComputerUsePermissionInfo? = nil
    ) -> CommaComputerUseResponse {
        CommaComputerUseResponse(
            ok: true,
            message: message,
            text: text,
            permissions: permissions
        )
    }

    static func failure(_ message: String) -> CommaComputerUseResponse {
        CommaComputerUseResponse(ok: false, error: message)
    }

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let jpegSignature: [UInt8] = [0xFF, 0xD8, 0xFF]

    private static func hasPNGSignature(_ data: Data) -> Bool {
        data.count >= pngSignature.count && data.prefix(pngSignature.count).elementsEqual(pngSignature)
    }

    private static func hasJPEGSignature(_ data: Data) -> Bool {
        data.count >= jpegSignature.count && data.prefix(jpegSignature.count).elementsEqual(jpegSignature)
    }

    private static func readValidatedSnapshotScreenshot(at path: String) -> (data: Data, contentType: String)? {
        guard ComputerUseSnapshotStore.isAllowedScreenshotPath(path),
              let data = FileManager.default.contents(atPath: path)
        else {
            return nil
        }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "png", hasPNGSignature(data) {
            return (data, "image/png")
        }
        if (ext == "jpg" || ext == "jpeg"), hasJPEGSignature(data) {
            return (data, "image/jpeg")
        }
        return nil
    }

    /// Converts a structured `DaemonResponse` into a socket response without
    /// scraping untrusted `Screenshot:` lines from accessibility text.
    static func fromDaemonResponse(_ response: DaemonResponse) -> CommaComputerUseResponse {
        guard response.ok else {
            var failure = Self.failure(response.error ?? response.text ?? "computer_use failed")
            failure.deniedPermission = response.deniedPermission
            return failure
        }
        guard let text = response.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .success()
        }
        if let image = imageResponse(from: text) {
            return image
        }
        if let path = response.screenshotPath,
           let screenshot = readValidatedSnapshotScreenshot(at: path)
        {
            let screenshotLine = "Screenshot: \(path)"
            let kept = text
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0 != screenshotLine }
            return CommaComputerUseResponse(
                ok: true,
                text: kept.joined(separator: "\n"),
                imageData: screenshot.data,
                imageContentType: screenshot.contentType,
                imageWidth: response.screenshotWidth,
                imageHeight: response.screenshotHeight
            )
        }
        return .success(text: text)
    }

    static func fromDaemonText(_ text: String?) -> CommaComputerUseResponse {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .success()
        }
        if let image = imageResponse(from: text) {
            return image
        }
        if let state = backgroundStateResponse(from: text) {
            return state
        }
        return .success(text: text)
    }

    /// Legacy text-only fallback retained for direct callers; strictly enforces
    /// snapshot directory containment and PNG/JPEG signature verification.
    static func backgroundStateResponse(from text: String) -> CommaComputerUseResponse? {
        guard text.hasPrefix("Computer Use state (") else { return nil }
        var path: String?
        var width: Int?
        var height: Int?
        var kept: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("Screenshot: ") {
                path = String(line.dropFirst("Screenshot: ".count))
                continue
            }
            if line.hasPrefix("ScreenshotSize: ") {
                let size = line.dropFirst("ScreenshotSize: ".count).split(separator: "x")
                if size.count == 2 {
                    width = Int(size[0])
                    height = Int(size[1])
                }
            }
            kept.append(line)
        }
        guard let path, let screenshot = readValidatedSnapshotScreenshot(at: path) else {
            return nil
        }
        return CommaComputerUseResponse(
            ok: true,
            text: kept.joined(separator: "\n"),
            imageData: screenshot.data,
            imageContentType: screenshot.contentType,
            imageWidth: width,
            imageHeight: height
        )
    }

    private static func imageResponse(from text: String) -> CommaComputerUseResponse? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            trimmed.hasPrefix("{"),
            let data = trimmed.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let dataURL = object["image_data_url"] as? String
        else {
            return nil
        }

        let parsed = parseDataURL(dataURL)
        guard let imageData = parsed.data else { return nil }

        return CommaComputerUseResponse(
            ok: true,
            message: object["message"] as? String,
            imageData: imageData,
            imageContentType: parsed.contentType,
            imagePath: object["path"] as? String,
            imageWidth: CommaComputerUseAction.intValue(object["image_width"]),
            imageHeight: CommaComputerUseAction.intValue(object["image_height"])
        )
    }

    private static func parseDataURL(_ value: String) -> (contentType: String?, data: Data?) {
        guard let comma = value.firstIndex(of: ",") else {
            return (nil, nil)
        }
        let header = String(value[..<comma])
        let payload = String(value[value.index(after: comma)...])
        let contentType = header
            .replacingOccurrences(of: "data:", with: "")
            .replacingOccurrences(of: ";base64", with: "")
        return (contentType.isEmpty ? nil : contentType, Data(base64Encoded: payload))
    }
}

private struct CommaComputerUseStreamMessage: Codable {
    var kind: String
    var message: String?
    var response: CommaComputerUseResponse?

    static func final(_ response: CommaComputerUseResponse) -> CommaComputerUseStreamMessage {
        CommaComputerUseStreamMessage(kind: "final", response: response)
    }

    func toJSON() -> String? {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

private enum CommaSocketUnauthorizedError: Error {
    case unauthorized
}

struct CommaComputerUseRequestError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

private struct CommaSocketError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
