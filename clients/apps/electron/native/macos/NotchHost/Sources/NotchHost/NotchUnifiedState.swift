import Foundation

/// Pure scene-selection and visibility state for `NotchHost`, combining
/// Electron's AirDrop / Settings preview / Tasks with an optional bridged
/// Computer Use session.
struct NotchUnifiedState: Equatable {
    enum ActiveSurface: Equatable {
        case airDrop
        case preview
        case unifiedComputerUseAndTasks
        case computerUseOnly
        case tasksOnly
        case generic
        case hidden
    }

    var hasElectronActivity: Bool = false
    var tasks: [CommaNotchScenePayloadTask] = []
    var hasAirDrop: Bool = false
    var hasPreview: Bool = false
    var computerUse: NotchBridgeComputerUseState?
    var computerUseGeneration: UInt64 = 0

    var activeSurface: ActiveSurface {
        if hasAirDrop { return .airDrop }
        if hasPreview { return .preview }
        if let cu = computerUse, cu.active {
            return tasks.isEmpty ? .computerUseOnly : .unifiedComputerUseAndTasks
        }
        if !tasks.isEmpty { return .tasksOnly }
        return hasElectronActivity ? .generic : .hidden
    }

    var effectiveHasActivity: Bool {
        activeSurface != .hidden
    }

    var visibleInFullScreen: Bool {
        computerUse?.active == true
    }

    var excludedDisplayID: UInt32? {
        guard let cu = computerUse, cu.active else { return nil }
        return cu.virtualDisplayId
    }

    /// Computes what preview-frame rate the Computer Use daemon should encode.
    /// Returns `.hidden` whenever AirDrop or Settings preview covers CU, or no
    /// CU session is active, so the daemon burns zero CPU encoding unseen frames.
    func desiredBridgeVisibility(isExpanded: Bool) -> NotchBridgeVisibilityMode {
        guard let cu = computerUse, cu.active else { return .hidden }
        guard !hasAirDrop, !hasPreview else { return .hidden }
        return isExpanded ? .expanded : .compact
    }

    /// Applies an Electron `hide` command: clears Electron's Tasks and AirDrop
    /// without disturbing an active bridged Computer Use session.
    mutating func applyElectronHide() {
        hasElectronActivity = false
        tasks = []
        hasAirDrop = false
    }

    /// Applies a Computer Use state update fenced by `generation`.
    /// Returns `true` if the state changed (including first activation).
    @discardableResult
    mutating func applyComputerUseState(
        _ state: NotchBridgeComputerUseState,
        generation: UInt64
    ) -> Bool {
        guard generation >= computerUseGeneration else { return false }
        computerUseGeneration = generation
        if !state.active {
            let hadCU = computerUse != nil
            computerUse = nil
            return hadCU
        }
        var resolved = state
        if let existing = computerUse, existing.sessionId == resolved.sessionId, existing.isStopping {
            resolved.isStopping = true
        }
        let changed = computerUse != resolved
        computerUse = resolved
        return changed
    }

    /// Clears Computer Use state on socket EOF only if `generation` matches the
    /// active publisher, so a stale EOF from a replaced daemon cannot clear a newer one.
    @discardableResult
    mutating func applyComputerUseDisconnect(generation: UInt64) -> Bool {
        guard generation == computerUseGeneration else { return false }
        let hadCU = computerUse != nil
        computerUse = nil
        return hadCU
    }
}
