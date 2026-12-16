@_exported import CUShared
import Foundation

public enum ComputerUseCLIError: Error, CustomStringConvertible, Equatable {
    case helpRequested
    case missingSubcommand
    case missingValue(String)
    case unknownSubcommand(String)
    case unknownPermissionAction(String)
    case unexpectedArgument(String)
    case invalidInteger(flag: String, value: String)
    case invalidDouble(flag: String, value: String)
    case invalidBool(flag: String, value: String)
    case invalidStepsJSON(String)

    public var description: String {
        switch self {
        case .helpRequested:
            ComputerUseCLI.usage
        case .missingSubcommand:
            "missing subcommand"
        case let .missingValue(flag):
            "missing value for \(flag)"
        case let .unknownSubcommand(command):
            "unknown subcommand: \(command)"
        case let .unknownPermissionAction(action):
            "unknown permissions action: \(action)"
        case let .unexpectedArgument(value):
            "unexpected argument: \(value)"
        case let .invalidInteger(flag, value):
            "invalid integer for \(flag): \(value)"
        case let .invalidDouble(flag, value):
            "invalid number for \(flag): \(value)"
        case let .invalidBool(flag, value):
            "invalid boolean for \(flag): \(value)"
        case let .invalidStepsJSON(message):
            "invalid steps JSON: \(message)"
        }
    }
}

public enum PermissionAction: Equatable, Sendable {
    /// Open the unified authorization window in the daemon. Non-blocking —
    /// the CLI returns immediately after the window is requested and the
    /// user drives the flow from there; poll with `.status`.
    case openUI
    /// Report the current TCC status for both required panes.
    case status
}

public struct ComputerUseOutputOptions: Equatable, Sendable {
    /// `nil` means automatic: capture screenshot on `get_app_state`, raw coordinate actions,
    /// or when the settled AX tree is empty/sparse (`<= 3` nodes).
    public var screenshot: Bool?
    /// When `true`, emit the full accessibility tree instead of an incremental diff.
    public var full: Bool
    /// When `false`, the caller will not prepend Help text so compact snapshots can use the wider budget.
    public var includeHelp: Bool

    public init(screenshot: Bool? = nil, full: Bool = false, includeHelp: Bool = true) {
        self.screenshot = screenshot
        self.full = full
        self.includeHelp = includeHelp
    }
}

public enum ComputerUseBatchStep: Equatable, Sendable {
    case click(elementIndex: Int?, x: Double?, y: Double?, button: MouseButton = .left, clicks: Int = 1, modifiers: [String] = [])
    case hover(elementIndex: Int?, x: Double?, y: Double?)
    case typeText(text: String, elementIndex: Int?)
    case setValue(elementIndex: Int, value: String)
    case pressKey(key: String)
    case scroll(elementIndex: Int?, x: Double? = nil, y: Double? = nil, direction: String, pages: Int)
    case performSecondaryAction(elementIndex: Int, action: String)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double)
    case wait(milliseconds: Int)

    public var opName: String {
        switch self {
        case .click: "click"
        case .hover: "hover"
        case .typeText: "type_text"
        case .setValue: "set_value"
        case .pressKey: "press_key"
        case .scroll: "scroll"
        case .performSecondaryAction: "perform_secondary_action"
        case .drag: "drag"
        case .wait: "wait"
        }
    }

    public var usesCoordinates: Bool {
        switch self {
        case let .click(elementIndex, x, y, _, _, _),
             let .hover(elementIndex, x, y),
             let .scroll(elementIndex, x, y, _, _):
            elementIndex == nil && x != nil && y != nil
        case .drag:
            true
        default:
            false
        }
    }
}

public enum PointToAskOp: String, Equatable, Sendable, CaseIterable {
    case open
    case hover
    case select
    case selectRegion = "select_region"
    case submit
    case state
    case cancel
}

public enum ComputerUseCLICommand: Equatable {
    case listApps
    case getAppState(app: String, windowTitle: String?)
    case click(snapshotID: String, elementIndex: Int?, x: Double?, y: Double?, button: MouseButton = .left, clicks: Int = 1, modifiers: [String] = [])
    case hover(snapshotID: String, elementIndex: Int?, x: Double?, y: Double?)
    case typeText(snapshotID: String, text: String, elementIndex: Int?)
    case setValue(snapshotID: String, elementIndex: Int, value: String)
    case pressKey(snapshotID: String, key: String)
    /// A chord for the whole system rather than one app.
    case pressGlobalKey(key: String)
    case pointToAsk(
        op: PointToAskOp,
        snapshotID: String?,
        elementIndex: Int?,
        x: Double?,
        y: Double?,
        w: Double?,
        h: Double?,
        text: String?
    )
    case scroll(snapshotID: String, elementIndex: Int?, x: Double? = nil, y: Double? = nil, direction: String, pages: Int)
    case performSecondaryAction(snapshotID: String, elementIndex: Int, action: String)
    case drag(snapshotID: String, fromX: Double, fromY: Double, toX: Double, toY: Double)
    case actions(snapshotID: String, steps: [ComputerUseBatchStep])
    case permissions(PermissionAction)
}

public enum ComputerUseCLI {
    public static let usage = """
    usage:
      <binary> start                                             # start the daemon (.app)
      <binary> stop                                              # stop the running daemon
      <binary> status                                            # report daemon status
      <binary> permissions                                       # open authorization window (non-blocking)
      <binary> permissions status                                # report TCC status for required panes
      <binary> list-apps
      <binary> get-app-state --app <name-or-bundle-id> [--window-title <substring>] [--screenshot <true|false>] [--full <true|false>]
      <binary> click --snapshot-id <id> [--element-index <n> | --x <px> --y <px>] [--button <left|right|middle>] [--clicks <1|2|3>] [--modifiers <csv>] [--screenshot <true|false>] [--full <true|false>]
      <binary> hover --snapshot-id <id> [--element-index <n> | --x <px> --y <px>] [--screenshot <true|false>] [--full <true|false>]
      <binary> type-text --snapshot-id <id> --text <text> [--element-index <n>] [--screenshot <true|false>] [--full <true|false>]
      <binary> set-value --snapshot-id <id> --element-index <n> --value <value> [--screenshot <true|false>] [--full <true|false>]
      <binary> press-key --snapshot-id <id> --key <combo> [--screenshot <true|false>] [--full <true|false>]
      <binary> press-global-key --key <combo>
      <binary> point-to-ask --op <open|hover|select|select_region|submit|state|cancel> [--snapshot-id <id>] [--element-index <n>] [--x <px> --y <px>] [--w <px> --h <px>] [--text <question>]
      <binary> scroll --snapshot-id <id> [--element-index <n> | --x <px> --y <px>] --direction <up|down|left|right> [--pages <1..20>] [--screenshot <true|false>] [--full <true|false>]
      <binary> perform-secondary-action --snapshot-id <id> --element-index <n> --action <label> [--screenshot <true|false>] [--full <true|false>]
      <binary> drag --snapshot-id <id> --from-x <px> --from-y <px> --to-x <px> --to-y <px> [--screenshot <true|false>] [--full <true|false>]
      <binary> actions --snapshot-id <id> --steps-json <json-array> [--screenshot <true|false>] [--full <true|false>]

    required permissions:
      accessibility, screen-recording

    notes:
      - Action subcommands require the daemon to be running; start it first with `start`.
      - get-app-state writes a snapshot file and screenshot, then returns a new snapshot id.
      - Action commands validate the snapshot fingerprint first; if the UI changed, they fail with a stale-state message.
      - click/drag coordinates are screenshot pixel coordinates from the snapshot image.
    """

    /// Help text rendered for agents coming in through the ComputerUse tool.
    /// Agents call `ComputerUse(action=<name>, args={...})`; the bridge turns
    /// snake_case keys into --kebab-case CLI flags, so this reference uses
    /// the snake_case form the agent sees.
    public static let agentUsage = """
    background mode actions. Call ComputerUse(action=<name>, thinking=<short step>, args={<key>: <value>, …}):

    Progress updates
      Keep progress explicit by passing top-level thinking in the same
      ComputerUse call as each state-changing action. Re-run get-app-state
      so the action uses a fresh snapshot. Background mode has no separate
      HUD thinking action, so do not use action=thinking here.

    Inspection
      list-apps            (no args) — running apps with pid + bundle id.
      get-app-state        app:string (name or bundle id), window_title?:string,
                           screenshot?:bool (default true)
                           — launches installed apps silently onto the virtual
                           desktop by default (or brings the target app to the
                           foreground when started with virtual_desktop: false),
                           captures a snapshot (accessibility tree + screenshot),
                           and returns a snapshot_id you reference below.

    Element actions (all require snapshot_id from the latest state; accept
    optional screenshot?:bool [default false on rich AX trees, auto true on
    coordinate actions or sparse trees] and full?:bool [default false, returns
    compact <app_state_diff>])
      actions              snapshot_id, steps:[{op, ...}] (1..20 sequential
                           steps settled once at the end — prefer this for
                           multi-step form fills, shortcuts, or click+type!)
                           Supported ops: click, hover, type_text, set_value,
                           press_key, scroll, perform_secondary_action, drag,
                           wait ({op:"wait", ms:200}).
      script               code:string, timeout_ms?:int (default 30000, max
                           110000) — isolated JS Code-Act runner for loops,
                           conditionals, and multi-step extraction in one turn
                           (globals: cua, log, sleep, help(); cua auto-tracks
                           lastSnapshotId and lastText).
      click                snapshot_id:string, element_index?:int OR x:int, y:int;
                           optional button?:"left"|"right"|"middle", clicks?:1..3,
                           modifiers?:["cmd","shift","opt","ctrl"].
      hover                snapshot_id:string, element_index?:int OR x:int, y:int
      type-text            snapshot_id, text:string, element_index?:int
      set-value            snapshot_id, element_index:int, value:string
      press-key            snapshot_id, key:string (e.g. "cmd+a")
      press-global-key     key:string — a chord with a modifier for the whole
                           system, as the keyboard sends it, so another app's
                           global shortcut fires.
      point-to-ask         op:"open"|"hover"|"select"|"select_region"|"submit"|"state"|"cancel",
                           optional snapshot_id/element_index or x/y (and w/h for select_region),
                           text for submit — drives Comma's real Point to Ask overlay on the physical screen.
      scroll               snapshot_id, element_index?:int OR x:int, y:int,
                           direction:"up"|"down"|"left"|"right", pages?:1..20
      perform-secondary-action
                           snapshot_id, element_index:int, action:string
      drag                 snapshot_id, from_x:int, from_y:int, to_x:int,
                           to_y:int

    Workflow
      1. get-app-state to obtain a snapshot_id, accessibility tree, and initial screenshot.
      2. Prefer actions (batch) for sequential steps and element_index over raw x/y.
      3. Every action returns a new snapshot_id plus <app_state_diff> (or full
         <app_state>); use that new snapshot_id directly without calling
         get-app-state again. Pass screenshot:true only when you need to inspect visuals.
      4. If any call fails with user_took_control (the user took control in Comma
         or paused/brought windows back from the Notch), stop calling actions
         immediately, tell the user you paused for them, and wait until they return
         control before calling get-app-state to refresh and continue.

    Background mode runs alongside the user: no app hiding, no dim mask.
    The user's pointer is untouched; a colored border briefly haloes the
    target window after each action.
    """

    public static let maxBatchSteps = 20

    public static func parse(arguments: [String]) throws -> ComputerUseCLICommand {
        try parseWithOptions(arguments: arguments).command
    }

    public static func parseWithOptions(
        arguments: [String]
    ) throws -> (command: ComputerUseCLICommand, options: ComputerUseOutputOptions) {
        guard let subcommand = arguments.first else {
            throw ComputerUseCLIError.missingSubcommand
        }

        if subcommand == "--help" || subcommand == "-h" {
            throw ComputerUseCLIError.helpRequested
        }

        if subcommand == "permissions" {
            return (try parsePermissions(positional: Array(arguments.dropFirst())), ComputerUseOutputOptions())
        }

        let flags = try parseFlags(arguments: Array(arguments.dropFirst()))
        let options = try ComputerUseOutputOptions(
            screenshot: optionalBool(flags, "--screenshot"),
            full: optionalBool(flags, "--full") ?? false,
            includeHelp: flags["--no-help"] == nil
        )

        let command: ComputerUseCLICommand
        switch subcommand {
        case "list-apps":
            command = .listApps
        case "get-app-state":
            command = try .getAppState(
                app: requiredString(flags, "--app"),
                windowTitle: flags["--window-title"]
            )
        case "click":
            command = try .click(
                snapshotID: requiredString(flags, "--snapshot-id"),
                elementIndex: optionalInt(flags, "--element-index"),
                x: optionalDouble(flags, "--x"),
                y: optionalDouble(flags, "--y"),
                button: parseButton(flags["--button"]),
                clicks: parseClicks(optionalInt(flags, "--clicks")),
                modifiers: parseModifiers(flags["--modifiers"])
            )
        case "hover":
            command = try .hover(
                snapshotID: requiredString(flags, "--snapshot-id"),
                elementIndex: optionalInt(flags, "--element-index"),
                x: optionalDouble(flags, "--x"),
                y: optionalDouble(flags, "--y")
            )
        case "type-text":
            command = try .typeText(
                snapshotID: requiredString(flags, "--snapshot-id"),
                text: requiredString(flags, "--text"),
                elementIndex: optionalInt(flags, "--element-index")
            )
        case "set-value":
            // An empty value clears the field.
            guard let value = flags["--value"] else {
                throw ComputerUseCLIError.missingValue("--value")
            }
            command = try .setValue(
                snapshotID: requiredString(flags, "--snapshot-id"),
                elementIndex: requiredInt(flags, "--element-index"),
                value: value
            )
        case "press-key":
            command = try .pressKey(
                snapshotID: requiredString(flags, "--snapshot-id"),
                key: requiredString(flags, "--key")
            )
        case "press-global-key":
            command = try .pressGlobalKey(key: requiredString(flags, "--key"))
        case "point-to-ask":
            command = try parsePointToAsk(flags)
        case "scroll":
            command = try .scroll(
                snapshotID: requiredString(flags, "--snapshot-id"),
                elementIndex: optionalInt(flags, "--element-index"),
                x: optionalDouble(flags, "--x"),
                y: optionalDouble(flags, "--y"),
                direction: parseDirection(requiredString(flags, "--direction")),
                pages: parsePages(optionalInt(flags, "--pages"))
            )
        case "perform-secondary-action":
            command = try .performSecondaryAction(
                snapshotID: requiredString(flags, "--snapshot-id"),
                elementIndex: requiredInt(flags, "--element-index"),
                action: requiredString(flags, "--action")
            )
        case "drag":
            command = try .drag(
                snapshotID: requiredString(flags, "--snapshot-id"),
                fromX: requiredDouble(flags, "--from-x"),
                fromY: requiredDouble(flags, "--from-y"),
                toX: requiredDouble(flags, "--to-x"),
                toY: requiredDouble(flags, "--to-y")
            )
        case "actions":
            let snapshotID = try requiredString(flags, "--snapshot-id")
            let rawJSON = try requiredString(flags, "--steps-json")
            let steps = try parseBatchSteps(json: rawJSON)
            command = .actions(snapshotID: snapshotID, steps: steps)
        default:
            throw ComputerUseCLIError.unknownSubcommand(subcommand)
        }
        return (command, options)
    }

    public static func parseBatchSteps(json: String) throws -> [ComputerUseBatchStep] {
        guard let data = json.data(using: .utf8),
              let rawArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            throw ComputerUseCLIError.invalidStepsJSON("expected a JSON array of step objects")
        }
        guard !rawArray.isEmpty else {
            throw ComputerUseCLIError.invalidStepsJSON("steps must not be empty")
        }
        guard rawArray.count <= maxBatchSteps else {
            throw ComputerUseCLIError.invalidStepsJSON("at most \(maxBatchSteps) steps are allowed")
        }
        return try rawArray.enumerated().map { idx, obj in
            try parseBatchStep(obj, stepNumber: idx + 1)
        }
    }

    private static func parseBatchStep(_ obj: [String: Any], stepNumber: Int) throws -> ComputerUseBatchStep {
        guard let rawOp = (obj["op"] as? String ?? obj["action"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_"),
            !rawOp.isEmpty
        else {
            throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber): missing 'op'")
        }
        /// nil when absent; a present value that is not a whole number fails the step instead of being dropped or truncated.
        func intVal(_ key: String) throws -> Int? {
            guard let raw = obj[key], !(raw is NSNull) else { return nil }
            if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
               n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue, abs(n.doubleValue) <= Double(Int32.max)
            {
                return n.intValue
            }
            if let s = raw as? String, let v = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return v }
            throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber) (\(rawOp)): '\(key)' must be an integer")
        }
        func doubleVal(_ key: String) -> Double? {
            if let n = obj[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
            if let s = obj[key] as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return nil
        }
        func reqInt(_ key: String) throws -> Int {
            guard let v = try intVal(key) else {
                throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber) (\(rawOp)): '\(key)' must be an integer")
            }
            return v
        }
        func reqDouble(_ key: String) throws -> Double {
            guard let v = doubleVal(key), v.isFinite else {
                throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber) (\(rawOp)): '\(key)' must be a number")
            }
            return v
        }
        func reqStr(_ key: String) throws -> String {
            guard let s = (obj[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
                throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber) (\(rawOp)): '\(key)' is required")
            }
            return s
        }
        func reqTarget(_ name: String) throws -> (Int?, Double?, Double?) {
            let (idx, x, y) = (try intVal("element_index"), doubleVal("x"), doubleVal("y"))
            if idx == nil, (x == nil || y == nil) {
                throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber) (\(name)): requires 'element_index' or 'x' and 'y'")
            }
            return (idx, x, y)
        }
        switch rawOp {
        case "click", "left_click", "right_click", "middle_click", "double_click", "triple_click":
            let (idx, x, y) = try reqTarget("click")
            let defaultBtn: MouseButton = rawOp == "right_click" ? .right : rawOp == "middle_click" ? .middle : .left
            let defaultClicks = rawOp == "double_click" ? 2 : rawOp == "triple_click" ? 3 : 1
            return try .click(
                elementIndex: idx, x: x, y: y,
                button: obj["button"].map(parseButton) ?? defaultBtn,
                clicks: parseClicks(intVal("clicks") ?? intVal("count") ?? defaultClicks),
                modifiers: parseModifiers(obj["modifiers"] ?? obj["modifier"])
            )
        case "hover", "mouse_move", "move":
            let (idx, x, y) = try reqTarget("hover")
            return .hover(elementIndex: idx, x: x, y: y)
        case "type_text":
            guard let text = obj["text"] as? String, !text.isEmpty else {
                throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber) (type_text): 'text' is required")
            }
            return try .typeText(text: text, elementIndex: intVal("element_index"))
        case "set_value":
            guard let value = obj["value"] as? String else {
                throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber) (set_value): 'value' is required")
            }
            return try .setValue(elementIndex: reqInt("element_index"), value: value)
        case "press_key":
            let key = (obj["key"] as? String ?? obj["combo"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !key.isEmpty else {
                throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber) (press_key): 'key' is required")
            }
            return .pressKey(key: key)
        case "scroll":
            let (idx, x, y) = try reqTarget("scroll")
            return try .scroll(
                elementIndex: idx, x: x, y: y,
                direction: parseDirection(obj["direction"]),
                pages: parsePages(intVal("pages"))
            )
        case "perform_secondary_action":
            return try .performSecondaryAction(
                elementIndex: reqInt("element_index"),
                action: reqStr("action")
            )
        case "drag":
            return try .drag(
                fromX: reqDouble("from_x"),
                fromY: reqDouble("from_y"),
                toX: reqDouble("to_x"),
                toY: reqDouble("to_y")
            )
        case "wait":
            let ms = try max(0, min(5000, intVal("ms") ?? intVal("milliseconds") ?? 200))
            return .wait(milliseconds: ms)
        default:
            throw ComputerUseCLIError.invalidStepsJSON("step \(stepNumber): unsupported op '\(rawOp)'")
        }
    }

    private static func parseButton(_ raw: Any?) throws -> MouseButton {
        guard let raw else { return .left }
        guard let name = raw as? String,
              let b = MouseButton(rawValue: name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        else {
            throw ComputerUseError.invalidArgument("button must be left, right, or middle")
        }
        return b
    }

    public static let maxScrollPages = 20
    public static let scrollDirections: Set<String> = ["up", "down", "left", "right"]

    private static func parseDirection(_ raw: Any?) throws -> String {
        guard let name = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              scrollDirections.contains(name)
        else {
            throw ComputerUseError.invalidArgument("direction must be up, down, left, or right")
        }
        return name
    }

    private static func parsePages(_ raw: Int?) throws -> Int {
        let pages = raw ?? 1
        guard (1 ... maxScrollPages).contains(pages) else {
            throw ComputerUseError.invalidArgument("pages must be an integer from 1 to \(maxScrollPages)")
        }
        return pages
    }

    private static func parseClicks(_ raw: Int?) throws -> Int {
        let count = raw ?? 1
        guard (1 ... 3).contains(count) else { throw ComputerUseError.invalidArgument("clicks must be 1, 2, or 3") }
        return count
    }

    private static func parseModifiers(_ raw: Any?) throws -> [String] {
        guard let raw else { return [] }
        let items: [String]
        if let s = raw as? String {
            items = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        } else if let arr = raw as? [String] {
            items = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        } else {
            throw ComputerUseError.invalidArgument("modifiers must be a string or array of strings")
        }
        _ = try BackgroundMouseDispatcher.parseModifierFlags(items)
        return items
    }

    private static func parsePointToAsk(_ flags: [String: String]) throws -> ComputerUseCLICommand {
        let rawOp = try requiredString(flags, "--op")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        guard let op = PointToAskOp(rawValue: rawOp) else {
            throw ComputerUseError.invalidArgument(
                "point_to_ask op must be one of: open, hover, select, select_region, submit, state, cancel"
            )
        }
        let snapshotID = flags["--snapshot-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptySnapshotID = (snapshotID?.isEmpty == false) ? snapshotID : nil
        let elementIndex = try optionalInt(flags, "--element-index")
        let x = try optionalDouble(flags, "--x")
        let y = try optionalDouble(flags, "--y")
        let w = try optionalDouble(flags, "--w")
        let h = try optionalDouble(flags, "--h")
        let text = flags["--text"]

        if elementIndex != nil && nonEmptySnapshotID == nil {
            throw ComputerUseError.invalidArgument("point_to_ask requires --snapshot-id when --element-index is provided")
        }
        if (x == nil) != (y == nil) {
            throw ComputerUseError.invalidArgument("point_to_ask requires both --x and --y")
        }
        if let x, !x.isFinite {
            throw ComputerUseError.invalidArgument("point_to_ask --x must be finite")
        }
        if let y, !y.isFinite {
            throw ComputerUseError.invalidArgument("point_to_ask --y must be finite")
        }

        switch op {
        case .open, .state, .cancel:
            break
        case .hover:
            if elementIndex == nil && (x == nil || y == nil) {
                throw ComputerUseError.invalidArgument("point_to_ask hover requires --element-index (with --snapshot-id) or --x and --y")
            }
        case .select:
            break
        case .selectRegion:
            guard let x, let y, let w, let h, x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else {
                throw ComputerUseError.invalidArgument("point_to_ask select_region requires finite --x, --y and positive --w, --h")
            }
        case .submit:
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ComputerUseError.invalidArgument("point_to_ask submit requires non-empty --text")
            }
        }

        return .pointToAsk(
            op: op,
            snapshotID: nonEmptySnapshotID,
            elementIndex: elementIndex,
            x: x,
            y: y,
            w: w,
            h: h,
            text: text
        )
    }

    private static func parsePermissions(positional: [String]) throws -> ComputerUseCLICommand {
        guard let action = positional.first else {
            // `permissions` with no arguments means "open the authorization UI".
            return .permissions(.openUI)
        }

        switch action {
        case "status":
            guard positional.dropFirst().isEmpty else {
                throw ComputerUseCLIError.unexpectedArgument(positional.dropFirst().first ?? "")
            }
            return .permissions(.status)
        default:
            throw ComputerUseCLIError.unknownPermissionAction(action)
        }
    }

    private static func parseFlags(arguments: [String]) throws -> [String: String] {
        var index = 0
        var values: [String: String] = [:]

        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("--") else {
                throw ComputerUseCLIError.unexpectedArgument(argument)
            }
            if argument == "--no-help" {
                values[argument] = "true"
                index += 1
                continue
            }
            index += 1

            guard index < arguments.count else {
                throw ComputerUseCLIError.missingValue(argument)
            }

            values[argument] = arguments[index]
            index += 1
        }

        return values
    }

    private static func requiredString(_ flags: [String: String], _ flag: String) throws -> String {
        guard let value = flags[flag], value.isEmpty == false else {
            throw ComputerUseCLIError.missingValue(flag)
        }
        return value
    }

    private static func optionalInt(_ flags: [String: String], _ flag: String) throws -> Int? {
        guard let value = flags[flag] else {
            return nil
        }
        guard let intValue = Int(value) else {
            throw ComputerUseCLIError.invalidInteger(flag: flag, value: value)
        }
        return intValue
    }

    private static func requiredInt(_ flags: [String: String], _ flag: String) throws -> Int {
        guard let value = try optionalInt(flags, flag) else {
            throw ComputerUseCLIError.missingValue(flag)
        }
        return value
    }

    private static func optionalDouble(_ flags: [String: String], _ flag: String) throws -> Double? {
        guard let value = flags[flag] else {
            return nil
        }
        guard let doubleValue = Double(value) else {
            throw ComputerUseCLIError.invalidDouble(flag: flag, value: value)
        }
        return doubleValue
    }

    private static func optionalBool(_ flags: [String: String], _ flag: String) throws -> Bool? {
        guard let raw = flags[flag] else {
            return nil
        }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes":
            return true
        case "false", "0", "no":
            return false
        default:
            throw ComputerUseCLIError.invalidBool(flag: flag, value: raw)
        }
    }

    private static func requiredDouble(_ flags: [String: String], _ flag: String) throws -> Double {
        guard let value = try optionalDouble(flags, flag) else {
            throw ComputerUseCLIError.missingValue(flag)
        }
        return value
    }
}
