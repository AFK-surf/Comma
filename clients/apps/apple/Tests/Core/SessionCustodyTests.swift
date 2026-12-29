import Foundation
import XCTest
@testable import Comma

/// The gate, told snapshots as a core that started from `SessionCustody.resume` publishes them (Android's
/// `SessionCustodyTest` checks its own the same way).
final class SessionCustodyTests: XCTestCase {
    private let origin = "https://api.example.com"
    private let session = "session-1"

    private func custody() throws -> SessionCustody {
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: origin)
        XCTAssertTrue(custody.adoptEarlier(StoredBearer(token: "bearer", audience: custody.audience, sessionId: session,
                                                        userId: "user-1", email: "user@example.com",
                                                        expiresAtEpochSeconds: 4_102_444_800)))
        return custody
    }

    private func signedIn(_ authority: String, revision: Int, generation: Int) -> [String: Any] {
        ["authority": ["authorityInstanceId": authority, "kind": "swiftui_keychain"], "phase": "signed_in",
         "revision": revision, "generation": generation, "session": ["sessionId": session]]
    }

    func testTheFirstCoreContinuesTheAppsAuthorityAndItsLeaseOpens() throws {
        let custody = try custody()
        // Before any snapshot: the app's authority, from the start.
        let resumed = custody.resume()
        XCTAssertEqual(resumed["authorityInstanceId"] as? String, custody.authorityInstanceId)
        XCTAssertEqual(resumed["generation"] as? Int64, 0)
        XCTAssertEqual(resumed["revision"] as? Int64, 0)
        XCTAssertTrue(resumed["sessionId"] is NSNull)

        let lease = SessionLease(audience: custody.audience, authorityInstanceId: custody.authorityInstanceId,
                                 generation: 1, sessionId: session)
        custody.gate(signedIn(custody.authorityInstanceId, revision: 1, generation: 1), lease: lease)
        XCTAssertEqual(custody.acquire(lease)?.token, "bearer")

        let next = custody.resume()
        XCTAssertEqual(next["authorityInstanceId"] as? String, custody.authorityInstanceId)
        XCTAssertEqual(next["generation"] as? Int64, 1)
        XCTAssertEqual(next["revision"] as? Int64, 1)
        XCTAssertEqual(next["sessionId"] as? String, session)
    }

    func testASnapshotOfAnotherAuthorityOpensNothing() throws {
        let custody = try custody()
        let lease = SessionLease(audience: custody.audience, authorityInstanceId: "another", generation: 1, sessionId: session)
        custody.gate(signedIn("another", revision: 1, generation: 1), lease: lease)
        XCTAssertNil(custody.acquire(lease))
        XCTAssertNil(custody.current())
        XCTAssertNotNil(custody.identity())
    }

    /// A 401 shuts the gate, and the generation it was seen at never opens again.
    func testARevokedGenerationStaysShut() throws {
        let custody = try custody()
        let authority = custody.authorityInstanceId
        let lease = SessionLease(audience: custody.audience, authorityInstanceId: authority, generation: 1, sessionId: session)
        custody.gate(signedIn(authority, revision: 1, generation: 1), lease: lease)
        let leased = try XCTUnwrap(custody.acquire(lease))
        XCTAssertTrue(custody.revoke(leased))
        XCTAssertNil(custody.current())
        custody.gate(signedIn(authority, revision: 2, generation: 1), lease: lease)
        XCTAssertNil(custody.acquire(lease))
    }

    /// Another account is kept beside the one in use, read again from the record, and switched to without signing in.
    func testAnotherAccountIsKeptAndSwitchedToWithoutSigningInAgain() throws {
        let record = MemoryRecord()
        let custody = try SessionCustody(record: record, apiOrigin: origin)
        XCTAssertTrue(custody.adoptEarlier(StoredBearer(token: "bearer-1", audience: custody.audience, sessionId: session,
                                                        userId: "user-1", email: "one@example.com",
                                                        expiresAtEpochSeconds: 4_102_444_800)))
        let kept = try XCTUnwrap(try custody.change(["kind": "keep"]) as? [String: Any])
        XCTAssertTrue(kept["active"] is NSNull)

        let answer: [String: Any] = ["token": "bearer-2", "session_id": "session-2", "expires_at": 4_102_444_800,
                                     "user": ["id": "user-2", "email": "two@example.com"]]
        let body = custody.keepBearer(try JSONSerialization.data(withJSONObject: answer), request: 1)
        let issued = try XCTUnwrap((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["credential"] as? String)
        let committed = try XCTUnwrap(try custody.change(["kind": "commit", "issued": issued, "supersede": [String]()]) as? [String: Any])
        XCTAssertEqual((committed["active"] as? [String: Any])?["userId"] as? String, "user-2")
        XCTAssertEqual((committed["pending"] as? [Any])?.count, 0)

        let again = try SessionCustody(record: record, apiOrigin: origin)
        let stored = again.vault()
        let ref = try XCTUnwrap(((stored["kept"] as? [[String: Any]])?.first)?["ref"] as? String)
        let switched = try XCTUnwrap(try again.change(["kind": "activate", "kept": ref]) as? [String: Any])
        let active = try XCTUnwrap(switched["active"] as? [String: Any])
        XCTAssertEqual(active["userId"] as? String, "user-1")
        XCTAssertEqual(again.tokenFor(try XCTUnwrap(active["ref"] as? String)), "bearer-1")
        let other = try XCTUnwrap(((switched["kept"] as? [[String: Any]])?.first)?["ref"] as? String)

        let forgotten = try XCTUnwrap(try again.change(["kind": "forget", "kept": other]) as? [String: Any])
        XCTAssertNil(forgotten["kept"])
        XCTAssertEqual((forgotten["pending"] as? [Any])?.count, 1)
    }

    /// After a failed `commit` write followed by a failed `quarantine` read that caches `unreadable`, a subsequent
    /// `change("quarantine")` must re-read the underlying record (without requiring a prior `vault()` call), return
    /// `false` without overwriting while still unreadable, and succeed once the store becomes readable again.
    func testQuarantineRetriesReadAfterCachedUnreadableWithoutPriorVaultCall() throws {
        let record = CountingFlakyRecord()
        let custody = try SessionCustody(record: record, apiOrigin: origin)
        let answer: [String: Any] = ["token": "bearer-quarantine", "session_id": "session-q", "expires_at": 4_102_444_800,
                                     "user": ["id": "user-q", "email": "q@example.com"]]
        let body = custody.keepBearer(try JSONSerialization.data(withJSONObject: answer), request: 1)
        let issued = try XCTUnwrap((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["credential"] as? String)

        // Commit fails to write, clearing `loaded`.
        record.writeFailure = KeychainError.status(-25308)
        XCTAssertThrowsError(try custody.change(["kind": "commit", "issued": issued, "supersede": [String]()]))

        // First quarantine fails to read and caches `unreadable = true`.
        record.readFailure = KeychainError.status(-25308)
        let writesBeforeFirstQuarantine = record.writeCount
        let firstResult = try custody.change(["kind": "quarantine", "issued": issued]) as? Bool
        XCTAssertNotEqual(firstResult, true)
        XCTAssertEqual(record.writeCount, writesBeforeFirstQuarantine)

        // Still unreadable: another quarantine re-reads, stays false, and never overwrites.
        let readsBeforeSecondQuarantine = record.readCount
        let secondResult = try custody.change(["kind": "quarantine", "issued": issued]) as? Bool
        XCTAssertEqual(secondResult, false)
        XCTAssertGreaterThan(record.readCount, readsBeforeSecondQuarantine)
        XCTAssertEqual(record.writeCount, writesBeforeFirstQuarantine)

        // Store recovers: quarantine retries read directly (no prior `vault()` call) and queues the bearer.
        record.readFailure = nil
        record.writeFailure = nil
        let readsBeforeRecovery = record.readCount
        let recoveredResult = try custody.change(["kind": "quarantine", "issued": issued]) as? Bool
        XCTAssertEqual(recoveredResult, true)
        XCTAssertGreaterThan(record.readCount, readsBeforeRecovery)
        let stored = custody.vault()
        XCTAssertEqual((stored["pending"] as? [[String: Any]])?.count, 1)
    }

    /// When a store already holds a kept account and a pending revocation, and a subsequent commit write failure +
    /// quarantine read failure caches `unreadable = true`, neither `dropped(_:)` nor `coreExited()` may overwrite the
    /// store while unreadable; once readable again, `change("quarantine")`, `coreExited()`, and `dropped(_:)` must each
    /// re-read once, write once, and preserve the existing `kept` and `pending` records.
    func testQuarantineDroppedAndCoreExitedPreserveKeptAndPendingAcrossCachedUnreadable() throws {
        enum Path: CaseIterable {
            case changeQuarantine
            case coreExited
            case dropped
        }

        for path in Path.allCases {
            let record = CountingFlakyRecord()
            let custody = try SessionCustody(record: record, apiOrigin: origin)

            // Pre-populate 1 kept account and 1 pending revocation.
            XCTAssertTrue(custody.adoptEarlier(StoredBearer(token: "bearer-kept", audience: custody.audience,
                                                            sessionId: "session-kept", userId: "user-kept",
                                                            email: "kept@example.com",
                                                            expiresAtEpochSeconds: 4_102_444_800)))
            _ = try XCTUnwrap(try custody.change(["kind": "keep"]) as? [String: Any])
            let pendingAnswer: [String: Any] = ["token": "bearer-pending", "session_id": "session-pending",
                                                "expires_at": 4_102_444_800,
                                                "user": ["id": "user-pending", "email": "pending@example.com"]]
            let pendingBody = custody.keepBearer(try JSONSerialization.data(withJSONObject: pendingAnswer), request: 41)
            let pendingIssued = try XCTUnwrap((try JSONSerialization.jsonObject(with: pendingBody) as? [String: Any])?["credential"] as? String)
            _ = try XCTUnwrap(try custody.change(["kind": "commit", "issued": pendingIssued, "supersede": [String]()]) as? [String: Any])
            _ = try XCTUnwrap(try custody.change(["kind": "signOut"]) as? [String: Any])

            let initialVault = custody.vault()
            XCTAssertEqual((initialVault["kept"] as? [[String: Any]])?.count, 1)
            XCTAssertEqual((initialVault["pending"] as? [[String: Any]])?.count, 1)

            // Another sign-in arrives, commit write fails, and first quarantine read fails caching `unreadable = true`.
            let answer: [String: Any] = ["token": "bearer-new", "session_id": "session-new", "expires_at": 4_102_444_800,
                                         "user": ["id": "user-new", "email": "new@example.com"]]
            let body = custody.keepBearer(try JSONSerialization.data(withJSONObject: answer), request: 42)
            let issued = try XCTUnwrap((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["credential"] as? String)

            record.writeFailure = KeychainError.status(-25308)
            XCTAssertThrowsError(try custody.change(["kind": "commit", "issued": issued, "supersede": [String]()]))

            record.readFailure = KeychainError.status(-25308)
            let firstQuarantine = try custody.change(["kind": "quarantine", "issued": issued]) as? Bool
            XCTAssertEqual(firstQuarantine, false)

            // Still unreadable: dropped(_:) and coreExited() must not write.
            let writesWhileUnreadable = record.writeCount
            custody.dropped(42)
            custody.coreExited()
            XCTAssertEqual(record.writeCount, writesWhileUnreadable, "path=\(path) must not write while unreadable")

            // Storage recovers: exercise the path under test directly (no prior vault() call).
            record.readFailure = nil
            record.writeFailure = nil
            let readsBefore = record.readCount
            let writesBefore = record.writeCount
            switch path {
            case .changeQuarantine:
                let ok = try custody.change(["kind": "quarantine", "issued": issued]) as? Bool
                XCTAssertEqual(ok, true)
            case .coreExited:
                custody.coreExited()
            case .dropped:
                custody.dropped(42)
            }
            XCTAssertEqual(record.readCount, readsBefore + 1, "path=\(path) should re-read once")
            XCTAssertEqual(record.writeCount, writesBefore + 1, "path=\(path) should write once")

            // Verify zero data loss from a fresh custody instance reading the persisted record.
            let reloaded = try SessionCustody(record: record, apiOrigin: origin).vault()
            XCTAssertEqual((reloaded["kept"] as? [[String: Any]])?.count, 1, "path=\(path) must preserve kept")
            XCTAssertEqual((reloaded["pending"] as? [[String: Any]])?.count, 2, "path=\(path) must have 2 pending")
        }
    }
}

private final class CountingFlakyRecord: CredentialRecord, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var _readFailure: (any Error)?
    private var _writeFailure: (any Error)?
    private var _readCount = 0
    private var _writeCount = 0

    var readFailure: (any Error)? {
        get { lock.withLock { _readFailure } }
        set { lock.withLock { _readFailure = newValue } }
    }
    var writeFailure: (any Error)? {
        get { lock.withLock { _writeFailure } }
        set { lock.withLock { _writeFailure = newValue } }
    }
    var readCount: Int { lock.withLock { _readCount } }
    var writeCount: Int { lock.withLock { _writeCount } }

    func read() throws -> Data? {
        try lock.withLock {
            _readCount += 1
            if let _readFailure { throw _readFailure }
            return data
        }
    }

    func write(_ data: Data) throws {
        try lock.withLock {
            _writeCount += 1
            if let _writeFailure { throw _writeFailure }
            self.data = data
        }
    }

    func delete() throws { lock.withLock { data = nil } }
}
