import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct PermissionPaneStatus: Codable, Sendable, Equatable {
    public let pane: PermissionPane
    public let granted: Bool

    public init(pane: PermissionPane, granted: Bool) {
        self.pane = pane
        self.granted = granted
    }
}

public struct PermissionStatusReport: Codable, Sendable, Equatable {
    public let bundlePath: String?
    public let statuses: [PermissionPaneStatus]

    public init(bundlePath: String?, statuses: [PermissionPaneStatus]) {
        self.bundlePath = bundlePath
        self.statuses = statuses
    }

    public var allGranted: Bool {
        statuses.allSatisfy(\.granted)
    }

    public func pretty() -> String {
        var lines: [String] = []
        if let bundlePath {
            lines.append("daemon bundle: \(bundlePath)")
        }
        for entry in statuses {
            let flag = entry.granted ? "granted" : "missing"
            lines.append("  \(entry.pane.rawValue): \(flag)")
        }
        return lines.joined(separator: "\n")
    }
}

/// What a new process says about the grants.
public struct FreshPermissions: Sendable, Equatable {
    public var grants: [PermissionPane: Bool]
    /// The user allowed the app to control some apps only. Accessibility is then not granted.
    public var chosenAppsOnly: Bool

    public init(grants: [PermissionPane: Bool], chosenAppsOnly: Bool) {
        self.grants = grants
        self.chosenAppsOnly = chosenAppsOnly
    }
}

public enum PermissionStatusProbe {
    public static func check(_ pane: PermissionPane) -> Bool {
        switch pane {
        case .accessibility:
            AXIsProcessTrusted()
        case .screenRecording:
            CGPreflightScreenCaptureAccess()
        }
    }

    /// The grant as a process started now would have it: asked of a new process (this executable's
    /// `--permissions-status`), as a running one keeps what it had when it started. Nil when it does not say. Ported
    /// from still.fail's Status.swift `fresh` (its `status` argument).
    public static func fresh(_ pane: PermissionPane) -> Bool? {
        freshGrants()?.grants[pane]
    }

    /// `fresh` for every pane, from one process.
    public static func freshGrants() -> FreshPermissions? {
        guard let executable = Bundle.main.executablePath else { return nil }
        return freshGrants(executable: URL(fileURLWithPath: executable), timeout: 10)
    }

    /// Ends a process that does not answer within `timeout` seconds.
    static func freshGrants(executable: URL, timeout: TimeInterval) -> FreshPermissions? {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--permissions-status"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        nonisolated(unsafe) let child = process
        let deadline = DispatchWorkItem {
            guard child.isRunning, child.processIdentifier > 0 else { return }
            kill(child.processIdentifier, SIGKILL)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit else { return nil }
        let said = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard
            let permissions = said?["permissions"] as? [String: Any],
            let accessibility = permissions["accessibility"] as? Bool,
            let screenRecording = permissions["screenRecording"] as? Bool
        else { return nil }
        return FreshPermissions(
            grants: [.accessibility: accessibility, .screenRecording: screenRecording],
            chosenAppsOnly: permissions["chosenAppsOnly"] as? Bool ?? false
        )
    }

    /// `own`, with the answers of a new process where it gives any. Asks off the caller's thread.
    public static func report(
        own: PermissionStatusReport = report(), freshProbe: (@Sendable () -> FreshPermissions?)?
    ) async -> PermissionStatusReport {
        guard let freshProbe, let fresh = await Task.detached(operation: freshProbe).value else { return own }
        return PermissionStatusReport(
            bundlePath: own.bundlePath,
            statuses: own.statuses.map { PermissionPaneStatus(pane: $0.pane, granted: fresh.grants[$0.pane] ?? $0.granted) }
        )
    }

    public static func report() -> PermissionStatusReport {
        let statuses = PermissionPane.allCases.map {
            PermissionPaneStatus(pane: $0, granted: check($0))
        }
        return PermissionStatusReport(
            bundlePath: Bundle.main.bundleURL.path,
            statuses: statuses
        )
    }
}
