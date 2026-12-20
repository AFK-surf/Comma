import CoreGraphics
import Foundation

// Main's proposals in the Task (T) and ready-result (R) lanes: up to three rows,
// and the undo of a discarded draft, over one feathered field at the focused
// window's bottom-right corner. The file lane (CardCommand) is apart and unchanged.

/// Which lane a proposal is in.
public enum ProposalLane: String, Codable, Equatable, Sendable {
    /// A result drafted in the background (a PRD, held in memory), to preview.
    case result = "R"
    /// A Task the person may create.
    case task = "T"
}

/// What Main is doing with a proposal's action.
public enum ProposalItemState: String, Codable, Equatable, Sendable {
    /// The Task is being made: the action spins where it is and takes no press.
    case applying
    /// It was not made: the reason replaces the line under the title.
    case failed
    /// It was made: the row says so for a moment, and its action opens the Task.
    case created
}

/// One proposal row.
public struct ProposalItem: Equatable, Sendable, Identifiable {
    public var id: String
    public var mailKey: String
    public var lane: ProposalLane
    public var title: String
    public var subtitle: String
    public var primaryActionLabel: String
    /// The ×'s name for assistive tech, in the app's language. Empty: the host's own.
    public var dismissLabel: String
    public var draftId: String?
    public var draftRev: Int?
    public var artifactKind: String?
    public var deliverableFormat: String?
    public var intentOnly: Bool
    public var intentEpoch: String
    public var sourceKind: String
    public var state: ProposalItemState?
    /// Why the action failed, shown in place of the subtitle while `state` is `failed`.
    public var statusText: String?
    /// How long the row stays while nothing holds it, in ms; the host keeps the time and
    /// says `proposalClosed` when it runs out. None: it stays until Main takes it away.
    public var autoDismissMs: Int?

    public init(
        id: String, mailKey: String = "", lane: ProposalLane, title: String, subtitle: String = "",
        primaryActionLabel: String, dismissLabel: String = "", draftId: String? = nil, draftRev: Int? = nil,
        artifactKind: String? = nil, deliverableFormat: String? = nil, intentOnly: Bool = false,
        intentEpoch: String = "", sourceKind: String = "",
        state: ProposalItemState? = nil, statusText: String? = nil, autoDismissMs: Int? = nil
    ) {
        self.id = id
        self.mailKey = mailKey
        self.lane = lane
        self.title = title
        self.subtitle = subtitle
        self.primaryActionLabel = primaryActionLabel
        self.dismissLabel = dismissLabel
        self.draftId = draftId
        self.draftRev = draftRev
        self.artifactKind = artifactKind
        self.deliverableFormat = deliverableFormat
        self.intentOnly = intentOnly
        self.intentEpoch = intentEpoch
        self.sourceKind = sourceKind
        self.state = state
        self.statusText = statusText
        self.autoDismissMs = autoDismissMs.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The line under the title: why it failed while it has, else why it is offered.
    public var shownSubtitle: String {
        if state == .failed, let statusText, !statusText.isEmpty { return statusText }
        return subtitle
    }
}

extension ProposalItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id, mailKey, lane, title, subtitle, primaryActionLabel, dismissLabel, draftId, draftRev, artifactKind
        case deliverableFormat, intentOnly
        case intentEpoch, sourceKind, state, statusText, autoDismissMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            mailKey: try c.decodeIfPresent(String.self, forKey: .mailKey) ?? "",
            lane: try c.decode(ProposalLane.self, forKey: .lane),
            title: try c.decode(String.self, forKey: .title),
            subtitle: try c.decodeIfPresent(String.self, forKey: .subtitle) ?? "",
            primaryActionLabel: try c.decode(String.self, forKey: .primaryActionLabel),
            dismissLabel: try c.decodeIfPresent(String.self, forKey: .dismissLabel) ?? "",
            draftId: try c.decodeIfPresent(String.self, forKey: .draftId),
            draftRev: try c.decodeIfPresent(Int.self, forKey: .draftRev),
            artifactKind: try c.decodeIfPresent(String.self, forKey: .artifactKind),
            deliverableFormat: try c.decodeIfPresent(String.self, forKey: .deliverableFormat),
            intentOnly: try c.decodeIfPresent(Bool.self, forKey: .intentOnly) ?? false,
            intentEpoch: try c.decodeIfPresent(String.self, forKey: .intentEpoch) ?? "",
            sourceKind: try c.decodeIfPresent(String.self, forKey: .sourceKind) ?? "",
            // A state this host does not know yet draws the row as it is.
            state: (try? c.decodeIfPresent(ProposalItemState.self, forKey: .state)) ?? nil,
            statusText: try c.decodeIfPresent(String.self, forKey: .statusText),
            autoDismissMs: try c.decodeIfPresent(Int.self, forKey: .autoDismissMs)
        )
    }
}

/// The undo of a draft just discarded, for the rest of its window.
public struct ProposalUndo: Equatable, Sendable {
    public var draftId: String
    public var draftRev: Int?
    public var rowGeneration: Int?
    public var label: String
    public var undoLabel: String
    /// How long the undo still holds, from when this line arrives.
    public var remainingMs: Int

    public init(
        draftId: String, draftRev: Int? = nil, rowGeneration: Int? = nil, label: String, undoLabel: String,
        remainingMs: Int
    ) {
        self.draftId = draftId
        self.draftRev = draftRev
        self.rowGeneration = rowGeneration
        self.label = label
        self.undoLabel = undoLabel
        self.remainingMs = max(0, remainingMs)
    }
}

extension ProposalUndo: Decodable {
    private enum CodingKeys: String, CodingKey {
        case draftId, draftRev, rowGeneration, label, undoLabel, remainingMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            draftId: try c.decode(String.self, forKey: .draftId),
            draftRev: try c.decodeIfPresent(Int.self, forKey: .draftRev),
            rowGeneration: try c.decodeIfPresent(Int.self, forKey: .rowGeneration),
            label: try c.decode(String.self, forKey: .label),
            undoLabel: try c.decode(String.self, forKey: .undoLabel),
            remainingMs: try c.decode(Int.self, forKey: .remainingMs)
        )
    }
}

/// What the proposal rows show and where.
public struct ProposalsContent: Equatable, Sendable {
    /// At most `maxItems`; more than that and the first ones show.
    public var items: [ProposalItem]
    public var undo: ProposalUndo?
    /// The focused window (Accessibility frame: top-left origin, y down).
    public var anchorRect: AnchorRect
    /// That window; the rows stay just above it. 0: unknown.
    public var targetWindowNumber: Int
    public var appearance: CardAppearance

    public static let maxItems = 3

    public init(
        items: [ProposalItem], undo: ProposalUndo? = nil, anchorRect: AnchorRect, targetWindowNumber: Int = 0,
        appearance: CardAppearance = .system
    ) {
        self.items = Array(items.prefix(Self.maxItems))
        self.undo = undo
        self.anchorRect = anchorRect
        self.targetWindowNumber = targetWindowNumber
        self.appearance = appearance
    }

    /// Nothing to show: no row and no undo.
    public var isEmpty: Bool { items.isEmpty && undo == nil }
}

/// Main → host for the proposal rows.
public enum ProposalCommand: Decodable, Equatable, Sendable {
    /// Shows the rows, or updates the ones on screen in place.
    case show(ProposalsContent)
    /// The focused window moved or was resized: the rows stay on its corner, moved
    /// there in the same frame, with no new entrance. Only the geometry comes, so a
    /// window being dragged costs one small line a frame.
    case reposition(anchorRect: AnchorRect, targetWindowNumber: Int?)
    /// `immediate`: gone in the same frame, with no exit.
    case hide(immediate: Bool)

    private enum CodingKeys: String, CodingKey {
        case type, items, undoBanner, anchorRect, targetWindowNumber, appearance, immediate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "showProposals":
            self = .show(ProposalsContent(
                items: try c.decodeIfPresent([ProposalItem].self, forKey: .items) ?? [],
                undo: try c.decodeIfPresent(ProposalUndo.self, forKey: .undoBanner),
                anchorRect: try c.decode(AnchorRect.self, forKey: .anchorRect),
                targetWindowNumber: try c.decodeIfPresent(Int.self, forKey: .targetWindowNumber) ?? 0,
                appearance: try c.decodeIfPresent(CardAppearance.self, forKey: .appearance) ?? .system
            ))
        case "repositionProposals":
            self = .reposition(
                anchorRect: try c.decode(AnchorRect.self, forKey: .anchorRect),
                targetWindowNumber: try c.decodeIfPresent(Int.self, forKey: .targetWindowNumber)
            )
        case "hideProposals":
            self = .hide(immediate: try c.decodeIfPresent(Bool.self, forKey: .immediate) ?? false)
        case let type:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown command \(type)")
        }
    }
}

/// Any line from Main: the file lane's commands or the proposal rows'.
public enum HostCommand: Decodable, Equatable, Sendable {
    case card(CardCommand)
    case proposals(ProposalCommand)
    case ocrImage(requestId: String, path: String)

    private enum CodingKeys: String, CodingKey {
        case type, requestId, path
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "showProposals", "repositionProposals", "hideProposals":
            self = .proposals(try ProposalCommand(from: decoder))
        case "ocrImage":
            let requestId = try c.decode(String.self, forKey: .requestId)
            let path = try c.decode(String.self, forKey: .path)
            guard !requestId.isEmpty, requestId.utf8.count <= 64, !path.isEmpty, path.utf8.count <= 1024 else {
                throw DecodingError.dataCorruptedError(forKey: .path, in: c, debugDescription: "Invalid ocrImage")
            }
            self = .ocrImage(requestId: requestId, path: path)
        default:
            self = .card(try CardCommand(from: decoder))
        }
    }
}

/// What the person did with a proposal row.
public enum ProposalActionKind: String, Codable, Equatable, Sendable {
    /// An R row's action: Main opens the draft's preview.
    case preview
    /// A T row's action: Main creates the Task.
    case apply
    /// The ×.
    case dismiss
    /// The undo row's action: the discarded draft comes back.
    case undoDiscard = "undo_discard"
    /// A created Task's row: Main opens the Task in Comma.
    case openTask = "open_task"
}

/// One action, as Main reads it (file-card-host-bridge.ts): empty identifiers,
/// revisions below 1 and negative generations are left out.
public struct ProposalAction: Equatable, Sendable {
    public var action: ProposalActionKind
    public var itemId: String?
    public var mailKey: String?
    public var draftId: String?
    public var draftRev: Int?
    public var rowGeneration: Int?

    public init(
        action: ProposalActionKind, itemId: String? = nil, mailKey: String? = nil, draftId: String? = nil,
        draftRev: Int? = nil, rowGeneration: Int? = nil
    ) {
        self.action = action
        self.itemId = itemId.flatMap { $0.isEmpty ? nil : $0 }
        self.mailKey = mailKey.flatMap { $0.isEmpty ? nil : $0 }
        self.draftId = draftId.flatMap { $0.isEmpty ? nil : $0 }
        self.draftRev = draftRev.flatMap { $0 >= 1 ? $0 : nil }
        self.rowGeneration = rowGeneration.flatMap { $0 >= 0 ? $0 : nil }
    }

    /// The row's own action: an R row previews its draft, a T row creates its Task, and a
    /// row whose Task was created opens it.
    public static func primary(_ item: ProposalItem) -> ProposalAction {
        let action: ProposalActionKind =
            item.state == .created ? .openTask : item.lane == .result ? .preview : .apply
        return ProposalAction(
            action: action, itemId: item.id, mailKey: item.mailKey, draftId: item.draftId, draftRev: item.draftRev
        )
    }

    public static func dismiss(_ item: ProposalItem) -> ProposalAction {
        ProposalAction(
            action: .dismiss, itemId: item.id, mailKey: item.mailKey, draftId: item.draftId, draftRev: item.draftRev
        )
    }

    public static func undo(_ undo: ProposalUndo) -> ProposalAction {
        ProposalAction(
            action: .undoDiscard, draftId: undo.draftId, draftRev: undo.draftRev, rowGeneration: undo.rowGeneration
        )
    }
}

/// Why a row left the screen by itself.
public enum ProposalCloseReason: String, Encodable, Equatable, Sendable {
    /// Its `autoDismissMs` ran out while nothing held it.
    case timeout
}

/// A row's time as the pointer holds the rows: what it will have left when the pointer lets go.
public struct ProposalHeldTime: Encodable, Equatable, Sendable {
    public var itemId: String
    public var mailKey: String
    public var remainingMs: Int

    public init(itemId: String, mailKey: String, remainingMs: Int) {
        self.itemId = itemId
        self.mailKey = mailKey
        self.remainingMs = remainingMs
    }

    private enum CodingKeys: String, CodingKey {
        case itemId, mailKey, remainingMs
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(itemId, forKey: .itemId)
        if !mailKey.isEmpty { try c.encode(mailKey, forKey: .mailKey) }
        try c.encode(remainingMs, forKey: .remainingMs)
    }
}

/// Host → Main for the proposal rows, one JSON object per stdout line.
public enum ProposalEvent: Encodable, Equatable, Sendable {
    case action(ProposalAction)
    /// A row left by itself; Main forgets it only now.
    case closed(itemId: String, mailKey: String, reason: ProposalCloseReason)
    /// The pointer holds the rows: they are still up, with these times when it lets go
    /// (`proposalsHeld`, while it holds them, so Main's own end waits for them).
    case held([ProposalHeldTime])

    private enum CodingKeys: String, CodingKey {
        case type, action, itemId, mailKey, draftId, draftRev, rowGeneration, reason, items
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .action(action):
            try c.encode("proposalAction", forKey: .type)
            try c.encode(action.action, forKey: .action)
            try c.encodeIfPresent(action.itemId, forKey: .itemId)
            try c.encodeIfPresent(action.mailKey, forKey: .mailKey)
            try c.encodeIfPresent(action.draftId, forKey: .draftId)
            try c.encodeIfPresent(action.draftRev, forKey: .draftRev)
            try c.encodeIfPresent(action.rowGeneration, forKey: .rowGeneration)
        case let .closed(itemId, mailKey, reason):
            try c.encode("proposalClosed", forKey: .type)
            try c.encode(itemId, forKey: .itemId)
            if !mailKey.isEmpty { try c.encode(mailKey, forKey: .mailKey) }
            try c.encode(reason, forKey: .reason)
        case let .held(items):
            try c.encode("proposalsHeld", forKey: .type)
            try c.encode(items, forKey: .items)
        }
    }

    /// One line for stdout, keys in a fixed order.
    public var line: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Where the proposal rows go: their bottom-right corner 16pt inside the
/// focused window's, kept inside the visible part of the screen that window is
/// mostly on, in AppKit screen points (origin at the primary display's
/// bottom-left, y up).
public enum ProposalPlacementSolver {
    /// From the window's right and bottom edges to the rows.
    public static let windowInset: CGFloat = 16

    public static func place(
        stackSize: CGSize,
        window: CGRect,
        screens: [(frame: CGRect, visibleFrame: CGRect)]
    ) -> Result<CGRect, CardSkipReason> {
        guard window.width > 0, window.height > 0,
              window.origin.x.isFinite, window.origin.y.isFinite,
              window.width.isFinite, window.height.isFinite,
              let screen = CardPlacementSolver.screen(for: window, among: screens)
        else { return .failure(.noScreen) }
        let inset = CardPlacementSolver.screenInset
        let visible = screen.visibleFrame.insetBy(dx: inset, dy: inset)
        guard visible.width >= stackSize.width, visible.height >= stackSize.height else { return .failure(.noRoom) }
        let x = min(max(window.maxX - windowInset - stackSize.width, visible.minX), visible.maxX - stackSize.width)
        let y = min(max(window.minY + windowInset, visible.minY), visible.maxY - stackSize.height)
        return .success(CGRect(origin: CGPoint(x: x, y: y), size: stackSize))
    }
}
