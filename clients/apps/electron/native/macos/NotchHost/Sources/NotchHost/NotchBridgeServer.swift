import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

enum NotchBridgeWire {
    static let protocolVersion = 1
    static let jsonTag: UInt8 = 0x01
    static let jpegFrameTag: UInt8 = 0x02
    static let maxControlPayloadBytes = 64 * 1024
    static let maxFramePayloadBytes = 512 * 1024
    static let maxDecodedFrameDimension = 1024
    static let authTimeoutSeconds: TimeInterval = 2.0
    static let bridgeAvailableNotification = Notification.Name("surf.comma.notch.bridgeAvailable")
}

enum NotchBridgeVisibilityMode: String, Codable, Equatable, Sendable {
    case hidden
    case compact
    case expanded
}

enum NotchBridgeActionKind: String, Codable, Equatable, Sendable {
    case checkComputer
    case pause
    case resume
    case stop
}

struct NotchBridgeComputerUseState: Codable, Equatable, Sendable {
    var sessionId: String
    var active: Bool
    var taskTitle: String?
    var activeAppName: String?
    var statusLine: String?
    /// `"running"`, `"localPaused"`, `"remoteHeld"`, or `"resumedWaiting"`.
    var pauseState: String
    var isShowingActiveSpinner: Bool
    var isStopping: Bool
    var canCheckComputer: Bool
    var canPause: Bool
    var canResume: Bool
    var canStop: Bool
    var playEntrance: Bool
    var virtualDisplayId: UInt32?

    var headline: String {
        if let title = Self.nonEmpty(taskTitle) { return title }
        if let app = Self.nonEmpty(activeAppName) { return app }
        return "Comma Computer Use"
    }

    var resolvedStatusLine: String {
        Self.nonEmpty(statusLine) ?? "Working on virtual desktop"
    }

    var isPaused: Bool {
        pauseState == "localPaused" || pauseState == "remoteHeld"
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}

struct NotchBridgeClientEnvelope: Decodable, Sendable {
    var type: String
    var protocolVersion: Int?
    var clientNonce: String?
    var clientProof: String?
    var state: NotchBridgeComputerUseState?
}

struct NotchBridgeServerEnvelope: Encodable, Sendable {
    var type: String
    var protocolVersion: Int? = nil
    var hostPid: Int32? = nil
    var serverNonce: String? = nil
    var serverProof: String? = nil
    var sessionId: String? = nil
    var action: String? = nil
    var mode: String? = nil
}

/// Local authenticated Unix-domain socket server hosted by `NotchHost`.
///
/// Accepts one active `CommaComputerUseDaemon` publisher at a time for the
/// paired runtime, verifies same-UID peer credentials plus a per-launch pairing
/// token before acknowledging (`hello`), decodes JPEG preview thumbnails off the
/// main actor with single-slot backpressure, and fences every callback by
/// monotonic connection generation so stale EOFs or delayed decodes never affect
/// a newer connection.
final class NotchBridgeServer: @unchecked Sendable {
    let socketPath: String
    private let expectedToken: String
    private let postAvailabilityNotification: Bool

    private let stateLock = NSLock()
    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var publishedIdentity: (dev: dev_t, ino: ino_t)?
    private var stopped = false

    private var activeGeneration: UInt64 = 0
    private var activeClientFD: Int32 = -1
    private var activeSessionId: String?
    private var activeVisibility: NotchBridgeVisibilityMode = .hidden

    private let ioQueue = DispatchQueue(label: "surf.comma.notch-host.bridge-io", qos: .utility)
    private let writeQueue = DispatchQueue(label: "surf.comma.notch-host.bridge-write", qos: .utility)
    private let decodeQueue = DispatchQueue(label: "surf.comma.notch-host.bridge-decode", qos: .utility)

    // Latest-frame-wins single pending slot for off-main JPEG decoding.
    private let decodeLock = NSLock()
    private var isDecoding = false
    private var pendingDecode: (generation: UInt64, data: Data)?

    var onClientAuthenticated: (@Sendable (UInt64) -> Void)?
    var onStateUpdate: (@MainActor (NotchBridgeComputerUseState, UInt64) -> Void)?
    var onFrameDecoded: (@Sendable (CGImage, UInt64) -> Void)?
    var onClientDisconnected: (@MainActor (UInt64) -> Void)?

    init(
        socketPath: String,
        expectedToken: String,
        initialGeneration: UInt64 = 0,
        postAvailabilityNotification: Bool = true
    ) {
        self.socketPath = socketPath
        self.expectedToken = expectedToken
        self.activeGeneration = initialGeneration
        self.postAvailabilityNotification = postAvailabilityNotification
    }

    var currentGeneration: UInt64 {
        stateLock.withLock { activeGeneration }
    }

    deinit {
        stop()
    }

    func start() throws {
        guard !expectedToken.isEmpty else {
            throw NSError(
                domain: "NotchBridgeServer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Bridge auth token must not be empty."]
            )
        }

        let directory = (socketPath as NSString).deletingLastPathComponent
        try ensurePrivateDirectory(atPath: directory)

        let stagingPath = (directory as NSString).appendingPathComponent(".\(getpid())")
        unlink(stagingPath)

        guard socketPath.utf8CString.count <= 104, stagingPath.utf8CString.count <= 104 else {
            throw NSError(
                domain: "NotchBridgeServer",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Bridge socket path exceeds 104-byte Unix socket limit."]
            )
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(
                domain: "NotchBridgeServer",
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "socket() failed: \(String(cString: strerror(errno)))"]
            )
        }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let stagingBytes = stagingPath.utf8CString
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            stagingBytes.withUnsafeBufferPointer { buf in
                raw.copyMemory(from: buf.baseAddress!, byteCount: buf.count)
            }
        }

        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
        guard bindOK else {
            let err = errno
            Darwin.close(fd)
            throw NSError(
                domain: "NotchBridgeServer",
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "bind() failed: \(String(cString: strerror(err)))"]
            )
        }

        guard chmod(stagingPath, S_IRUSR | S_IWUSR) == 0,
              Darwin.listen(fd, 8) == 0
        else {
            let err = errno
            Darwin.close(fd)
            unlink(stagingPath)
            throw NSError(
                domain: "NotchBridgeServer",
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "listen/chmod failed: \(String(cString: strerror(err)))"]
            )
        }

        var info = stat()
        guard lstat(stagingPath, &info) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(stagingPath)
            throw NSError(
                domain: "NotchBridgeServer",
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "lstat() failed: \(String(cString: strerror(err)))"]
            )
        }

        guard rename(stagingPath, socketPath) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(stagingPath)
            throw NSError(
                domain: "NotchBridgeServer",
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "rename() failed: \(String(cString: strerror(err)))"]
            )
        }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        stateLock.withLock {
            serverFD = fd
            publishedIdentity = (dev: info.st_dev, ino: info.st_ino)
            acceptSource = source
            stopped = false
        }
        source.resume()

        if postAvailabilityNotification {
            DistributedNotificationCenter.default().postNotificationName(
                NotchBridgeWire.bridgeAvailableNotification,
                object: socketPath,
                userInfo: nil,
                deliverImmediately: true
            )
        }
    }

    func stop() {
        let (source, clientFD, identity) = stateLock.withLock { () -> (DispatchSourceRead?, Int32, (dev: dev_t, ino: ino_t)?) in
            stopped = true
            let s = acceptSource
            acceptSource = nil
            serverFD = -1
            let cfd = activeClientFD
            activeClientFD = -1
            activeSessionId = nil
            activeGeneration &+= 1
            let id = publishedIdentity
            publishedIdentity = nil
            return (s, cfd, id)
        }

        decodeLock.withLock {
            pendingDecode = nil
        }

        // Only wake the reader loop via shutdown(); serveClient(fd:) is the sole
        // owner of close(clientFD) so the descriptor can never be double-closed.
        if clientFD >= 0 {
            Darwin.shutdown(clientFD, SHUT_RDWR)
        }
        source?.cancel()

        // Only unlink if the path still points to our own published socket inode.
        if let identity {
            var current = stat()
            if lstat(socketPath, &current) == 0,
               current.st_dev == identity.dev,
               current.st_ino == identity.ino
            {
                unlink(socketPath)
            }
        }
    }

    func sendVisibility(_ mode: NotchBridgeVisibilityMode) {
        let (fd, generation): (Int32, UInt64) = stateLock.withLock {
            activeVisibility = mode
            return (activeClientFD, activeGeneration)
        }
        guard fd >= 0 else { return }
        let message = NotchBridgeServerEnvelope(type: "visibility", mode: mode.rawValue)
        enqueueControlMessage(message, to: fd, generation: generation)
    }

    func sendAction(_ action: NotchBridgeActionKind, sessionId: String) {
        let (fd, generation, currentSession): (Int32, UInt64, String?) = stateLock.withLock {
            (activeClientFD, activeGeneration, activeSessionId)
        }
        guard fd >= 0, currentSession == sessionId else { return }
        let message = NotchBridgeServerEnvelope(
            type: "action",
            sessionId: sessionId,
            action: action.rawValue
        )
        enqueueControlMessage(message, to: fd, generation: generation)
    }

    private func acceptPendingConnections() {
        while true {
            let listenFD = stateLock.withLock { serverFD }
            guard listenFD >= 0 else { return }

            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EWOULDBLOCK || errno == EAGAIN {
                    return
                }
                return
            }

            // On Darwin, accept() inherits O_NONBLOCK from the listening socket;
            // clear it so per-connection blocking reads respect SO_RCVTIMEO cleanly.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0, (clientFlags & O_NONBLOCK) != 0 {
                _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }

            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var euid: uid_t = 0
            var egid: gid_t = 0
            guard getpeereid(clientFD, &euid, &egid) == 0, euid == getuid() else {
                Darwin.close(clientFD)
                continue
            }

            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.serveClient(fd: clientFD)
            }
        }
    }

    private func serveClient(fd: Int32) {
        // Bound the initial auth read so an unauthenticated peer cannot tie up a worker.
        setReadTimeout(fd: fd, seconds: NotchBridgeWire.authTimeoutSeconds)

        // Step 1: Receive client auth init (clientNonce only; pairing token never crosses the wire).
        guard let (tag, payload) = readFrame(fd: fd),
              tag == NotchBridgeWire.jsonTag,
              let auth = try? JSONDecoder().decode(NotchBridgeClientEnvelope.self, from: payload),
              auth.type == "auth",
              let clientNonce = auth.clientNonce,
              !clientNonce.isEmpty
        else {
            Darwin.close(fd)
            return
        }

        // Step 2: Prove out-of-band knowledge of expectedToken via serverProof bound to both nonces.
        let serverNonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let challenge = NotchBridgeServerEnvelope(
            type: "challenge",
            protocolVersion: NotchBridgeWire.protocolVersion,
            hostPid: getpid(),
            serverNonce: serverNonce,
            serverProof: Self.computeServerProof(
                token: expectedToken,
                clientNonce: clientNonce,
                serverNonce: serverNonce
            )
        )
        guard let challengeData = try? JSONEncoder().encode(challenge),
              Self.writeFrame(fd: fd, tag: NotchBridgeWire.jsonTag, payload: challengeData)
        else {
            Darwin.close(fd)
            return
        }

        // Step 3: Verify client's matching proof before admitting the connection.
        let expectedClientProof = Self.computeClientProof(
            token: expectedToken,
            clientNonce: clientNonce,
            serverNonce: serverNonce
        )
        guard let (verifyTag, verifyPayload) = readFrame(fd: fd),
              verifyTag == NotchBridgeWire.jsonTag,
              let verify = try? JSONDecoder().decode(NotchBridgeClientEnvelope.self, from: verifyPayload),
              verify.type == "verify",
              let clientProof = verify.clientProof,
              Self.constantTimeEqual(clientProof, expectedClientProof)
        else {
            Darwin.close(fd)
            return
        }

        // Clear read timeout after mutual authentication; the connection stays idle-open until EOF.
        setReadTimeout(fd: fd, seconds: 0)

        let (generation, previousFD, visibility, isStopped): (UInt64, Int32, NotchBridgeVisibilityMode, Bool) = stateLock.withLock {
            if stopped {
                return (0, -1, .hidden, true)
            }
            activeGeneration &+= 1
            let gen = activeGeneration
            let prev = activeClientFD
            activeClientFD = fd
            activeSessionId = nil
            return (gen, prev, activeVisibility, false)
        }

        guard !isStopped else {
            Darwin.close(fd)
            return
        }

        if previousFD >= 0 {
            Darwin.shutdown(previousFD, SHUT_RDWR)
        }

        // Advance downstream generation fencing synchronously before hello/frames can arrive.
        onClientAuthenticated?(generation)

        let hello = NotchBridgeServerEnvelope(
            type: "hello",
            protocolVersion: NotchBridgeWire.protocolVersion,
            hostPid: getpid()
        )
        enqueueControlMessage(hello, to: fd, generation: generation)
        let visMsg = NotchBridgeServerEnvelope(type: "visibility", mode: visibility.rawValue)
        enqueueControlMessage(visMsg, to: fd, generation: generation)

        while let (frameTag, framePayload) = readFrame(fd: fd) {
            let stillActive = stateLock.withLock { activeGeneration == generation && !stopped }
            guard stillActive else { break }

            switch frameTag {
            case NotchBridgeWire.jsonTag:
                guard let envelope = try? JSONDecoder().decode(NotchBridgeClientEnvelope.self, from: framePayload) else {
                    continue
                }
                if envelope.type == "state", let state = envelope.state {
                    stateLock.withLock {
                        if activeGeneration == generation {
                            activeSessionId = state.active ? state.sessionId : nil
                        }
                    }
                    let callback = onStateUpdate
                    Task { @MainActor in
                        callback?(state, generation)
                    }
                }
            case NotchBridgeWire.jpegFrameTag:
                enqueueDecode(data: framePayload, generation: generation)
            default:
                break
            }
        }

        let wasActive = stateLock.withLock { () -> Bool in
            if activeGeneration == generation {
                activeClientFD = -1
                activeSessionId = nil
                return true
            }
            return false
        }
        // Unblock any in-flight write on `writeQueue` and wait for it to finish
        // before closing `fd`, preventing a concurrent write-after-close on a reused fd.
        Darwin.shutdown(fd, SHUT_RDWR)
        writeQueue.sync {}
        Darwin.close(fd)

        if wasActive {
            decodeLock.withLock {
                if pendingDecode?.generation == generation {
                    pendingDecode = nil
                }
            }
            let callback = onClientDisconnected
            Task { @MainActor in
                callback?(generation)
            }
        }
    }

    private func enqueueControlMessage(
        _ message: NotchBridgeServerEnvelope,
        to fd: Int32,
        generation: UInt64
    ) {
        guard let jsonData = try? JSONEncoder().encode(message) else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            let stillCurrent = self.stateLock.withLock {
                self.activeGeneration == generation && self.activeClientFD == fd && !self.stopped
            }
            guard stillCurrent else { return }
            if !Self.writeFrame(fd: fd, tag: NotchBridgeWire.jsonTag, payload: jsonData) {
                Darwin.shutdown(fd, SHUT_RDWR)
            }
        }
    }

    private func enqueueDecode(data: Data, generation: UInt64) {
        let shouldStart = decodeLock.withLock { () -> Bool in
            pendingDecode = (generation: generation, data: data)
            if isDecoding {
                return false
            }
            isDecoding = true
            return true
        }
        guard shouldStart else { return }

        decodeQueue.async { [weak self] in
            self?.drainDecodeLoop()
        }
    }

    private func drainDecodeLoop() {
        while true {
            let next: (generation: UInt64, data: Data)? = decodeLock.withLock {
                if let item = pendingDecode {
                    pendingDecode = nil
                    return item
                }
                isDecoding = false
                return nil
            }
            guard let next else { return }

            let stillCurrent = stateLock.withLock {
                activeGeneration == next.generation && !stopped
            }
            guard stillCurrent else { continue }

            guard let image = Self.decodeBoundedJPEG(next.data) else { continue }

            let stillCurrentAfterDecode = stateLock.withLock {
                activeGeneration == next.generation && !stopped
            }
            guard stillCurrentAfterDecode else { continue }

            onFrameDecoded?(image, next.generation)
        }
    }

    static func decodeBoundedJPEG(_ data: Data) -> CGImage? {
        guard !data.isEmpty, data.count <= NotchBridgeWire.maxFramePayloadBytes else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            guard width > 0, height > 0,
                  width <= NotchBridgeWire.maxDecodedFrameDimension,
                  height <= NotchBridgeWire.maxDecodedFrameDimension
            else {
                return nil
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldAllowFloat: false,
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    private func ensurePrivateDirectory(atPath directory: String) throws {
        var info = stat()
        if lstat(directory, &info) == 0 {
            let isDir = (info.st_mode & S_IFMT) == S_IFDIR
            guard isDir, info.st_uid == getuid() else {
                throw NSError(
                    domain: "NotchBridgeServer",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Bridge socket directory is not a user-owned directory."]
                )
            }
            _ = chmod(directory, 0o700)
            return
        }
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(directory, 0o700)
    }

    private func setReadTimeout(fd: Int32, seconds: TimeInterval) {
        var tv = timeval()
        if seconds > 0 {
            tv.tv_sec = Int(seconds)
            tv.tv_usec = Int32((seconds - floor(seconds)) * 1_000_000)
        }
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func readFrame(fd: Int32) -> (UInt8, Data)? {
        var header = [UInt8](repeating: 0, count: 5)
        guard Self.readExact(fd: fd, into: &header, count: 5) else { return nil }
        let payloadLen = (UInt32(header[0]) << 24)
            | (UInt32(header[1]) << 16)
            | (UInt32(header[2]) << 8)
            | UInt32(header[3])
        let tag = header[4]
        let limit: Int = (tag == NotchBridgeWire.jpegFrameTag)
            ? NotchBridgeWire.maxFramePayloadBytes
            : NotchBridgeWire.maxControlPayloadBytes
        guard Int(payloadLen) <= limit else { return nil }

        var payload = Data(count: Int(payloadLen))
        if payloadLen > 0 {
            let ok = payload.withUnsafeMutableBytes { rawBuf -> Bool in
                guard let base = rawBuf.baseAddress else { return false }
                return Self.readExactRaw(fd: fd, buffer: base, count: Int(payloadLen))
            }
            guard ok else { return nil }
        }
        return (tag, payload)
    }

    static func writeFrame(fd: Int32, tag: UInt8, payload: Data) -> Bool {
        var header = [UInt8](repeating: 0, count: 5)
        let length = UInt32(payload.count)
        header[0] = UInt8((length >> 24) & 0xFF)
        header[1] = UInt8((length >> 16) & 0xFF)
        header[2] = UInt8((length >> 8) & 0xFF)
        header[3] = UInt8(length & 0xFF)
        header[4] = tag

        let headerOK = header.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            return writeExactRaw(fd: fd, buffer: base, count: 5)
        }
        guard headerOK else { return false }
        if payload.isEmpty { return true }
        return payload.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            return writeExactRaw(fd: fd, buffer: base, count: payload.count)
        }
    }

    private static func readExact(fd: Int32, into bytes: inout [UInt8], count: Int) -> Bool {
        bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            return readExactRaw(fd: fd, buffer: base, count: count)
        }
    }

    private static func readExactRaw(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, buffer.advanced(by: offset), count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func writeExactRaw(fd: Int32, buffer: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, buffer.advanced(by: offset), count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    static func computeServerProof(token: String, clientNonce: String, serverNonce: String) -> String {
        let input = Data("comma-notch-server-v1:\(token):\(clientNonce):\(serverNonce)".utf8)
        let digest = SHA256.hash(data: input)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func computeClientProof(token: String, clientNonce: String, serverNonce: String) -> String {
        let input = Data("comma-notch-client-v1:\(token):\(clientNonce):\(serverNonce)".utf8)
        let digest = SHA256.hash(data: input)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0 ..< a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}
