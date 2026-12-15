import Foundation

/// The message box the card belongs to, as the Accessibility API reports its
/// frame: points from the top-left corner of the primary display, y down.
public struct AnchorRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// A picture shows its own pixels; any other file draws the paper icon.
public enum FileKind: String, Codable, Equatable, Sendable {
    case file
    case image
}

/// `attach`: the target app keeps a pasted file as an unsent draft, so the
/// primary button attaches it. `copy_or_drag`: any other target; the person
/// copies the file or drags it in, and the clipboard is never touched for them.
public enum ActionMode: String, Codable, Equatable, Sendable {
    case attach
    case copyOrDrag = "copy_or_drag"
}

public enum CardAppearance: String, Codable, Equatable, Sendable {
    case system
    case light
    case dark
}

/// How an anchored card sits against the box Main names.
public enum AnchorPlacement: Equatable, Sendable {
    /// On the box's top-right outer corner: a chat composer, whose outside is the conversation.
    case outside
    /// Inside the box's bottom-right corner, clear of the text already in it (`avoid`, in Accessibility
    /// coordinates; nil when unknown): a mail body, whose outside is the format bar and the To, Cc and Subject fields.
    case inside(avoid: AnchorRect?)
}

/// Where the card is placed: anchored to an Accessibility box, or floating in the focused window's bottom-right corner.
public enum CardPlacementSpec: Equatable, Sendable {
    case anchored(anchorRect: AnchorRect, placement: AnchorPlacement, targetWindowNumber: Int = 0)
    case windowCorner
}

/// Target for a `reposition` command.
public enum CardRepositionTarget: Equatable, Sendable {
    case anchored(anchorRect: AnchorRect, placement: AnchorPlacement? = nil)
    case windowCorner
}

public struct CardContent: Equatable, Sendable {
    public var cardId: String
    public var fileName: String
    /// The type as Main names it (`PDF`, `M4A`), written under the glyph.
    public var fileExtension: String
    public var fileKind: FileKind
    /// What a drag carries. The host never opens the file.
    public var filePath: String
    /// Why it is offered now, in one phrase Main localized ("Downloaded just now").
    public var reason: String
    /// Where it came from and how long ago, read to assistive tech with the name.
    public var sourceLabel: String
    public var ageLabel: String
    /// A picture's preview, made by Main. Nil draws the paper icon instead.
    public var thumbnailPNG: Data?
    public var actionMode: ActionMode
    public var primaryActionLabel: String
    public var placementSpec: CardPlacementSpec
    public var appearance: CardAppearance
    /// Settings' sample card: there is no file behind it, so it cannot be dragged.
    public var preview: Bool
    /// The card leaves by itself after this long without the pointer on one of
    /// its controls, and says `closed` with `timeout`. 0: it stays until hidden.
    public var autoDismissMs: Int
    /// The ×'s name for assistive tech, in the app's language. Empty: the host's own.
    public var dismissLabel: String

    /// A drag carries the file only when there is one: never for a preview,
    /// never an empty path (which would name the host's own folder).
    public var canDrag: Bool { !preview && !filePath.isEmpty }

    public init(
        cardId: String, fileName: String, fileExtension: String, fileKind: FileKind, filePath: String,
        reason: String, sourceLabel: String = "", ageLabel: String = "", thumbnailPNG: Data? = nil,
        actionMode: ActionMode, primaryActionLabel: String, placementSpec: CardPlacementSpec,
        appearance: CardAppearance = .system, preview: Bool = false, autoDismissMs: Int = 0, dismissLabel: String = ""
    ) {
        self.cardId = cardId
        self.fileName = fileName
        self.fileExtension = fileExtension
        self.fileKind = fileKind
        self.filePath = filePath
        self.reason = reason
        self.sourceLabel = sourceLabel
        self.ageLabel = ageLabel
        self.thumbnailPNG = thumbnailPNG
        self.actionMode = actionMode
        self.primaryActionLabel = primaryActionLabel
        self.placementSpec = placementSpec
        self.appearance = appearance
        self.preview = preview
        self.autoDismissMs = max(0, autoDismissMs)
        self.dismissLabel = dismissLabel
    }

    public init(
        cardId: String, fileName: String, fileExtension: String, fileKind: FileKind, filePath: String,
        reason: String, sourceLabel: String = "", ageLabel: String = "", thumbnailPNG: Data? = nil,
        actionMode: ActionMode, primaryActionLabel: String, anchorRect: AnchorRect,
        anchoring: AnchorPlacement = .outside, targetWindowNumber: Int = 0, appearance: CardAppearance = .system,
        preview: Bool = false, autoDismissMs: Int = 0, dismissLabel: String = ""
    ) {
        self.init(
            cardId: cardId, fileName: fileName, fileExtension: fileExtension, fileKind: fileKind, filePath: filePath,
            reason: reason, sourceLabel: sourceLabel, ageLabel: ageLabel, thumbnailPNG: thumbnailPNG,
            actionMode: actionMode, primaryActionLabel: primaryActionLabel,
            placementSpec: .anchored(anchorRect: anchorRect, placement: anchoring, targetWindowNumber: targetWindowNumber),
            appearance: appearance, preview: preview, autoDismissMs: autoDismissMs, dismissLabel: dismissLabel
        )
    }
}

/// Main → ProactiveFileCardHost, one JSON object per stdin line.
public enum CardCommand: Decodable, Equatable, Sendable {
    /// Shows a card, or replaces the one on screen.
    case show(CardContent)
    /// The box the card belongs to moved or grew: the card follows it, with no
    /// new entrance and no new `shown`.
    case reposition(cardId: String, target: CardRepositionTarget)

    public static func reposition(
        cardId: String, anchorRect: AnchorRect, anchoring: AnchorPlacement? = nil
    ) -> CardCommand {
        .reposition(cardId: cardId, target: .anchored(anchorRect: anchorRect, placement: anchoring))
    }
    /// The target turned out not to take attachments (or the file changed):
    /// the same card switches its button in place and says why in `notice`.
    case updateMode(cardId: String, actionMode: ActionMode, primaryActionLabel: String, notice: String?)
    /// A picture's preview arrived after the first frame: swap it in place without resetting interaction.
    case updateThumbnail(cardId: String, thumbnailPNG: Data)
    /// The moment passed; a hide for a card no longer on screen does nothing.
    /// `immediate`: gone in the same frame, with no exit.
    case hide(cardId: String, immediate: Bool)
    case quit

    private enum CodingKeys: String, CodingKey {
        case type, cardId, fileName, fileExtension, fileKind, filePath, reason, sourceLabel, ageLabel
        case thumbnailPngBase64, actionMode, primaryActionLabel, anchorRect, targetWindowNumber, appearance
        case notice, preview, autoDismissMs, dismissLabel, immediate, placement
    }

    private enum WirePlacement: Decodable {
        case windowCorner
        case inside(avoid: AnchorRect?)
        case outside

        private struct ObjectForm: Decodable {
            var kind: String
            var avoidRect: AnchorRect?
        }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let raw = try? single.decode(String.self)
            {
                switch raw {
                case "windowCorner":
                    self = .windowCorner
                case "inside":
                    self = .inside(avoid: nil)
                case "above", "below", "outside":
                    self = .outside
                default:
                    throw DecodingError.dataCorruptedError(
                        in: single, debugDescription: "Unknown placement \(raw)"
                    )
                }
                return
            }
            let obj = try ObjectForm(from: decoder)
            switch obj.kind {
            case "windowCorner":
                self = .windowCorner
            case "inside":
                self = .inside(avoid: obj.avoidRect)
            default:
                self = .outside
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "show":
            let thumbnail = try container.decodeIfPresent(String.self, forKey: .thumbnailPngBase64)
            let wirePlacement = try container.decodeIfPresent(WirePlacement.self, forKey: .placement)
            let placementSpec: CardPlacementSpec
            if case .windowCorner = wirePlacement {
                placementSpec = .windowCorner
            } else {
                let rect = try container.decode(AnchorRect.self, forKey: .anchorRect)
                let winNo = try container.decodeIfPresent(Int.self, forKey: .targetWindowNumber) ?? 0
                let anchorPlacement: AnchorPlacement = switch wirePlacement {
                case let .inside(avoid): .inside(avoid: avoid)
                case .outside, .none, .windowCorner: .outside
                }
                placementSpec = .anchored(anchorRect: rect, placement: anchorPlacement, targetWindowNumber: winNo)
            }
            self = .show(CardContent(
                cardId: try container.decode(String.self, forKey: .cardId),
                fileName: try container.decode(String.self, forKey: .fileName),
                fileExtension: try container.decodeIfPresent(String.self, forKey: .fileExtension) ?? "",
                fileKind: try container.decodeIfPresent(FileKind.self, forKey: .fileKind) ?? .file,
                filePath: try container.decode(String.self, forKey: .filePath),
                reason: try container.decodeIfPresent(String.self, forKey: .reason) ?? "",
                sourceLabel: try container.decodeIfPresent(String.self, forKey: .sourceLabel) ?? "",
                ageLabel: try container.decodeIfPresent(String.self, forKey: .ageLabel) ?? "",
                // A preview that does not decode draws the paper icon, as none would.
                thumbnailPNG: thumbnail.flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) },
                actionMode: try container.decode(ActionMode.self, forKey: .actionMode),
                primaryActionLabel: try container.decode(String.self, forKey: .primaryActionLabel),
                placementSpec: placementSpec,
                appearance: try container.decodeIfPresent(CardAppearance.self, forKey: .appearance) ?? .system,
                preview: try container.decodeIfPresent(Bool.self, forKey: .preview) ?? false,
                autoDismissMs: try container.decodeIfPresent(Int.self, forKey: .autoDismissMs) ?? 0,
                dismissLabel: try container.decodeIfPresent(String.self, forKey: .dismissLabel) ?? ""
            ))
        case "reposition":
            let cardId = try container.decode(String.self, forKey: .cardId)
            let wirePlacement = try container.decodeIfPresent(WirePlacement.self, forKey: .placement)
            if case .windowCorner = wirePlacement {
                self = .reposition(cardId: cardId, target: .windowCorner)
            } else {
                let rect = try container.decode(AnchorRect.self, forKey: .anchorRect)
                let anchorPlacement: AnchorPlacement? = switch wirePlacement {
                case let .inside(avoid): .inside(avoid: avoid)
                case .outside: .outside
                case .none, .windowCorner: nil
                }
                self = .reposition(cardId: cardId, target: .anchored(anchorRect: rect, placement: anchorPlacement))
            }
        case "updateMode":
            self = .updateMode(
                cardId: try container.decode(String.self, forKey: .cardId),
                actionMode: try container.decode(ActionMode.self, forKey: .actionMode),
                primaryActionLabel: try container.decode(String.self, forKey: .primaryActionLabel),
                notice: try container.decodeIfPresent(String.self, forKey: .notice)
            )
        case "updateThumbnail":
            let cardId = try container.decode(String.self, forKey: .cardId)
            let raw = try container.decode(String.self, forKey: .thumbnailPngBase64)
            guard !cardId.isEmpty,
                  !raw.isEmpty,
                  let data = Data(base64Encoded: raw, options: .ignoreUnknownCharacters),
                  !data.isEmpty
            else {
                throw DecodingError.dataCorruptedError(
                    forKey: .thumbnailPngBase64, in: container, debugDescription: "Invalid updateThumbnail"
                )
            }
            self = .updateThumbnail(cardId: cardId, thumbnailPNG: data)
        case "hide":
            self = .hide(
                cardId: try container.decode(String.self, forKey: .cardId),
                immediate: try container.decodeIfPresent(Bool.self, forKey: .immediate) ?? false
            )
        case "quit":
            self = .quit
        case let type:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: container, debugDescription: "Unknown command \(type)"
            )
        }
    }
}

/// What the person did with a card.
public enum CardAction: String, Codable, Equatable, Sendable {
    /// The primary button in `attach` mode: Main checks the target again and pastes.
    case attach
    /// The primary button in `copy_or_drag` mode: Main copies the file.
    case copy
    /// The file left the card in a drag; the drag carries it, not the clipboard.
    case dragStarted = "drag_started"
    /// The file drag was accepted by a drop target (`!operation.isEmpty`).
    case dragCompleted = "drag_completed"
    /// The file drag ended without a drop (`operation.isEmpty`).
    case dragCancelled = "drag_cancelled"
    /// The ×.
    case dismiss
}

/// Why a card never showed.
public enum CardSkipReason: String, Codable, Equatable, Sendable, Error {
    /// Above and below the box, the screen has no room that leaves the box uncovered.
    case noRoom = "no_room"
    /// The box has no usable frame, or there is no screen.
    case noScreen = "no_screen"
    /// Another window completely covered the panel (or the screen was locked/off-Space) before its first refresh.
    case occluded
    /// Neither WindowServer scroll-wheel masking nor PostEvent forwarding could be guaranteed.
    case scrollPassThroughUnavailable = "scroll_pass_through_unavailable"
}

/// Why a card that was on screen left it.
public enum CardCloseReason: String, Codable, Equatable, Sendable {
    /// Main hid it.
    case hidden
    /// Main showed another card in its place.
    case replaced
    /// The person pressed the ×.
    case dismissed
    /// It was left alone for `autoDismissMs`.
    case timeout
    /// The host quit (Main asked, or its input closed).
    case quit
    /// The box moved where the card has no room without covering it.
    case noRoom = "no_room"
    /// The box moved off every screen.
    case noScreen = "no_screen"
    /// Another window covered the panel before presentation.
    case occluded
    /// Scroll pass-through could no longer be guaranteed without PostEvent access.
    case scrollPassThroughUnavailable = "scroll_pass_through_unavailable"

    public init(_ skip: CardSkipReason) {
        switch skip {
        case .noRoom: self = .noRoom
        case .noScreen: self = .noScreen
        case .occluded: self = .occluded
        case .scrollPassThroughUnavailable: self = .scrollPassThroughUnavailable
        }
    }
}

/// ProactiveFileCardHost → Main, one JSON object per stdout line.
public enum CardEvent: Encodable, Equatable, Sendable {
    case ready
    /// Sent once per card on the display's first refresh callback after the panel is ordered in,
    /// only if the card is still current, ordered in, and unoccluded (`NSWindow.occlusionState.contains(.visible)`
    /// and no opaque window strictly above covers its content rect). If occluded before that callback, the host
    /// emits `skipped(.occluded)` instead; WindowServer pixel composition itself has no public completion hook.
    case shown(cardId: String)
    /// A `show` that never reached the screen.
    case skipped(cardId: String, reason: CardSkipReason)
    /// A shown card left the screen.
    case closed(cardId: String, reason: CardCloseReason)
    case action(cardId: String, action: CardAction)
    case ocrResult(requestId: String, text: String?)

    private enum CodingKeys: String, CodingKey {
        case type, cardId, action, reason, requestId, text
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ready:
            try container.encode("ready", forKey: .type)
        case let .shown(cardId):
            try container.encode("shown", forKey: .type)
            try container.encode(cardId, forKey: .cardId)
        case let .skipped(cardId, reason):
            try container.encode("skipped", forKey: .type)
            try container.encode(cardId, forKey: .cardId)
            try container.encode(reason, forKey: .reason)
        case let .closed(cardId, reason):
            try container.encode("closed", forKey: .type)
            try container.encode(cardId, forKey: .cardId)
            try container.encode(reason, forKey: .reason)
        case let .action(cardId, action):
            try container.encode("action", forKey: .type)
            try container.encode(cardId, forKey: .cardId)
            try container.encode(action, forKey: .action)
        case let .ocrResult(requestId, text):
            try container.encode("ocrResult", forKey: .type)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(text, forKey: .text)
        }
    }
}

public extension CardEvent {
    /// One line for stdout, keys in a fixed order.
    var line: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

public enum ProactivityOcrText {
    public static func normalize(_ lines: [String], maxChars: Int = 240) -> String {
        guard maxChars > 0 else { return "" }
        var seen: Set<String> = []
        var parts: [String] = []
        for raw in lines {
            let cleaned = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }
                .joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if cleaned.isEmpty || (cleaned.count <= 32 && !seen.insert(cleaned.lowercased()).inserted) { continue }
            parts.append(cleaned)
        }
        let joined = parts.joined(separator: " ")
        return joined.count <= maxChars ? joined : String(joined.prefix(maxChars))
    }
}
