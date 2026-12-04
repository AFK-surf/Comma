import CommaCore
import Foundation
import Security

/**
 * The app's signed-in session, read for the share extension from the app's credential store (`SessionCustody`'s one
 * Keychain record, `surf.comma.ios.credentials` / the API origin). Read only: `SessionCustody` stays the one writer of
 * that record, so nothing here saves, adopts, revokes or deletes a credential. The app and the extension share the
 * Keychain group the record is in (`keychain-access-groups`), which is the app's own default group: the record stays
 * where earlier versions wrote it.
 */
struct SharedSessionReader: Sendable {
    /// `SessionCustody`'s record for this origin (`CoreRuntime.make`).
    static let service = "surf.comma.ios.credentials"
    private static let maxRecordBytes = 1_048_576

    let audience: String
    private let read: @Sendable () throws -> Data?

    /// The reader of `audience`'s record; `read` gives its bytes (the Keychain item, or a test's).
    init(audience: String, read: @escaping @Sendable () throws -> Data?) {
        self.audience = audience
        self.read = read
    }

    /// The Keychain record of `origin`, read with the extension's own Keychain groups (no group named, so an unsigned
    /// build and a signed one read it alike).
    static func keychain(origin: URL) -> SharedSessionReader? {
        guard let audience = canonicalAudience(origin) else { return nil }
        return SharedSessionReader(audience: audience) {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                        kSecAttrAccount as String: audience, kSecAttrSynchronizable as String: false,
                                        kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data else { throw CommaError.credentialStorage(status) }
            return data
        }
    }

    /// The active credential, when it is this origin's, unexpired at `now` and whole; nil otherwise. A record that cannot
    /// be read is no session.
    func credential(now: Date = Date()) -> StoredCredential? {
        guard let data = try? read(), data.count <= Self.maxRecordBytes,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let active = json["active"] as? [String: Any],
              let token = active["token"] as? String, !token.isEmpty,
              let audience = active["audience"] as? String, audience == self.audience,
              let sessionID = active["sessionId"] as? String, !sessionID.isEmpty,
              let userID = active["userId"] as? String, !userID.isEmpty,
              let email = active["email"] as? String, !email.isEmpty,
              let expires = (active["expiresAtEpochSeconds"] as? NSNumber)?.int64Value,
              TimeInterval(expires) > now.timeIntervalSince1970 else { return nil }
        return StoredCredential(origin: audience, token: token,
                                session: CommaSession(id: sessionID, expiresAt: TimeInterval(expires), user: CommaUser(id: userID, email: email)))
    }

    /// `scheme://host[:port]` with a default port left out, as `SessionCustody.canonicalAudience` names it.
    static func canonicalAudience(_ origin: URL) -> String? {
        guard let url = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else { return nil }
        let port = url.port.flatMap { ($0 == 443 && scheme == "https") || ($0 == 80 && scheme == "http") ? nil : $0 }
        return "\(scheme)://\(host.lowercased())\(port.map { ":\($0)" } ?? "")"
    }
}

/// `CommaClient`'s credential store in the share extension: the app's session, borrowed. Saving and deleting do
/// nothing, so a 401 the extension sees ends only its own client, never the app's record (the app finds the session
/// ended itself, the next time it asks the server).
struct SharedSessionCredentials: CredentialStore {
    let reader: SharedSessionReader

    func load(origin: String) throws -> StoredCredential? {
        origin == reader.audience ? reader.credential() : nil
    }
    func save(_ credential: StoredCredential) throws {}
    func delete(origin: String) throws {}
}
