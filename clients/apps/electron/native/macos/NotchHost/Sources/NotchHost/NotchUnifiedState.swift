import Foundation

/// Pure scene-selection and visibility state for `NotchHost`, combining
/// Electron's AirDrop, Settings preview, and Tasks.
struct NotchUnifiedState: Equatable {
    enum ActiveSurface: Equatable {
        case airDrop
        case preview
        case tasksOnly
        case generic
        case hidden
    }

    var hasElectronActivity: Bool = false
    var tasks: [CommaNotchScenePayloadTask] = []
    var hasAirDrop: Bool = false
    var hasPreview: Bool = false

    var activeSurface: ActiveSurface {
        if hasAirDrop { return .airDrop }
        if hasPreview { return .preview }
        if !tasks.isEmpty { return .tasksOnly }
        return hasElectronActivity ? .generic : .hidden
    }

    var effectiveHasActivity: Bool {
        activeSurface != .hidden
    }

    mutating func applyElectronHide() {
        hasElectronActivity = false
        tasks = []
        hasAirDrop = false
    }
}
