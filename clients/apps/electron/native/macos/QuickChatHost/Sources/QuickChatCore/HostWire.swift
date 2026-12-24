import Foundation

/// Main → QuickChatHost, one JSON object per stdin line.
public enum HostCommand: Decodable, Equatable, Sendable {
    /// The interface text in Comma's language, and the modifier whose double tap
    /// opens Quick Chat (nil: a global shortcut Main holds opens it). Sent
    /// first, and again when either changes.
    case configure(QuickChatStrings, tap: TapModifier?)
    /// Whether the Message for a `submit` was accepted.
    case result(requestId: String, ok: Bool, message: String?)
    /// The server's words for a `transcribe`; nil when it could not transcribe it.
    case transcript(clipId: String, text: String?)
    /// The ticket for a `dictationTicket`; nil when there is no live dictation now.
    case dictationTicket(requestId: String, ticket: DictationTicket?)
    /// The menu-bar item or Quick Chat's global shortcut: listen, as a double tap does.
    case listen
    /// The menu-bar item or global shortcut of Quick CUA: listen for something to do on this Mac. `epoch` names this
    /// listening: Main takes only requests of its latest one, and only in the workspace it began in. `liveAudio`: the
    /// microphone goes to Main for Live Control's own socket (`cuaAudio…`), which says the words back. `skydive`:
    /// SkydiveHost hears the person itself; the overlay takes no microphone and follows `cuaStatus.level`.
    case listenCua(epoch: Int, liveAudio: Bool = false, skydive: Bool = false)
    /// Live Control's words for utterance `commandId` of listening `epoch`; final ones run there as its request.
    case cuaTranscript(epoch: Int, commandId: String, text: String, isFinal: Bool)
    /// Live Control heard no request in utterance `commandId`: nothing of it runs.
    case cuaTranscriptError(epoch: Int, commandId: String, code: String)
    /// Quick CUA was turned off: its overlay goes.
    case cuaClose
    /// What the Router does for this Mac's requests, each time it changes, for the listening `epoch`.
    case cuaStatus(QuickCuaStatus, epoch: Int)

    private enum CodingKeys: String, CodingKey {
        case type, strings, tap, requestId, ok, message, clipId, text, url, ticket, steps, running, taskTitle, epoch
        case liveAudio, commandId, final, code, skydive, level, actions, confirm, speech, statusLabel, controls, draft, draftNonce, drafts, draftSession
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "configure":
            // A configure without `tap` keeps ⌘.
            self = .configure(
                try container.decode(QuickChatStrings.self, forKey: .strings),
                tap: container.contains(.tap) ? try container.decodeIfPresent(TapModifier.self, forKey: .tap) : .meta
            )
        case "result":
            self = .result(
                requestId: try container.decode(String.self, forKey: .requestId),
                ok: try container.decode(Bool.self, forKey: .ok),
                message: try container.decodeIfPresent(String.self, forKey: .message)
            )
        case "listen":
            self = .listen
        case "listenCua":
            self = .listenCua(epoch: try container.decode(Int.self, forKey: .epoch),
                              liveAudio: try container.decodeIfPresent(Bool.self, forKey: .liveAudio) ?? false,
                              skydive: try container.decodeIfPresent(Bool.self, forKey: .skydive) ?? false)
        case "cuaTranscript":
            self = .cuaTranscript(
                epoch: try container.decode(Int.self, forKey: .epoch),
                commandId: try container.decode(String.self, forKey: .commandId),
                text: try container.decode(String.self, forKey: .text),
                isFinal: try container.decodeIfPresent(Bool.self, forKey: .final) ?? false
            )
        case "cuaTranscriptError":
            self = .cuaTranscriptError(
                epoch: try container.decode(Int.self, forKey: .epoch),
                commandId: try container.decode(String.self, forKey: .commandId),
                code: try container.decode(String.self, forKey: .code)
            )
        case "cuaClose":
            self = .cuaClose
        case "cuaStatus":
            self = .cuaStatus(QuickCuaStatus(
                steps: try container.decode([QuickCuaStep].self, forKey: .steps),
                running: try container.decode(Int.self, forKey: .running),
                taskTitle: try container.decodeIfPresent(String.self, forKey: .taskTitle),
                level: try container.decodeIfPresent(Double.self, forKey: .level),
                actions: try container.decodeIfPresent([QuickCuaAction].self, forKey: .actions) ?? [],
                confirm: try container.decodeIfPresent(QuickCuaConfirm.self, forKey: .confirm),
                speech: try container.decodeIfPresent(String.self, forKey: .speech),
                statusLabel: try container.decodeIfPresent(String.self, forKey: .statusLabel),
                controls: try container.decodeIfPresent(SkydiveControls.self, forKey: .controls),
                draft: try container.decodeIfPresent(String.self, forKey: .draft),
                drafts: try container.decodeIfPresent([String].self, forKey: .drafts),
                draftSession: try container.decodeIfPresent(Int.self, forKey: .draftSession),
                draftNonce: try container.decodeIfPresent(Int.self, forKey: .draftNonce)
            ), epoch: try container.decode(Int.self, forKey: .epoch))
        case "transcript":
            self = .transcript(
                clipId: try container.decode(String.self, forKey: .clipId),
                text: try container.decodeIfPresent(String.self, forKey: .text)
            )
        case "dictationTicket":
            let url = try container.decodeIfPresent(String.self, forKey: .url)
            let ticket = try container.decodeIfPresent(String.self, forKey: .ticket)
            self = .dictationTicket(
                requestId: try container.decode(String.self, forKey: .requestId),
                ticket: url.flatMap { url in ticket.map { DictationTicket(url: url, ticket: $0) } }
            )
        case let type:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: container, debugDescription: "Unknown command \(type)"
            )
        }
    }
}

/// One step of a Quick CUA run, as its bubble shows it.
public struct QuickCuaStep: Decodable, Equatable, Sendable {
    public enum State: String, Decodable, Sendable {
        /// The Router works on it now.
        case working
        /// An earlier step of the run.
        case past
        case done
        case failed
        case stopped
    }

    public var copyText: String?
    public var text: String
    public var state: State
    /// The Task it belongs to, which a click on it opens.
    public var taskId: String?

    public init(text: String, state: State, taskId: String? = nil) {
        self.text = text
        self.state = state
        self.taskId = taskId
    }

    /// The run ends on it.
    public var isLast: Bool { state == .done || state == .failed || state == .stopped }
}

/// Main's account of a Quick CUA run: its steps, oldest first (the newest
/// few), how many requests are still being done, and the title of the Task the
/// newest of them runs as, once the Router named one.
public struct SkydiveControls: Decodable, Equatable, Sendable {
    public let paused: Bool
    public let micOn: Bool
    public let annotationsCount: Int
}

public struct QuickCuaAction: Decodable, Equatable, Sendable {
    public enum ID: String, Codable, Sendable {
        case openDebugSettings = "open_debug_settings"
        case switchLiveControl = "switch_live_control"
    }
    public let id: ID
    public let label: String
    public let primary: Bool?
}

public struct QuickCuaStatus: Equatable, Sendable {
    public var steps: [QuickCuaStep]
    public var running: Int
    /// One line, or nil: absent, empty or only white space.
    public var taskTitle: String?
    /// Skydive: the microphone's level, 0…1; nil from Live Control and the Router.
    public var level: Double?
    public var actions: [QuickCuaAction]
    /// Skydive: an action waiting for the person's Continue or Cancel.
    public var confirm: QuickCuaConfirm?
    public var speech: String?
    public var statusLabel: String?
    public var draft: String?
    public var drafts: [String]?
    public var draftSession: Int?
    public var draftNonce: Int?
    public var controls: SkydiveControls?

    public init(
        steps: [QuickCuaStep], running: Int, taskTitle: String? = nil, level: Double? = nil,
        actions: [QuickCuaAction] = [], confirm: QuickCuaConfirm? = nil, speech: String? = nil, statusLabel: String? = nil, controls: SkydiveControls? = nil,
        draft: String? = nil, drafts: [String]? = nil, draftSession: Int? = nil, draftNonce: Int? = nil
    ) {
        self.steps = steps
        self.running = running
        func singleLine(_ value: String?) -> String? {
            let line = value?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return line?.isEmpty == false ? line : nil
        }
        self.taskTitle = singleLine(taskTitle)
        self.statusLabel = singleLine(statusLabel)
        self.draft = draft
        self.drafts = drafts
        self.draftSession = draftSession
        self.draftNonce = draftNonce
        self.controls = controls
        let reply = speech?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.speech = reply?.isEmpty == false ? reply : nil
        self.level = level.map { min(max($0.isFinite ? $0 : 0, 0), 1) }
        self.actions = actions
        self.confirm = confirm
    }

    public static let none = QuickCuaStatus(steps: [], running: 0)

    /// Everything asked is over: the last step shows for a moment, then Quick CUA goes.
    public var finished: Bool { running == 0 && steps.last?.isLast == true }
}

/// An action Skydive waits on before it does it: what it is, and how long it still waits (`remainingMs` of `totalMs`)
/// before it lets it go on its own.
public struct QuickCuaConfirm: Decodable, Equatable, Sendable {
    public var id: String
    public var action: String
    public var remainingMs: Int
    public var totalMs: Int

    public init(id: String, action: String, remainingMs: Int, totalMs: Int) {
        self.id = id
        self.action = action
        self.remainingMs = max(remainingMs, 0)
        self.totalMs = max(totalMs, self.remainingMs)
    }

    private enum CodingKeys: String, CodingKey { case id, action, remainingMs, totalMs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            action: try c.decodeIfPresent(String.self, forKey: .action) ?? "",
            remainingMs: try c.decodeIfPresent(Int.self, forKey: .remainingMs) ?? 0,
            totalMs: try c.decodeIfPresent(Int.self, forKey: .totalMs) ?? 0
        )
    }

    /// What is left of the wait, 0…1.
    public var fraction: Double { totalMs > 0 ? Double(remainingMs) / Double(totalMs) : 0 }
    /// The whole seconds left, rounded up, as the card counts them.
    public var seconds: Int { (remainingMs + 999) / 1000 }
}

/// A modifier whose double tap opens Quick Chat, as Main names it.
public enum TapModifier: String, Decodable, Equatable, Sendable {
    case alt, control, meta, shift
}

/// Where live dictation's socket is (`/v1/comma/dictation`), and the one-use ticket that opens it.
public struct DictationTicket: Equatable, Sendable {
    public var url: String
    public var ticket: String

    public init(url: String, ticket: String) {
        self.url = url
        self.ticket = ticket
    }
}

public struct QuickChatStrings: Codable, Equatable, Sendable {
    /// Shown in the text area until the first words arrive.
    public var listening: String
    /// The buttons' labels for VoiceOver: close (Esc) and send (Return).
    public var close: String
    public var send: String
    /// While macOS downloads the speech model for the language.
    public var preparing: String
    public var microphoneDenied: String
    public var speechUnavailable: String
    /// The send failed; it waits in the Notch to be sent again.
    public var sendFailed: String
    /// Over the words while they are edited: a tap of the modifier (or the shortcut) listens again.
    public var resume: String
    /// Quick CUA's own words; English until Main sends them.
    public var cua: QuickCuaStrings?

    public init(
        listening: String, close: String, send: String, preparing: String,
        microphoneDenied: String, speechUnavailable: String, sendFailed: String, resume: String,
        cua: QuickCuaStrings? = nil
    ) {
        self.listening = listening
        self.close = close
        self.send = send
        self.preparing = preparing
        self.microphoneDenied = microphoneDenied
        self.speechUnavailable = speechUnavailable
        self.sendFailed = sendFailed
        self.resume = resume
        self.cua = cua
    }

    /// Until Main's `configure` arrives.
    public static let english = QuickChatStrings(
        listening: "Listening…",
        close: "Close",
        send: "Send",
        preparing: "Preparing speech recognition…",
        microphoneDenied: "Allow Comma to use the microphone in System Settings.",
        speechUnavailable: "Speech recognition is unavailable.",
        sendFailed: "Couldn’t send. Try again from the Notch.",
        resume: "Press ⌘ to continue"
    )
}

public struct QuickCuaStrings: Codable, Equatable, Sendable {
    /// The overlay's name, for VoiceOver: what is said is done on this Mac.
    public var label: String
    /// The capsule's label while it listens; the words themselves never show.
    public var listening: String
    /// While the Router has said no step yet.
    public var working: String
    /// The stop button's label for VoiceOver, and the line once it is pressed.
    public var stop: String
    /// The last step of a run that was stopped.
    public var stopped: String
    /// Skydive's confirmation card: its title and its two buttons; English until Main sends them.
    public var confirmTitle: String
    public var controls: [String: String]?
    public var confirmContinue: String
    public var confirmCancel: String

    public init(
        label: String, listening: String, working: String, stop: String, stopped: String,
        confirmTitle: String = "Confirm action", confirmContinue: String = "Continue", confirmCancel: String = "Cancel"
    ) {
        self.label = label
        self.listening = listening
        self.working = working
        self.stop = stop
        self.stopped = stopped
        self.confirmTitle = confirmTitle
        self.confirmContinue = confirmContinue
        self.confirmCancel = confirmCancel
    }

    private enum CodingKeys: String, CodingKey {
        case label, listening, working, stop, stopped, confirmTitle, confirmContinue, confirmCancel, controls
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let english = Self.english
        self.init(
            label: try c.decode(String.self, forKey: .label),
            listening: try c.decode(String.self, forKey: .listening),
            working: try c.decode(String.self, forKey: .working),
            stop: try c.decode(String.self, forKey: .stop),
            stopped: try c.decode(String.self, forKey: .stopped),
            confirmTitle: try c.decodeIfPresent(String.self, forKey: .confirmTitle) ?? english.confirmTitle,
            confirmContinue: try c.decodeIfPresent(String.self, forKey: .confirmContinue) ?? english.confirmContinue,
            confirmCancel: try c.decodeIfPresent(String.self, forKey: .confirmCancel) ?? english.confirmCancel
        )
        controls = try c.decodeIfPresent([String: String].self, forKey: .controls)
    }

    public static let english = QuickCuaStrings(
        label: "Quick Control Computer",
        listening: "Listening…",
        working: "Working…",
        stop: "Stop",
        stopped: "Stopped"
    )
}

/// QuickChatHost → Main, one JSON object per stdout line.
public enum HostEvent: Encodable, Equatable, Sendable {
    case ready
    /// Enter was pressed. Main shows the pending send while its clips finish.
    case preparing(requestId: String, text: String, update: Bool = false)
    /// Enter was pressed on this text; Main sends the Message and answers `result`.
    /// `audio` (M4A, base64 on the wire) is what the microphone heard after
    /// `draft`, for the server to transcribe; `text` is sent when it cannot.
    /// A prepared submit is valid only while Main still holds its pending send.
    case submit(
        requestId: String, text: String, draft: String, audio: Data?, prepared: Bool = false
    )
    /// One audio clip (M4A, base64). Send-time clips wait for transcription admission.
    case transcribe(clipId: String, audio: Data, waitForSlot: Bool = false)
    /// A ticket for live dictation, answered by the command of the same name.
    case dictationTicket(requestId: String)
    /// A pause still needs the final transcript. Main can request the first frame now.
    case cuaWarm(epoch: Int, draft: String? = nil)
    /// What was said up to a pause in Quick CUA, for the listening `epoch` it was said in: Main hands the words to
    /// the Router at once and answers `result`. `activeApp` names the frontmost non-Comma app, when known.
    case cuaSubmit(requestId: String, text: String, epoch: Int, activeApp: String? = nil)
    /// Quick CUA's stop button or Esc in listening `epoch`: what the Router is doing for that listening's workspace stops.
    case cuaStop(epoch: Int)
    /// A step's bubble was clicked: Main shows its Task.
    case cuaOpenTask(taskId: String)
    /// Quick CUA's listening `epoch` closed: Main may hang up the call it made for it.
    case cuaDismiss(epoch: Int)
    /// With `liveAudio`: an utterance begins, with what was heard just before it; its 16 kHz mono s16le PCM (base64)
    /// follows in 40 ms chunks, until it ends at its pause or is cancelled (nil: every one not yet run).
    case cuaAudioBegin(epoch: Int, commandId: String)
    case cuaAudioChunk(epoch: Int, pcm: String)
    case cuaAudioEnd(epoch: Int, commandId: String)
    case cuaAudioCancel(epoch: Int, commandId: String?)
    /// Skydive's card for action `commandId` was answered: Continue (`proceed`) or Cancel.
    case cuaConfirmReply(commandId: String, proceed: Bool)
    case cuaAction(epoch: Int, action: QuickCuaAction.ID)
    case cuaControl(epoch: Int, action: String, value: String)

    private enum CodingKeys: String, CodingKey {
        case type, requestId, text, draft, audio, clipId, prepared, update, waitForSlot, taskId, epoch, activeApp
        case commandId, pcm
        case action, value
        case proceed = "continue"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ready:
            try container.encode("ready", forKey: .type)
        case let .preparing(requestId, text, update):
            try container.encode("preparing", forKey: .type)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(text, forKey: .text)
            if update { try container.encode(true, forKey: .update) }
        case let .submit(requestId, text, draft, audio, prepared):
            try container.encode("submit", forKey: .type)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(text, forKey: .text)
            try container.encode(draft, forKey: .draft)
            try container.encodeIfPresent(audio, forKey: .audio)
            if prepared { try container.encode(true, forKey: .prepared) }
        case let .transcribe(clipId, audio, waitForSlot):
            try container.encode("transcribe", forKey: .type)
            try container.encode(clipId, forKey: .clipId)
            try container.encode(audio, forKey: .audio)
            if waitForSlot { try container.encode(true, forKey: .waitForSlot) }
        case let .dictationTicket(requestId):
            try container.encode("dictationTicket", forKey: .type)
            try container.encode(requestId, forKey: .requestId)
        case let .cuaWarm(epoch, draft):
            try container.encode("cuaWarm", forKey: .type)
            try container.encode(epoch, forKey: .epoch)
            if let draft, !draft.isEmpty { try container.encode(draft, forKey: .draft) }
        case let .cuaSubmit(requestId, text, epoch, activeApp):
            try container.encode("cuaSubmit", forKey: .type)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(text, forKey: .text)
            try container.encode(epoch, forKey: .epoch)
            if let activeApp, !activeApp.isEmpty { try container.encode(activeApp, forKey: .activeApp) }
        case let .cuaStop(epoch):
            try container.encode("cuaStop", forKey: .type)
            try container.encode(epoch, forKey: .epoch)
        case let .cuaOpenTask(taskId):
            try container.encode("cuaOpenTask", forKey: .type)
            try container.encode(taskId, forKey: .taskId)
        case let .cuaDismiss(epoch):
            try container.encode("cuaDismiss", forKey: .type)
            try container.encode(epoch, forKey: .epoch)
        case let .cuaAudioBegin(epoch, commandId), let .cuaAudioEnd(epoch, commandId):
            let begins = if case .cuaAudioBegin = self { true } else { false }
            try container.encode(begins ? "cuaAudioBegin" : "cuaAudioEnd", forKey: .type)
            try container.encode(epoch, forKey: .epoch)
            try container.encode(commandId, forKey: .commandId)
        case let .cuaAudioChunk(epoch, pcm):
            try container.encode("cuaAudioChunk", forKey: .type)
            try container.encode(epoch, forKey: .epoch)
            try container.encode(pcm, forKey: .pcm)
        case let .cuaAudioCancel(epoch, commandId):
            try container.encode("cuaAudioCancel", forKey: .type)
            try container.encode(epoch, forKey: .epoch)
            try container.encodeIfPresent(commandId, forKey: .commandId)
        case let .cuaAction(epoch, action):
            try container.encode("cuaAction", forKey: .type)
            try container.encode(epoch, forKey: .epoch)
            try container.encode(action, forKey: .action)
        case let .cuaControl(epoch, action, value):
            try container.encode("cuaControl", forKey: .type)
            try container.encode(epoch, forKey: .epoch)
            try container.encode(action, forKey: .action)
            try container.encode(value, forKey: .value)
        case let .cuaConfirmReply(commandId, proceed):
            try container.encode("cuaConfirmReply", forKey: .type)
            try container.encode(commandId, forKey: .commandId)
            try container.encode(proceed, forKey: .proceed)
        }
    }
}
