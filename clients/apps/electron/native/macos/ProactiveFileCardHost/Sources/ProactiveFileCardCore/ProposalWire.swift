import CoreGraphics
import Foundation

// Main's proposals in the Task (T) and ready-result (R) lanes: up to three rows,
// and the undo of a discarded draft, on one solid surface by the focused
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
    public var intentOnly: Bool
    public var intentEpoch: String
    public var sourceKind: String
    public var state: ProposalItemState?
    /// Why the action failed, shown in place of the subtitle while `state` is `failed`.
    public var statusText: String?
    /// How long the row stays while nothing holds it, in ms; the host keeps the time and
    /// says `proposalClosed` when it runs out. None: it stays until Main takes it away.
    public var autoDismissMs: Int?
    /// What the draft is (`comparison`, `summary`, `reply_draft`, `prd` or `prototype`), for its mark. None or
    /// one this host does not know: the artifact kind decides.
    public var deliverableFormat: String?
    /// The site the row was offered on (`docs.example.com`), for the menu's mute. None: no such choice.
    public var siteHost: String?

    public init(
        id: String, mailKey: String = "", lane: ProposalLane, title: String, subtitle: String = "",
        primaryActionLabel: String, dismissLabel: String = "", draftId: String? = nil, draftRev: Int? = nil,
        artifactKind: String? = nil, deliverableFormat: String? = nil, intentOnly: Bool = false,
        intentEpoch: String = "", sourceKind: String = "",
        state: ProposalItemState? = nil, statusText: String? = nil, autoDismissMs: Int? = nil,
        siteHost: String? = nil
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
        self.intentOnly = intentOnly
        self.intentEpoch = intentEpoch
        self.sourceKind = sourceKind
        self.state = state
        self.statusText = statusText
        self.autoDismissMs = autoDismissMs.flatMap { $0 > 0 ? $0 : nil }
        self.deliverableFormat = deliverableFormat.flatMap { $0.isEmpty ? nil : $0 }
        self.siteHost = siteHost.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// What the draft is, as the host draws it: Main's format when it is one the host knows,
    /// else the artifact kind's (a demo is a prototype; a document, a PRD).
    public var format: DeliverableFormat? {
        DeliverableFormat.of(deliverableFormat, artifactKind: artifactKind, lane: lane)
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
        case intentEpoch, sourceKind, state, statusText, autoDismissMs, siteHost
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
            autoDismissMs: try c.decodeIfPresent(Int.self, forKey: .autoDismissMs),
            siteHost: try c.decodeIfPresent(String.self, forKey: .siteHost)
        )
    }
}

/// What a ready draft is, for its mark.
public enum DeliverableFormat: String, Equatable, Sendable, CaseIterable {
    case comparison
    case summary
    case replyDraft = "reply_draft"
    case prd
    case prototype
    case image

    /// Main's format when the host knows it; else from the artifact kind, for R rows only.
    public static func of(_ wire: String?, artifactKind: String?, lane: ProposalLane) -> DeliverableFormat? {
        if let wire, let known = DeliverableFormat(rawValue: wire), known != .image { return known }
        guard lane == .result else { return nil }
        switch artifactKind {
        case "image": return .image
        case "demo": return .prototype
        default: return .prd
        }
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
    /// The text the person has selected in that window (Accessibility frame), when there is one:
    /// the rows go just below it (or above, without room), never over it.
    public var selectionRect: AnchorRect?
    /// The app's language for the host's own words (the menu, the preview): `zh…` or another.
    /// Empty: the system's.
    public var locale: String
    /// Main acts on the `···` menu's `pause_30m` (Pion says so; Electron's bridge does not, and its menu offers no
    /// pause that would do nothing).
    public var canPause: Bool

    public static let maxItems = 3

    public init(
        items: [ProposalItem], undo: ProposalUndo? = nil, anchorRect: AnchorRect, targetWindowNumber: Int = 0,
        appearance: CardAppearance = .system, selectionRect: AnchorRect? = nil, locale: String = "",
        canPause: Bool = false
    ) {
        self.items = Array(items.prefix(Self.maxItems))
        self.undo = undo
        self.anchorRect = anchorRect
        self.targetWindowNumber = targetWindowNumber
        self.appearance = appearance
        self.selectionRect = selectionRect.flatMap(\.usableSelection)
        self.locale = locale
        self.canPause = canPause
    }

    /// Nothing to show: no row and no undo.
    public var isEmpty: Bool { items.isEmpty && undo == nil }
}

extension AnchorRect {
    /// A selection the rows can stand beside: finite, with some width and height.
    var usableSelection: AnchorRect? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return self
    }
}

/// A ready draft opened in place of its row: the preview the row grows into.
public struct ProposalExpandedPreview: Equatable, Sendable {
    public var itemId: String
    public var mailKey: String
    public var draftId: String?
    public var draftRev: Int?
    public var title: String
    public var deliverableFormat: String?
    public var artifactKind: String?
    public var siteHost: String?
    /// The draft as Markdown (headings, lists, tables, paragraphs), as far as it has come.
    public var bodyMarkdown: String
    /// More is still coming: the actions that use the draft wait.
    public var streaming: Bool
    /// The server checked every cited section of this revision. Until then nothing leaves the preview.
    public var verified: Bool
    /// A refinement is on its way: the composer waits.
    public var steerBusy: Bool
    /// Why the last refinement did not land, in the app's language.
    public var steerError: String?
    /// Main can put the draft back where the person was writing. Until it says so, the preview offers no
    /// Insert back.
    public var canInsertBack: Bool

    public init(
        itemId: String, mailKey: String = "", draftId: String? = nil, draftRev: Int? = nil, title: String,
        deliverableFormat: String? = nil, artifactKind: String? = nil, siteHost: String? = nil,
        bodyMarkdown: String = "", streaming: Bool = false, verified: Bool = false,
        steerBusy: Bool = false, steerError: String? = nil, canInsertBack: Bool = false
    ) {
        self.canInsertBack = canInsertBack
        self.itemId = itemId
        self.mailKey = mailKey
        self.draftId = draftId.flatMap { $0.isEmpty ? nil : $0 }
        self.draftRev = draftRev.flatMap { $0 >= 1 ? $0 : nil }
        self.title = title
        self.deliverableFormat = deliverableFormat.flatMap { $0.isEmpty ? nil : $0 }
        self.artifactKind = artifactKind.flatMap { $0.isEmpty ? nil : $0 }
        self.siteHost = siteHost.flatMap { $0.isEmpty ? nil : $0 }
        self.bodyMarkdown = bodyMarkdown
        self.streaming = streaming
        self.verified = verified
        self.steerBusy = steerBusy
        self.steerError = steerError.flatMap { $0.isEmpty ? nil : $0 }
    }

    public var format: DeliverableFormat? {
        DeliverableFormat.of(deliverableFormat, artifactKind: artifactKind, lane: .result)
    }

    /// Copy, insert and Task take the draft only once it is whole, checked, and no refinement is on its way
    /// (as Main's `InlinePreview::unlocked`).
    public var actionsUnlocked: Bool { !streaming && verified && !steerBusy }

    /// Main's change to the preview on screen: only the fields it names change.
    public func updated(by patch: ProposalPreviewPatch) -> ProposalExpandedPreview {
        var next = self
        if let v = patch.draftRev { next.draftRev = v >= 1 ? v : next.draftRev }
        if let v = patch.title { next.title = v }
        if let v = patch.deliverableFormat { next.deliverableFormat = v.isEmpty ? nil : v }
        if let v = patch.siteHost { next.siteHost = v.isEmpty ? nil : v }
        if let v = patch.bodyMarkdown { next.bodyMarkdown = v }
        if let v = patch.appendMarkdown { next.bodyMarkdown += v }
        if let v = patch.streaming { next.streaming = v }
        if let v = patch.verified { next.verified = v }
        if let v = patch.steerBusy { next.steerBusy = v }
        if let v = patch.steerError { next.steerError = v.isEmpty ? nil : v }
        if let v = patch.canInsertBack { next.canInsertBack = v }
        return next
    }
}

/// The fields of `updateProposalPreview`: each one present replaces the preview's.
public struct ProposalPreviewPatch: Equatable, Sendable {
    public var itemId: String
    public var draftRev: Int?
    public var title: String?
    public var deliverableFormat: String?
    public var siteHost: String?
    public var bodyMarkdown: String?
    /// Words that arrived after `bodyMarkdown`, added at its end.
    public var appendMarkdown: String?
    public var streaming: Bool?
    public var verified: Bool?
    public var steerBusy: Bool?
    /// Empty clears it.
    public var steerError: String?
    public var canInsertBack: Bool?

    public init(
        itemId: String, draftRev: Int? = nil, title: String? = nil, deliverableFormat: String? = nil,
        siteHost: String? = nil, bodyMarkdown: String? = nil, appendMarkdown: String? = nil, streaming: Bool? = nil,
        verified: Bool? = nil, steerBusy: Bool? = nil, steerError: String? = nil,
        canInsertBack: Bool? = nil
    ) {
        self.canInsertBack = canInsertBack
        self.itemId = itemId
        self.draftRev = draftRev
        self.title = title
        self.deliverableFormat = deliverableFormat
        self.siteHost = siteHost
        self.bodyMarkdown = bodyMarkdown
        self.appendMarkdown = appendMarkdown
        self.streaming = streaming
        self.verified = verified
        self.steerBusy = steerBusy
        self.steerError = steerError
    }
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
    /// A ready draft's row grows in place into its preview (`showProposalPreview`).
    case showPreview(ProposalExpandedPreview)
    /// The preview on screen changes where it is: more words, its check, a refinement's state.
    case updatePreview(ProposalPreviewPatch)
    /// The preview goes back into its row.
    case collapsePreview
    /// Main put the preview's draft on the clipboard (`proposalCopied`): only then does Copy say Copied.
    case copied(itemId: String)

    private enum CodingKeys: String, CodingKey {
        case type, items, undoBanner, anchorRect, targetWindowNumber, appearance, immediate, selectionRect
        case selectionBounds, locale, canPause
        case itemId, mailKey, draftId, draftRev, title, deliverableFormat, artifactKind, siteHost, bodyMarkdown
        case appendMarkdown, streaming, verified, steerBusy, steerError, canInsertBack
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
                appearance: try c.decodeIfPresent(CardAppearance.self, forKey: .appearance) ?? .system,
                // `selectionBounds` is the Electron bridge's name for the same rectangle.
                selectionRect: (try? c.decodeIfPresent(AnchorRect.self, forKey: .selectionRect))
                    ?? (try? c.decodeIfPresent(AnchorRect.self, forKey: .selectionBounds)) ?? nil,
                locale: try c.decodeIfPresent(String.self, forKey: .locale) ?? "",
                canPause: try c.decodeIfPresent(Bool.self, forKey: .canPause) ?? false
            ))
        case "repositionProposals":
            self = .reposition(
                anchorRect: try c.decode(AnchorRect.self, forKey: .anchorRect),
                targetWindowNumber: try c.decodeIfPresent(Int.self, forKey: .targetWindowNumber)
            )
        case "hideProposals":
            self = .hide(immediate: try c.decodeIfPresent(Bool.self, forKey: .immediate) ?? false)
        case "showProposalPreview":
            self = .showPreview(ProposalExpandedPreview(
                itemId: try c.decode(String.self, forKey: .itemId),
                mailKey: try c.decodeIfPresent(String.self, forKey: .mailKey) ?? "",
                draftId: try c.decodeIfPresent(String.self, forKey: .draftId),
                draftRev: try c.decodeIfPresent(Int.self, forKey: .draftRev),
                title: try c.decodeIfPresent(String.self, forKey: .title) ?? "",
                deliverableFormat: try c.decodeIfPresent(String.self, forKey: .deliverableFormat),
                artifactKind: try c.decodeIfPresent(String.self, forKey: .artifactKind),
                siteHost: try c.decodeIfPresent(String.self, forKey: .siteHost),
                bodyMarkdown: try c.decodeIfPresent(String.self, forKey: .bodyMarkdown) ?? "",
                streaming: try c.decodeIfPresent(Bool.self, forKey: .streaming) ?? false,
                verified: try c.decodeIfPresent(Bool.self, forKey: .verified) ?? false,
                steerBusy: try c.decodeIfPresent(Bool.self, forKey: .steerBusy) ?? false,
                steerError: try c.decodeIfPresent(String.self, forKey: .steerError),
                canInsertBack: try c.decodeIfPresent(Bool.self, forKey: .canInsertBack) ?? false
            ))
        case "updateProposalPreview":
            self = .updatePreview(ProposalPreviewPatch(
                itemId: try c.decode(String.self, forKey: .itemId),
                draftRev: try c.decodeIfPresent(Int.self, forKey: .draftRev),
                title: try c.decodeIfPresent(String.self, forKey: .title),
                deliverableFormat: try c.decodeIfPresent(String.self, forKey: .deliverableFormat),
                siteHost: try c.decodeIfPresent(String.self, forKey: .siteHost),
                bodyMarkdown: try c.decodeIfPresent(String.self, forKey: .bodyMarkdown),
                appendMarkdown: try c.decodeIfPresent(String.self, forKey: .appendMarkdown),
                streaming: try c.decodeIfPresent(Bool.self, forKey: .streaming),
                verified: try c.decodeIfPresent(Bool.self, forKey: .verified),
                steerBusy: try c.decodeIfPresent(Bool.self, forKey: .steerBusy),
                steerError: try c.decodeIfPresent(String.self, forKey: .steerError),
                canInsertBack: try c.decodeIfPresent(Bool.self, forKey: .canInsertBack)
            ))
        case "collapseProposalPreview":
            self = .collapsePreview
        case "proposalCopied":
            let itemId = try c.decode(String.self, forKey: .itemId)
            guard !itemId.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .itemId, in: c, debugDescription: "Empty itemId")
            }
            self = .copied(itemId: itemId)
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
        case "showProposals", "repositionProposals", "hideProposals", "showProposalPreview", "updateProposalPreview",
             "collapseProposalPreview", "proposalCopied":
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
    /// The preview's own window: Main opens the draft there, apart from the rows.
    case popOut = "pop_out"
    /// The preview's Copy: Main copies the checked draft.
    case copyDraft = "copy_draft"
    /// The preview's Insert: Main puts the checked draft back where the person was writing.
    case insertBack = "insert_back"
    /// The preview's Task: Main makes a Task of the checked draft.
    case createTask = "create_task"
    /// A refinement of the draft: the person's own `instruction` from the composer.
    case steer
    /// The preview goes back into its row.
    case collapse
    /// The menu's Pause: no proposals for 30 minutes.
    case pause30m = "pause_30m"
    /// The menu's Mute: no proposals on `siteHost`.
    case muteSite = "mute_site"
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
    /// A refinement's words (`steer`), at most `maxInstructionBytes` in UTF-8; longer words are none, never cut.
    public var instruction: String?
    /// The site to mute (`mute_site`).
    public var siteHost: String?

    public init(
        action: ProposalActionKind, itemId: String? = nil, mailKey: String? = nil, draftId: String? = nil,
        draftRev: Int? = nil, rowGeneration: Int? = nil, instruction: String? = nil, siteHost: String? = nil
    ) {
        self.action = action
        self.itemId = itemId.flatMap { $0.isEmpty ? nil : $0 }
        self.mailKey = mailKey.flatMap { $0.isEmpty ? nil : $0 }
        self.draftId = draftId.flatMap { $0.isEmpty ? nil : $0 }
        self.draftRev = draftRev.flatMap { $0 >= 1 ? $0 : nil }
        self.rowGeneration = rowGeneration.flatMap { $0 >= 0 ? $0 : nil }
        self.instruction = instruction
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty || !Self.instructionFits($0) ? nil : $0 }
        self.siteHost = siteHost.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether refinement words (trimmed) are within what Main and the server take: `maxInstructionBytes` in UTF-8
    /// (`proactive_tr_endpoints.ex`: `nul_free?(instruction, 500)`; Main's `MAX_STEER_INSTRUCTION_BYTES`).
    public static func instructionFits(_ words: String) -> Bool {
        words.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count <= maxInstructionBytes
    }

    public static let maxInstructionBytes = 500

    /// One of the menu's or the preview's actions for `item`.
    public static func of(
        _ action: ProposalActionKind, _ item: ProposalItem, instruction: String? = nil
    ) -> ProposalAction {
        ProposalAction(
            action: action, itemId: item.id, mailKey: item.mailKey, draftId: item.draftId, draftRev: item.draftRev,
            instruction: instruction, siteHost: action == .muteSite ? item.siteHost : nil
        )
    }

    /// One of the preview's actions.
    public static func of(
        _ action: ProposalActionKind, _ preview: ProposalExpandedPreview, instruction: String? = nil
    ) -> ProposalAction {
        ProposalAction(
            action: action, itemId: preview.itemId, mailKey: preview.mailKey, draftId: preview.draftId,
            draftRev: preview.draftRev, instruction: instruction,
            siteHost: action == .muteSite ? preview.siteHost : nil
        )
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
        case type, action, itemId, mailKey, draftId, draftRev, rowGeneration, reason, items, instruction, siteHost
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
            try c.encodeIfPresent(action.instruction, forKey: .instruction)
            try c.encodeIfPresent(action.siteHost, forKey: .siteHost)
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

/// Which side of a selection the surface stands on.
public enum SelectionSide: Equatable, Sendable {
    case below, above
}

/// Where the proposal surface goes, in AppKit screen points (origin at the primary display's
/// bottom-left, y up), kept inside the visible part of the screen the window is mostly on
/// (12pt in from its edges):
///
/// - With the person's selection: 8pt below it, its left edge on the selection's (above it
///   when there is no room below), never over it.
/// - Without one: its bottom-right corner 16pt inside the focused window's.
public enum ProposalPlacementSolver {
    /// From the window's right and bottom edges to the rows.
    public static let windowInset: CGFloat = 16
    /// From the selection to the surface.
    public static let selectionGap: CGFloat = 8
    /// From the visible screen's edges.
    public static let screenInset: CGFloat = 12

    public static func place(
        stackSize: CGSize,
        window: CGRect,
        selection: CGRect? = nil,
        stayNearSelection: Bool = false,
        lockedSide: SelectionSide? = nil,
        requiredHeight: CGFloat = 0,
        screens: [(frame: CGRect, visibleFrame: CGRect)]
    ) -> Result<CGRect, CardSkipReason> {
        guard window.width > 0, window.height > 0,
              window.origin.x.isFinite, window.origin.y.isFinite,
              window.width.isFinite, window.height.isFinite,
              let screen = CardPlacementSolver.screen(for: window, among: screens)
        else { return .failure(.noScreen) }
        let visible = screen.visibleFrame.insetBy(dx: screenInset, dy: screenInset)
        guard visible.width >= stackSize.width, visible.height >= stackSize.height else { return .failure(.noRoom) }
        func clampX(_ x: CGFloat) -> CGFloat { min(max(x, visible.minX), visible.maxX - stackSize.width) }
        if let selection, selection.width > 0, selection.height > 0, selection.minX.isFinite, selection.minY.isFinite,
           selection.width.isFinite, selection.height.isFinite {
            let x = clampX(selection.minX)
            // A side already taken (a preview grown from a row there) is kept: never across the selection.
            if let lockedSide {
                let y = lockedSide == .below
                    ? selection.minY - selectionGap - stackSize.height
                    : selection.maxY + selectionGap
                let clamped = min(max(y, visible.minY), visible.maxY - stackSize.height)
                return .success(CGRect(x: x, y: clamped, width: stackSize.width, height: stackSize.height))
            }
            // AppKit y up: below the selection is under its minY. Each side only when the surface lies wholly
            // on the screen there, with room for `requiredHeight` too (the preview a row may grow into), so the
            // row stands where its preview fits.
            let need = max(stackSize.height, requiredHeight)
            let below = selection.minY - selectionGap - stackSize.height
            if selection.minY - selectionGap - need >= visible.minY, below + stackSize.height <= visible.maxY {
                return .success(CGRect(x: x, y: below, width: stackSize.width, height: stackSize.height))
            }
            let above = selection.maxY + selectionGap
            if above >= visible.minY, above + need <= visible.maxY {
                return .success(CGRect(x: x, y: above, width: stackSize.width, height: stackSize.height))
            }
            // No room on either side for what may grow there: the row still stands by the selection where
            // it fits itself.
            if requiredHeight > stackSize.height {
                // (wholly on the screen either way: a selection far off it names no side the row can stand on)
                if below >= visible.minY, below + stackSize.height <= visible.maxY {
                    return .success(CGRect(x: x, y: below, width: stackSize.width, height: stackSize.height))
                }
                if above >= visible.minY, above + stackSize.height <= visible.maxY {
                    return .success(CGRect(x: x, y: above, width: stackSize.width, height: stackSize.height))
                }
            }
            // No room on either side. A preview grown from a row by the selection stays by it, its top as near
            // the selection's foot as the screen lets it; anything else goes to the window's corner.
            if stayNearSelection {
                let y = min(max(below, visible.minY), visible.maxY - stackSize.height)
                return .success(CGRect(x: x, y: y, width: stackSize.width, height: stackSize.height))
            }
        }
        let x = clampX(window.maxX - windowInset - stackSize.width)
        let y = min(max(window.minY + windowInset, visible.minY), visible.maxY - stackSize.height)
        return .success(CGRect(origin: CGPoint(x: x, y: y), size: stackSize))
    }
}
