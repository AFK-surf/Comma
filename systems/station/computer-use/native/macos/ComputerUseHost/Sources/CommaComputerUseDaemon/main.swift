import AppKit
import CUBackground
import CUShared
import Darwin
import Foundation

if #available(macOS 14.0, *) {
    MainActor.assumeIsolated {
        if CommandLine.arguments.contains("--prepare-app") {
            do {
                print(try StandaloneApplication.prepare().path)
            } catch {
                fputs("Could not install Comma Computer Use: \(error)\n", stderr)
                exit(1)
            }
        } else if StandaloneApplication.isNested(Bundle.main.bundleURL) {
            fputs("Run --prepare-app and open the returned application before using Computer Use.\n", stderr)
            exit(1)
        } else if CommandLine.arguments.contains("--proactivity-sensor") {
            // The light focus sensor of the proactive file card: its own process and runtime, never the daemon's.
            startProactivitySensor()
        } else if CommandLine.arguments.contains("--proactivity-accessibility-prompt") {
            // Settings › Proactivity asks for Accessibility only: the system's own trust prompt for this helper, then
            // the Accessibility pane. Never the Computer Use permission window, never Screen Recording.
            promptProactivityAccessibility()
        } else if CommandLine.arguments.contains("--permissions-status") {
            do {
                var permissions = commaPermissionInfo(PermissionStatusProbe.report())
                let trusted = permissions.accessibility
                permissions.accessibility = PermissionGuideVariant.current.hasFullAccessibility(
                    trusted: trusted, postsEvents: CGPreflightPostEventAccess()
                )
                if trusted, !permissions.accessibility { permissions.chosenAppsOnly = true }
                let response = CommaComputerUseResponse.success(permissions: permissions)
                let data = try JSONEncoder().encode(response)
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data([0x0A]))
            } catch {
                fputs("Could not encode permission status.\n", stderr)
                exit(1)
            }
        } else {
            startCommaComputerUseDaemon()
        }
    }
} else {
    fputs("CommaComputerUseDaemon requires macOS 14 or newer.\n", stderr)
    exit(1)
}

@available(macOS 14.0, *)
@MainActor
private func startCommaComputerUseDaemon() {
    signal(SIGPIPE, SIG_IGN)

    let app = NSApplication.shared
    let delegate = CommaComputerUseDaemonAppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

@available(macOS 14.0, *)
@MainActor
private final class CommaComputerUseDaemonAppDelegate: NSObject, NSApplicationDelegate {
    private var socketServer: CommaComputerUseSocketServer?
    private var permissionWindow: PermissionAuthWindowController?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let environment = ProcessInfo.processInfo.environment
        let authToken = commaComputerUseAuthToken(environment: environment)
        if CommandLine.arguments.contains("--permissions-ui") {
            let window = PermissionAuthWindowController()
            window.onClose = { NSApplication.shared.terminate(nil) }
            permissionWindow = window
            window.show()
            return
        }
        let socketPath = commaComputerUseSocketPath(environment: environment)
        guard !authToken.isEmpty else {
            fputs("Failed to start daemon: COMMA_COMPUTER_USE_AUTH_TOKEN is required.\n", stderr)
            NSApplication.shared.terminate(nil)
            return
        }

        DaemonPermissionBridge.shared = PermissionFlowBridge()
        SessionRegistry.shared.registerBackground(
            factory: { BackgroundModeRuntime() },
            help: ComputerUseCLI.agentUsage
        )

        let socketServer = CommaComputerUseSocketServer(socketPath: socketPath, authToken: authToken)
        self.socketServer = socketServer
        socketServer.onShutdownRequested = {
            requestDaemonShutdown()
        }
        socketServer.onSocketLost = {
            fputs("The socket path no longer names this daemon: this daemon ends.\n", stderr)
            requestDaemonShutdown()
        }
        socketServer.onRemoteUserHold = { held in
            // Flip the lock-protected flag and bump the snapshot invalidation epoch synchronously
            // on the socket queue so in-flight @MainActor batches abort immediately without waiting
            // for MainActor drain, then sync the Notch UI asynchronously on MainActor.
            SessionRegistry.shared.setRemoteUserHold(held)
            ComputerUseSnapshotStore.invalidateAll()
            Task { @MainActor in
                let currentHeld = SessionRegistry.shared.heldByRemoteUser
                if !currentHeld {
                    SessionRegistry.shared.touchActiveSessionActivity()
                }
                BackgroundModeRuntime.applyRemoteUserHold()
            }
        }
        socketServer.onRequest = { [weak self] request in
            guard let self else { return .failure("Daemon shutting down") }
            return await self.handle(request)
        }

        do {
            try socketServer.start()
        } catch {
            fputs("Failed to start daemon: \(error)\n", stderr)
            NSApplication.shared.terminate(nil)
        }

        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .utility))
            source.setEventHandler { requestDaemonShutdown() }
            source.resume()
            signalSources.append(source)
        }
    }

    private func handle(_ request: CommaComputerUseRequest) async -> CommaComputerUseResponse {
        switch request.kind {
        case let .control(control):
            return await handleControl(control)
        case let .action(action):
            return await handleAction(
                action,
                display: request.display,
                thinking: request.thinking,
                sessionId: request.sessionId
            )
        }
    }

    private func handleControl(_ control: String) async -> CommaComputerUseResponse {
        switch control.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "hello":
            return .success(message: "comma-computer-use-daemon")

        case "open-permission-flow":
            let message = SessionRegistry.shared.openPermissionFlow()
            return await .success(message: message, permissions: commaPermissionInfo(permissionReport()))

        case "permissions-status":
            let report = await permissionReport()
            return .success(text: report.pretty(), permissions: commaPermissionInfo(report))

        case "shutdown":
            return .success()

        default:
            return .failure("Unsupported computer_use control: \(control)")
        }
    }

    private func handleAction(
        _ action: CommaComputerUseAction,
        display: Int?,
        thinking: String?,
        sessionId: String?
    ) async -> CommaComputerUseResponse {
        let effectiveSessionID: String? = (sessionId?.isEmpty == false) ? sessionId : nil
        switch action.name {
        case "start":
            if let requestedMode = action.string("mode")?.trimmingCharacters(in: .whitespacesAndNewlines),
               !requestedMode.isEmpty,
               requestedMode != ModeKind.background.rawValue
            {
                return .failure("Computer Use runs in background mode only (mode=\(requestedMode) was removed)")
            }
            let apps = action.stringArray("apps")
            let title = action.string("title")
            let virtualDesktop = action.bool("virtual_desktop")
            let control = SessionControl(
                op: .start,
                mode: .background,
                background: BackgroundStartArgs(
                    apps: apps,
                    title: title,
                    virtualDesktop: virtualDesktop
                ),
                sessionId: effectiveSessionID
            )
            return await .fromDaemonResponse(SessionRegistry.shared.handle(session: control))

        case "end", "stop":
            return await .fromDaemonResponse(
                SessionRegistry.shared.handle(
                    session: SessionControl(op: .stop, sessionId: effectiveSessionID)
                )
            )

        case "status":
            return await .success(
                text: SessionRegistry.shared.sessionStatusJSON(for: effectiveSessionID),
                permissions: commaPermissionInfo(permissionReport())
            )

        case "permissions_status":
            let report = await permissionReport()
            return .success(text: report.pretty(), permissions: commaPermissionInfo(report))

        case "mode_help":
            if let help = SessionRegistry.shared.helpText(for: .background) {
                return .success(text: help)
            }
            return .failure("No help registered for mode=background")

        default:
            if let thinking, !thinking.isEmpty {
                SessionRegistry.shared.recordThinking(thinking, sessionId: effectiveSessionID)
            }
            do {
                let argv = try commaArgv(for: action, display: display, thinking: thinking)
                return await .fromDaemonResponse(
                    SessionRegistry.shared.handle(action: argv, sessionId: effectiveSessionID)
                )
            } catch {
                return .failure("\(error)")
            }
        }
    }

    /// Starts a process from macOS 27.3. Only for a request that asks for the permissions, never for each action.
    private func permissionReport() async -> PermissionStatusReport {
        await PermissionStatusProbe.report(freshProbe: PermissionAuthViewModel.systemFreshProbe)
    }

    fileprivate func shutdown() {
        socketServer?.stop()
        SessionRegistry.shared.deactivateIfActive()
        DaemonCursor.shared.tearDown()
        NSApplication.shared.terminate(nil)
    }
}

@available(macOS 14.0, *)
private func requestDaemonShutdown() {
    DispatchQueue.main.async {
        (NSApplication.shared.delegate as? CommaComputerUseDaemonAppDelegate)?.shutdown()
    }
    // A main thread that does not run the shutdown (a stuck action) cannot keep the process.
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) {
        _exit(0)
    }
}

private func commaComputerUseSocketPath(environment: [String: String]) -> String {
    if let path = environment["COMMA_COMPUTER_USE_SOCKET_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !path.isEmpty {
        return path
    }
    return NSTemporaryDirectory()
        .appending("comma-computer-use")
        .appending("/")
        .appending("computeruse.sock")
}

private func commaComputerUseAuthToken(environment: [String: String]) -> String {
    environment["COMMA_COMPUTER_USE_AUTH_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

private func commaPermissionInfo(_ report: PermissionStatusReport) -> CommaComputerUsePermissionInfo {
    var accessibility = false
    var screenRecording = false
    for status in report.statuses {
        switch status.pane {
        case .accessibility:
            accessibility = status.granted
        case .screenRecording:
            screenRecording = status.granted
        }
    }
    return CommaComputerUsePermissionInfo(
        accessibility: accessibility,
        screenRecording: screenRecording
    )
}

private func commaArgv(
    for action: CommaComputerUseAction,
    display: Int?,
    thinking: String?
) throws -> [String] {
    let name = action.name
    if let argv = try backgroundArgv(for: action) {
        return argv
    }
    switch name {
    case "get_screenshot", "screenshot":
        return withDisplay(["screenshot"], display: display)
    case "get_screen_size", "screen_size":
        return withDisplay(["screen-size"], display: display)
    case "get_cursor_position", "cursor_position":
        return withDisplay(["cursor-position"], display: display)
    case "zoom":
        return try withDisplay([
            "zoom",
            "--x1", action.requiredString("x1"),
            "--y1", action.requiredString("y1"),
            "--x2", action.requiredString("x2"),
            "--y2", action.requiredString("y2"),
        ], display: display)
    case "click", "left_click", "right_click", "middle_click":
        var argv = try [
            "click",
            "--x", action.requiredString("x"),
            "--y", action.requiredString("y"),
            "--button", mouseButton(for: name),
        ]
        if let count = action.string("count") {
            argv += ["--count", count]
        }
        return withDisplay(argv, display: display)
    case "double_click":
        return try withDisplay([
            "click",
            "--x", action.requiredString("x"),
            "--y", action.requiredString("y"),
            "--button", "left",
            "--count", "2",
        ], display: display)
    case "triple_click":
        return try withDisplay([
            "click",
            "--x", action.requiredString("x"),
            "--y", action.requiredString("y"),
            "--button", "left",
            "--count", "3",
        ], display: display)
    case "mouse_move":
        return try withDisplay([
            "mouse-move",
            "--x", action.requiredString("x"),
            "--y", action.requiredString("y"),
        ], display: display)
    case "left_click_drag":
        return try withDisplay([
            "drag",
            "--from-x", action.requiredString("from_x"),
            "--from-y", action.requiredString("from_y"),
            "--to-x", action.requiredString("to_x"),
            "--to-y", action.requiredString("to_y"),
            "--button", "left",
        ], display: display)
    case "drag":
        return try withDisplay([
            "drag",
            "--from-x", action.requiredString("from_x"),
            "--from-y", action.requiredString("from_y"),
            "--to-x", action.requiredString("to_x"),
            "--to-y", action.requiredString("to_y"),
            "--button", action.optionalString("button") ?? "left",
        ], display: display)
    case "left_mouse_down":
        return try withDisplay([
            "mouse-down",
            "--x", action.requiredString("x"),
            "--y", action.requiredString("y"),
            "--button", "left",
        ], display: display)
    case "left_mouse_up":
        return try withDisplay([
            "mouse-up",
            "--x", action.requiredString("x"),
            "--y", action.requiredString("y"),
            "--button", "left",
        ], display: display)
    case "scroll":
        return try withDisplay([
            "scroll",
            "--x", action.requiredString("x"),
            "--y", action.requiredString("y"),
            "--direction", action.requiredString("direction"),
            "--amount", action.optionalString("amount") ?? "3",
        ], display: display)
    case "key":
        return try ["press-key", "--key", action.requiredString("combo")]
    case "type":
        return try ["type-text", "--text", action.requiredString("text")]
    case "hold_key":
        return try [
            "hold-key",
            "--key", action.requiredString("key"),
            "--seconds", action.requiredString("duration"),
        ]
    case "wait", "wait_action":
        return ["wait", "--seconds", action.optionalString("duration") ?? "1"]
    case "focus":
        return try ["focus", "--app", action.requiredString("app")]
    case "thinking":
        return [
            "thinking",
            "--text", action.optionalString("text") ?? thinking ?? "",
        ]
    case "list_applications", "list-applications":
        return ["list-applications"]
    case "list_windows", "list-windows":
        return ["list-windows"]
    default:
        throw CommaComputerUseRequestError("unsupported computer_use action \(name)")
    }
}

/// Background-mode actions address a snapshot from `get_app_state`. The
/// names `click`, `scroll` and `drag` exist in both modes; a `snapshot_id`
/// selects the background form. Returns nil for foreground actions.
private func backgroundArgv(for action: CommaComputerUseAction) throws -> [String]? {
    let snapshotID = action.optionalString("snapshot_id")
    func element(_ argv: inout [String], required: Bool) throws {
        if required {
            argv += try ["--element-index", action.requiredString("element_index")]
        } else if let index = action.optionalString("element_index") {
            argv += ["--element-index", index]
        }
    }
    func appendOutputFlags(_ argv: inout [String]) {
        if let screenshot = action.bool("screenshot") {
            argv += ["--screenshot", screenshot ? "true" : "false"]
        }
        if let full = action.bool("full") {
            argv += ["--full", full ? "true" : "false"]
        }
        if action.bool("no_help") == true {
            argv.append("--no-help")
        }
    }
    func appendTarget(_ argv: inout [String]) throws {
        if action.optionalString("element_index") != nil {
            try element(&argv, required: true)
        } else {
            argv += try ["--x", action.requiredString("x"), "--y", action.requiredString("y")]
        }
    }
    switch action.name {
    case "press_global_key":
        return try ["press-global-key", "--key", action.requiredString("key")]
    case "point_to_ask":
        var argv = try ["point-to-ask", "--op", action.requiredString("op")]
        if let snapshotID, !snapshotID.isEmpty {
            argv += ["--snapshot-id", snapshotID]
        }
        if let index = action.optionalString("element_index"), !index.isEmpty {
            argv += ["--element-index", index]
        }
        if let x = action.optionalString("x"), !x.isEmpty {
            argv += ["--x", x]
        }
        if let y = action.optionalString("y"), !y.isEmpty {
            argv += ["--y", y]
        }
        if let w = action.optionalString("w"), !w.isEmpty {
            argv += ["--w", w]
        }
        if let h = action.optionalString("h"), !h.isEmpty {
            argv += ["--h", h]
        }
        if let text = action.verbatimString("text"), !text.isEmpty {
            argv += ["--text", text]
        }
        return argv
    case "get_app_state":
        var argv = try ["get-app-state", "--app", action.requiredString("app")]
        if let title = action.optionalString("window_title"), !title.isEmpty {
            argv += ["--window-title", title]
        }
        appendOutputFlags(&argv)
        return argv
    case "actions":
        guard let snapshotID, !snapshotID.isEmpty else {
            throw CommaComputerUseRequestError("'snapshot_id' is required; call get_app_state first")
        }
        guard let steps = action.args["steps"] as? [Any], !steps.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: steps),
              let json = String(data: data, encoding: .utf8)
        else {
            throw CommaComputerUseRequestError("'steps' must be a non-empty array")
        }
        var argv = ["actions", "--snapshot-id", snapshotID, "--steps-json", json]
        appendOutputFlags(&argv)
        return argv
    case "type_text", "set_value", "press_key", "perform_secondary_action":
        guard let snapshotID, !snapshotID.isEmpty else {
            throw CommaComputerUseRequestError("'snapshot_id' is required; call get_app_state first")
        }
        var argv = [action.name.replacingOccurrences(of: "_", with: "-"), "--snapshot-id", snapshotID]
        switch action.name {
        case "type_text":
            guard let text = action.verbatimString("text"), !text.isEmpty else {
                throw CommaComputerUseRequestError("'text' is required")
            }
            argv += ["--text", text]
            try element(&argv, required: false)
        case "set_value":
            // An empty value clears the field.
            guard let value = action.verbatimString("value") else {
                throw CommaComputerUseRequestError("'value' is required")
            }
            try element(&argv, required: true)
            argv += ["--value", value]
        case "press_key":
            argv += try ["--key", action.optionalString("key") ?? action.requiredString("combo")]
        default:
            try element(&argv, required: true)
            argv += try ["--action", action.requiredString("action")]
        }
        appendOutputFlags(&argv)
        return argv
    case "click", "left_click", "right_click", "middle_click", "double_click", "triple_click":
        guard let snapshotID, !snapshotID.isEmpty else { return nil }
        var argv = ["click", "--snapshot-id", snapshotID]
        try appendTarget(&argv)
        if let btn = action.optionalString("button"), !btn.isEmpty { argv += ["--button", btn] }
        else if action.name == "right_click" { argv += ["--button", "right"] }
        else if action.name == "middle_click" { argv += ["--button", "middle"] }
        if let c = action.optionalString("clicks") ?? action.optionalString("count"), !c.isEmpty { argv += ["--clicks", c] }
        else if action.name == "double_click" { argv += ["--clicks", "2"] }
        else if action.name == "triple_click" { argv += ["--clicks", "3"] }
        let mods = action.stringArray("modifiers")
        if !mods.isEmpty { argv += ["--modifiers", mods.joined(separator: ",")] }
        else if let m = action.optionalString("modifiers") ?? action.optionalString("modifier"), !m.isEmpty { argv += ["--modifiers", m] }
        appendOutputFlags(&argv)
        return argv
    case "hover", "mouse_move", "move":
        guard let snapshotID, !snapshotID.isEmpty else { return nil }
        var argv = ["hover", "--snapshot-id", snapshotID]
        try appendTarget(&argv)
        appendOutputFlags(&argv)
        return argv
    case "scroll":
        guard let snapshotID, !snapshotID.isEmpty else { return nil }
        var argv = ["scroll", "--snapshot-id", snapshotID]
        try appendTarget(&argv)
        argv += try ["--direction", action.requiredString("direction")]
        if let pages = action.optionalString("pages") ?? action.optionalString("amount"), !pages.isEmpty {
            argv += ["--pages", pages]
        }
        appendOutputFlags(&argv)
        return argv
    case "drag", "left_click_drag":
        guard let snapshotID, !snapshotID.isEmpty else { return nil }
        var argv = try [
            "drag", "--snapshot-id", snapshotID,
            "--from-x", action.requiredString("from_x"),
            "--from-y", action.requiredString("from_y"),
            "--to-x", action.requiredString("to_x"),
            "--to-y", action.requiredString("to_y"),
        ]
        appendOutputFlags(&argv)
        return argv
    default:
        return nil
    }
}

private func mouseButton(for actionName: String) -> String {
    switch actionName {
    case "right_click":
        return "right"
    case "middle_click":
        return "middle"
    default:
        return "left"
    }
}

private func withDisplay(_ argv: [String], display: Int?) -> [String] {
    // Board foreground runtime currently operates on the main display.
    // Keep accepting display in the outer protocol so the Go/Electron contract
    // remains stable while multi-display support is ported.
    argv
}
