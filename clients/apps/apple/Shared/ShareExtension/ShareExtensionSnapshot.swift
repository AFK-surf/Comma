import CommaCore
import Foundation

/**
 * What the app last showed, for the share extension (`CommaShareExtension`): the backend, whose account, the Workspace
 * and its Router chat, where the sheet sends. Only what the sheet routes by: never a credential (the extension reads the
 * session from the Keychain, `SharedSessionReader`). The app writes it as these change and clears it at sign-out; the
 * extension uses it only for the account the Keychain session is, so a snapshot of an account signed out since is never
 * used for another one. A snapshot an earlier build wrote, with more in it, reads as this one.
 */
struct ShareExtensionSnapshot: Codable, Equatable, Sendable {
    /// The API origin the app used (`AppConfiguration.baseURL`), after the hidden backend switch.
    let backendOrigin: String
    let accountUserID: String
    let workspace: Workspace
    /// The Workspace's Router chat, once the app resolved it; the extension opens it itself without one.
    let routerConversationID: String?
    /// Seconds since 1970.
    let updatedAt: TimeInterval

    init(backendOrigin: String, accountUserID: String, workspace: Workspace, routerConversationID: String?,
         updatedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.backendOrigin = backendOrigin
        self.accountUserID = accountUserID
        self.workspace = workspace
        self.routerConversationID = routerConversationID
        self.updatedAt = updatedAt
    }
}

/// The App Group's defaults, where the app writes the snapshot and the backend it uses and the extension reads them.
struct ShareExtensionStore: @unchecked Sendable {
    static let snapshotKey = "comma.share.snapshot"
    /// The known backend the app uses (`BackendEnvironment.rawValue`), as the hidden switch left it.
    static let backendKey = "comma.share.backend-environment"

    let defaults: UserDefaults?

    init(defaults: UserDefaults?) { self.defaults = defaults }

    /// The App Group this build names (`COMMA_APP_GROUP`), or none (a build without one shares nothing).
    static func appGroup(bundle: Bundle = .main) -> ShareExtensionStore {
        let group = bundle.object(forInfoDictionaryKey: "COMMA_APP_GROUP") as? String
        return ShareExtensionStore(defaults: group.flatMap { $0.isEmpty ? nil : UserDefaults(suiteName: $0) })
    }

    func read() -> ShareExtensionSnapshot? {
        guard let data = defaults?.data(forKey: Self.snapshotKey) else { return nil }
        return try? JSONDecoder().decode(ShareExtensionSnapshot.self, from: data)
    }

    /// Writes the snapshot, or clears it (nil); an unchanged one is not written again.
    func write(_ snapshot: ShareExtensionSnapshot?) {
        guard let defaults else { return }
        guard let snapshot else { return defaults.removeObject(forKey: Self.snapshotKey) }
        if let current = read(), current.withoutTime == snapshot.withoutTime { return }
        if let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: Self.snapshotKey) }
    }

    var backend: BackendEnvironment? { defaults?.string(forKey: Self.backendKey).flatMap(BackendEnvironment.init(rawValue:)) }

    func write(backend: BackendEnvironment?) {
        guard let defaults, backend != self.backend else { return }
        if let backend { defaults.set(backend.rawValue, forKey: Self.backendKey) } else { defaults.removeObject(forKey: Self.backendKey) }
    }

    /// The snapshot for the account `userID` at `origin`; nil for any other (another account, another backend).
    func snapshot(userID: String, origin: String) -> ShareExtensionSnapshot? {
        guard let value = read(), value.accountUserID == userID, value.backendOrigin == origin else { return nil }
        return value
    }
}

private extension ShareExtensionSnapshot {
    /// The snapshot with its time left out, to tell a change from a rewrite of the same.
    var withoutTime: ShareExtensionSnapshot {
        ShareExtensionSnapshot(backendOrigin: backendOrigin, accountUserID: accountUserID, workspace: workspace,
                               routerConversationID: routerConversationID, updatedAt: 0)
    }
}
