/// Where Quick Chat's sends go when the account has several workspaces. Each
/// Quick Chat starts at the one the app works in (Main's `target`); a click on
/// the target or Tab chooses the next, for its sends only: the app's own
/// workspace stays as it is. With one workspace nothing is shown or chosen.
/// While the team workspace the app worked in is gone (`lost`), the target
/// names it and nothing is sent until the person chooses another: the words
/// stay as they are.
public struct QuickChatTargets: Equatable, Sendable {
    public private(set) var items: [QuickChatTarget] = []
    /// The one the app works in; nil while none can take a send.
    public private(set) var fallback: String?
    /// The one this Quick Chat sends to.
    public private(set) var selected: String?
    public private(set) var lost: QuickChatLost?

    public init() {}

    /// Whether Quick Chat shows its target: the account has several workspaces, or the app's is gone.
    public var isShown: Bool { items.count > 1 || lost != nil }

    /// Return sends nothing: the app's workspace is gone and no other is chosen.
    public var blocksSend: Bool { lost != nil && selected == nil }

    /// The selected one's name, or the gone one's, while shown.
    public var label: String? {
        guard isShown else { return nil }
        guard let selected else { return lost?.label }
        return items.first { $0.id == selected }?.label
    }

    /// Main's list changed. A choice the list still has stays; any other falls back to Main's target.
    public mutating func update(_ items: [QuickChatTarget], target: String?, lost: QuickChatLost? = nil) {
        self.items = items
        self.lost = lost
        fallback = target.flatMap { id in items.contains { $0.id == id } ? id : nil }
        if let selected, items.contains(where: { $0.id == selected }) { return }
        selected = fallback
    }

    /// A new Quick Chat starts at the one the app works in.
    public mutating func reset() {
        selected = fallback
    }

    /// A click on the target or Tab: the next workspace, round to the first.
    public mutating func next() {
        guard isShown, !items.isEmpty else { return }
        let index = selected.flatMap { id in items.firstIndex { $0.id == id } } ?? -1
        selected = items[(index + 1) % items.count].id
    }
}
