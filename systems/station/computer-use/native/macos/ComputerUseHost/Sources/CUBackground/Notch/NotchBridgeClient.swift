import CoreGraphics
import CoreImage
import CryptoKit
import CUShared
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pairing file written by Comma Electron (`<runtimeDirectory>/notch-bridge.json`)
/// with mode `0600` to pair a specific Comma runtime with its own `NotchHost`.
public struct NotchBridgePairingConfig: Codable, Equatable, Sendable {
    public var socketPath: String
    public var token: String

    public init(socketPath: String, token: String) {
        self.socketPath = socketPath
        self.token = token
    }

    public static var defaultURL: URL {
        DaemonPaths.runtimeDirectory.appendingPathComponent("notch-bridge.json", isDirectory: false)
    }

    /// Loads the pairing file only when it is a regular (non-symlink) file owned by `getuid()`.
    public static func load(from url: URL = defaultURL) -> NotchBridgePairingConfig? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { return nil }
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(NotchBridgePairingConfig.self, from: data),
              !config.socketPath.isEmpty,
              !config.token.isEmpty
        else {
            return nil
        }
        return config
    }
}

public enum NotchBridgeVisibilityMode: String, Codable, Equatable, Sendable {
    case hidden
    case compact
    case expanded
}

public enum NotchBridgeActionKind: String, Codable, Equatable, Sendable {
    case checkComputer
    case pause
    case resume
    case stop
}

public struct NotchBridgeComputerUseState: Codable, Equatable, Sendable {
    public var sessionId: String
    public var active: Bool
    public var taskTitle: String?
    public var activeAppName: String?
    public var statusLine: String?
    public var pauseState: String
    public var isShowingActiveSpinner: Bool
    public var isStopping: Bool
    public var canCheckComputer: Bool
    public var canPause: Bool
    public var canResume: Bool
    public var canStop: Bool
    public var playEntrance: Bool
    public var virtualDisplayId: UInt32?

    public init(
        sessionId: String,
        active: Bool,
        taskTitle: String? = nil,
        activeAppName: String? = nil,
        statusLine: String? = nil,
        pauseState: String = "running",
        isShowingActiveSpinner: Bool = true,
        isStopping: Bool = false,
        canCheckComputer: Bool = true,
        canPause: Bool = false,
        canResume: Bool = false,
        canStop: Bool = true,
        playEntrance: Bool = true,
        virtualDisplayId: UInt32? = nil
    ) {
        self.sessionId = sessionId
        self.active = active
        self.taskTitle = taskTitle
        self.activeAppName = activeAppName
        self.statusLine = statusLine
        self.pauseState = pauseState
        self.isShowingActiveSpinner = isShowingActiveSpinner
        self.isStopping = isStopping
        self.canCheckComputer = canCheckComputer
        self.canPause = canPause
        self.canResume = canResume
        self.canStop = canStop
        self.playEntrance = playEntrance
        self.virtualDisplayId = virtualDisplayId
    }
}

private enum NotchBridgeClientWire {
    static let protocolVersion = 1
    static let jsonTag: UInt8 = 0x01
    static let jpegFrameTag: UInt8 = 0x02
    static let maxControlPayloadBytes = 64 * 1024
    static let maxFramePayloadBytes = 512 * 1024
    static let bridgeAvailableNotification = Notification.Name("surf.comma.notch.bridgeAvailable")

    static let compactTargetSize = CGSize(width: 112, height: 72)
    static let expandedTargetSize = CGSize(width: 448, height: 280)
    static let compactMinFrameInterval: TimeInterval = 1.0 / 8.0
    static let expandedMinFrameInterval: TimeInterval = 1.0 / 20.0
    static let compactJPEGQuality: CGFloat = 0.72
    static let expandedJPEGQuality: CGFloat = 0.78
}

private struct BridgeClientEnvelope: Encodable, Sendable {
    var type: String
    var protocolVersion: Int? = nil
    var clientNonce: String? = nil
    var clientProof: String? = nil
    var state: NotchBridgeComputerUseState? = nil
}

private struct BridgeServerEnvelope: Decodable, Sendable {
    var type: String
    var protocolVersion: Int?
    var hostPid: Int32?
    var serverNonce: String?
    var serverProof: String?
    var sessionId: String?
    var action: String?
    var mode: String?
}

/// Authenticated Unix-domain socket client that bridges live Computer Use
/// session state and rate-limited thumbnail frames into Comma's unified
/// `NotchHost`, with immediate fallback whenever `NotchHost` is absent or exits.
@available(macOS 14.0, *)
public final class NotchBridgeClient: @unchecked Sendable {
    private let pairingURL: URL
    private let observeAvailabilityNotification: Bool

    private let lock = NSLock()
    private var started = false
    private var connected = false
    private var connectionGeneration: UInt64 = 0
    private var socketFD: Int32 = -1
    private var currentState: NotchBridgeComputerUseState?
    private var hasDeliveredInitialEntrance = false
    private var visibilityMode: NotchBridgeVisibilityMode = .compact
    private var availabilityObserver: NSObjectProtocol?

    // Control-first outbound writer state (control messages always drain ahead of frames;
    // at most one pending frame slot so slow readers never queue stale frames).
    private let writeLock = NSLock()
    private var isWriting = false
    private var pendingControlPayloads: [Data] = []
    private var pendingFramePayload: Data?
    private static let writeQueueKey = DispatchSpecificKey<UInt8>()
    private let writeQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "surf.comma.cu-notch-bridge.write", qos: .utility)
        queue.setSpecific(key: NotchBridgeClient.writeQueueKey, value: 1)
        return queue
    }()

    // Single-slot off-main thumbnail encoder so SCStream's interactive sample queue
    // never blocks on scaling or JPEG encoding. Also retains the most recent source
    // frame so visibility transitions (hidden -> compact/expanded, compact -> expanded)
    // immediately render a crisp frame even when the virtual desktop is static.
    private let encodeLock = NSLock()
    private var isEncoding = false
    private var pendingSurface: IOSurfaceRef?
    private var pendingCGImage: CGImage?
    private var lastSourceSurface: IOSurfaceRef?
    private var lastSourceCGImage: CGImage?
    private var lastEncodeTimestamp: TimeInterval = 0
    private let encodeQueue = DispatchQueue(label: "surf.comma.cu-notch-bridge.encode", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let connectQueue = DispatchQueue(label: "surf.comma.cu-notch-bridge.connect", qos: .utility)

    public var onConnected: (@MainActor () -> Void)?
    public var onDisconnected: (@MainActor () -> Void)?
    public var onAction: (@MainActor (NotchBridgeActionKind) -> Void)?

    public init(
        pairingURL: URL = NotchBridgePairingConfig.defaultURL,
        observeAvailabilityNotification: Bool = true
    ) {
        self.pairingURL = pairingURL
        self.observeAvailabilityNotification = observeAvailabilityNotification
    }

    deinit {
        stop(sendInactive: false)
    }

    public var isConnected: Bool {
        lock.withLock { connected }
    }

    /// Starts observing `NotchHost` availability and attempts an immediate bounded
    /// connection so the standalone panel never flashes when `NotchHost` is already up.
    /// Returns `true` if connected and acknowledged before returning.
    @discardableResult
    public func start(
        initialState: NotchBridgeComputerUseState,
        handshakeTimeout: TimeInterval = 0.15
    ) -> Bool {
        lock.withLock {
            started = true
            currentState = initialState
            hasDeliveredInitialEntrance = false
        }

        // Subscribe BEFORE probing so a NotchHost launching concurrently cannot be missed.
        if observeAvailabilityNotification {
            installAvailabilityObserver()
        }

        return attemptConnectSync(handshakeTimeout: handshakeTimeout)
    }

    public func updateState(_ state: NotchBridgeComputerUseState) {
        let shouldSend: Bool = lock.withLock {
            currentState = state
            return connected
        }
        guard shouldSend else { return }
        enqueueStateMessage(state)
    }

    /// Submits a live `IOSurfaceRef` from `VirtualDesktopStream`'s sample queue.
    /// Non-blocking: stores only the latest surface and schedules off-main encoding.
    public func submitSurface(_ surface: IOSurfaceRef) {
        let canEncode = lock.withLock { connected && visibilityMode != .hidden }
        let shouldSchedule = encodeLock.withLock { () -> Bool in
            lastSourceSurface = surface
            lastSourceCGImage = nil
            guard canEncode else { return false }
            pendingSurface = surface
            pendingCGImage = nil
            if isEncoding { return false }
            isEncoding = true
            return true
        }
        guard shouldSchedule else { return }

        encodeQueue.async { [weak self] in
            self?.drainEncodeLoop()
        }
    }

    /// Submits a `CGImage` preview frame (used by tests and static fallback previews).
    public func submitCGImage(_ image: CGImage) {
        let canEncode = lock.withLock { connected && visibilityMode != .hidden }
        let shouldSchedule = encodeLock.withLock { () -> Bool in
            lastSourceCGImage = image
            lastSourceSurface = nil
            guard canEncode else { return false }
            pendingCGImage = image
            pendingSurface = nil
            if isEncoding { return false }
            isEncoding = true
            return true
        }
        guard shouldSchedule else { return }

        encodeQueue.async { [weak self] in
            self?.drainEncodeLoop()
        }
    }

    /// Re-encodes the most recent cached surface/image immediately (used on
    /// visibility upgrades so a static desktop never stays black or low-res).
    private func reencodeLatestFrameIfAvailable() {
        let canEncode = lock.withLock { connected && visibilityMode != .hidden }
        guard canEncode else { return }

        let shouldSchedule = encodeLock.withLock { () -> Bool in
            lastEncodeTimestamp = 0
            if pendingSurface == nil && pendingCGImage == nil {
                if let surface = lastSourceSurface {
                    pendingSurface = surface
                } else if let image = lastSourceCGImage {
                    pendingCGImage = image
                } else {
                    return false
                }
            }
            if isEncoding { return false }
            isEncoding = true
            return true
        }
        guard shouldSchedule else { return }

        encodeQueue.async { [weak self] in
            self?.drainEncodeLoop()
        }
    }

    public func stop(sendInactive: Bool = true) {
        if sendInactive {
            let finalPayload: Data? = lock.withLock {
                guard connected, var s = currentState else { return nil }
                s.active = false
                let envelope = BridgeClientEnvelope(type: "state", state: s)
                return try? JSONEncoder().encode(envelope)
            }
            if let finalPayload {
                let sendFinal = {
                    let fd = self.lock.withLock { self.connected ? self.socketFD : -1 }
                    if fd >= 0 {
                        _ = Self.writeFrame(fd: fd, tag: NotchBridgeClientWire.jsonTag, payload: finalPayload)
                    }
                }
                if DispatchQueue.getSpecific(key: Self.writeQueueKey) != nil {
                    sendFinal()
                } else {
                    writeQueue.sync(execute: sendFinal)
                }
            }
        }

        let (fd, obs): (Int32, NSObjectProtocol?) = lock.withLock {
            started = false
            connected = false
            connectionGeneration &+= 1
            let f = socketFD
            socketFD = -1
            currentState = nil
            let o = availabilityObserver
            availabilityObserver = nil
            return (f, o)
        }

        if let obs {
            DistributedNotificationCenter.default().removeObserver(obs)
        }

        writeLock.withLock {
            pendingControlPayloads.removeAll()
            pendingFramePayload = nil
        }
        encodeLock.withLock {
            pendingSurface = nil
            pendingCGImage = nil
            lastSourceSurface = nil
            lastSourceCGImage = nil
            lastEncodeTimestamp = 0
        }

        // Wake the reader loop via shutdown(); readLoop/handleDisconnect is the sole
        // owner of close(fd) once connected, preventing any fd double-close race.
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    private func installAvailabilityObserver() {
        let existing = lock.withLock { () -> NSObjectProtocol? in
            let prev = availabilityObserver
            availabilityObserver = nil
            return prev
        }
        if let existing {
            DistributedNotificationCenter.default().removeObserver(existing)
        }

        let obs = DistributedNotificationCenter.default().addObserver(
            forName: NotchBridgeClientWire.bridgeAvailableNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let notifiedPath = notification.object as? String
            self?.scheduleReconnectAttempt(notifiedSocketPath: notifiedPath)
        }

        lock.withLock {
            if started {
                availabilityObserver = obs
            } else {
                DistributedNotificationCenter.default().removeObserver(obs)
            }
        }
    }

    private func scheduleReconnectAttempt(notifiedSocketPath: String? = nil) {
        connectQueue.async { [weak self] in
            guard let self else { return }
            let shouldTry = self.lock.withLock { self.started && !self.connected }
            guard shouldTry else { return }
            if let notifiedSocketPath,
               let config = NotchBridgePairingConfig.load(from: self.pairingURL),
               config.socketPath != notifiedSocketPath
            {
                return
            }
            _ = self.attemptConnectSync(handshakeTimeout: 0.5)
        }
    }

    @discardableResult
    private func attemptConnectSync(handshakeTimeout: TimeInterval) -> Bool {
        let alreadyConnected = lock.withLock { !started || connected }
        if alreadyConnected {
            return lock.withLock { connected }
        }

        guard let config = NotchBridgePairingConfig.load(from: pairingURL) else {
            return false
        }
        guard config.socketPath.utf8CString.count <= 104 else { return false }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let deadline = ProcessInfo.processInfo.systemUptime + handshakeTimeout
        let applyRemainingTimeout: () -> Bool = {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0.005 else { return false }
            self.setSocketTimeout(fd: fd, option: SO_RCVTIMEO, seconds: remaining)
            self.setSocketTimeout(fd: fd, option: SO_SNDTIMEO, seconds: remaining)
            return true
        }
        guard applyRemainingTimeout() else {
            Darwin.close(fd)
            return false
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = config.socketPath.utf8CString
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            pathBytes.withUnsafeBufferPointer { buf in
                raw.copyMemory(from: buf.baseAddress!, byteCount: buf.count)
            }
        }

        let connectOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0

        guard connectOK else {
            Darwin.close(fd)
            return false
        }

        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0, euid == getuid() else {
            Darwin.close(fd)
            return false
        }

        // Step 1: Send clientNonce only; the pairing secret never leaves the process in plaintext.
        let clientNonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let auth = BridgeClientEnvelope(
            type: "auth",
            protocolVersion: NotchBridgeClientWire.protocolVersion,
            clientNonce: clientNonce
        )
        guard let authData = try? JSONEncoder().encode(auth),
              Self.writeFrame(fd: fd, tag: NotchBridgeClientWire.jsonTag, payload: authData)
        else {
            Darwin.close(fd)
            return false
        }

        // Step 2: Verify server's proof of prior knowledge of `config.token` BEFORE proving ours or sending frames.
        guard applyRemainingTimeout(),
              let (challengeTag, challengePayload) = Self.readFrame(fd: fd),
              challengeTag == NotchBridgeClientWire.jsonTag,
              let challenge = try? JSONDecoder().decode(BridgeServerEnvelope.self, from: challengePayload),
              challenge.type == "challenge",
              let serverNonce = challenge.serverNonce,
              !serverNonce.isEmpty,
              let serverProof = challenge.serverProof
        else {
            Darwin.close(fd)
            return false
        }

        let expectedServerProof = Self.computeServerProof(
            token: config.token,
            clientNonce: clientNonce,
            serverNonce: serverNonce
        )
        guard Self.constantTimeEqual(serverProof, expectedServerProof) else {
            Darwin.close(fd)
            return false
        }

        // Step 3: Send client proof bound to both nonces and wait for authenticated hello ack.
        let verify = BridgeClientEnvelope(
            type: "verify",
            clientProof: Self.computeClientProof(
                token: config.token,
                clientNonce: clientNonce,
                serverNonce: serverNonce
            )
        )
        guard applyRemainingTimeout(),
              let verifyData = try? JSONEncoder().encode(verify),
              Self.writeFrame(fd: fd, tag: NotchBridgeClientWire.jsonTag, payload: verifyData),
              applyRemainingTimeout(),
              let (tag, payload) = Self.readFrame(fd: fd),
              tag == NotchBridgeClientWire.jsonTag,
              let hello = try? JSONDecoder().decode(BridgeServerEnvelope.self, from: payload),
              hello.type == "hello"
        else {
            Darwin.close(fd)
            return false
        }

        // Handshake succeeded: clear read timeout and set bounded 1s write timeout.
        setSocketTimeout(fd: fd, option: SO_RCVTIMEO, seconds: 0)
        setSocketTimeout(fd: fd, option: SO_SNDTIMEO, seconds: 1.0)

        let (generation, snapshotToSend, didCommit): (UInt64, NotchBridgeComputerUseState?, Bool) = lock.withLock {
            guard started, !connected else { return (0, nil, false) }
            connectionGeneration &+= 1
            let gen = connectionGeneration
            socketFD = fd
            connected = true
            visibilityMode = .compact
            var snapshot = currentState
            if hasDeliveredInitialEntrance {
                snapshot?.playEntrance = false
            } else if snapshot != nil {
                hasDeliveredInitialEntrance = true
            }
            return (gen, snapshot, true)
        }

        guard didCommit else {
            Darwin.close(fd)
            return false
        }

        if let snapshotToSend {
            enqueueStateMessage(snapshotToSend)
        }
        reencodeLatestFrameIfAvailable()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else {
                Darwin.close(fd)
                return
            }
            self.readLoop(fd: fd, generation: generation)
        }

        let connectedCallback = onConnected
        Task { @MainActor in
            connectedCallback?()
        }
        return true
    }

    private func readLoop(fd: Int32, generation: UInt64) {
        while let (tag, payload) = Self.readFrame(fd: fd) {
            let stillCurrent = lock.withLock { connected && connectionGeneration == generation }
            guard stillCurrent else { break }
            guard tag == NotchBridgeClientWire.jsonTag,
                  let message = try? JSONDecoder().decode(BridgeServerEnvelope.self, from: payload)
            else { continue }

            switch message.type {
            case "visibility":
                if let raw = message.mode, let mode = NotchBridgeVisibilityMode(rawValue: raw) {
                    let previous = lock.withLock { () -> NotchBridgeVisibilityMode in
                        let old = visibilityMode
                        visibilityMode = mode
                        return old
                    }
                    if previous != mode, mode != .hidden {
                        // Reset throttle and re-encode the latest cached frame immediately
                        // so static desktops update cleanly across hidden/compact/expanded.
                        reencodeLatestFrameIfAvailable()
                    }
                }
            case "action":
                guard let rawAction = message.action,
                      let action = NotchBridgeActionKind(rawValue: rawAction),
                      let sessionId = message.sessionId
                else { continue }
                let matchesSession = lock.withLock { currentState?.sessionId == sessionId }
                guard matchesSession else { continue }
                let callback = onAction
                Task { @MainActor in
                    callback?(action)
                }
            default:
                break
            }
        }

        handleDisconnect(fd: fd, generation: generation)
    }

    private func handleDisconnect(fd: Int32, generation: UInt64) {
        let shouldNotify: Bool = lock.withLock {
            guard connectionGeneration == generation else { return false }
            let wasConnected = connected
            connected = false
            if socketFD == fd {
                socketFD = -1
            }
            return wasConnected && started
        }
        // Wake any blocked write on `writeQueue` and drain it before closing `fd`
        // so a concurrent write can never target a reused file descriptor.
        Darwin.shutdown(fd, SHUT_RDWR)
        if DispatchQueue.getSpecific(key: Self.writeQueueKey) == nil {
            writeQueue.sync {}
        }
        Darwin.close(fd)

        writeLock.withLock {
            pendingControlPayloads.removeAll()
            pendingFramePayload = nil
        }

        if shouldNotify {
            let callback = onDisconnected
            Task { @MainActor in
                callback?()
            }
        }
    }

    private func enqueueStateMessage(_ state: NotchBridgeComputerUseState) {
        let envelope = BridgeClientEnvelope(type: "state", state: state)
        guard let jsonData = try? JSONEncoder().encode(envelope) else { return }

        let shouldSchedule = writeLock.withLock { () -> Bool in
            pendingControlPayloads.append(jsonData)
            if isWriting { return false }
            isWriting = true
            return true
        }
        guard shouldSchedule else { return }

        writeQueue.async { [weak self] in
            self?.drainWriteLoop()
        }
    }

    private func enqueueFramePayload(_ jpegData: Data) {
        guard !jpegData.isEmpty, jpegData.count <= NotchBridgeClientWire.maxFramePayloadBytes else { return }

        let shouldSchedule = writeLock.withLock { () -> Bool in
            pendingFramePayload = jpegData
            if isWriting { return false }
            isWriting = true
            return true
        }
        guard shouldSchedule else { return }

        writeQueue.async { [weak self] in
            self?.drainWriteLoop()
        }
    }

    private func drainWriteLoop() {
        while true {
            let next: (tag: UInt8, data: Data)? = writeLock.withLock {
                if !pendingControlPayloads.isEmpty {
                    return (NotchBridgeClientWire.jsonTag, pendingControlPayloads.removeFirst())
                }
                if let frame = pendingFramePayload {
                    pendingFramePayload = nil
                    return (NotchBridgeClientWire.jpegFrameTag, frame)
                }
                isWriting = false
                return nil
            }
            guard let next else { return }

            let (fd, generation, isConn): (Int32, UInt64, Bool) = lock.withLock {
                (socketFD, connectionGeneration, connected)
            }
            guard isConn, fd >= 0 else { continue }

            if !Self.writeFrame(fd: fd, tag: next.tag, payload: next.data) {
                Darwin.shutdown(fd, SHUT_RDWR)
                let stillSame = lock.withLock { connectionGeneration == generation }
                if stillSame {
                    writeLock.withLock {
                        pendingControlPayloads.removeAll()
                        pendingFramePayload = nil
                    }
                }
            }
        }
    }

    private func drainEncodeLoop() {
        while true {
            let work: (surface: IOSurfaceRef?, image: CGImage?)? = encodeLock.withLock {
                if pendingSurface == nil && pendingCGImage == nil {
                    isEncoding = false
                    return nil
                }
                let s = pendingSurface
                let img = pendingCGImage
                pendingSurface = nil
                pendingCGImage = nil
                return (s, img)
            }
            guard let work else { return }

            let (isConn, mode): (Bool, NotchBridgeVisibilityMode) = lock.withLock {
                (connected, visibilityMode)
            }
            guard isConn, mode != .hidden else { continue }

            let minInterval = (mode == .expanded)
                ? NotchBridgeClientWire.expandedMinFrameInterval
                : NotchBridgeClientWire.compactMinFrameInterval
            let now = ProcessInfo.processInfo.systemUptime
            let shouldSkip = encodeLock.withLock { () -> Bool in
                if lastEncodeTimestamp > 0 && (now - lastEncodeTimestamp) < minInterval {
                    return true
                }
                lastEncodeTimestamp = now
                return false
            }
            if shouldSkip { continue }

            let targetSize = (mode == .expanded)
                ? NotchBridgeClientWire.expandedTargetSize
                : NotchBridgeClientWire.compactTargetSize
            let quality = (mode == .expanded)
                ? NotchBridgeClientWire.expandedJPEGQuality
                : NotchBridgeClientWire.compactJPEGQuality

            let sourceCI: CIImage?
            if let surface = work.surface {
                sourceCI = CIImage(ioSurface: surface)
            } else if let cgImage = work.image {
                sourceCI = CIImage(cgImage: cgImage)
            } else {
                sourceCI = nil
            }
            guard let sourceCI,
                  let jpeg = encodeThumbnailJPEG(sourceCI, targetSize: targetSize, quality: quality)
            else { continue }

            enqueueFramePayload(jpeg)
        }
    }

    private func encodeThumbnailJPEG(
        _ image: CIImage,
        targetSize: CGSize,
        quality: CGFloat
    ) -> Data? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        let scaleX = targetSize.width / extent.width
        let scaleY = targetSize.height / extent.height
        let scale = min(1.0, max(scaleX, scaleY))
        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let outRect = CGRect(
            x: 0,
            y: 0,
            width: min(targetSize.width, ceil(scaled.extent.width)),
            height: min(targetSize.height, ceil(scaled.extent.height))
        )
        guard outRect.width > 0, outRect.height > 0 else { return nil }

        guard let cgImage = ciContext.createCGImage(scaled, from: outRect) else { return nil }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    private func setSocketTimeout(fd: Int32, option: Int32, seconds: TimeInterval) {
        var tv = timeval()
        if seconds > 0 {
            tv.tv_sec = Int(seconds)
            tv.tv_usec = Int32((seconds - floor(seconds)) * 1_000_000)
        }
        setsockopt(fd, SOL_SOCKET, option, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func readFrame(fd: Int32) -> (UInt8, Data)? {
        var header = [UInt8](repeating: 0, count: 5)
        guard readExact(fd: fd, into: &header, count: 5) else { return nil }
        let payloadLen = (UInt32(header[0]) << 24)
            | (UInt32(header[1]) << 16)
            | (UInt32(header[2]) << 8)
            | UInt32(header[3])
        let tag = header[4]
        let limit = (tag == NotchBridgeClientWire.jpegFrameTag)
            ? NotchBridgeClientWire.maxFramePayloadBytes
            : NotchBridgeClientWire.maxControlPayloadBytes
        guard Int(payloadLen) <= limit else { return nil }

        var payload = Data(count: Int(payloadLen))
        if payloadLen > 0 {
            let ok = payload.withUnsafeMutableBytes { rawBuf -> Bool in
                guard let base = rawBuf.baseAddress else { return false }
                return readExactRaw(fd: fd, buffer: base, count: Int(payloadLen))
            }
            guard ok else { return nil }
        }
        return (tag, payload)
    }

    private static func writeFrame(fd: Int32, tag: UInt8, payload: Data) -> Bool {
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

    public static func computeServerProof(token: String, clientNonce: String, serverNonce: String) -> String {
        let input = Data("comma-notch-server-v1:\(token):\(clientNonce):\(serverNonce)".utf8)
        let digest = SHA256.hash(data: input)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func computeClientProof(token: String, clientNonce: String, serverNonce: String) -> String {
        let input = Data("comma-notch-client-v1:\(token):\(clientNonce):\(serverNonce)".utf8)
        let digest = SHA256.hash(data: input)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0 ..< a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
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
}
