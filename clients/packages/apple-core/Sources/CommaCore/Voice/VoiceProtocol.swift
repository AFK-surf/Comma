import Foundation

/// How a call ended, as the caller sees it.
public enum VoiceCallResult: String, Sendable, Equatable {
    case ended, credentialsExpired, busy, unavailable, disabled, interrupted
}

/// What the Router is doing during a voice call (`call.state`).
public enum VoiceActivityState: String, Sendable, Equatable {
    case listening, speaking, thinking, working
}

/// Progress of work the Router took on during a call (`delegation.updated`).
public enum VoiceDelegationStatus: String, Sendable, Equatable {
    case started, progress, done, failed
    public var isActive: Bool { self == .started || self == .progress }
}

/// How the Router takes the call (`call.mode`): spoken conversation, or fast computer control of one device.
public enum VoiceCallMode: String, Sendable, Equatable {
    case voice, cua
}

/// One piece of delegated work reported over `delegation.updated`.
public struct VoiceDelegation: Sendable, Equatable, Identifiable {
    public var id: String
    public var status: VoiceDelegationStatus
    public var summary: String?
    public var taskID: String?
    public var taskTitle: String?
    /// The `call.command` this work came from, as the client named it.
    public var clientRequestID: String?

    public init(id: String, status: VoiceDelegationStatus, summary: String? = nil,
                taskID: String? = nil, taskTitle: String? = nil, clientRequestID: String? = nil) {
        self.id = id; self.status = status; self.summary = summary
        self.taskID = taskID; self.taskTitle = taskTitle; self.clientRequestID = clientRequestID
    }
}

/// The server's `session.started`. The resume fields are optional: an older server sends neither.
public struct VoiceStarted: Sendable, Equatable {
    public var callID: String
    public var audioFormat: String
    public var maxDurationSeconds: Int
    /// Lets this client reattach to the same call after its connection drops (`session.resume`). A secret.
    public var resumeToken: String?
    /// The server reattached an existing call instead of starting one.
    public var resumed: Bool
    public var routerCall: Bool?

    public init(callID: String, audioFormat: String, maxDurationSeconds: Int, resumeToken: String? = nil,
                resumed: Bool = false, routerCall: Bool? = nil) {
        self.callID = callID; self.audioFormat = audioFormat; self.maxDurationSeconds = maxDurationSeconds
        self.resumeToken = resumeToken; self.resumed = resumed
        self.routerCall = routerCall
    }
}

/// Playback counters for `client.metrics`; no audio, text or identifiers.
public struct VoicePlaybackMetrics: Sendable, Equatable {
    public var underruns: Int
    /// The jitter buffer's current target.
    public var bufferMilliseconds: Int
    public init(underruns: Int, bufferMilliseconds: Int) { self.underruns = underruns; self.bufferMilliseconds = bufferMilliseconds }
}

/// One `comma.voice.v1` text message from Salix (docs/messaging-voice.md#websocket-voice-api).
public enum VoiceMessage: Sendable, Equatable, CustomStringConvertible {
    case started(VoiceStarted)
    case identity(routerCall: Bool?, agentName: String?)
    case clear
    case mark(String)
    case transcript(role: String, text: String, final: Bool)
    case callState(VoiceActivityState)
    case delegationUpdated(VoiceDelegation)
    /// The mode the server now holds, sent after a change and replayed on resume.
    case callMode(VoiceCallMode, deviceID: String?)
    case ended(reason: String, durationSeconds: Double?)
    case error(code: Int, message: String)

    /// Transcripts and server messages never reach logs.
    public var description: String {
        switch self {
        case .started: "started"
        case .identity: "identity"
        case .clear: "clear"
        case .mark: "mark"
        case .transcript: "transcript([redacted])"
        case .callState(let state): "callState(\(state.rawValue))"
        case .delegationUpdated(let delegation): "delegationUpdated(\(delegation.status.rawValue))"
        case .callMode(let mode, _): "callMode(\(mode.rawValue))"
        case .ended(let reason, _): "ended(\(VoiceProtocol.diagnosticReason(reason)))"
        case .error(let code, _): "error(\(code))"
        }
    }
}

/// Wire codec with no audio, UI or transport dependency.
public enum VoiceProtocol {
    public static let subprotocol = "comma.voice.v1"
    public static let audioFormat = "pcm16_24k"
    public static let sampleRate = 24_000.0
    public static let maxFrameBytes = 16 * 1024
    /// 20 ms of 24 kHz mono PCM16.
    public static let frameBytes = 960
    public static let frameNanoseconds: UInt64 = 20_000_000

    public static func start(version: String, displayName: String? = nil) throws -> String {
        let client = "comma-ios/\(version)"
        guard !version.isEmpty, client.utf8.count <= 128 else { throw CommaError.invalidInput("Invalid client version.") }
        var message: [String: Any] = ["type": "session.start", "audio_format": audioFormat, "client": client]
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            guard name.utf8.count <= 128 else { throw CommaError.invalidInput("Invalid display name.") }
            message["display_name"] = name
        }
        return try encode(message)
    }

    public static func played(_ name: String) -> String {
        (try? encode(["type": "output.played", "name": name])) ?? "{\"type\":\"output.played\"}"
    }

    public static let end = "{\"type\":\"session.end\"}"

    /// The first frame of a reconnect, instead of `session.start`, within the server's grace window.
    public static func resume(token: String, version: String) throws -> String {
        let client = "comma-ios/\(version)"
        guard !token.isEmpty, token.utf8.count <= 1024, !version.isEmpty, client.utf8.count <= 128 else {
            throw CommaError.invalidInput("Invalid resume.")
        }
        return try encode(["type": "session.resume", "resume_token": token, "audio_format": audioFormat, "client": client])
    }

    /// Counts only; `jitter` and `rtt` are left out when not measured.
    public static func metrics(underruns: Int, bufferMilliseconds: Int, jitterMilliseconds: Int?, rttMilliseconds: Int? = nil) -> String {
        var message: [String: Any] = ["type": "client.metrics", "underruns": max(0, underruns), "buffer_ms": max(0, bufferMilliseconds)]
        if let jitterMilliseconds { message["jitter_ms"] = max(0, jitterMilliseconds) }
        if let rttMilliseconds { message["rtt_ms"] = max(0, rttMilliseconds) }
        return (try? encode(message)) ?? "{\"type\":\"client.metrics\"}"
    }

    /// Asks the server to take the call as `mode`; a `deviceID` names the computer `cua` controls.
    public static func mode(_ mode: VoiceCallMode, deviceID: String? = nil) throws -> String {
        var message: [String: Any] = ["type": "call.mode", "mode": mode.rawValue]
        if let deviceID {
            guard matches(deviceID, maxLength: 128) else { throw CommaError.invalidInput("Invalid device.") }
            message["device_id"] = deviceID
        }
        return try encode(message)
    }

    /// Typed words the Router acts on directly, without the voice model. The server drops a command whose
    /// `clientRequestID` it does not accept, so an invalid one is refused here.
    public static func command(_ text: String, deviceID: String? = nil, clientRequestID: String? = nil) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxCommandBytes else { throw CommaError.invalidInput("Invalid command.") }
        var message: [String: Any] = ["type": "call.command", "text": trimmed]
        if let deviceID {
            guard matches(deviceID, maxLength: 128) else { throw CommaError.invalidInput("Invalid device.") }
            message["device_id"] = deviceID
        }
        if let clientRequestID {
            guard matches(clientRequestID, maxLength: 64) else { throw CommaError.invalidInput("Invalid request.") }
            message["client_request_id"] = clientRequestID
        }
        // Escaped control characters can make a short text a frame the server refuses.
        let frame = try encode(message)
        guard frame.utf8.count <= maxFrameBytes else { throw CommaError.invalidInput("Invalid command.") }
        return frame
    }

    public static func taskCancelled(delegationID: String, taskID: String) throws -> String {
        guard let delegation = boundedID(delegationID), let task = boundedID(taskID) else {
            throw CommaError.invalidInput("Invalid task cancellation.")
        }
        return try encode(["type": "call.task_cancelled", "delegation_id": delegation, "task_id": task])
    }

    public static let maxCommandBytes = 4_096

    /// A close code after which no resume is attempted: refused credentials, busy, unavailable, or an expired resume.
    public static func fatalClose(_ code: Int?) -> Bool { [1000, 4400, 4401, 4404, 4409, 4503].contains(code ?? 0) }

    public static func validAudio(_ size: Int) -> Bool { (0...maxFrameBytes).contains(size) && size % 2 == 0 }

    /// Unknown types and fields, and malformed messages, are not application events.
    public static func decode(_ text: String) -> VoiceMessage? {
        let data = Data(text.utf8)
        guard data.count <= maxFrameBytes,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return nil }
        switch type {
        case "session.started":
            guard let id = json["call_id"] as? String, let format = json["audio_format"] as? String,
                  let limit = integer(json["max_duration_s"]) else { return nil }
            return .started(VoiceStarted(callID: id, audioFormat: format, maxDurationSeconds: limit,
                                         resumeToken: (json["resume_token"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                         resumed: boolean(json["resumed"]) ?? false,
                                         routerCall: boolean(json["router_call"])))
        case "call.identity":
            return .identity(routerCall: boolean(json["router_call"]), agentName: json["agent_name"] as? String)
        case "output.clear": return .clear
        case "output.mark":
            guard let name = json["name"] as? String else { return nil }
            return .mark(name)
        case "transcript":
            guard let role = json["role"] as? String, let text = json["text"] as? String,
                  let final = json["final"] as? Bool else { return nil }
            return .transcript(role: role, text: text, final: final)
        case "call.state":
            guard let raw = json["state"] as? String, let state = VoiceActivityState(rawValue: raw) else { return nil }
            return .callState(state)
        case "delegation.updated":
            guard let id = boundedID(json["delegation_id"]),
                  let raw = json["status"] as? String,
                  let status = VoiceDelegationStatus(rawValue: raw) else { return nil }
            return .delegationUpdated(VoiceDelegation(
                id: id, status: status,
                summary: textField(json["summary"], maxLength: 1_000),
                taskID: boundedID(json["task_id"]),
                taskTitle: textField(json["task_title"], maxLength: 256),
                clientRequestID: (json["client_request_id"] as? String).flatMap { matches($0, maxLength: 64) ? $0 : nil }
            ))
        case "call.mode":
            guard let raw = json["mode"] as? String, let mode = VoiceCallMode(rawValue: raw) else { return nil }
            let device = (json["device_id"] as? String).flatMap { matches($0, maxLength: 128) ? $0 : nil }
            return .callMode(mode, deviceID: mode == .cua ? device : nil)
        case "session.ended":
            guard let reason = json["reason"] as? String else { return nil }
            return .ended(reason: reason, durationSeconds: (json["duration_s"] as? NSNumber)?.doubleValue)
        case "error":
            guard let code = integer(json["code"]), let message = json["message"] as? String else { return nil }
            return .error(code: code, message: message)
        default: return nil
        }
    }

    /// An HTTP status or WebSocket close code.
    public static func result(code: Int?, reason: String? = nil) -> VoiceCallResult {
        switch code {
        case 1000: .ended
        case 401, 4401: .credentialsExpired
        case 409, 4409: .busy
        case 503, 4503: reason == "disabled" || reason == "voice calls are disabled" ? .disabled : .unavailable
        default: .interrupted
        }
    }

    /// An `error` always precedes a refusal or limit, even when the server then closes with 1000.
    public static func errorResult(code: Int, message: String) -> VoiceCallResult {
        let value = result(code: code, reason: message)
        return value == .ended ? .unavailable : value
    }

    /// The close reason is the server's end reason, which is more specific than the shared code.
    public static func closeResult(code: Int?, reason: String) -> VoiceCallResult {
        endReasons.contains(reason) ? endedResult(reason) : result(code: code, reason: reason)
    }

    public static func endedResult(_ reason: String) -> VoiceCallResult {
        switch reason {
        case "revoked": .credentialsExpired
        case "busy": .busy
        case "disabled": .disabled
        case "draining", "model_error", "unavailable", "node_full", "not_configured", "attach_timeout", "billing_unavailable":
            .unavailable
        case "bad_frame", "too_fast", "start_timeout", "idle_timeout", "pong_timeout", "slow_reader", "carrier_error", "other":
            .interrupted
        default: .ended
        }
    }

    /// A reason the server gives when it ends the call itself; such a close is never resumed. A close for a stalled
    /// connection (no pong, or playback too far behind) leaves the call waiting for a resume, so it is not one.
    public static func isEndReason(_ reason: String) -> Bool { endReasons.contains(reason) && !stalledReasons.contains(reason) }

    /// An `error` code that may precede a close for a stalled connection. The close's reason tells whether the call
    /// waits for a resume: 4408 is also the code of the timeouts that end the call.
    public static func mayPrecedeResumableClose(_ code: Int) -> Bool { code == 4408 || code == 4410 }

    private static let stalledReasons: Set<String> = ["pong_timeout", "slow_reader"]

    /// A fixed vocabulary, safe for local diagnostics; any other text is reported as unrecognized.
    public static func diagnosticReason(_ reason: String) -> String { endReasons.contains(reason) ? reason : "unrecognized" }

    private static let endReasons: Set<String> = [
        "completed", "caller_hangup", "agent_hangup", "max_duration", "revoked", "busy", "disabled", "draining",
        "model_error", "unavailable", "node_full", "not_configured", "bad_frame", "too_fast", "start_timeout",
        "idle_timeout", "pong_timeout", "slow_reader", "carrier_error", "attach_timeout", "billing_unavailable", "other",
    ]

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.rounded() == double && abs(double) < 1e9 ? Int(double) : nil
    }

    /// Never truncate an identifier to the prefix of a different task or delegation.
    private static func boundedID(_ value: Any?) -> String? {
        guard let id = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              (1...256).contains(id.utf8.count) else { return nil }
        return id
    }

    private static func textField(_ value: Any?, maxLength: Int) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text.count > maxLength ? String(text.prefix(maxLength)) : text
    }

    /// `[A-Za-z0-9._:-]{1,maxLength}`, the server's form for device and request ids.
    private static func matches(_ id: String, maxLength: Int) -> Bool {
        (1...maxLength).contains(id.utf8.count)
            && id.utf8.allSatisfy { $0.isASCIIAlphanumeric || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: "-") }
    }

    private static func encode(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}

private extension UInt8 {
    var isASCIIAlphanumeric: Bool { (48...57).contains(self) || (65...90).contains(self) || (97...122).contains(self) }
}
