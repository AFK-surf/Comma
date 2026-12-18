import AppKit
import ApplicationServices
import CoreGraphics
import CUShared
import Foundation
import ObjectiveC
import OSLog

private let virtualDesktopLogger = Logger(
    subsystem: "surf.comma.CommaComputerUse",
    category: "VirtualDesktop"
)

/// Identifies a running or installed macOS application across localized names,
/// English `.app` bundle stems, and bundle identifiers.
public struct AppIdentity: Sendable, Equatable {
    public let bundleIdentifier: String?
    public let localizedName: String?
    public let bundleName: String?
    public let displayName: String?

    public init(
        bundleIdentifier: String? = nil,
        localizedName: String? = nil,
        bundleName: String? = nil,
        displayName: String? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.bundleName = bundleName
        self.displayName = displayName
    }

    public init(runningApp: NSRunningApplication) {
        self.bundleIdentifier = runningApp.bundleIdentifier
        self.localizedName = runningApp.localizedName
        self.bundleName = runningApp.bundleURL?.deletingPathExtension().lastPathComponent
        self.displayName = nil
    }
}

public enum AppIdentifierMatcher {
    static func runningApplication(
        matching query: String,
        in runningApps: [NSRunningApplication]
    ) -> NSRunningApplication? {
        let passes: [(NSApplication.ActivationPolicy, Bool)] = [
            (.regular, false), (.accessory, false), (.regular, true),
        ]
        for (policy, allowFuzzy) in passes {
            let apps = runningApps.filter { $0.activationPolicy == policy }
            if let index = bestMatchIndex(
                for: query,
                in: apps.map(AppIdentity.init(runningApp:)),
                allowFuzzy: allowFuzzy
            ) {
                return apps[index]
            }
        }
        return nil
    }

    public static func bestMatchIndex(
        for query: String,
        in candidates: [AppIdentity],
        allowFuzzy: Bool = true
    ) -> Int? {
        let normalized = normalize(query)
        guard !normalized.isEmpty else { return nil }
        let stripped = stripAppSuffix(normalized)
        guard !stripped.isEmpty else { return nil }

        if let idx = candidates.firstIndex(where: { normalize($0.bundleIdentifier) == normalized }) {
            return idx
        }
        if let idx = candidates.firstIndex(where: { stripAppSuffix(normalize($0.localizedName)) == stripped }) {
            return idx
        }
        if let idx = candidates.firstIndex(where: {
            stripAppSuffix(normalize($0.bundleName)) == stripped
                || stripAppSuffix(normalize($0.displayName)) == stripped
        }) {
            return idx
        }
        guard allowFuzzy else { return nil }

        let matches = { (name: String) in matchesWord(stripped, in: name) }
        return bestNameMatchIndex(in: candidates, extract: { [$0.localizedName] }, matches: matches)
            ?? bestNameMatchIndex(in: candidates, extract: { [$0.bundleName, $0.displayName] }, matches: matches)
    }

    private static func matchesWord(_ stripped: String, in name: String) -> Bool {
        var start = name.startIndex
        while let range = name.range(of: stripped, options: .caseInsensitive, range: start..<name.endIndex) {
            if isWordBoundary(range.lowerBound, in: name) && isWordBoundary(range.upperBound, in: name) {
                return true
            }
            start = name.index(after: range.lowerBound)
        }
        return false
    }

    static func suggestCandidateAppNames(
        for query: String, runningApps: [NSRunningApplication], installedAppNames: [String], limit: Int = 15
    ) -> [String] {
        guard limit > 0 else { return [] }
        let query = stripAppSuffix(normalize(query))
        var running: [String] = []
        var excluded = Set<String>()
        for app in runningApps {
            let stem = app.bundleURL?.deletingPathExtension().lastPathComponent
            let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if app.activationPolicy == .regular, app.processIdentifier != getpid() {
                if let name = name?.isEmpty == false ? name : stem { running.append(name) }
            } else {
                excluded.formUnion([normalize(name), normalize(stem)])
            }
        }

        var seen = Set<String>()
        var ranked: [(rank: Int, lengthDifference: Int, source: Int, key: String, name: String)] = []
        for (source, names) in [running, installedAppNames].enumerated() {
            for name in names {
                let key = normalize(name)
                guard !key.isEmpty, source == 0 || !excluded.contains(key), seen.insert(key).inserted else { continue }
                let rank: Int
                if !query.isEmpty && key == query {
                    rank = 0
                } else if !query.isEmpty && (key.hasPrefix(query) || matchesWord(query, in: name)) {
                    rank = 1
                } else {
                    rank = typoRank(query, key)
                }
                let difference = (2...3).contains(rank) ? abs(key.count - query.count) : 0
                ranked.append((rank, difference, source, key, name))
            }
        }
        return ranked.sorted(by: <).prefix(limit).map(\.name)
    }

    // Rank names within one edit, or two edits for longer queries. Other names share the fallback rank.
    private static func typoRank(_ query: String, _ name: String) -> Int {
        let threshold = query.count < 5 ? 1 : 2
        guard !query.isEmpty, abs(query.count - name.count) <= threshold else { return 4 }
        let letters = Array(name)
        var row = Array(0...letters.count)
        for character in query {
            var diagonal = row[0]
            row[0] += 1
            for (i, letter) in letters.enumerated() {
                let above = row[i + 1]
                row[i + 1] = min(above + 1, row[i] + 1, diagonal + (character == letter ? 0 : 1))
                diagonal = above
            }
            if row.min()! > threshold { return 4 }
        }
        let distance = row[letters.count]
        return distance <= threshold ? 1 + distance : 4
    }

    private static func isWordBoundary(_ index: String.Index, in name: String) -> Bool {
        guard index != name.startIndex && index != name.endIndex else { return true }
        let previous = name[name.index(before: index)]
        let current = name[index]
        if !previous.isLetter && !previous.isNumber || !current.isLetter && !current.isNumber { return true }
        if previous.isNumber != current.isNumber { return true }
        if (previous.isLetter && !previous.isCased) || (current.isLetter && !current.isCased) { return true }
        return current.isUppercase && (previous.isLowercase
            || name[name.index(after: index)...].first?.isLowercase == true)
    }

    private static func bestNameMatchIndex(
        in candidates: [AppIdentity],
        extract: (AppIdentity) -> [String?],
        matches: (String) -> Bool
    ) -> Int? {
        var best: (index: Int, length: Int, text: String)?
        for (index, candidate) in candidates.enumerated() {
            let matching = extract(candidate).compactMap { value -> String? in
                guard let value else { return nil }
                let name = stripAppSuffix(value.trimmingCharacters(in: .whitespacesAndNewlines))
                return matches(name) ? name.lowercased() : nil
            }
            guard let shortest = matching.min(by: {
                if $0.count != $1.count { return $0.count < $1.count }
                return $0 < $1
            }) else {
                continue
            }
            if let current = best {
                if shortest.count < current.length
                    || (shortest.count == current.length && shortest < current.text)
                {
                    best = (index, shortest.count, shortest)
                }
            } else {
                best = (index, shortest.count, shortest)
            }
        }
        return best?.index
    }

    private static func normalize(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private static func stripAppSuffix(_ value: String) -> String {
        if value.lowercased().hasSuffix(".app") {
            return String(value.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }
}

/// Snapshot of AX window properties used to select an app's primary window for
/// virtual-desktop migration.
public struct VirtualDesktopWindowCandidate: Sendable, Equatable {
    public let title: String
    public let subrole: String
    public let isMain: Bool
    public let isFocused: Bool
    public let isMinimized: Bool
    public let isFullScreen: Bool
    public let frame: CGRect?

    public init(
        title: String,
        subrole: String = "",
        isMain: Bool = false,
        isFocused: Bool = false,
        isMinimized: Bool = false,
        isFullScreen: Bool = false,
        frame: CGRect? = nil
    ) {
        self.title = title
        self.subrole = subrole
        self.isMain = isMain
        self.isFocused = isFocused
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
        self.frame = frame
    }
}

public enum VirtualDesktopWindowSelector {
    public static func selectIndex(
        from candidates: [VirtualDesktopWindowCandidate],
        preferredTitle: String? = nil
    ) -> Int? {
        guard !candidates.isEmpty else { return nil }
        let indexed = Array(candidates.enumerated())

        let usable = indexed.filter { _, c in
            guard !c.isMinimized, !c.isFullScreen else { return false }
            guard let frame = c.frame else { return true }
            return frame.width >= 50 && frame.height >= 50
        }
        let nonMinimized = indexed.filter { !$0.element.isMinimized && !$0.element.isFullScreen }
        let pool = !usable.isEmpty ? usable : (!nonMinimized.isEmpty ? nonMinimized : indexed)

        if let wanted = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !wanted.isEmpty
        {
            if let exact = pool.first(where: { $0.element.title.lowercased() == wanted }) {
                return exact.offset
            }
            if let partial = pool.first(where: { $0.element.title.lowercased().contains(wanted) }) {
                return partial.offset
            }
        }

        if let main = pool.first(where: { $0.element.isMain }) {
            return main.offset
        }
        if let focused = pool.first(where: { $0.element.isFocused }) {
            return focused.offset
        }

        let standard = pool.filter { $0.element.subrole == (kAXStandardWindowSubrole as String) }
        if let largestStandard = largestByArea(in: standard) {
            return largestStandard.offset
        }
        if let largest = largestByArea(in: pool) {
            return largest.offset
        }
        return pool.first?.offset
    }

    private static func largestByArea(
        in candidates: [(offset: Int, element: VirtualDesktopWindowCandidate)]
    ) -> (offset: Int, element: VirtualDesktopWindowCandidate)? {
        candidates
            .compactMap { entry -> ((offset: Int, element: VirtualDesktopWindowCandidate), CGFloat)? in
                guard let frame = entry.element.frame, !frame.isEmpty else { return nil }
                return (entry, frame.width * frame.height)
            }
            .max(by: { $0.1 < $1.1 })?
            .0
    }
}

/// Pure decision policy for whether Computer Use should launch or reopen an app
/// via `NSWorkspace.openApplication`.
public enum VirtualDesktopAppLaunchPolicy {
    /// Returns `true` only when launching/reopening is allowed and will not
    /// disturb an already-running app whose windows live on another Mission
    /// Control Space or Full-Screen Space (which AX omits from the current Space).
    public static func shouldLaunchOrReopen(
        isRunning: Bool,
        hasVisibleAXWindow: Bool,
        hasAnyLayerZeroCGWindow: Bool,
        allowLaunch: Bool
    ) -> Bool {
        guard allowLaunch else { return false }
        if hasVisibleAXWindow {
            return false
        }
        if isRunning && hasAnyLayerZeroCGWindow {
            return false
        }
        return true
    }
}

/// Tracks the live user-selected foreground PID across an explicit
/// `VirtualDesktopManager` lifecycle operation (launch, unhide, unminimize,
/// or synchronous migration) via `NSWorkspace.didActivateApplicationNotification`.
///
/// Using an ordered activation history rather than a static start-of-operation PID:
/// - `A -> B` (target self-activates, even before `openApplication` completes) restores `A`.
/// - `A -> C` (user switches to `C`) preserves `C`.
/// - `A -> C -> B` (user switches to `C`, then target self-activates) restores `C` (never stale `A`).
/// - `B -> B` (user was already working in target `B`) never suppresses `B` and never restores.
public struct VirtualDesktopFocusTracker: Equatable, Sendable {
    public let initialFrontmostPID: pid_t?
    public let selfPID: pid_t
    public private(set) var suppressedTargetPIDs: Set<pid_t>
    private var activationHistory: [pid_t]

    public init(
        initialFrontmostPID: pid_t?,
        suppressedTargetPIDs: Set<pid_t> = [],
        selfPID: pid_t
    ) {
        self.selfPID = selfPID
        let resolvedInitial: pid_t? = if let initialFrontmostPID, initialFrontmostPID != selfPID {
            initialFrontmostPID
        } else {
            nil
        }
        self.initialFrontmostPID = resolvedInitial
        self.activationHistory = resolvedInitial.map { [$0] } ?? []
        // Never suppress the app the user was ALREADY working in before this operation started.
        self.suppressedTargetPIDs = suppressedTargetPIDs.filter { $0 != resolvedInitial }
    }

    public mutating func addSuppressedTarget(_ pid: pid_t) {
        guard pid != initialFrontmostPID else { return }
        suppressedTargetPIDs.insert(pid)
    }

    public mutating func recordActivation(_ pid: pid_t) {
        guard pid != selfPID else { return }
        if activationHistory.last != pid {
            activationHistory.append(pid)
            if activationHistory.count > 32 {
                activationHistory.removeFirst(activationHistory.count - 32)
            }
        }
    }

    public var restoreTargetPID: pid_t? {
        activationHistory.last { !suppressedTargetPIDs.contains($0) }
    }

    /// `true` once any external app OTHER than `initialFrontmostPID` and
    /// `suppressedTargetPIDs` has activated since tracking began (used by the
    /// post-launch watch to permanently relinquish focus restoration once the
    /// user manually switches to another app).
    public var userSwitchedAwayFromInitial: Bool {
        activationHistory.contains { pid in
            pid != initialFrontmostPID && !suppressedTargetPIDs.contains(pid)
        }
    }

    public func restorePIDIfStolen(
        by targetPID: pid_t,
        currentFrontmostPID: pid_t?
    ) -> pid_t? {
        // If the user was already working in `targetPID` at operation start, we
        // never claim focus ownership over `targetPID` (fail-open on both B -> B
        // and B -> C -> B, since switching back to B is indistinguishable from steal).
        guard initialFrontmostPID != targetPID else { return nil }
        guard let candidate = restoreTargetPID,
              VirtualDesktopFocusGuard.shouldRestoreFrontmost(
                  previousPID: candidate,
                  targetPID: targetPID,
                  currentFrontmostPID: currentFrontmostPID
              )
        else {
            return nil
        }
        return candidate
    }
}

/// Guards the user's active application focus during background app launches
/// and window migrations.
public enum VirtualDesktopFocusGuard {
    /// Restores `previousPID` ONLY when the launched/migrated target app stole
    /// frontmost activation away from a different app. Never overrides focus if
    /// the user was already in `targetPID` or intentionally switched to a third
    /// application.
    public static func shouldRestoreFrontmost(
        previousPID: pid_t?,
        targetPID: pid_t,
        currentFrontmostPID: pid_t?
    ) -> Bool {
        guard let previousPID, let currentFrontmostPID else { return false }
        guard previousPID != targetPID else { return false }
        return currentFrontmostPID == targetPID
    }
}

/// Per-tick decision for the asynchronous post-launch watch task.
public struct VirtualDesktopPostLaunchWatchAction: Equatable, Sendable {
    public let shouldIsolateWindows: Bool
    public let shouldKeepGuardingFocus: Bool
    public let shouldAttemptFocusRestore: Bool
    public let shouldContinueWatch: Bool
}

/// Pure policy decoupling post-launch window isolation from focus restoration.
public enum VirtualDesktopPostLaunchWatchPolicy {
    /// Evaluates one post-launch watch tick:
    /// - If the user switches to a third non-managed app, focus restoration stops
    ///   (`shouldKeepGuardingFocus == false`) so we never yank them back, while
    ///   virtual-desktop window isolation continues for late-spawning windows.
    /// - Another session-managed app self-activating during multi-app launch is
    ///   ignored as a user switch.
    public static func step(
        isolateToVirtualDesktop: Bool,
        guardingFocus: Bool,
        remainingRestoreAttempts: Int,
        previousPID: pid_t?,
        launchedPID: pid_t,
        currentFrontmostPID: pid_t?,
        managedPIDs: Set<pid_t>,
        userTookOverFocus: Bool = false
    ) -> VirtualDesktopPostLaunchWatchAction {
        var keepGuarding = guardingFocus && !userTookOverFocus && remainingRestoreAttempts > 0
        if keepGuarding,
           let previousPID,
           let frontPID = currentFrontmostPID,
           frontPID != previousPID,
           frontPID != launchedPID,
           !managedPIDs.contains(frontPID)
        {
            keepGuarding = false
        }
        let shouldRestore = keepGuarding && VirtualDesktopFocusGuard.shouldRestoreFrontmost(
            previousPID: previousPID,
            targetPID: launchedPID,
            currentFrontmostPID: currentFrontmostPID
        )
        let shouldContinue = isolateToVirtualDesktop || keepGuarding
        return VirtualDesktopPostLaunchWatchAction(
            shouldIsolateWindows: isolateToVirtualDesktop,
            shouldKeepGuardingFocus: keepGuarding,
            shouldAttemptFocusRestore: shouldRestore,
            shouldContinueWatch: shouldContinue
        )
    }
}

/// Resolves installed macOS `.app` bundles from standard application folders
/// and LaunchServices without launching subprocesses.
public enum VirtualDesktopAppResolver {
    public static func defaultSearchDirectories() -> [URL] {
        searchDirectories(includeUtilities: true)
    }

    private static func searchDirectories(includeUtilities: Bool) -> [URL] {
        let systemRoots = ["/Applications", "/System/Applications"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        return systemRoots.flatMap { root in
            includeUtilities ? [root, root.appendingPathComponent("Utilities", isDirectory: true)] : [root]
        } + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
    }

    @MainActor
    public static func resolveAppBundleURL(
        matching query: String,
        searchDirectories: [URL]? = nil,
        selfBundleID: String? = Bundle.main.bundleIdentifier,
        allowLaunchServicesLookup: Bool = true
    ) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if allowLaunchServicesLookup,
           let direct = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed)
        {
            let resolvedID = readBundleInfo(at: direct).bundleIdentifier
            if let selfBundleID, !selfBundleID.isEmpty, resolvedID == selfBundleID {
                return nil
            }
            if let resolvedID, ComputerUseCore.commaSelfBundleIDs.contains(resolvedID.lowercased()) {
                return nil
            }
            return direct
        }

        let candidates = installedApps(in: searchDirectories ?? defaultSearchDirectories(), excluding: selfBundleID)
        guard let index = AppIdentifierMatcher.bestMatchIndex(
            for: trimmed,
            in: candidates.map(\.identity)
        ) else {
            return nil
        }
        let chosen = candidates[index]
        if let resolvedID = chosen.identity.bundleIdentifier,
           ComputerUseCore.commaSelfBundleIDs.contains(resolvedID.lowercased())
        {
            return nil
        }
        return chosen.url
    }

    static func installedGUIAppNames(
        in directories: [URL] = searchDirectories(includeUtilities: false), selfBundleID: String? = Bundle.main.bundleIdentifier
    ) -> [String] {
        installedApps(in: directories, excluding: selfBundleID, guiOnly: true).compactMap(\.identity.bundleName)
    }

    private static func installedApps(
        in directories: [URL], excluding selfBundleID: String?, guiOnly: Bool = false
    ) -> [(url: URL, identity: AppIdentity)] {
        let fm = FileManager.default
        var candidates: [(url: URL, identity: AppIdentity)] = []

        for dir in directories {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            let sortedItems = items.sorted { lhs, rhs in
                let lName = lhs.lastPathComponent.lowercased()
                let rName = rhs.lastPathComponent.lowercased()
                if lName != rName { return lName < rName }
                return lhs.lastPathComponent < rhs.lastPathComponent
            }

            for url in sortedItems where url.pathExtension.lowercased() == "app" {
                let info = readBundleInfo(at: url)
                if guiOnly && !info.isGUI { continue }
                if let selfBundleID, !selfBundleID.isEmpty, info.bundleIdentifier == selfBundleID {
                    continue
                }
                let displayName = fm.displayName(atPath: url.path)
                let identity = AppIdentity(
                    bundleIdentifier: info.bundleIdentifier,
                    localizedName: info.displayName ?? info.bundleName,
                    bundleName: url.deletingPathExtension().lastPathComponent,
                    displayName: displayName
                )
                candidates.append((url, identity))
            }
        }
        return candidates
    }

    private static func readBundleInfo(at appURL: URL) -> (
        bundleIdentifier: String?,
        displayName: String?,
        bundleName: String?,
        isGUI: Bool
    ) {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard
            let data = try? Data(contentsOf: plistURL),
            let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            return (nil, nil, nil, false)
        }
        return (
            bundleIdentifier: dict["CFBundleIdentifier"] as? String,
            displayName: dict["CFBundleDisplayName"] as? String,
            bundleName: dict["CFBundleName"] as? String,
            isGUI: !["LSUIElement", "LSBackgroundOnly"].contains { key in
                (dict[key] as? NSNumber)?.boolValue == true || (dict[key] as? NSString)?.boolValue == true
            }
        )
    }
}

/// Manages background and physical-screen application launching for Computer Use.
@MainActor
public final class VirtualDesktopManager {
    private var sessionGeneration: UInt64 = 0
    private var migrationEpoch: UInt64 = 0

    private static let focusRestoreAXTimeoutSeconds: Float = 0.25
    private static let maxLaunchFocusRestoreAttempts = 8

    @MainActor
    final class ScopedFocusTracker {
        var state: VirtualDesktopFocusTracker
        private nonisolated(unsafe) var observer: NSObjectProtocol?

        init(
            initialFrontmostPID: pid_t?,
            suppressedTargetPIDs: Set<pid_t> = [],
            selfPID: pid_t = getpid()
        ) {
            self.state = VirtualDesktopFocusTracker(
                initialFrontmostPID: initialFrontmostPID,
                suppressedTargetPIDs: suppressedTargetPIDs,
                selfPID: selfPID
            )
            self.observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                    .processIdentifier
                MainActor.assumeIsolated {
                    guard let self, let pid else { return }
                    self.state.recordActivation(pid)
                }
            }
        }

        func addSuppressedTarget(_ pid: pid_t) {
            state.addSuppressedTarget(pid)
        }

        var restoreTargetPID: pid_t? {
            state.restoreTargetPID
        }

        var suppressedTargetPIDs: Set<pid_t> {
            state.suppressedTargetPIDs
        }

        var userSwitchedAwayFromInitial: Bool {
            state.userSwitchedAwayFromInitial
        }

        func restorePIDIfStolen(by targetPID: pid_t, currentFrontmostPID: pid_t?) -> pid_t? {
            state.restorePIDIfStolen(by: targetPID, currentFrontmostPID: currentFrontmostPID)
        }

        func stop() {
            if let observer {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
                self.observer = nil
            }
        }

        deinit {
            if let observer {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
            }
        }
    }

    public var currentSessionGeneration: UInt64 {
        sessionGeneration
    }

    /// Optional callback notifying the session-scoped `BackgroundFocusGuard`
    /// whenever a target app PID is launched in the background so delayed
    /// self-activation is caught event-driven.
    public var onBackgroundTargetPID: ((pid_t, TimeInterval, pid_t?) -> Void)?

    public init() {}

    public func stop() {
        sessionGeneration &+= 1
    }

    func canContinueMigration(
        generation: UInt64,
        migrationEpoch epoch: UInt64,
        isolateToVirtualDesktop _: Bool
    ) -> Bool {
        sessionGeneration == generation && migrationEpoch == epoch
    }

    public func launchAppsInBackgroundIfNeeded(named appNames: [String]) async {
        let generation = sessionGeneration
        let epoch = migrationEpoch
        let focusTracker = ScopedFocusTracker(initialFrontmostPID: currentExternalFrontmostPID())
        defer { focusTracker.stop() }
        for query in appNames {
            guard !Task.isCancelled,
                  canContinueMigration(generation: generation, migrationEpoch: epoch, isolateToVirtualDesktop: false)
            else { return }
            await launchAppInBackgroundIfNeeded(
                named: query,
                focusTracker: focusTracker,
                generation: generation,
                migrationEpoch: epoch
            )
        }
    }

    /// Plain background-mode fallback when the virtual desktop is disabled:
    /// launches an unrunning or genuinely windowless installed app silently
    /// (`activates = false`) and restores user focus if the app tries to steal
    /// activation.
    public func launchAppInBackgroundIfNeeded(named query: String) async {
        let focusTracker = ScopedFocusTracker(initialFrontmostPID: currentExternalFrontmostPID())
        defer { focusTracker.stop() }
        await launchAppInBackgroundIfNeeded(
            named: query,
            focusTracker: focusTracker,
            generation: sessionGeneration,
            migrationEpoch: migrationEpoch
        )
    }

    /// Physical-screen Quick CUA (`virtual_desktop: false`): launches or activates the target app in the foreground.
    public func activateOrLaunchAppOnPhysicalScreen(
        named query: String,
        preferredWindowTitle: String? = nil,
        shouldContinue: @MainActor () -> Bool = { true }
    ) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, shouldContinue() else { return }
        let generation = sessionGeneration
        let bringToFront: (NSRunningApplication) -> Void = { app in
            app.unhide()
            _ = app.activate()
            if AXIsProcessTrusted() {
                let appEl = AXUIElementCreateApplication(app.processIdentifier)
                _ = AXUIElementSetMessagingTimeout(appEl, Self.focusRestoreAXTimeoutSeconds)
                _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
        }
        let running = matchingRunningApplication(for: trimmed)
        let targetPID: pid_t
        if let appURL = resolveBundleURL(for: trimmed, runningApp: running) {
            do {
                targetPID = try await Self.openApplication(at: appURL, activates: true)
            } catch {
                virtualDesktopLogger.warning("Foreground launch failed for \(trimmed, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return
            }
            guard !Task.isCancelled, sessionGeneration == generation, shouldContinue() else { return }
            if let app = NSRunningApplication(processIdentifier: targetPID), !app.isTerminated, !app.isActive {
                bringToFront(app)
            }
        } else if let running {
            targetPID = running.processIdentifier
            bringToFront(running)
        } else {
            return
        }
        if let app = NSRunningApplication(processIdentifier: targetPID), !app.isTerminated, shouldContinue() {
            let windows = mergedAXWindows(of: app)
            if !hasUsableAXWindow(in: windows) {
                _ = unminimizeWindow(in: windows, preferredTitle: preferredWindowTitle)
            } else if let wanted = preferredWindowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty {
                let candidates = windows.map(windowCandidate(for:))
                if let idx = VirtualDesktopWindowSelector.selectIndex(from: candidates, preferredTitle: wanted),
                   candidates[idx].title.lowercased().contains(wanted.lowercased())
                {
                    _ = AXUIElementPerformAction(windows[idx], kAXRaiseAction as CFString)
                }
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 2.0
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard !Task.isCancelled, sessionGeneration == generation, shouldContinue(),
                  let app = NSRunningApplication(processIdentifier: targetPID), !app.isTerminated
            else { return }
            if hasUsableAXWindow(of: app) { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func launchAppInBackgroundIfNeeded(
        named query: String,
        focusTracker: ScopedFocusTracker,
        generation: UInt64,
        migrationEpoch epoch: UInt64
    ) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let running = matchingRunningApplication(for: trimmed)
        let hasAX = running.map { hasUsableAXWindow(of: $0) } ?? false
        let hasCG = running.map { hasAnyLayerZeroCGWindow(for: $0.processIdentifier) } ?? false
        guard VirtualDesktopAppLaunchPolicy.shouldLaunchOrReopen(
            isRunning: running != nil,
            hasVisibleAXWindow: hasAX,
            hasAnyLayerZeroCGWindow: hasCG,
            allowLaunch: true
        ) else {
            return
        }
        guard let appURL = resolveBundleURL(for: trimmed, runningApp: running) else { return }
        await launchAndIsolateInBackground(
            appURL: appURL,
            query: trimmed,
            preferredWindowTitle: nil,
            isolateToVirtualDesktop: false,
            focusTracker: focusTracker,
            generation: generation,
            migrationEpoch: epoch
        )
    }

    private func launchAndIsolateInBackground(
        appURL: URL,
        query: String,
        preferredWindowTitle: String?,
        isolateToVirtualDesktop: Bool,
        focusTracker: ScopedFocusTracker,
        generation: UInt64,
        migrationEpoch epoch: UInt64
    ) async {
        let preLaunchFrontmostPID = currentExternalFrontmostPID()
        let launchedPID: pid_t
        do {
            launchedPID = try await Self.openApplication(at: appURL, activates: false)
        } catch {
            virtualDesktopLogger.warning(
                "Background launch failed for \(query, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return
        }

        guard !Task.isCancelled,
              canContinueMigration(
                  generation: generation,
                  migrationEpoch: epoch,
                  isolateToVirtualDesktop: isolateToVirtualDesktop
              )
        else { return }
        focusTracker.addSuppressedTarget(launchedPID)
        onBackgroundTargetPID?(
            launchedPID,
            BackgroundFocusGuardPolicy.defaultLaunchTailSeconds,
            preLaunchFrontmostPID
        )

        let timeout: TimeInterval = isolateToVirtualDesktop ? 5.0 : 3.0
        let deadline = ProcessInfo.processInfo.systemUptime + timeout

        while ProcessInfo.processInfo.systemUptime < deadline {
            guard !Task.isCancelled,
                  canContinueMigration(
                      generation: generation,
                      migrationEpoch: epoch,
                      isolateToVirtualDesktop: isolateToVirtualDesktop
                  )
            else { return }

            guard let app = NSRunningApplication(processIdentifier: launchedPID), !app.isTerminated else {
                return
            }

            let windows = mergedAXWindows(of: app)
            if hasUsableAXWindow(in: windows) {
                // Brief inline settle so initial splash replacement finishes before returning.
                try? await Task.sleep(nanoseconds: 80_000_000)
                return
            }

            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private static func openApplication(at appURL: URL, activates: Bool) async throws -> pid_t {
        try await withCheckedThrowingContinuation { continuation in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = activates
            config.hides = false
            config.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let app {
                    continuation.resume(returning: app.processIdentifier)
                } else {
                    continuation.resume(throwing: VirtualDesktopError.launchFailed)
                }
            }
        }
    }

    private func matchingRunningApplication(for query: String) -> NSRunningApplication? {
        let selfPID = getpid()
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != selfPID
                && !ComputerUseCore.commaSelfBundleIDs.contains($0.bundleIdentifier?.lowercased() ?? "")
        }
        return AppIdentifierMatcher.runningApplication(matching: query, in: apps)
    }

    private func resolveBundleURL(for query: String, runningApp: NSRunningApplication?) -> URL? {
        if let bundleID = runningApp?.bundleIdentifier?.lowercased(),
           ComputerUseCore.commaSelfBundleIDs.contains(bundleID)
        {
            return nil
        }
        let selfURL = Bundle.main.bundleURL.standardizedFileURL
        let candidate = runningApp?.bundleURL ?? VirtualDesktopAppResolver.resolveAppBundleURL(matching: query)
        guard let candidate, candidate.standardizedFileURL != selfURL else {
            return nil
        }
        return candidate
    }

    public func currentExternalFrontmostPID() -> pid_t? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid()
        else { return nil }
        return front.processIdentifier
    }

    @discardableResult
    private func restoreFocusIfStolen(using tracker: ScopedFocusTracker, targetPID: pid_t) -> Bool {
        let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let restorePID = tracker.restorePIDIfStolen(
            by: targetPID,
            currentFrontmostPID: currentPID
        ) else {
            return false
        }
        return restoreFocusIfStolen(previousPID: restorePID, targetPID: targetPID)
    }

    @discardableResult
    public func restoreFocusIfStolen(previousPID: pid_t?, targetPID: pid_t) -> Bool {
        let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard VirtualDesktopFocusGuard.shouldRestoreFrontmost(
            previousPID: previousPID,
            targetPID: targetPID,
            currentFrontmostPID: currentPID
        ) else {
            return false
        }
        guard let previousPID,
              let previousApp = NSRunningApplication(processIdentifier: previousPID),
              !previousApp.isTerminated
        else {
            return false
        }
        // On macOS 14–27, NSRunningApplication.activate() is cooperative and ignored
        // when called by an inactive `.accessory` daemon. Setting kAXFrontmostAttribute
        // through our granted Accessibility permission reliably returns frontmost focus
        // to the user's app without stealing Spaces. Use a short dedicated AX timeout
        // so a hung app can never stall MainActor.
        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(previousPID)
            _ = AXUIElementSetMessagingTimeout(appEl, Self.focusRestoreAXTimeoutSeconds)
            if AXUIElementSetAttributeValue(
                appEl,
                kAXFrontmostAttribute as CFString,
                kCFBooleanTrue
            ) == .success {
                return true
            }
        }
        // Re-check current frontmost after AX failure/timeout so we never yank focus back
        // if the user intentionally switched to a third app while AX was in flight.
        let latestPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard VirtualDesktopFocusGuard.shouldRestoreFrontmost(
            previousPID: previousPID,
            targetPID: targetPID,
            currentFrontmostPID: latestPID
        ) else {
            return false
        }
        return previousApp.activate()
    }

    private func mergedAXWindows(
        of app: NSRunningApplication,
        timeoutSeconds: Float? = nil
    ) -> [AXUIElement] {
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        if let timeoutSeconds {
            _ = AXUIElementSetMessagingTimeout(appEl, timeoutSeconds)
        } else {
            ComputerUseCore.configureAXMessagingTimeout(appEl)
        }
        return mergeAXWindowCandidates(
            listedWindows: cuAttribute(appEl, name: kAXWindowsAttribute as String) as [AXUIElement]? ?? [],
            focusedWindow: cuAttribute(appEl, name: kAXFocusedWindowAttribute as String) as AXUIElement?,
            mainWindow: cuAttribute(appEl, name: kAXMainWindowAttribute as String) as AXUIElement?
        )
    }

    @discardableResult
    private func unminimizeWindow(in windows: [AXUIElement], preferredTitle: String?) -> Bool {
        let minimized = windows.filter { cuBoolAttribute($0, name: kAXMinimizedAttribute as String) == true }
        guard !minimized.isEmpty else { return false }
        let idx = VirtualDesktopWindowSelector.selectIndex(from: minimized.map(windowCandidate(for:)), preferredTitle: preferredTitle) ?? 0
        _ = AXUIElementSetAttributeValue(minimized[idx], kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        return true
    }

    private func hasUsableAXWindow(of app: NSRunningApplication) -> Bool {
        hasUsableAXWindow(in: mergedAXWindows(of: app))
    }

    private func hasUsableAXWindow(in windows: [AXUIElement]) -> Bool {
        windows.contains { window in
            guard cuBoolAttribute(window, name: kAXMinimizedAttribute as String) != true else {
                return false
            }
            guard let frame = cuFrame(window) else { return false }
            return frame.width >= 50 && frame.height >= 50
        }
    }

    private func hasAnyLayerZeroCGWindow(for pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }
        for info in list {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid
            else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { continue }
            if bounds.width >= 50 && bounds.height >= 50 {
                return true
            }
        }
        return false
    }

    private func windowCandidate(for window: AXUIElement) -> VirtualDesktopWindowCandidate {
        VirtualDesktopWindowCandidate(
            title: cuTitle(window),
            subrole: cuAttribute(window, name: kAXSubroleAttribute as String) as String? ?? "",
            isMain: cuBoolAttribute(window, name: kAXMainAttribute as String) == true,
            isFocused: cuBoolAttribute(window, name: kAXFocusedAttribute as String) == true,
            isMinimized: cuBoolAttribute(window, name: kAXMinimizedAttribute as String) == true,
            isFullScreen: cuBoolAttribute(window, name: "AXFullScreen") == true,
            frame: cuFrame(window)
        )
    }

}

public enum VirtualDesktopError: LocalizedError {
    case privateAPIUnavailable
    case creationFailed
    case launchFailed

    public var errorDescription: String? {
        switch self {
        case .privateAPIUnavailable:
            "CGVirtualDisplay private API is unavailable on this macOS version"
        case .creationFailed:
            "Failed to create virtual display for Comma Computer Use"
        case .launchFailed:
            "Failed to launch target application in the background"
        }
    }
}
