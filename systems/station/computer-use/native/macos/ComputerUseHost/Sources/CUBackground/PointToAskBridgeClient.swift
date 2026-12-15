import CUShared
import Darwin
import Foundation

/// Pairing file written by Comma Electron (`<runtimeDirectory>/point-to-ask-bridge.json`)
/// with mode `0600` to authenticate local Unix-domain socket requests to `PointToAskController`.
public struct PointToAskBridgePairingConfig: Codable, Equatable, Sendable {
    public var socketPath: String
    public var token: String
    public var pid: Int32

    public init(socketPath: String, token: String, pid: Int32) {
        self.socketPath = socketPath
        self.token = token
        self.pid = pid
    }

    public static var defaultURL: URL {
        DaemonPaths.runtimeDirectory.appendingPathComponent("point-to-ask-bridge.json", isDirectory: false)
    }

    /// Loads and validates the pairing file:
    /// - regular file (`S_IFREG`, non-symlink) owned by `getuid()`
    /// - `pid > 0` and host process still alive
    /// - `socketPath` is a Unix socket (`S_IFSOCK`) owned by `getuid()`
    public static func load(from url: URL = defaultURL) -> PointToAskBridgePairingConfig? {
        try? loadValidated(from: url)
    }

    public static func loadValidated(from url: URL = defaultURL) throws -> PointToAskBridgePairingConfig {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw PointToAskBridgeError.unavailable("Point to Ask bridge pairing file was not found (ensure Point to Ask is enabled in Comma).")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            throw PointToAskBridgeError.invalidPairing("Point to Ask bridge pairing file must be a regular file owned by the current user.")
        }
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(PointToAskBridgePairingConfig.self, from: data),
              !config.socketPath.isEmpty,
              !config.token.isEmpty
        else {
            throw PointToAskBridgeError.invalidPairing("Point to Ask bridge pairing file is malformed.")
        }
        guard config.pid > 0 else {
            throw PointToAskBridgeError.invalidPairing("Point to Ask bridge pairing file has an invalid pid.")
        }
        if kill(config.pid, 0) != 0 && errno != EPERM {
            throw PointToAskBridgeError.unavailable("Point to Ask host process (pid \(config.pid)) is not running.")
        }
        var sockInfo = stat()
        guard lstat(config.socketPath, &sockInfo) == 0,
              (sockInfo.st_mode & S_IFMT) == S_IFSOCK,
              sockInfo.st_uid == getuid()
        else {
            throw PointToAskBridgeError.unavailable("Point to Ask bridge socket is unavailable or not owned by the current user.")
        }
        return config
    }
}

public enum PointToAskBridgeError: Error, CustomStringConvertible, Equatable, Sendable {
    case unavailable(String)
    case invalidPairing(String)
    case socketError(String)
    case timeout(String)
    case protocolError(String)

    public var description: String {
        switch self {
        case let .unavailable(msg),
             let .invalidPairing(msg),
             let .socketError(msg),
             let .timeout(msg),
             let .protocolError(msg):
            return msg
        }
    }
}

public struct PointToAskBridgeBounds: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

public struct PointToAskBridgeEditableTarget: Codable, Equatable, Sendable {
    public var mode: String

    public init(mode: String) {
        self.mode = mode
    }
}

public struct PointToAskBridgeState: Codable, Equatable, Sendable {
    public var active: Bool
    public var enabled: Bool
    public var mode: String?
    public var appName: String?
    public var bundleId: String?
    public var summary: String?
    public var bounds: PointToAskBridgeBounds?
    public var protectedTarget: Bool?
    public var editableTarget: PointToAskBridgeEditableTarget?
    public var status: String?
    public var messagesCount: Int?
    public var found: Bool?
    public var regionNotice: String?

    public init(
        active: Bool,
        enabled: Bool,
        mode: String? = nil,
        appName: String? = nil,
        bundleId: String? = nil,
        summary: String? = nil,
        bounds: PointToAskBridgeBounds? = nil,
        protectedTarget: Bool? = nil,
        editableTarget: PointToAskBridgeEditableTarget? = nil,
        status: String? = nil,
        messagesCount: Int? = nil,
        found: Bool? = nil,
        regionNotice: String? = nil
    ) {
        self.active = active
        self.enabled = enabled
        self.mode = mode
        self.appName = appName
        self.bundleId = bundleId
        self.summary = summary
        self.bounds = bounds
        self.protectedTarget = protectedTarget
        self.editableTarget = editableTarget
        self.status = status
        self.messagesCount = messagesCount
        self.found = found
        self.regionNotice = regionNotice
    }
}

public struct PointToAskBridgeResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var state: PointToAskBridgeState?

    public init(
        ok: Bool,
        error: String? = nil,
        message: String? = nil,
        state: PointToAskBridgeState? = nil
    ) {
        self.ok = ok
        self.error = error
        self.message = message
        self.state = state
    }
}

private struct PointToAskBridgeRequestPayload: Encodable, Sendable {
    var token: String
    var op: String
    var x: Double?
    var y: Double?
    var w: Double?
    var h: Double?
    var text: String?
    var expectedWindowId: Int?
}

/// Synchronous authenticated Unix-domain socket client for driving Comma Electron's
/// `PointToAskController` with strict pairing verification and bounded I/O timeouts.
public struct PointToAskBridgeClient: Sendable {
    private static let maxResponseBytes = 256 * 1024

    public let pairingURL: URL
    public let timeoutSeconds: TimeInterval

    public init(
        pairingURL: URL = PointToAskBridgePairingConfig.defaultURL,
        timeoutSeconds: TimeInterval = 15.0
    ) {
        self.pairingURL = pairingURL
        self.timeoutSeconds = max(0.1, timeoutSeconds)
    }

    public func send(
        op: String,
        x: Double? = nil,
        y: Double? = nil,
        w: Double? = nil,
        h: Double? = nil,
        text: String? = nil,
        expectedWindowId: Int? = nil
    ) throws -> PointToAskBridgeResponse {
        let config = try PointToAskBridgePairingConfig.loadValidated(from: pairingURL)
        let payload = PointToAskBridgeRequestPayload(
            token: config.token,
            op: op,
            x: x,
            y: y,
            w: w,
            h: h,
            text: text,
            expectedWindowId: expectedWindowId
        )
        var requestData = try JSONEncoder().encode(payload)
        requestData.append(0x0A)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PointToAskBridgeError.socketError("Failed to create Unix socket (errno \(errno)).")
        }
        defer { _ = Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(
            tv_sec: Int(timeoutSeconds.rounded(.towardZero)),
            tv_usec: __darwin_suseconds_t((timeoutSeconds - timeoutSeconds.rounded(.towardZero)) * 1_000_000)
        )
        if tv.tv_sec == 0 && tv.tv_usec == 0 {
            tv.tv_usec = 100_000
        }
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(config.socketPath.utf8)
        guard pathBytes.count < maxPathLen else {
            throw PointToAskBridgeError.socketError("Point to Ask bridge socket path exceeds sun_path limit.")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, byte) in pathBytes.enumerated() {
                rawBuf[idx] = byte
            }
        }
        let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + pathBytes.count + 1)

        let connectResult: Int32 = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                while true {
                    let rc = Darwin.connect(fd, sockPtr, addrLen)
                    if rc == 0 || errno != EINTR {
                        return rc
                    }
                }
            }
        }
        guard connectResult == 0 else {
            let err = errno
            if err == EAGAIN || err == EWOULDBLOCK || err == ETIMEDOUT {
                throw PointToAskBridgeError.timeout("Timed out connecting to Point to Ask bridge.")
            }
            throw PointToAskBridgeError.socketError("Failed to connect to Point to Ask bridge (errno \(err)).")
        }

        try writeAll(fd: fd, data: requestData)
        let lineData: Data
        do {
            lineData = try readLine(fd: fd)
        } catch PointToAskBridgeError.timeout {
            if op == "submit" {
                throw PointToAskBridgeError.timeout(
                    "submit timed out after sending; check Point-to-Ask state before retrying"
                )
            }
            throw PointToAskBridgeError.timeout("Timed out waiting for Point to Ask bridge response.")
        }
        do {
            return try JSONDecoder().decode(PointToAskBridgeResponse.self, from: lineData)
        } catch {
            throw PointToAskBridgeError.protocolError("Failed to decode Point to Ask bridge response: \(error)")
        }
    }

    /// Runs the blocking POSIX Unix-domain socket exchange on a background queue
    /// so `@MainActor` (and user-takeover detection) is never blocked while waiting.
    public func sendAsync(
        op: String,
        x: Double? = nil,
        y: Double? = nil,
        w: Double? = nil,
        h: Double? = nil,
        text: String? = nil,
        expectedWindowId: Int? = nil
    ) async throws -> PointToAskBridgeResponse {
        let client = self
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let response = try client.send(
                        op: op,
                        x: x,
                        y: y,
                        w: w,
                        h: h,
                        text: text,
                        expectedWindowId: expectedWindowId
                    )
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                if written < 0 && errno == EINTR {
                    continue
                }
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == ETIMEDOUT {
                    throw PointToAskBridgeError.timeout("Timed out writing to Point to Ask bridge.")
                }
                throw PointToAskBridgeError.socketError("Failed to write to Point to Ask bridge (errno \(err)).")
            }
        }
    }

    private func readLine(fd: Int32) throws -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                if let newlineIndex = chunk[0 ..< count].firstIndex(of: 0x0A) {
                    buffer.append(contentsOf: chunk[0 ..< newlineIndex])
                    return buffer
                }
                buffer.append(contentsOf: chunk[0 ..< count])
                if buffer.count > Self.maxResponseBytes {
                    throw PointToAskBridgeError.protocolError("Point to Ask bridge response exceeded maximum line length.")
                }
                continue
            }
            if count == 0 {
                if !buffer.isEmpty {
                    return buffer
                }
                throw PointToAskBridgeError.protocolError("Point to Ask bridge closed the connection without a response.")
            }
            if errno == EINTR {
                continue
            }
            let err = errno
            if err == EAGAIN || err == EWOULDBLOCK || err == ETIMEDOUT {
                throw PointToAskBridgeError.timeout("Timed out waiting for Point to Ask bridge response.")
            }
            throw PointToAskBridgeError.socketError("Failed to read from Point to Ask bridge (errno \(err)).")
        }
    }
}
