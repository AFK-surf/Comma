import AppIntents
import Foundation

/// Quick Control Computer from Shortcuts, Spotlight, Siri, the Action Button or a Control Center shortcut: opens Comma
/// on a call in `cua` mode with the computer's screen. Refused while Settings › Advanced › Debug › Quick Control
/// Computer is off.
struct QuickControlComputerIntent: AppIntent {
    static let title: LocalizedStringResource = "Quick Control Computer"
    static let description = IntentDescription("Starts a Comma call that controls your computer.")
    static let openAppWhenRun = true

    /// Installed by the app at launch; waits for the app to finish starting, then starts or opens the call.
    @MainActor static var start: (@MainActor () async -> CallController.QuickControlStart)?

    init() {}

    func perform() async throws -> some IntentResult {
        guard UserDefaults.standard.bool(forKey: DebugFeatureFlags.quickControlComputerKey) else {
            throw QuickControlComputerError.disabled
        }
        switch await Self.start?() ?? .signedOut {
        case .started: return .result()
        case .disabled: throw QuickControlComputerError.disabled
        case .signedOut: throw QuickControlComputerError.signedOut
        case .unavailable: throw QuickControlComputerError.unavailable
        case .noComputer: throw QuickControlComputerError.noComputer
        }
    }
}

enum QuickControlComputerError: Error, Equatable, CustomLocalizedStringResourceConvertible {
    case disabled, signedOut, unavailable, noComputer

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .disabled: "Quick Control Computer is off. Turn it on in Settings › Advanced › Debug."
        case .signedOut: "Sign in to Comma first."
        case .unavailable: "Calls aren’t available in this workspace."
        case .noComputer: "No computer is online. The call continues."
        }
    }
}

struct CommaAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: QuickControlComputerIntent(),
                    phrases: ["Quick Control Computer with \(.applicationName)", "Control my computer with \(.applicationName)"],
                    shortTitle: "Quick Control Computer", systemImageName: "desktopcomputer")
    }
}
