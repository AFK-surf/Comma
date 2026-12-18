import AppKit
import ApplicationServices
import CryptoKit
import CUShared
import Foundation

public struct ComputerUseSnapshotMetadata: Codable, Equatable, Sendable {
    public var id: String
    public var createdAt: Date
    public var appName: String
    public var bundleID: String
    public var pid: pid_t
    public var windowTitle: String
    public var windowID: Int
    public var windowLayer: Int?
    public var windowFrame: CGRectCodable
    public var screenshotPath: String?
    public var screenshotSize: CGSizeCodable?
    public var fingerprint: String
    /// One entry per flattened AX node at capture time, aligned with the
    /// public `--element-index`. Used to re-locate the element in a fresh
    /// tree via parent-chain matching when an action runs later.
    public var nodeSignatures: [CachedNodeSignature]
    /// Monotonic invalidation epoch stamped at save time so takeover/pause can
    /// invalidate pre-takeover disk snapshots deterministically.
    public var epoch: UInt64?

    public init(
        id: String,
        createdAt: Date,
        appName: String,
        bundleID: String,
        pid: pid_t,
        windowTitle: String,
        windowID: Int,
        windowLayer: Int? = nil,
        windowFrame: CGRectCodable,
        screenshotPath: String?,
        screenshotSize: CGSizeCodable?,
        fingerprint: String,
        nodeSignatures: [CachedNodeSignature],
        epoch: UInt64? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.windowLayer = windowLayer
        self.windowFrame = windowFrame
        self.screenshotPath = screenshotPath
        self.screenshotSize = screenshotSize
        self.fingerprint = fingerprint
        self.nodeSignatures = nodeSignatures
        self.epoch = epoch
    }
}

/// Per-node identity captured at snapshot time. Stable-ish attributes the
/// resolver uses to re-locate the same element in a later, possibly-shifted
/// UI tree. `childIndexAmongSameRole` disambiguates siblings that share
/// role+subrole+title (e.g. unlabeled rows).
public struct CachedNodeSignature: Codable, Equatable, Sendable {
    public var depth: Int
    public var role: String
    public var subrole: String
    public var title: String
    public var identifier: String
    public var childIndexAmongSameRole: Int
    /// Stable element index emitted in the snapshot (may be non-contiguous when
    /// elements are inserted/removed on the same window across revisions).
    public var index: Int?

    public init(
        depth: Int,
        role: String,
        subrole: String,
        title: String,
        identifier: String,
        childIndexAmongSameRole: Int,
        index: Int? = nil
    ) {
        self.depth = depth
        self.role = role
        self.subrole = subrole
        self.title = title
        self.identifier = identifier
        self.childIndexAmongSameRole = childIndexAmongSameRole
        self.index = index
    }
}

public struct CGRectCodable: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        width = rect.size.width
        height = rect.size.height
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct CGSizeCodable: Codable, Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(_ size: CGSize) {
        width = size.width
        height = size.height
    }

    public var cgSize: CGSize {
        CGSize(width: width, height: height)
    }
}

struct ComputerUseSnapshotFile: Codable {
    var metadata: ComputerUseSnapshotMetadata
}

public enum ComputerUseError: Error, CustomStringConvertible {
    var daemonResponse: DaemonResponse {
        var response = DaemonResponse.failure(description)
        if case .screenRecordingPermissionRequired = self { response.deniedPermission = .screenRecording }
        return response
    }

    case screenLocked
    case screenRecordingPermissionRequired
    case accessibilityPermissionDenied
    case appNotRunning(String, candidates: [String] = [])
    case windowNotFound(app: String, title: String?)
    case snapshotNotFound(String)
    case staleState(appName: String)
    case screenshotUnavailable(windowID: Int)
    case coordinateActionRequiresScreenshot
    case elementNotFound(Int)
    case elementFrameUnavailable(Int)
    case elementNotSettable(Int)
    case elementNotScrollable(Int)
    case focusedElementUnavailable
    case noEditableValue(Int)
    case secondaryActionNotFound(elementIndex: Int, action: String)
    case unsupportedKey(String)
    case invalidArgument(String)
    case cgWindowUnavailable(pid: pid_t, title: String)
    case snapshotStoreFailure(String)
    case stoppedByUser
    case pausedByUser(String)

    public var description: String {
        switch self {
        case .screenLocked:
            return "screenLocked: This Mac is locked. Unlock it first."
        case .screenRecordingPermissionRequired:
            return "screenRecordingPermissionRequired: Allow Comma Computer Use in System Settings → Privacy & Security → Screen Recording."
        case .accessibilityPermissionDenied:
            return "Accessibility permission is required for this process"
        case let .appNotRunning(app, candidates):
            let suffix = candidates.isEmpty ? "" : " (available apps: \(candidates.joined(separator: ", ")))"
            return "appNotRunning \(app)\(suffix)"
        case let .windowNotFound(app, title):
            if let title, title.isEmpty == false {
                return "windowNotFound app=\(app) title~\"\(title)\""
            }
            return "windowNotFound app=\(app)"
        case let .snapshotNotFound(id):
            return "snapshotNotFound \(id)"
        case let .staleState(appName):
            return "The user changed '\(appName)'. Re-query the latest state with `get-app-state` before sending more actions."
        case let .screenshotUnavailable(windowID):
            return "screenshotUnavailable windowID=\(windowID)"
        case .coordinateActionRequiresScreenshot:
            return "coordinateActionRequiresScreenshot: snapshot has no screenshot; call get_app_state or re-run the prior action with screenshot=true before using x/y coordinates"
        case let .elementNotFound(index):
            return "elementNotFound \(index)"
        case let .elementFrameUnavailable(index):
            return "elementFrameUnavailable \(index)"
        case let .elementNotSettable(index):
            return "elementNotSettable \(index)"
        case let .elementNotScrollable(index):
            return "elementNotScrollable \(index)"
        case .focusedElementUnavailable:
            return "focusedElementUnavailable"
        case let .noEditableValue(index):
            return "noEditableValue \(index)"
        case let .secondaryActionNotFound(elementIndex, action):
            return "secondaryActionNotFound element=\(elementIndex) action=\"\(action)\""
        case let .unsupportedKey(key):
            return "unsupportedKey \(key)"
        case let .invalidArgument(message):
            return "invalidArgument \(message)"
        case let .cgWindowUnavailable(pid, title):
            return "cgWindowUnavailable pid=\(pid) title=\"\(title)\""
        case let .snapshotStoreFailure(message):
            return "snapshotStoreFailure \(message)"
        case .stoppedByUser:
            return SessionRegistry.stoppedByUserMessage
        case let .pausedByUser(message):
            return message
        }
    }
}

public struct RunningAppDescriptor: Equatable, Sendable {
    public var name: String
    public var bundleID: String
    public var pid: pid_t
    public var isActive: Bool

    public init(name: String, bundleID: String, pid: pid_t, isActive: Bool) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
        self.isActive = isActive
    }
}

public struct ComputerUseCommandOutput: Sendable {
    public var text: String
    public var metadata: ComputerUseSnapshotMetadata?

    public init(text: String, metadata: ComputerUseSnapshotMetadata? = nil) {
        self.text = text
        self.metadata = metadata
    }
}

struct CUWindowSnapshot {
    let windowID: Int
    let ownerName: String
    let name: String
    let layer: Int
    let alpha: Double
    let bounds: CGRect
}

struct RuntimeAXNode {
    let index: Int
    let depth: Int
    let element: AXUIElement
    let role: String
    let subrole: String
    let title: String
    let value: Any?
    let help: String
    let identifier: String
    let url: URL?
    let enabled: Bool?
    let selected: Bool?
    let expanded: Bool?
    let focused: Bool?
    var frame: CGRect?
    let actions: [String]
    let isValueSettable: Bool
    let valueTypeDescription: String?
}

struct RuntimeAppSnapshot {
    let app: NSRunningApplication
    let appElement: AXUIElement
    let windowElement: AXUIElement
    let windowID: Int
    let windowLayer: Int
    let windowTitle: String
    let windowFrame: CGRect
    let nodes: [RuntimeAXNode]
    let nodeIndexMap: [Int: Int]
    let focusedElementIndex: Int?
    let selectedText: String?
    let screenshotURL: URL?
    let screenshotSize: CGSize?
    let fingerprint: String
    /// The window has more elements than a snapshot keeps (`ComputerUseCore.maxSnapshotNodes`).
    var nodesCut = false

    init(
        app: NSRunningApplication,
        appElement: AXUIElement,
        windowElement: AXUIElement,
        windowID: Int,
        windowLayer: Int,
        windowTitle: String,
        windowFrame: CGRect,
        nodes: [RuntimeAXNode],
        focusedElementIndex: Int?,
        selectedText: String?,
        screenshotURL: URL?,
        screenshotSize: CGSize?,
        fingerprint: String,
        nodesCut: Bool = false
    ) {
        self.app = app
        self.appElement = appElement
        self.windowElement = windowElement
        self.windowID = windowID
        self.windowLayer = windowLayer
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.nodes = nodes
        var map: [Int: Int] = [:]
        map.reserveCapacity(nodes.count)
        for (offset, node) in nodes.enumerated() {
            map[node.index] = offset
        }
        self.nodeIndexMap = map
        self.focusedElementIndex = focusedElementIndex
        self.selectedText = selectedText
        self.screenshotURL = screenshotURL
        self.screenshotSize = screenshotSize
        self.fingerprint = fingerprint
        self.nodesCut = nodesCut
    }

    func node(index: Int) throws -> RuntimeAXNode {
        if let offset = nodeIndexMap[index] {
            return nodes[offset]
        }
        throw ComputerUseError.elementNotFound(index)
    }

    func withWindowFrame(_ frame: CGRect) -> RuntimeAppSnapshot {
        RuntimeAppSnapshot(
            app: app,
            appElement: appElement,
            windowElement: windowElement,
            windowID: windowID,
            windowLayer: windowLayer,
            windowTitle: windowTitle,
            windowFrame: frame,
            nodes: nodes,
            focusedElementIndex: focusedElementIndex,
            selectedText: selectedText,
            screenshotURL: screenshotURL,
            screenshotSize: screenshotSize,
            fingerprint: fingerprint,
            nodesCut: nodesCut
        )
    }
}

/// In-memory revision cache and per-window stable element ID allocator.
/// Eliminates disk JSON round-trips and full pre-action AX walks when the
/// live `AXUIElement` handles from the referenced snapshot are still valid,
/// and keeps element indices stable across revisions of the same window so
/// structural diffs stay small.
@MainActor
final class ComputerUseRevisionStore {
    static let shared = ComputerUseRevisionStore()

    struct WindowKey: Hashable {
        let pid: pid_t
        let windowID: Int
    }

    struct Entry {
        let metadata: ComputerUseSnapshotMetadata
        let snapshot: RuntimeAppSnapshot
    }

    private struct WindowIDTable {
        var nextID: Int = 0
        var activeIDs: [AXElementKey: Int] = [:]
        var previousIDs: [AXElementKey: Int] = [:]
    }

    private static let maxSnapshots = 16
    private static let maxWindows = 16

    private var entries: [String: Entry] = [:]
    private var snapshotOrder: [String] = []
    private var windowTables: [WindowKey: WindowIDTable] = [:]
    private var windowOrder: [WindowKey] = []

    func store(metadata: ComputerUseSnapshotMetadata, snapshot: RuntimeAppSnapshot) {
        entries[metadata.id] = Entry(metadata: metadata, snapshot: snapshot)
        snapshotOrder.removeAll(where: { $0 == metadata.id })
        snapshotOrder.append(metadata.id)
        while snapshotOrder.count > Self.maxSnapshots {
            let evicted = snapshotOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }

    func entry(for snapshotID: String) -> Entry? {
        entries[snapshotID]
    }

    func metadata(for snapshotID: String) -> ComputerUseSnapshotMetadata? {
        entries[snapshotID]?.metadata
    }

    /// Assigns stable monotonic indices for `elements` in `(pid, windowID)`.
    /// First capture on a window yields `0, 1, 2, ...` in DFS order; subsequent
    /// captures preserve the same ID for surviving `AXUIElement`s (via `CFEqual`).
    func assignStableIDs(for elements: [AXUIElement], pid: pid_t, windowID: Int) -> [Int] {
        let key = WindowKey(pid: pid, windowID: windowID)
        var table = windowTables[key] ?? WindowIDTable()
        var newActive: [AXElementKey: Int] = [:]
        newActive.reserveCapacity(elements.count)
        var assigned: [Int] = []
        assigned.reserveCapacity(elements.count)

        for element in elements {
            let elemKey = AXElementKey(element)
            let id: Int
            if let existing = table.activeIDs[elemKey] {
                id = existing
            } else if let recent = table.previousIDs[elemKey] {
                id = recent
            } else {
                id = table.nextID
                table.nextID += 1
            }
            newActive[elemKey] = id
            assigned.append(id)
        }

        table.previousIDs = table.activeIDs
        table.activeIDs = newActive
        windowTables[key] = table

        windowOrder.removeAll(where: { $0 == key })
        windowOrder.append(key)
        while windowOrder.count > Self.maxWindows {
            let evicted = windowOrder.removeFirst()
            windowTables.removeValue(forKey: evicted)
        }

        return assigned
    }

    func clear() {
        entries.removeAll()
        snapshotOrder.removeAll()
        windowTables.removeAll()
        windowOrder.removeAll()
    }
}

enum ScreenshotCapturePolicy {
    case always
    case never
    /// Captures a screenshot when `prefer` is true, or automatically falls back
    /// to capturing one when the accessibility tree is empty/sparse (`<= sparseThreshold` nodes).
    case auto(prefer: Bool)

    static let sparseTreeNodeThreshold = 3

    func shouldCapture(nodeCount: Int) -> Bool {
        switch self {
        case .always:
            return true
        case .never:
            return false
        case let .auto(prefer):
            return prefer || nodeCount <= Self.sparseTreeNodeThreshold
        }
    }
}

struct WindowSelection {
    var titleSubstring: String?
}

private final class SnapshotEpochState: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0

    var current: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }

    @discardableResult
    func advance() -> UInt64 {
        lock.lock()
        epoch &+= 1
        let next = epoch
        lock.unlock()
        return next
    }
}

public enum ComputerUseSnapshotStore {
    private static let epochState = SnapshotEpochState()

    /// Advances the snapshot validity epoch so every disk-backed snapshot saved
    /// before a user takeover/pause is deterministically rejected on load.
    @discardableResult
    public static func invalidateAll() -> UInt64 {
        BackgroundClickPrimerCache.shared.invalidate()
        return epochState.advance()
    }

    public static var currentEpoch: UInt64 {
        epochState.current
    }

    public static var rootURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "computerusenext",
            isDirectory: true
        )
    }

    /// Returns true only when `path` resolves directly inside `rootURL`
    /// (following symlinks) and has a `.png`, `.jpg`, or `.jpeg` file extension.
    public static func isAllowedScreenshotPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let rootResolved = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let fileResolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
        let ext = fileResolved.pathExtension.lowercased()
        guard ext == "png" || ext == "jpg" || ext == "jpeg" else { return false }
        return fileResolved.deletingLastPathComponent().path == rootResolved.path
    }

    static func ensureRootDirectory() throws {
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
    }

    static func metadataURL(for snapshotID: String) -> URL {
        rootURL.appendingPathComponent("\(snapshotID).json")
    }

    static func screenshotURL(for snapshotID: String, ext: String = "png") -> URL {
        rootURL.appendingPathComponent("\(snapshotID).\(ext)")
    }

    static func save(snapshot: RuntimeAppSnapshot) throws -> ComputerUseSnapshotMetadata {
        try ensureRootDirectory()

        let snapshotID = UUID().uuidString.lowercased()
        let screenshotPath: String?
        let screenshotSize: CGSizeCodable?

        if let sourceScreenshotURL = snapshot.screenshotURL {
            let sourceExt = sourceScreenshotURL.pathExtension.lowercased()
            let targetExt = (sourceExt == "jpg" || sourceExt == "jpeg") ? "jpg" : "png"
            let targetURL = screenshotURL(for: snapshotID, ext: targetExt)
            if FileManager.default.fileExists(atPath: targetURL.path) {
                try FileManager.default.removeItem(at: targetURL)
            }
            try FileManager.default.copyItem(at: sourceScreenshotURL, to: targetURL)
            screenshotPath = targetURL.path
            screenshotSize = snapshot.screenshotSize.map(CGSizeCodable.init)
        } else {
            screenshotPath = nil
            screenshotSize = nil
        }

        let metadata = ComputerUseSnapshotMetadata(
            id: snapshotID,
            createdAt: Date(),
            appName: snapshot.app.localizedName ?? snapshot.app.bundleIdentifier ?? "Unknown",
            bundleID: snapshot.app.bundleIdentifier ?? "",
            pid: snapshot.app.processIdentifier,
            windowTitle: snapshot.windowTitle,
            windowID: snapshot.windowID,
            windowLayer: snapshot.windowLayer,
            windowFrame: CGRectCodable(snapshot.windowFrame),
            screenshotPath: screenshotPath,
            screenshotSize: screenshotSize,
            fingerprint: snapshot.fingerprint,
            nodeSignatures: nodeSignatures(for: snapshot.nodes),
            epoch: epochState.current
        )

        let data = try JSONEncoder.computerUse.encode(ComputerUseSnapshotFile(metadata: metadata))
        try data.write(to: metadataURL(for: snapshotID), options: .atomic)
        return metadata
    }

    @MainActor
    static func loadMetadata(snapshotID: String) throws -> ComputerUseSnapshotMetadata {
        if let cached = ComputerUseRevisionStore.shared.metadata(for: snapshotID) {
            return cached
        }
        return try load(snapshotID: snapshotID)
    }

    static func load(snapshotID: String) throws -> ComputerUseSnapshotMetadata {
        let url = metadataURL(for: snapshotID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ComputerUseError.snapshotNotFound(snapshotID)
        }
        let data = try Data(contentsOf: url)
        let metadata = try JSONDecoder.computerUse.decode(ComputerUseSnapshotFile.self, from: data).metadata
        let activeEpoch = epochState.current
        if activeEpoch > 0 && metadata.epoch != activeEpoch {
            throw ComputerUseError.staleState(appName: metadata.appName)
        }
        return metadata
    }
}

package enum ScreenAccess {
    @TaskLocal package static var isScreenLocked: @Sendable () -> Bool = {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    static func requireUnlocked() throws {
        if isScreenLocked() { throw ComputerUseError.screenLocked }
    }
}

enum ComputerUseCore {
    static func listRunningApps() -> [RunningAppDescriptor] {
        NSWorkspace.shared.runningApplications
            .filter { app in
                app.activationPolicy != .prohibited &&
                    (app.localizedName?.isEmpty == false || app.bundleIdentifier?.isEmpty == false)
            }
            .sorted { lhs, rhs in
                let lhsName = lhs.localizedName ?? lhs.bundleIdentifier ?? ""
                let rhsName = rhs.localizedName ?? rhs.bundleIdentifier ?? ""
                return lhsName.localizedCaseInsensitiveCompare(rhsName) == .orderedAscending
            }
            .map { app in
                RunningAppDescriptor(
                    name: app.localizedName ?? app.bundleIdentifier ?? "Unknown",
                    bundleID: app.bundleIdentifier ?? "",
                    pid: app.processIdentifier,
                    isActive: app.isActive
                )
            }
    }

    @MainActor
    static func captureSnapshot(
        appIdentifier: String,
        selection: WindowSelection = .init(),
        screenshotPolicy: ScreenshotCapturePolicy = .auto(prefer: true)
    ) throws -> RuntimeAppSnapshot {
        try ScreenAccess.requireUnlocked()
        guard AXIsProcessTrusted() else {
            throw ComputerUseError.accessibilityPermissionDenied
        }

        let app = try resolveRunningApplication(matching: appIdentifier)
        return try captureSnapshot(
            app: app,
            selection: selection,
            screenshotPolicy: screenshotPolicy
        )
    }

    @MainActor
    static func captureSnapshot(
        metadata: ComputerUseSnapshotMetadata,
        screenshotPolicy: ScreenshotCapturePolicy
    ) throws -> RuntimeAppSnapshot {
        guard AXIsProcessTrusted() else {
            throw ComputerUseError.accessibilityPermissionDenied
        }

        guard let app = resolveRunningApp(metadata: metadata) else {
            throw ComputerUseError.staleState(appName: metadata.appName)
        }

        return try captureSnapshot(
            app: app,
            selection: WindowSelection(titleSubstring: metadata.windowTitle),
            screenshotPolicy: screenshotPolicy,
            preferredWindowID: metadata.windowID,
            preferredWindowFrame: metadata.windowFrame.cgRect
        )
    }

    /// Re-captures the exact `(pid, windowID)` after the host migrated the window
    /// onto the virtual desktop, omitting the stale pre-migration frame hint and
    /// refusing to fall back to another window if the migrated window closed.
    @MainActor
    static func recaptureMigratedSnapshot(
        metadata: ComputerUseSnapshotMetadata,
        screenshotPolicy: ScreenshotCapturePolicy = .auto(prefer: true)
    ) throws -> RuntimeAppSnapshot {
        guard AXIsProcessTrusted() else {
            throw ComputerUseError.accessibilityPermissionDenied
        }

        guard let app = resolveRunningApp(metadata: metadata) else {
            throw ComputerUseError.staleState(appName: metadata.appName)
        }

        return try captureSnapshot(
            app: app,
            selection: WindowSelection(titleSubstring: metadata.windowTitle),
            screenshotPolicy: screenshotPolicy,
            preferredWindowID: metadata.windowID,
            preferredWindowFrame: nil,
            requireExactWindowID: true
        )
    }

    internal static func exactWindowIndex(
        in windowIDs: [Int],
        requiredWindowID: Int
    ) -> Int? {
        windowIDs.firstIndex(of: requiredWindowID)
    }

    /// Look up the running app by bundleID + pid, falling back to pid-only if
    /// the metadata's bundleID is empty (unpackaged binaries have no bundle
    /// id, but we still identify them uniquely by pid).
    private static func resolveRunningApp(
        metadata: ComputerUseSnapshotMetadata
    ) -> NSRunningApplication? {
        if metadata.bundleID.isEmpty == false {
            if let match = NSRunningApplication.runningApplications(
                withBundleIdentifier: metadata.bundleID
            ).first(where: { $0.processIdentifier == metadata.pid }) {
                return match
            }
        }
        return NSWorkspace.shared.runningApplications.first(where: {
            $0.processIdentifier == metadata.pid
        })
    }

    static func formattedState(
        snapshot: RuntimeAppSnapshot,
        metadata: ComputerUseSnapshotMetadata,
        diffAgainst previous: RuntimeAppSnapshot? = nil,
        previousID: String? = nil,
        forceFull: Bool = false,
        includeHelp: Bool = true
    ) -> ComputerUseCommandOutput {
        let maxChars = forceFull ? nil : ComputerUseStateFormatter.defaultBudget(includeHelp: includeHelp)
        let body: String
        if !forceFull,
           let previous,
           let previousID,
           let diff = ComputerUseStateFormatter.formatDiff(
               previous: previous,
               previousID: previousID,
               current: snapshot,
               maxChars: maxChars
           )
        {
            body = """
            Computer Use state (ComputerUseNext Snapshot: \(metadata.id))
            <app_state_diff base="\(previousID)">
            \(diff)
            </app_state_diff>
            """
        } else {
            let stateDump = ComputerUseStateFormatter.format(snapshot: snapshot, maxChars: maxChars)
            body = """
            Computer Use state (ComputerUseNext Snapshot: \(metadata.id))
            <app_state>
            \(stateDump)
            </app_state>
            """
        }

        var text = body
        if let screenshotPath = metadata.screenshotPath {
            text += "\nScreenshot: \(screenshotPath)"
        }

        if let screenshotSize = metadata.screenshotSize {
            text += "\nScreenshotSize: \(Int(screenshotSize.width))x\(Int(screenshotSize.height))"
        }

        return ComputerUseCommandOutput(text: text, metadata: metadata)
    }

    /// Fast live pre-action validation using the in-memory revision cache.
    /// Avoids disk JSON reads and full-tree AX walks (~50–250 ms) by checking
    /// liveness of the cached app, window, and (when provided) target `AXUIElement`
    /// directly via a single `kAXRoleAttribute` IPC (~0.02 ms). Falls back to
    /// full `validateSnapshot` + `resolveCachedElement` on cache miss or live check miss.
    @MainActor
    static func resolveLiveSnapshot(
        snapshotID: String,
        requireStableFrame: Bool = false
    ) throws -> (metadata: ComputerUseSnapshotMetadata, snapshot: RuntimeAppSnapshot, fromCache: Bool) {
        try ScreenAccess.requireUnlocked()
        if let cached = ComputerUseRevisionStore.shared.entry(for: snapshotID) {
            if !cached.snapshot.app.isTerminated,
               cuAttribute(cached.snapshot.windowElement, name: kAXRoleAttribute as String) as String? != nil
            {
                let liveSnapshot = cuFrame(cached.snapshot.windowElement)
                    .map { cached.snapshot.withWindowFrame($0) }
                    ?? cached.snapshot
                if requireStableFrame {
                    try ensureStableFrameForCoordinateAction(
                        metadata: cached.metadata,
                        fresh: liveSnapshot
                    )
                }
                return (cached.metadata, liveSnapshot, true)
            }
        }

        let metadata = try ComputerUseSnapshotStore.load(snapshotID: snapshotID)
        let fresh = try validateSnapshot(metadata)
        if requireStableFrame {
            try ensureStableFrameForCoordinateAction(metadata: metadata, fresh: fresh)
        }
        return (metadata, fresh, false)
    }

    /// Resolves a single element target for an action, preferring an O(1) live
    /// `AXUIElement` check against the cached revision before falling back to
    /// a full AX walk + signature path resolution.
    @MainActor
    static func resolveActionElement(
        snapshotID: String,
        elementIndex: Int
    ) throws -> (metadata: ComputerUseSnapshotMetadata, snapshot: RuntimeAppSnapshot, node: RuntimeAXNode, fromCache: Bool) {
        try ScreenAccess.requireUnlocked()
        if let cached = ComputerUseRevisionStore.shared.entry(for: snapshotID),
           !cached.snapshot.app.isTerminated,
           cuAttribute(cached.snapshot.windowElement, name: kAXRoleAttribute as String) as String? != nil,
           var node = try? cached.snapshot.node(index: elementIndex),
           let liveRole = cuAttribute(node.element, name: kAXRoleAttribute as String) as String?,
           liveRole == node.role
        {
            if let liveFrame = cuFrame(node.element) {
                node.frame = liveFrame
            }
            let liveSnapshot = cuFrame(cached.snapshot.windowElement)
                .map { cached.snapshot.withWindowFrame($0) }
                ?? cached.snapshot
            return (cached.metadata, liveSnapshot, node, true)
        }

        let metadata = try ComputerUseSnapshotStore.load(snapshotID: snapshotID)
        let fresh = try validateSnapshot(metadata)
        let node = try resolveCachedElement(
            cachedIndex: elementIndex,
            metadata: metadata,
            fresh: fresh
        )
        return (metadata, fresh, node, false)
    }

    /// Re-fetch the target window and its AX tree. Fails only when the window
    /// is actually gone (closed, app quit, different window surfaced).
    ///
    /// Frame drift is deliberately NOT treated as stale here: dynamic web
    /// content (Chrome PWAs like Telegram Web) regularly causes AX to report
    /// sub-pixel frame shifts that don't affect element resolution. Coordinate
    /// actions layer their own drift check on top via
    /// `ensureStableFrameForCoordinateAction`.
    @MainActor
    static func validateSnapshot(_ metadata: ComputerUseSnapshotMetadata) throws -> RuntimeAppSnapshot {
        do {
            return try captureSnapshot(metadata: metadata, screenshotPolicy: .never)
        } catch ComputerUseError.screenLocked {
            throw ComputerUseError.screenLocked
        } catch {
            throw ComputerUseError.staleState(appName: metadata.appName)
        }
    }

    /// Tolerance for coordinate actions: Chrome PWAs frequently report AX
    /// frames that shift by 1–4 px between successive reads during message
    /// rendering / composer height changes. 2 px was too tight; 8 px is still
    /// well below a clickable-target size.
    private static let coordinateFrameTolerance: CGFloat = 8

    /// Guard that coordinate-addressed actions (click --x/--y, drag) should
    /// call before translating screenshot pixels to a click point. Element-
    /// index actions don't care about frame drift.
    static func ensureStableFrameForCoordinateAction(
        metadata: ComputerUseSnapshotMetadata,
        fresh: RuntimeAppSnapshot
    ) throws {
        guard nearlyEqualRects(
            fresh.windowFrame,
            metadata.windowFrame.cgRect,
            tolerance: coordinateFrameTolerance
        ) else {
            throw ComputerUseError.staleState(appName: metadata.appName)
        }
    }

    /// Re-locate the element the caller addressed with `--element-index N`
    /// against the fresh tree. The cached signatures + parent-chain walk
    /// tolerate small UI reshuffles (row insertions, same-name siblings
    /// reordering) but reject if the target clearly no longer exists.
    static func resolveCachedElement(
        cachedIndex: Int,
        metadata: ComputerUseSnapshotMetadata,
        fresh: RuntimeAppSnapshot
    ) throws -> RuntimeAXNode {
        guard let freshIndex = resolveFreshElementIndex(
            cachedIndex: cachedIndex,
            cached: metadata.nodeSignatures,
            fresh: fresh.nodes
        ) else {
            throw ComputerUseError.staleState(appName: metadata.appName)
        }
        return try fresh.node(index: freshIndex)
    }

    @MainActor
    static func persistAndFormat(
        snapshot: RuntimeAppSnapshot,
        diffAgainst previous: RuntimeAppSnapshot? = nil,
        previousID: String? = nil,
        forceFull: Bool = false,
        includeHelp: Bool = true
    ) throws -> ComputerUseCommandOutput {
        let metadata = try ComputerUseSnapshotStore.save(snapshot: snapshot)
        ComputerUseRevisionStore.shared.store(metadata: metadata, snapshot: snapshot)
        return formattedState(
            snapshot: snapshot,
            metadata: metadata,
            diffAgainst: previous,
            previousID: previousID,
            forceFull: forceFull,
            includeHelp: includeHelp
        )
    }

    @MainActor
    static func captureSettledSnapshot(
        afterActionOn snapshot: RuntimeAppSnapshot,
        screenshotPolicy: ScreenshotCapturePolicy,
        fastSinglePassWhenChanged: Bool = false,
        shouldAbort: (() -> Bool)? = nil
    ) throws -> RuntimeAppSnapshot {
        guard AXIsProcessTrusted() else {
            throw ComputerUseError.accessibilityPermissionDenied
        }

        let deadline = ProcessInfo.processInfo.systemUptime + ComputerUseActionSettleTiming.timeout
        let configuredPasses = ComputerUseActionSettleTiming.requiredStablePasses
        let explicitPasses = ProcessInfo.processInfo.environment["CUNEXT_ACTION_SETTLE_STABLE_PASSES"] != nil
        var lastFingerprint: String?
        var stablePasses = 0
        var latestSnapshot: RuntimeAppSnapshot?

        while true {
            if shouldAbort?() == true {
                throw SessionRegistry.shared.isPausedByUser
                    ? ComputerUseError.pausedByUser(SessionRegistry.shared.currentPauseMessage)
                    : ComputerUseError.stoppedByUser
            }
            let passStart = ProcessInfo.processInfo.systemUptime
            let candidate = try captureSnapshot(
                app: snapshot.app,
                selection: WindowSelection(titleSubstring: snapshot.windowTitle),
                screenshotPolicy: .never,
                preferredWindowID: snapshot.windowID
            )
            let passDuration = ProcessInfo.processInfo.systemUptime - passStart
            latestSnapshot = candidate

            // For synchronous AX mutations (like `set_value`, `type_text`, `scroll`),
            // once the tree already reflects the mutation we don't need a redundant second walk.
            if fastSinglePassWhenChanged,
               !explicitPasses,
               candidate.fingerprint != snapshot.fingerprint
            {
                break
            }

            if candidate.fingerprint == lastFingerprint {
                stablePasses += 1
            } else {
                lastFingerprint = candidate.fingerprint
                stablePasses = 1
            }

            if stablePasses >= configuredPasses {
                break
            }

            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                break
            }

            // When the AX walk itself already took longer than `pollInterval` and the
            // tree has already mutated, avoid sleeping a full extra poll interval before
            // the stability confirmation pass.
            let targetSleep: TimeInterval = (candidate.fingerprint != snapshot.fingerprint && passDuration >= ComputerUseActionSettleTiming.pollInterval)
                ? 0.005
                : ComputerUseActionSettleTiming.pollInterval
            ActionOverlayRuntime.pump(
                for: min(targetSleep, remaining)
            )
        }

        if shouldAbort?() == true {
            throw SessionRegistry.shared.isPausedByUser
                ? ComputerUseError.pausedByUser(SessionRegistry.shared.currentPauseMessage)
                : ComputerUseError.stoppedByUser
        }

        guard let latestSnapshot else {
            throw ComputerUseError.windowNotFound(
                app: snapshot.app.localizedName ?? snapshot.app.bundleIdentifier ?? "Unknown",
                title: snapshot.windowTitle
            )
        }

        guard screenshotPolicy.shouldCapture(nodeCount: latestSnapshot.nodes.count) else {
            return latestSnapshot
        }

        // The settled tree is current: only its window's picture is added.
        let screenshotCapture = try BackgroundWindowCapture.captureWindowScreenshot(windowID: latestSnapshot.windowID)
        return RuntimeAppSnapshot(
            app: latestSnapshot.app,
            appElement: latestSnapshot.appElement,
            windowElement: latestSnapshot.windowElement,
            windowID: latestSnapshot.windowID,
            windowLayer: latestSnapshot.windowLayer,
            windowTitle: latestSnapshot.windowTitle,
            windowFrame: latestSnapshot.windowFrame,
            nodes: latestSnapshot.nodes,
            focusedElementIndex: latestSnapshot.focusedElementIndex,
            selectedText: latestSnapshot.selectedText,
            screenshotURL: screenshotCapture?.url,
            screenshotSize: screenshotCapture?.size,
            fingerprint: latestSnapshot.fingerprint,
            nodesCut: latestSnapshot.nodesCut
        )
    }

    /// Per-call Accessibility IPC timeout, replacing macOS's 6 s default so a suspended or hung app cannot hold the
    /// daemon's main thread for tens of seconds. Setting it on the system-wide element applies to child elements too.
    static let axMessagingTimeoutSeconds: Float = 1.5
    private static let configuredSystemWideTimeout: Void = {
        _ = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axMessagingTimeoutSeconds)
    }()

    @discardableResult
    static func configureAXMessagingTimeout(_ element: AXUIElement) -> AXError {
        _ = configuredSystemWideTimeout
        return AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
    }

    @MainActor
    private static func captureSnapshot(
        app: NSRunningApplication,
        selection: WindowSelection,
        screenshotPolicy: ScreenshotCapturePolicy,
        preferredWindowID: Int? = nil,
        preferredWindowFrame: CGRect? = nil,
        requireExactWindowID: Bool = false
    ) throws -> RuntimeAppSnapshot {
        try ScreenAccess.requireUnlocked()
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        configureAXMessagingTimeout(appElement)
        let resolveTarget = {
            try resolveWindow(
                in: appElement, app: app, titleSubstring: selection.titleSubstring,
                preferredWindowID: preferredWindowID, preferredWindowFrame: preferredWindowFrame,
                requireExactWindowID: requireExactWindowID
            )
        }
        let readyWindow = ChromiumAccessibilityActivation.shared.activateIfNeeded(
            pid: app.processIdentifier, root: appElement, resolveWindow: { try? resolveTarget() }, axElement: \.element
        )
        let windowMatch = try readyWindow ?? resolveTarget()

        let focusedElement = cuAttribute(
            appElement,
            name: kAXFocusedUIElementAttribute as String
        ) as AXUIElement?

        let (nodes, nodesCut) = flattenTree(
            from: windowMatch.element,
            focusedElement: focusedElement,
            pid: app.processIdentifier,
            windowID: windowMatch.cgWindow.windowID
        )

        let focusedIndex = focusedElement.flatMap { focused in
            nodes.first(where: { CFEqual($0.element, focused) })?.index
        }

        let selectedText = focusedElement.flatMap {
            cuAttribute($0, name: kAXSelectedTextAttribute as String) as String?
        }

        let screenshotCapture = screenshotPolicy.shouldCapture(nodeCount: nodes.count)
            ? try BackgroundWindowCapture.captureWindowScreenshot(windowID: windowMatch.cgWindow.windowID)
            : nil

        let fingerprint = fingerprint(
            app: app,
            windowID: windowMatch.cgWindow.windowID,
            windowTitle: windowMatch.title,
            windowFrame: windowMatch.frame,
            nodes: nodes,
            focusedElementIndex: focusedIndex,
            selectedText: selectedText
        )

        return RuntimeAppSnapshot(
            app: app,
            appElement: appElement,
            windowElement: windowMatch.element,
            windowID: windowMatch.cgWindow.windowID,
            windowLayer: windowMatch.cgWindow.layer,
            windowTitle: windowMatch.title,
            windowFrame: windowMatch.frame,
            nodes: nodes,
            focusedElementIndex: focusedIndex,
            selectedText: selectedText,
            screenshotURL: screenshotCapture?.url,
            screenshotSize: screenshotCapture?.size,
            fingerprint: fingerprint,
            nodesCut: nodesCut
        )
    }

    @MainActor
    static func resolveTargetWindowPreview(
        appIdentifier: String,
        titleSubstring: String?
    ) -> (windowID: Int, windowLayer: Int, windowFrame: CGRect)? {
        guard AXIsProcessTrusted(), let app = try? resolveRunningApplication(matching: appIdentifier) else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        configureAXMessagingTimeout(appElement)
        guard let match = try? resolveWindow(in: appElement, app: app, titleSubstring: titleSubstring, preferredWindowID: nil) else {
            return nil
        }
        return (match.cgWindow.windowID, match.cgWindow.layer, match.frame)
    }

    internal static let commaSelfBundleIDs: Set<String> = [
        "surf.comma.desktop",
        "surf.comma.desktop.staging",
        "surf.comma.desktop.dev",
        "surf.cue.desktop",
        "surf.cue.desktop.staging",
        "surf.cue.desktop.dev",
        "surf.cue.comma",
    ]

    internal static func rejectCommaSelfTarget(bundleIdentifier: String?) throws {
        guard let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              commaSelfBundleIDs.contains(id)
        else { return }
        throw ComputerUseError.invalidArgument(
            "computer_use_self_target: env.computer_use cannot automate Comma itself. "
                + "Use env.exec with `comma run` / `comma call in-app-browser` for web tasks in Comma's in-app browser, "
                + "or `comma call <module>` for Comma settings."
        )
    }

    private static func resolveRunningApplication(matching identifier: String) throws -> NSRunningApplication {
        let apps = NSWorkspace.shared.runningApplications
        if let app = AppIdentifierMatcher.runningApplication(matching: identifier, in: apps) {
            try rejectCommaSelfTarget(bundleIdentifier: app.bundleIdentifier)
            return app
        }
        let candidates = AppIdentifierMatcher.suggestCandidateAppNames(
            for: identifier, runningApps: apps, installedAppNames: VirtualDesktopAppResolver.installedGUIAppNames()
        )
        throw ComputerUseError.appNotRunning(identifier, candidates: candidates)
    }

    private static func resolveWindow(
        in appElement: AXUIElement,
        app: NSRunningApplication,
        titleSubstring: String?,
        preferredWindowID: Int?,
        preferredWindowFrame: CGRect? = nil,
        requireExactWindowID: Bool = false
    ) throws -> (element: AXUIElement, title: String, frame: CGRect, cgWindow: CUWindowSnapshot) {
        let windows = mergeAXWindowCandidates(
            listedWindows: cuAttribute(appElement, name: kAXWindowsAttribute as String) as [AXUIElement]? ?? [],
            focusedWindow: cuAttribute(appElement, name: kAXFocusedWindowAttribute as String) as AXUIElement?,
            mainWindow: cuAttribute(appElement, name: kAXMainWindowAttribute as String) as AXUIElement?
        )
        let cgWindows = cuCGWindows(for: app.processIdentifier)

        var candidates: [(AXUIElement, String, CGRect, CUWindowSnapshot)] = []

        for window in windows {
            guard let frame = cuFrame(window) else {
                continue
            }

            let title = cuTitle(window)
            let matchingWindow = matchCGWindow(
                axWindow: window,
                candidates: cgWindows,
                preferredWindowID: preferredWindowID,
                title: title,
                frame: frame,
                requireExactWindowID: requireExactWindowID
            )

            guard let cgWindow = matchingWindow else {
                continue
            }

            candidates.append((window, title, frame, cgWindow))
        }

        if let preferredWindowID {
            if let exactIndex = Self.exactWindowIndex(
                in: candidates.map(\.3.windowID),
                requiredWindowID: preferredWindowID
            ) {
                return candidates[exactIndex]
            }
            if requireExactWindowID {
                throw ComputerUseError.windowNotFound(
                    app: app.localizedName ?? app.bundleIdentifier ?? "Unknown",
                    title: titleSubstring
                )
            }
        }

        // Chrome/PWA rotates CG window IDs more aggressively than AX, so
        // preferredWindowID often misses. When the caller also supplies the
        // cached frame, prefer the candidate closest in size/position — this
        // reliably discriminates a 1044x737 main window from a 320x370
        // contextual popup that shares the same app.
        if let preferredWindowFrame,
           let best = bestCandidateByFrame(candidates, hint: preferredWindowFrame)
        {
            return best
        }

        let filtered: [(AXUIElement, String, CGRect, CUWindowSnapshot)] = if let titleSubstring, titleSubstring.isEmpty == false {
            candidates.filter { candidate in
                candidate.1.localizedCaseInsensitiveContains(titleSubstring)
            }
        } else {
            candidates
        }

        if let main = filtered.first(where: { cuBoolAttribute($0.0, name: kAXMainAttribute as String) == true }) {
            return main
        }

        if let focused = filtered.first(where: { cuBoolAttribute($0.0, name: kAXFocusedAttribute as String) == true }) {
            return focused
        }

        if let first = filtered.first {
            return first
        }

        throw ComputerUseError.windowNotFound(
            app: app.localizedName ?? app.bundleIdentifier ?? "Unknown",
            title: titleSubstring
        )
    }

    /// Pick the candidate whose AX frame is closest (by center + size) to a
    /// hint frame. Returns nil if no candidate is within the max distance
    /// threshold, so a totally-off hint doesn't make us confidently pick
    /// a wrong window.
    private static func bestCandidateByFrame(
        _ candidates: [(AXUIElement, String, CGRect, CUWindowSnapshot)],
        hint: CGRect
    ) -> (AXUIElement, String, CGRect, CUWindowSnapshot)? {
        func score(_ frame: CGRect) -> CGFloat {
            let dx = frame.midX - hint.midX
            let dy = frame.midY - hint.midY
            let dw = frame.width - hint.width
            let dh = frame.height - hint.height
            return sqrt(dx * dx + dy * dy) + abs(dw) + abs(dh)
        }
        return candidates
            .map { ($0, score($0.2)) }
            .min(by: { $0.1 < $1.1 })?.0
    }

    private static func matchCGWindow(
        axWindow: AXUIElement,
        candidates: [CUWindowSnapshot],
        preferredWindowID: Int?,
        title: String,
        frame: CGRect,
        requireExactWindowID: Bool = false
    ) -> CUWindowSnapshot? {
        matchCGWindow(
            axWindowID: BackgroundSkyLight.cgWindowID(forAXWindow: axWindow),
            candidates: candidates,
            preferredWindowID: preferredWindowID,
            title: title,
            frame: frame,
            requireExactWindowID: requireExactWindowID
        )
    }

    /// Pairs an AX window with its corresponding CoreGraphics window snapshot.
    ///
    /// When `requireExactWindowID` is `true` (used by post-migration recapture),
    /// pairing requires a verified `axWindowID == preferredWindowID` and refuses
    /// all frame/title fallbacks so a same-frame sibling whose AX ID is unavailable
    /// can never be paired with the target window's screenshot.
    internal static func matchCGWindow(
        axWindowID: CGWindowID?,
        candidates: [CUWindowSnapshot],
        preferredWindowID: Int?,
        title: String,
        frame: CGRect,
        requireExactWindowID: Bool = false
    ) -> CUWindowSnapshot? {
        if requireExactWindowID {
            guard let preferredWindowID,
                  let axWindowID,
                  Int(axWindowID) == preferredWindowID
            else {
                return nil
            }
            return candidates.first(where: { $0.windowID == preferredWindowID })
        }

        if let exactWindowID = axWindowID,
           let exact = candidates.first(where: { $0.windowID == Int(exactWindowID) })
        {
            return exact
        }

        // Preferred-ID pairing is only safe when the CG frame matches the AX
        // window's frame. Otherwise, when an app (Chrome PWAs, Electron) has
        // multiple AX windows but only one surfaces via CG, every AX window
        // would pair with the same CG window — and downstream windowID-based
        // tie-breakers then pick whichever happens to be first in the list.
        if let preferredWindowID,
           let preferred = candidates.first(where: { $0.windowID == preferredWindowID }),
           nearlyEqualRects(preferred.bounds, frame, tolerance: 4)
        {
            return preferred
        }

        if title.isEmpty == false {
            let sameTitle = candidates.filter {
                $0.name.localizedCaseInsensitiveContains(title)
            }
            if let frameMatch = sameTitle.first(where: {
                nearlyEqualRects($0.bounds, frame)
            }) {
                return frameMatch
            }
            if let firstTitle = sameTitle.first {
                return firstTitle
            }
        }

        return candidates.first(where: { nearlyEqualRects($0.bounds, frame) }) ??
            candidates.first(where: { $0.layer == 0 })
    }

    /// The most elements a snapshot reads from one window. A window's accessibility tree can be very large (a long
    /// table, a terminal's history, a web page) or, as an app reports it, have no end; the walk stops there.
    static let maxSnapshotNodes = 5000

    /// Batch-fetched attributes for every node in `flattenTree`, reducing 13
    /// separate Mach IPC round-trips per node down to 1.
    @MainActor
    private static let batchNodeAttributes: CFArray = [
        kAXChildrenAttribute as CFString,
        kAXValueAttribute as CFString,
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXHelpAttribute as CFString,
        kAXIdentifierAttribute as CFString,
        kAXURLAttribute as CFString,
        kAXEnabledAttribute as CFString,
        kAXSelectedAttribute as CFString,
        kAXExpandedAttribute as CFString,
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
    ] as CFArray

    private struct FetchedNodeAttributes {
        let children: [AXUIElement]
        let value: Any?
        let role: String
        let subrole: String
        let title: String
        let help: String
        let identifier: String
        let url: URL?
        let enabled: Bool?
        let selected: Bool?
        let expanded: Bool?
        let frame: CGRect?
    }

    internal static func isAXErrorPlaceholder(_ value: AnyObject) -> Bool {
        if CFGetTypeID(value) == CFNullGetTypeID() {
            return true
        }
        return CFGetTypeID(value) == AXValueGetTypeID()
            && AXValueGetType(value as! AXValue) == .axError
    }

    @MainActor
    private static func fetchNodeAttributes(_ element: AXUIElement) -> FetchedNodeAttributes {
        var rawValues: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(
            element,
            batchNodeAttributes,
            [],
            &rawValues
        )
        if error == .success, let arr = rawValues as? [AnyObject], arr.count == 13 {
            let children = arr[0] as? [AXUIElement] ?? []
            let rawValue: Any? = isAXErrorPlaceholder(arr[1]) ? nil : arr[1]
            let role = arr[2] as? String ?? "AXUnknown"
            let subrole = arr[3] as? String ?? ""
            let title = arr[4] as? String ?? ""
            let help = arr[5] as? String ?? ""
            let identifier = arr[6] as? String ?? ""
            let url = arr[7] as? URL
            let enabled = (arr[8] as? NSNumber).flatMap {
                CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
            }
            let selected = (arr[9] as? NSNumber).flatMap {
                CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
            }
            let expanded = (arr[10] as? NSNumber).flatMap {
                CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
            }
            let frame: CGRect?
            if CFGetTypeID(arr[11]) == AXValueGetTypeID(),
               CFGetTypeID(arr[12]) == AXValueGetTypeID(),
               let pos = cuCGPoint(from: arr[11] as! AXValue),
               let size = cuCGSize(from: arr[12] as! AXValue)
            {
                frame = CGRect(origin: pos, size: size)
            } else {
                frame = nil
            }
            return FetchedNodeAttributes(
                children: children,
                value: rawValue,
                role: role,
                subrole: subrole,
                title: title,
                help: help,
                identifier: identifier,
                url: url,
                enabled: enabled,
                selected: selected,
                expanded: expanded,
                frame: frame
            )
        }

        return FetchedNodeAttributes(
            children: cuAttribute(element, name: kAXChildrenAttribute as String) as [AXUIElement]? ?? [],
            value: cuRawAttribute(element, name: kAXValueAttribute as String),
            role: cuAttribute(element, name: kAXRoleAttribute as String) as String? ?? "AXUnknown",
            subrole: cuAttribute(element, name: kAXSubroleAttribute as String) as String? ?? "",
            title: cuTitle(element),
            help: cuAttribute(element, name: kAXHelpAttribute as String) as String? ?? "",
            identifier: cuAttribute(element, name: kAXIdentifierAttribute as String) as String? ?? "",
            url: cuAttribute(element, name: kAXURLAttribute as String) as URL?,
            enabled: cuBoolAttribute(element, name: kAXEnabledAttribute as String),
            selected: cuBoolAttribute(element, name: kAXSelectedAttribute as String),
            expanded: cuBoolAttribute(element, name: kAXExpandedAttribute as String),
            frame: cuFrame(element)
        )
    }

    /// Roles that never expose a settable `kAXValueAttribute` in AppKit/WebKit/Chromium,
    /// allowing `flattenTree` to skip one Mach IPC round-trip per node (~75–85% of nodes).
    /// Note: `AXScrollBar` and `AXSplitter` are excluded because native `NSScroller` and
    /// `NSSplitView` dividers expose settable `AXValue`; `set_value`/`type_text` also verify
    /// live settability on demand so no control is ever falsely rejected.
    internal static let nonSettableValueRoles: Set<String> = [
        "AXStaticText", "AXImage", "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem",
        "AXTab", "AXHeading", "AXToolbar", "AXMenuBar", "AXMenu",
        "AXWindow", "AXSheet", "AXDrawer", "AXGrowArea", "AXRuler",
        "AXRulerMarker", "AXProgressIndicator", "AXBusyIndicator", "AXRelevanceIndicator",
        "AXLevelIndicator", "AXDisclosureTriangle", "AXMenuButton", "AXHelpTag",
    ]

    /// Purely decorative/structural roles that never expose interactive AX actions,
    /// skipping `AXUIElementCopyActionNames` IPC on those nodes.
    internal static let nonActionableRoles: Set<String> = [
        "AXImage", "AXRuler", "AXRulerMarker", "AXProgressIndicator",
        "AXBusyIndicator", "AXRelevanceIndicator", "AXGrowArea",
        "AXToolbar", "AXMenuBar", "AXHelpTag",
    ]

    internal static func shouldQueryActions(forRole role: String) -> Bool {
        !nonActionableRoles.contains(role)
    }

    internal static func shouldQueryValueSettable(forRole role: String, enabled: Bool?) -> Bool {
        enabled != false && !nonSettableValueRoles.contains(role)
    }

    /// The window's elements, depth first, each once, at most `maxSnapshotNodes`; and whether elements were left out.
    @MainActor
    private static func flattenTree(
        from root: AXUIElement,
        focusedElement: AXUIElement?,
        pid: pid_t,
        windowID: Int
    ) -> (nodes: [RuntimeAXNode], cut: Bool) {
        var rawNodes: [(depth: Int, element: AXUIElement, attrs: FetchedNodeAttributes, actions: [String], settable: Bool)] = []
        var stack: [(key: AXElementKey, depth: Int)] = [(AXElementKey(root), 0)]
        var visited = Set<AXElementKey>()
        var cut = false

        while let current = stack.popLast() {
            guard visited.insert(current.key).inserted else { continue }
            if visited.count > maxSnapshotNodes {
                cut = true
                break
            }
            let element = current.key.element
            let attrs = fetchNodeAttributes(element)
            let actions = shouldQueryActions(forRole: attrs.role) ? cuActions(element) : []
            let settable = shouldQueryValueSettable(forRole: attrs.role, enabled: attrs.enabled)
                ? cuIsAttributeSettable(element, name: kAXValueAttribute as String)
                : false
            rawNodes.append((current.depth, element, attrs, actions, settable))

            let maxNewChildren = maxSnapshotNodes - visited.count + 1
            var nextChildren: [AXElementKey] = []
            var seenInParent = Set<AXElementKey>()
            for child in attrs.children {
                let childKey = AXElementKey(child)
                guard !visited.contains(childKey), seenInParent.insert(childKey).inserted else { continue }
                nextChildren.append(childKey)
                if nextChildren.count >= maxNewChildren { break }
            }
            for childKey in nextChildren.reversed() {
                stack.append((childKey, current.depth + 1))
            }
        }

        let stableIDs = ComputerUseRevisionStore.shared.assignStableIDs(
            for: rawNodes.map(\.element),
            pid: pid,
            windowID: windowID
        )
        var nodes: [RuntimeAXNode] = []
        nodes.reserveCapacity(rawNodes.count)
        for (offset, item) in rawNodes.enumerated() {
            let attrs = item.attrs
            nodes.append(RuntimeAXNode(
                index: stableIDs[offset],
                depth: item.depth,
                element: item.element,
                role: attrs.role,
                subrole: attrs.subrole,
                title: attrs.title,
                value: attrs.value,
                help: attrs.help,
                identifier: attrs.identifier,
                url: attrs.url,
                enabled: attrs.enabled,
                selected: attrs.selected,
                expanded: attrs.expanded,
                focused: focusedElement.map { CFEqual($0, item.element) },
                frame: attrs.frame,
                actions: item.actions,
                isValueSettable: item.settable,
                valueTypeDescription: describeValueType(attrs.value)
            ))
        }
        return (nodes, cut)
    }

    /// Visits a tree depth first, children in order, each element once, at most `limit` elements. Returns whether
    /// elements were left out. An element is told apart by `Hashable`, not by object: accessibility gives a new object
    /// each time an element is read, and a tree that leads back to an element it already holds would otherwise never
    /// end.
    static func walkTree<Element: Hashable>(
        from root: Element,
        limit: Int,
        children: (Element) -> [Element],
        visit: (Element, Int) -> Void
    ) -> Bool {
        var stack: [(element: Element, depth: Int)] = [(root, 0)]
        var visited = Set<Element>()
        while let current = stack.popLast() {
            guard visited.insert(current.element).inserted else { continue }
            if visited.count > limit { return true }
            visit(current.element, current.depth)
            let maxNewChildren = limit - visited.count + 1
            var nextChildren: [Element] = []
            var seenInParent = Set<Element>()
            for child in children(current.element) {
                guard !visited.contains(child), seenInParent.insert(child).inserted else { continue }
                nextChildren.append(child)
                if nextChildren.count >= maxNewChildren { break }
            }
            for child in nextChildren.reversed() {
                stack.append((child, current.depth + 1))
            }
        }
        return false
    }

    private static func fingerprint(
        app: NSRunningApplication,
        windowID: Int,
        windowTitle: String,
        windowFrame: CGRect,
        nodes: [RuntimeAXNode],
        focusedElementIndex: Int?,
        selectedText: String?
    ) -> String {
        let parts = nodes.map { node -> String in
            let components: [String] = [
                "\(node.index)",
                node.role,
                node.subrole,
                node.title,
                stableFingerprintValue(for: node),
                node.help,
                node.identifier,
                stableFingerprintURL(for: node),
                node.enabled.map(String.init) ?? "",
                node.selected.map(String.init) ?? "",
                node.expanded.map(String.init) ?? "",
                node.frame.map(stableRectString) ?? "",
                node.actions.joined(separator: ","),
            ]
            return components.joined(separator: "|")
        }

        let payload = """
        \(app.bundleIdentifier ?? "")
        |\(app.processIdentifier)
        |\(windowID)
        |\(windowTitle)
        |\(stableRectString(windowFrame))
        |focus=\(focusedElementIndex.map(String.init) ?? "")
        |selected=\(selectedText ?? "")
        |\(parts.joined(separator: "\n"))
        """

        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

private enum ComputerUseActionSettleTiming {
    static var timeout: TimeInterval {
        milliseconds(from: "CUNEXT_ACTION_SETTLE_TIMEOUT_MS", fallback: 1000)
    }

    static var pollInterval: TimeInterval {
        milliseconds(from: "CUNEXT_ACTION_SETTLE_POLL_MS", fallback: 30)
    }

    static var requiredStablePasses: Int {
        guard
            let raw = ProcessInfo.processInfo.environment["CUNEXT_ACTION_SETTLE_STABLE_PASSES"],
            let value = Int(raw)
        else {
            return 2
        }

        return max(1, value)
    }

    private static func milliseconds(from key: String, fallback: Double) -> TimeInterval {
        guard
            let raw = ProcessInfo.processInfo.environment[key],
            let value = Double(raw),
            value >= 0
        else {
            return fallback / 1000
        }

        return value / 1000
    }
}

enum ComputerUseStateFormatter {
    static let defaultMaxChars = 8_500
    static let noHelpMaxChars = 13_000
    private static let maxFieldChars = 240
    private static let maxSelectedTextChars = 1_000
    private static let compactMaxIndentDepth = 8
    private static let compactNoiseSecondaryActions: Set<String> = [
        "show menu", "scroll to visible",
    ]
    static func defaultBudget(includeHelp: Bool) -> Int {
        includeHelp ? defaultMaxChars : noHelpMaxChars
    }
    private static let noiseContainerRoles: Set<String> = [
        "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem", "AXUnknown",
    ]
    private static let semanticRoles: Set<String> = [
        "AXButton", "AXTextField", "AXSearchField", "AXTextArea", "AXMenuItem", "AXMenuButton",
        "AXLink", "AXTab", "AXCheckBox", "AXRadioButton", "AXComboBox", "AXPopUpButton",
        "AXSlider", "AXStaticText", "AXSwitch", "AXIncrementor", "AXSegmentedControl",
    ]

    private static func truncate(_ text: String, maxChars limit: Int?) -> String {
        guard let limit, text.count > limit else { return text }
        return String(text.prefix(limit)) + "… [truncated]"
    }

    /// Double-JSON-escaped character cost so `{content: JSON.stringify({result})}` stays under Salix's 16k preview cap.
    private static func doubleJsonCost(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { n, s in
            switch s.value {
            case 0x09, 0x0A, 0x0D, 0x22, 0x5C: n + 4
            case 0 ..< 0x20: n + 7
            default: n + 1
            }
        }
    }

    private static func formatFooter(_ snapshot: RuntimeAppSnapshot, maxChars: Int?, includeSelectionNote: Bool) -> String {
        let cut = snapshot.nodesCut ? "\nThe window has more elements than these \(snapshot.nodes.count): the rest are not listed." : ""
        let focused = snapshot.focusedElementIndex.flatMap { i in
            (try? snapshot.node(index: i)).map { "\nThe focused UI element is \(i) \(describeRole($0.role))." }
        } ?? ""
        guard let raw = snapshot.selectedText, !raw.isEmpty else { return "\(cut)\(focused)" }
        let note = includeSelectionNote ? "\n\nNote: Pay special attention to the content selected by the user." : ""
        return "\(cut)\(focused)\n\nSelected text: ```\n\(truncate(raw, maxChars: maxChars == nil ? nil : maxSelectedTextChars))\n```\(note)"
    }

    static func format(snapshot: RuntimeAppSnapshot, maxChars: Int? = defaultMaxChars) -> String {
        let compact = maxChars != nil
        let fieldCap = compact ? maxFieldChars : nil
        let appName = snapshot.app.localizedName ?? snapshot.app.bundleIdentifier ?? "Unknown"
        let header = "App=\(snapshot.app.bundleIdentifier ?? appName) (pid \(snapshot.app.processIdentifier))\n"
            + "Window: \"\(truncate(snapshot.windowTitle, maxChars: fieldCap))\", App: \(appName)."
        let footer = formatFooter(snapshot, maxChars: maxChars, includeSelectionNote: true)
        let allLines = snapshot.nodes.map { format(node: $0, maxFieldChars: fieldCap, compact: compact) }
        let lineCosts = allLines.map { doubleJsonCost($0) + 4 }
        let totalCost = doubleJsonCost(header) + 4 + lineCosts.reduce(0, +) + doubleJsonCost(footer)
        guard let budget = maxChars, totalCost > budget else {
            return "\(header)\n\(allLines.joined(separator: "\n"))\(footer)"
        }
        let available = max(0, budget - doubleJsonCost(header) - doubleJsonCost(footer) - 200)
        var picked = Set<Int>(), used = 0
        func tryPick(_ offset: Int) {
            let cost = lineCosts[offset]
            guard used + cost <= available, picked.insert(offset).inserted else { return }
            used += cost
        }
        if !snapshot.nodes.isEmpty { tryPick(0) }
        if let fIdx = snapshot.focusedElementIndex, let fOff = snapshot.nodeIndexMap[fIdx] {
            var chain = [fOff], d = snapshot.nodes[fOff].depth
            for i in stride(from: fOff - 1, through: 0, by: -1) where d > 0 && snapshot.nodes[i].depth < d {
                chain.append(i); d = snapshot.nodes[i].depth
            }
            chain.reversed().forEach(tryPick)
        }
        var tiers: [[Int]] = [[], [], []]
        for (off, node) in snapshot.nodes.enumerated() where !picked.contains(off) && !isNoiseContainer(node) {
            let inView = isInViewport(node, windowFrame: snapshot.windowFrame)
            let sem = isSemanticOrInteractive(node)
            if inView && sem { tiers[0].append(off) } else if inView { tiers[1].append(off) } else if sem { tiers[2].append(off) }
        }
        for off in tiers.joined() { tryPick(off); if used >= available { break } }
        let body = picked.sorted().map { allLines[$0] }.joined(separator: "\n")
        let omitted = snapshot.nodes.count - picked.count
        let note = omitted > 0 ? "\n... (\(omitted) of \(snapshot.nodes.count) elements omitted; pass full=true for full tree.)" : ""
        return "\(header)\n\(body)\(note)\(footer)"
    }

    private static func isInViewport(_ node: RuntimeAXNode, windowFrame: CGRect) -> Bool {
        guard !windowFrame.isEmpty, let frame = node.frame else { return true }
        return !frame.isEmpty && frame.intersects(windowFrame)
    }

    private static func isNoiseContainer(_ node: RuntimeAXNode) -> Bool {
        noiseContainerRoles.contains(node.role)
            && node.title.isEmpty && node.identifier.isEmpty && node.help.isEmpty
            && node.url == nil && stringifyValue(node.value).isEmpty
            && node.actions.isEmpty && !node.isValueSettable
    }

    private static func isSemanticOrInteractive(_ node: RuntimeAXNode) -> Bool {
        semanticRoles.contains(node.role) || node.isValueSettable || !node.actions.isEmpty
    }

    /// Emits a compact structural diff (`+`/`-`/`~`) against `previous` on the
    /// same window. Returns `nil` when a full dump is clearer or shorter
    /// (different window, tiny tree, or >= 60% of nodes changed).
    static func formatDiff(
        previous: RuntimeAppSnapshot,
        previousID: String,
        current: RuntimeAppSnapshot,
        maxChars: Int? = defaultMaxChars
    ) -> String? {
        guard previous.app.processIdentifier == current.app.processIdentifier,
              previous.windowID == current.windowID,
              current.nodes.count > 15
        else {
            return nil
        }

        let compact = maxChars != nil
        let fieldCap = compact ? maxFieldChars : nil
        var prevFull: [Int: String] = [:], prevNodes: [Int: RuntimeAXNode] = [:]
        prevFull.reserveCapacity(previous.nodes.count)
        for node in previous.nodes {
            prevFull[node.index] = format(node: node, maxFieldChars: nil, compact: compact)
            prevNodes[node.index] = node
        }

        var currentIDs = Set<Int>()
        currentIDs.reserveCapacity(current.nodes.count)
        var diffLines: [String] = []
        var unchangedCount = 0

        for node in current.nodes {
            currentIDs.insert(node.index)
            let fullLine = format(node: node, maxFieldChars: nil, compact: compact)
            if let oldFull = prevFull[node.index] {
                if oldFull == fullLine {
                    unchangedCount += 1
                } else {
                    var displayNew = format(node: node, maxFieldChars: fieldCap, compact: compact)
                    if let oldNode = prevNodes[node.index],
                       displayNew == format(node: oldNode, maxFieldChars: fieldCap, compact: compact)
                    {
                        displayNew += " [edited beyond truncation]"
                    }
                    diffLines.append("~ \(displayNew)")
                }
            } else {
                diffLines.append("+ \(format(node: node, maxFieldChars: fieldCap, compact: compact))")
            }
        }

        for node in previous.nodes where !currentIDs.contains(node.index) {
            diffLines.append("- \(format(node: node, maxFieldChars: fieldCap, compact: compact))")
        }

        // If most of the tree changed (e.g., navigation to a new view), emit full state.
        let threshold = max(10, Int(Double(current.nodes.count) * 0.6))
        if diffLines.count >= threshold {
            return nil
        }

        let appName = current.app.localizedName ?? current.app.bundleIdentifier ?? "Unknown"
        let appID = current.app.bundleIdentifier ?? appName
        let header = "App=\(appID) (pid \(current.app.processIdentifier))\n"
            + "Window: \"\(truncate(current.windowTitle, maxChars: fieldCap))\", App: \(appName) (diff vs \(previousID), \(unchangedCount) unchanged)."
        let footer = formatFooter(current, maxChars: maxChars, includeSelectionNote: false)
        var keptLines = diffLines, omitNote = ""
        if let budget = maxChars {
            let available = max(0, budget - doubleJsonCost(header) - doubleJsonCost(footer) - 200)
            var used = 0
            keptLines = Array(diffLines.prefix { line in
                let cost = doubleJsonCost(line) + 4
                guard used + cost <= available else { return false }
                used += cost; return true
            })
            if keptLines.count < diffLines.count {
                omitNote = "\n... (\(diffLines.count - keptLines.count) diff lines omitted; pass full=true for full tree.)"
            }
        }
        if diffLines.isEmpty {
            return "\(header)\n(no accessibility tree changes)\(footer)"
        }
        let body = keptLines.isEmpty ? "" : "\n" + keptLines.joined(separator: "\n")
        return "\(header)\(body)\(omitNote)\(footer)"
    }

    private static func format(node: RuntimeAXNode, maxFieldChars: Int? = nil, compact: Bool = false) -> String {
        let indent = compact
            ? String(repeating: " ", count: min(node.depth, compactMaxIndentDepth))
            : String(repeating: "\t", count: node.depth)
        let stateDescription = describeStates(node)
        let suffixParts = describeDetails(node, maxFieldChars: maxFieldChars, compact: compact)
        let suffix = suffixParts.isEmpty ? "" : " " + suffixParts.joined(separator: ", ")
        return "\(indent)\(node.index) \(describeRole(node.role))\(stateDescription)\(suffix)"
    }

    private static func describeStates(_ node: RuntimeAXNode) -> String {
        var states: [String] = []

        if node.enabled == false {
            states.append("disabled")
        }
        if node.selected == true {
            states.append("selected")
        }
        if node.expanded == true {
            states.append("expanded")
        }
        if node.isValueSettable {
            states.append("settable")
        }
        if let valueTypeDescription = node.valueTypeDescription, node.isValueSettable {
            states.append(valueTypeDescription)
        }

        guard states.isEmpty == false else {
            return ""
        }
        return " (\(states.joined(separator: ", ")))"
    }

    private static func sanitizeSingleLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func describeDetails(_ node: RuntimeAXNode, maxFieldChars: Int? = nil, compact: Bool = false) -> [String] {
        var details: [String] = []

        let safeTitle = truncate(sanitizeSingleLine(node.title), maxChars: maxFieldChars)
        if !safeTitle.isEmpty { details.append(safeTitle) }
        let safeIdentifier = truncate(sanitizeSingleLine(node.identifier), maxChars: maxFieldChars)
        if !safeIdentifier.isEmpty { details.append("ID: \(safeIdentifier)") }
        let safeHelp = truncate(sanitizeSingleLine(node.help), maxChars: maxFieldChars)
        if !safeHelp.isEmpty { details.append("Help: \(safeHelp)") }
        if let url = node.url { details.append("URL: \(truncate(sanitizeSingleLine(url.absoluteString), maxChars: maxFieldChars))") }
        let valueString = truncate(sanitizeSingleLine(stringifyValue(node.value)), maxChars: maxFieldChars)
        if !valueString.isEmpty, valueString != safeTitle { details.append("Value: \(valueString)") }

        let secondaryActions = node.actions
            .map(displayName(forAction:))
            .filter { action in
                guard action.caseInsensitiveCompare("Press") != .orderedSame else { return false }
                return !compact || !compactNoiseSecondaryActions.contains(action.lowercased())
            }

        if secondaryActions.isEmpty == false {
            details.append("Secondary Actions: \(secondaryActions.joined(separator: ", "))")
        }

        return details
    }
}

extension JSONEncoder {
    static var computerUse: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var computerUse: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

func displayName(forAction action: String) -> String {
    let trimmed = action.hasPrefix("AX") ? String(action.dropFirst(2)) : action
    let noByPage = trimmed.replacingOccurrences(of: "ByPage", with: "")
    return splitCamelCase(noByPage).joined(separator: " ")
}

func describeRole(_ role: String) -> String {
    if role == kAXWindowRole as String {
        return "standard window"
    }
    if role == kAXStaticTextRole as String {
        return "text"
    }
    return splitCamelCase(role.hasPrefix("AX") ? String(role.dropFirst(2)) : role)
        .joined(separator: " ")
        .lowercased()
}

func splitCamelCase(_ string: String) -> [String] {
    guard string.isEmpty == false else {
        return []
    }

    var words: [String] = []
    var current = ""

    for scalar in string.unicodeScalars {
        let character = Character(scalar)
        if current.isEmpty == false,
           CharacterSet.uppercaseLetters.contains(scalar)
        {
            words.append(current)
            current = String(character)
        } else {
            current.append(character)
        }
    }

    if current.isEmpty == false {
        words.append(current)
    }

    return words
}

func stringifyValue(_ value: Any?) -> String {
    guard let value else {
        return ""
    }

    if let string = value as? String {
        return string
    }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "1" : "0"
        }
        return number.stringValue
    }
    if let url = value as? URL {
        return url.absoluteString
    }
    let cfObject = value as AnyObject
    if CFGetTypeID(cfObject) == AXValueGetTypeID() {
        let axValue = value as! AXValue
        switch AXValueGetType(axValue) {
        case .cgPoint:
            var point = CGPoint.zero
            guard AXValueGetValue(axValue, .cgPoint, &point) else {
                return ""
            }
            return NSStringFromPoint(point)
        case .cgSize:
            var size = CGSize.zero
            guard AXValueGetValue(axValue, .cgSize, &size) else {
                return ""
            }
            return NSStringFromSize(size)
        case .cfRange:
            var range = CFRange()
            guard AXValueGetValue(axValue, .cfRange, &range) else {
                return ""
            }
            return "{\(range.location), \(range.length)}"
        default:
            return ""
        }
    }
    return String(describing: value)
}

func describeValueType(_ value: Any?) -> String? {
    guard let value else {
        return nil
    }
    if value is String {
        return "string"
    }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return "bool"
        }
        if CFNumberIsFloatType(number) {
            return "float"
        }
        return "int"
    }
    return nil
}

func stableRectString(_ rect: CGRect) -> String {
    "\(round(rect.origin.x * 100) / 100),\(round(rect.origin.y * 100) / 100),\(round(rect.width * 100) / 100),\(round(rect.height * 100) / 100)"
}

func stableFingerprintValue(for node: RuntimeAXNode) -> String {
    if node.role == kAXStaticTextRole as String {
        return ""
    }

    if node.isValueSettable {
        return stringifyValue(node.value)
    }

    switch node.role {
    case kAXCheckBoxRole as String,
         kAXRadioButtonRole as String,
         kAXSliderRole as String,
         kAXScrollBarRole as String:
        return stringifyValue(node.value)
    default:
        return ""
    }
}

func stableFingerprintURL(for node: RuntimeAXNode) -> String {
    guard node.role == kAXTextFieldRole as String else {
        return ""
    }
    return node.url?.absoluteString ?? ""
}

/// Parent index for each position in a depth-annotated DFS flatten.
/// Parent of node[i] is the most recent earlier node with depth == depth[i]-1.
func parentIndicesFromDepths(_ depths: [Int]) -> [Int?] {
    var parents: [Int?] = Array(repeating: nil, count: depths.count)
    var stack: [Int] = []
    for i in 0 ..< depths.count {
        while let top = stack.last, depths[top] >= depths[i] {
            stack.removeLast()
        }
        parents[i] = stack.last
        stack.append(i)
    }
    return parents
}

/// For each index i, the 0-based position of i among its siblings that share
/// the same role+subrole. Used to tie-break when multiple siblings have the
/// same title/identifier.
func childIndicesAmongSameRole(
    roles: [String],
    subroles: [String],
    parents: [Int?]
) -> [Int] {
    var counts: [Int: [String: Int]] = [:] // parentIndex → "role|subrole" → nextIndex
    var result: [Int] = Array(repeating: 0, count: roles.count)
    for i in 0 ..< roles.count {
        let parentKey = parents[i] ?? -1
        let bucketKey = "\(roles[i])|\(subroles[i])"
        let next = counts[parentKey, default: [:]][bucketKey, default: 0]
        result[i] = next
        counts[parentKey, default: [:]][bucketKey] = next + 1
    }
    return result
}

/// Build a signature for each node aligned with `nodes[i]`.
func nodeSignatures(for nodes: [RuntimeAXNode]) -> [CachedNodeSignature] {
    let depths = nodes.map(\.depth)
    let roles = nodes.map(\.role)
    let subroles = nodes.map(\.subrole)
    let parents = parentIndicesFromDepths(depths)
    let childIndices = childIndicesAmongSameRole(
        roles: roles,
        subroles: subroles,
        parents: parents
    )
    return nodes.enumerated().map { i, node in
        CachedNodeSignature(
            depth: node.depth,
            role: node.role,
            subrole: node.subrole,
            title: node.title,
            identifier: node.identifier,
            childIndexAmongSameRole: childIndices[i],
            index: node.index
        )
    }
}

/// Resolve the element index in `fresh` that best matches `cachedIndex`'s
/// parent chain in `cached`. Returns nil if no viable match exists, which
/// callers translate to staleState.
func resolveFreshElementIndex(
    cachedIndex: Int,
    cached: [CachedNodeSignature],
    fresh: [RuntimeAXNode]
) -> Int? {
    guard !cached.isEmpty, !fresh.isEmpty else {
        return nil
    }
    let cachedOffset: Int?
    if let matched = cached.firstIndex(where: { $0.index == cachedIndex }) {
        cachedOffset = matched
    } else if cachedIndex >= 0, cachedIndex < cached.count, cached[cachedIndex].index == nil {
        cachedOffset = cachedIndex
    } else {
        cachedOffset = nil
    }
    guard let startOffset = cachedOffset else {
        return nil
    }

    let cachedParents = parentIndicesFromDepths(cached.map(\.depth))
    var path: [CachedNodeSignature] = []
    var cursor: Int? = startOffset
    while let c = cursor {
        path.append(cached[c])
        cursor = cachedParents[c]
    }
    path.reverse()

    let freshDepths = fresh.map(\.depth)
    let freshParents = parentIndicesFromDepths(freshDepths)
    let freshChildIndices = childIndicesAmongSameRole(
        roles: fresh.map(\.role),
        subroles: fresh.map(\.subrole),
        parents: freshParents
    )

    // Root is position 0 by construction of flattenTree. Verify root role still
    // matches — if the window root changed role entirely, the tree is alien.
    guard let rootStep = path.first, rootStep.role == fresh[0].role else {
        return nil
    }

    var freshCursor = 0
    for step in path.dropFirst() {
        let children = (0 ..< fresh.count).filter { freshParents[$0] == freshCursor }
        var bestScore = Int.min
        var best: Int?
        for child in children {
            let s = matchScore(
                candidate: fresh[child],
                childIndex: freshChildIndices[child],
                target: step
            )
            if s > bestScore {
                bestScore = s
                best = child
            }
        }
        guard let best, bestScore >= 0 else {
            return nil
        }
        freshCursor = best
    }
    return fresh[freshCursor].index
}

private func matchScore(
    candidate: RuntimeAXNode,
    childIndex: Int,
    target: CachedNodeSignature
) -> Int {
    guard candidate.role == target.role else { return Int.min }
    var score = 0

    if !target.subrole.isEmpty {
        if candidate.subrole == target.subrole { score += 2 }
        else if !candidate.subrole.isEmpty { score -= 2 }
    } else if !candidate.subrole.isEmpty {
        score -= 1
    }

    if !target.identifier.isEmpty {
        if candidate.identifier == target.identifier { score += 4 }
        else if !candidate.identifier.isEmpty { score -= 3 }
    }

    if !target.title.isEmpty {
        if candidate.title == target.title { score += 3 }
        else if !candidate.title.isEmpty { score -= 2 }
    }

    if childIndex == target.childIndexAmongSameRole { score += 1 }

    return score
}

func windowLocalPoint(
    fromScreenshotPixel point: CGPoint,
    screenshotSize: CGSize,
    windowFrame: CGRect
) -> CGPoint {
    windowLocalPoint(
        fromScreenshotPixel: Point<ScreenshotPixelSpace>(point),
        screenshotSize: screenshotSize,
        windowFrame: windowFrame
    ).cgPoint
}

func nearlyEqualRects(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 2) -> Bool {
    abs(lhs.origin.x - rhs.origin.x) <= tolerance &&
        abs(lhs.origin.y - rhs.origin.y) <= tolerance &&
        abs(lhs.width - rhs.width) <= tolerance &&
        abs(lhs.height - rhs.height) <= tolerance
}

/// An accessibility element as a set holds it: equal and hashed as Core Foundation compares elements (the same element
/// read twice is two objects).
struct AXElementKey: Hashable {
    let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }

    static func == (lhs: AXElementKey, rhs: AXElementKey) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }
}

func cuRawAttribute(_ element: AXUIElement, name: String) -> Any? {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    guard error == .success else {
        return nil
    }
    return value
}

func cuAttribute<T>(_ element: AXUIElement, name: String) -> T? {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    guard error == .success else {
        return nil
    }
    return value as? T
}

func cuBoolAttribute(_ element: AXUIElement, name: String) -> Bool? {
    cuAttribute(element, name: name) as Bool?
}

func cuTitle(_ element: AXUIElement) -> String {
    cuAttribute(element, name: kAXTitleAttribute as String) as String? ?? ""
}

func cuActions(_ element: AXUIElement) -> [String] {
    var value: CFArray?
    let error = AXUIElementCopyActionNames(element, &value)
    guard error == .success else {
        return []
    }
    return value as? [String] ?? []
}

func cuFrame(_ element: AXUIElement) -> CGRect? {
    guard
        let positionValue = cuAttribute(element, name: kAXPositionAttribute as String) as AXValue?,
        let sizeValue = cuAttribute(element, name: kAXSizeAttribute as String) as AXValue?,
        let position = cuCGPoint(from: positionValue),
        let size = cuCGSize(from: sizeValue)
    else {
        return nil
    }

    return CGRect(origin: position, size: size)
}

func cuIsAttributeSettable(_ element: AXUIElement, name: String) -> Bool {
    var settable = DarwinBoolean(false)
    let error = AXUIElementIsAttributeSettable(
        element,
        name as CFString,
        &settable
    )
    return error == .success && settable.boolValue
}

func cuCGPoint(from value: AXValue) -> CGPoint? {
    guard AXValueGetType(value) == .cgPoint else {
        return nil
    }

    var point = CGPoint.zero
    return AXValueGetValue(value, .cgPoint, &point) ? point : nil
}

func cuCGSize(from value: AXValue) -> CGSize? {
    guard AXValueGetType(value) == .cgSize else {
        return nil
    }

    var size = CGSize.zero
    return AXValueGetValue(value, .cgSize, &size) ? size : nil
}

func cuRange(from value: AXValue) -> CFRange? {
    guard AXValueGetType(value) == .cfRange else {
        return nil
    }

    var range = CFRange()
    return AXValueGetValue(value, .cfRange, &range) ? range : nil
}

func cuCGWindows(for pid: pid_t) -> [CUWindowSnapshot] {
    guard
        let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]
    else {
        return []
    }

    return info.compactMap { entry in
        guard
            let ownerPID = entry[kCGWindowOwnerPID as String] as? Int,
            ownerPID == Int(pid),
            let windowID = entry[kCGWindowNumber as String] as? Int,
            let layer = entry[kCGWindowLayer as String] as? Int
        else {
            return nil
        }

        let ownerName = entry[kCGWindowOwnerName as String] as? String ?? ""
        let name = entry[kCGWindowName as String] as? String ?? ""
        let alpha = entry[kCGWindowAlpha as String] as? Double ?? -1
        let bounds = (entry[kCGWindowBounds as String] as? NSDictionary)
            .flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null

        return CUWindowSnapshot(
            windowID: windowID,
            ownerName: ownerName,
            name: name,
            layer: layer,
            alpha: alpha,
            bounds: bounds
        )
    }
}

func mergeAXWindowCandidates(
    listedWindows: [AXUIElement],
    focusedWindow: AXUIElement?,
    mainWindow: AXUIElement?
) -> [AXUIElement] {
    var merged: [AXUIElement] = []

    for candidate in listedWindows + [focusedWindow, mainWindow].compactMap(\.self) {
        if merged.contains(where: { CFEqual($0, candidate) }) {
            continue
        }
        merged.append(candidate)
    }

    return merged
}
