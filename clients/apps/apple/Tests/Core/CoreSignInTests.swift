import Foundation
import XCTest
@testable import Comma

/**
 * The app's sign-in as it runs: `CommaStore` on the client core the app carries (Hermes running core.hbc), its requests
 * and databases in this process, and a fake Comma API in place of the server. The bearer the server issues stays in
 * `SessionCustody`: the core names it by reference, and the app adds it to the requests of the open session.
 */
@MainActor
final class CoreSignInTests: XCTestCase {
    private var runtimes: [CoreRuntime] = []
    private var directories: [URL] = []

    override func tearDown() async throws {
        for runtime in runtimes { await runtime.core.closed() }
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        runtimes = []
        directories = []
    }

    private func start(_ server: FakeServer, custody: SessionCustody,
                       google: any GoogleIdentityTokens = GoogleSignInSheet(),
                       apple: (any AppleIdentityTokens)? = nil) async throws -> (CommaStore, CoreRuntime) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let downloads = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        directories.append(directory)
        let runtime = try CoreRuntime.make(custody: custody, dataDirectory: directory.appendingPathComponent("core"),
                                           downloadRoot: downloads, configuration: server.configuration,
                                           google: google, apple: apple)
        runtimes.append(runtime)
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: server.origin)!, credentialService: "CoreSignInTests"),
                               runtime: runtime, workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        await store.start()
        return (store, runtime)
    }

    private func session(_ token: String? = nil) -> [String: Any] {
        var answer: [String: Any] = ["expires_at": 4_102_444_800, "session_id": "session-1",
                                     "user": ["email": "peng@example.com", "id": "user-1", "name": "Peng", "status": "active"]]
        if let token { answer["token"] = token }
        return answer
    }

    private func phase(_ core: any CoreAPI, _ wanted: String) async {
        _ = await core.first(["topic": "session"]) { value in SessionSnapshot(value).phase == wanted ? true : nil }
    }

    func testEmailCodeSignsInAndRequestsCarryTheBearerTheCoreNeverHolds() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/email/login", json: ["challenge_id": "challenge-1"])
        server.on("POST", "/v1/comma/auth/email/verify", json: session("issued_secret"))
        server.on("POST", "/v1/comma/auth/logout", json: ["signed_out": true])
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        let (store, runtime) = try await start(server, custody: custody)
        await phase(runtime.core, "signed_out")

        let asked = await store.requestEmailCode(email: "peng@example.com")
        XCTAssertNil(asked)
        XCTAssertEqual(server.requests("POST", "/v1/comma/auth/email/login").first?.body["email"] as? String, "peng@example.com")
        await until { store.signIn?.challengeID != nil }
        let verified = await store.verify(code: "123456")
        XCTAssertNil(verified)
        await until { store.session != nil }

        XCTAssertEqual(store.session?.user.id, "user-1")
        XCTAssertEqual(custody.identity()?.userId, "user-1")
        let snapshot = await runtime.core.first(["topic": "session"]) { CoreJSON(value: $0) }
        let published = try JSONSerialization.data(withJSONObject: try XCTUnwrap(snapshot?.value))
        XCTAssertFalse(String(decoding: published, as: UTF8.self).contains("issued_secret"))
        // The member's profile is read with the session's bearer.
        let profile = await server.first("GET", "/v1/comma/me/profile")
        XCTAssertEqual(profile.authorization, "Bearer issued_secret")

        // Signing out ends the session on this iPhone at once; the core then revokes it with its bearer.
        await store.logout()
        XCTAssertNil(store.error)
        await until { store.session == nil }
        XCTAssertNil(custody.identity())
        let logout = await server.first("POST", "/v1/comma/auth/logout")
        XCTAssertEqual(logout.authorization, "Bearer issued_secret")
    }

    func testGoogleSignsInThroughTheCoreAndKeepsTheBearerInCustody() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/google/attempt", json: ["platform": "ios", "attempt_id": "gla_ios_1", "client_id": "ios-client", "nonce": "server-nonce"])
        server.on("POST", "/v1/comma/auth/google", json: session("google_secret"))
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        let google = GoogleTokenFixture { clientId, nonce in
            XCTAssertEqual(clientId, "ios-client")
            XCTAssertEqual(nonce, "server-nonce")
            return "nonce-bound-id-token"
        }
        let (store, runtime) = try await start(server, custody: custody, google: google)
        await phase(runtime.core, "signed_out")
        let problem = await store.signInWithGoogle()
        XCTAssertNil(problem)
        await until { store.session != nil }
        XCTAssertEqual(custody.identity()?.userId, "user-1")
        let attempt = try XCTUnwrap(server.requests("POST", "/v1/comma/auth/google/attempt").first)
        XCTAssertEqual(attempt.body["platform"] as? String, "ios")
        let completion = try XCTUnwrap(server.requests("POST", "/v1/comma/auth/google").first)
        XCTAssertEqual(completion.body["credential"] as? String, "nonce-bound-id-token")
        XCTAssertEqual(completion.body["attempt_id"] as? String, "gla_ios_1")
        XCTAssertEqual(completion.body["nonce"] as? String, "server-nonce")
        XCTAssertEqual(completion.body["client_kind"] as? String, "ios")
        let profile = await server.first("GET", "/v1/comma/me/profile")
        XCTAssertEqual(profile.authorization, "Bearer google_secret")
        let snapshot = await runtime.core.first(["topic": "session"]) { CoreJSON(value: $0) }
        let published = try JSONSerialization.data(withJSONObject: try XCTUnwrap(snapshot?.value))
        XCTAssertFalse(String(decoding: published, as: UTF8.self).contains("google_secret"))
    }

    func testGoogleLinkUsesTheExistingCodeStageAndGoogleVerification() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/google/attempt", json: ["platform": "ios", "attempt_id": "gla_ios_2", "client_id": "ios-client", "nonce": "nonce"])
        server.on("POST", "/v1/comma/auth/google", json: ["status": "otp_required", "challenge_id": "google-link", "email": "peng@example.com"])
        server.on("POST", "/v1/comma/auth/google/link/verify", json: session("linked_secret"))
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        let (store, runtime) = try await start(server, custody: custody, google: GoogleTokenFixture { _, _ in "google-token" })
        await phase(runtime.core, "signed_out")
        let started = await store.signInWithGoogle()
        XCTAssertNil(started)
        await until { store.signIn?.challengeID != nil }
        XCTAssertEqual(store.signIn?.linkingGoogle, true)
        XCTAssertEqual(store.signIn?.email, "peng@example.com")
        XCTAssertNil(custody.identity())
        let verified = await store.verify(code: "123456")
        XCTAssertNil(verified)
        await until { store.session != nil }
        XCTAssertEqual(custody.identity()?.userId, "user-1")
        let verification = try XCTUnwrap(server.requests("POST", "/v1/comma/auth/google/link/verify").first)
        XCTAssertEqual(verification.body["challenge_id"] as? String, "google-link")
        XCTAssertEqual(verification.body["code"] as? String, "123456")
        XCTAssertTrue(server.requests("POST", "/v1/comma/auth/email/verify").isEmpty)
    }

    func testCancelledGoogleAuthorizationDoesNotExchangeOrKeepCredentials() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/google/attempt", json: ["platform": "ios", "attempt_id": "gla_ios_3", "client_id": "ios-client", "nonce": "nonce"])
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        let (store, runtime) = try await start(server, custody: custody, google: GoogleTokenFixture { _, _ in throw CancellationError() })
        await phase(runtime.core, "signed_out")
        let problem = await store.signInWithGoogle()
        XCTAssertNil(problem)
        await phase(runtime.core, "signed_out")
        XCTAssertNil(store.session)
        XCTAssertNil(custody.identity())
        XCTAssertFalse(store.loading)
        XCTAssertTrue(server.requests("POST", "/v1/comma/auth/google").isEmpty)
    }

    func testAKeptSessionIsCheckedAndShownAgainAtLaunch() async throws {
        let server = FakeServer()
        server.on("GET", "/v1/comma/auth/session", json: session())
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        custody.adoptEarlier(StoredBearer(token: "kept_secret", audience: custody.audience, sessionId: "session-1",
                                          userId: "user-1", email: "peng@example.com", expiresAtEpochSeconds: 4_102_444_800))
        let (store, runtime) = try await start(server, custody: custody)

        await phase(runtime.core, "signed_in")
        await until { store.session != nil }
        XCTAssertEqual(store.session?.id, "session-1")
        XCTAssertEqual(server.requests("GET", "/v1/comma/auth/session").first?.authorization, "Bearer kept_secret")
    }

    /// A service outage must not remove the saved account from the phone's main interface.
    func testServiceOutageKeepsTheSavedAccountAndExplicitRejectionEndsIt() async throws {
        let server = FakeServer()
        server.on("GET", "/v1/comma/auth/session", status: 503, json: ["error": "unavailable"])
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        custody.adoptEarlier(StoredBearer(token: "kept_secret", audience: custody.audience, sessionId: "session-1",
                                          userId: "user-1", email: "peng@example.com", expiresAtEpochSeconds: 4_102_444_800))
        let (store, runtime) = try await start(server, custody: custody)
        _ = await server.first("GET", "/v1/comma/auth/session")
        _ = try await runtime.core.call("session.recover")
        let snapshot = await runtime.core.first(["topic": "session"]) { value -> SessionSnapshot? in
            let snapshot = SessionSnapshot(value)
            return snapshot.phase == "initializing" ? nil : snapshot
        }
        store.observe(try XCTUnwrap(snapshot))
        XCTAssertEqual(store.session?.user.id, "user-1")
        XCTAssertEqual(store.session?.id, "session-1")
        XCTAssertNil(store.sessionProblem)
        XCTAssertEqual(custody.identity()?.userId, "user-1")

        server.on("GET", "/v1/comma/auth/session", status: 401, json: ["error": "unauthorized"])
        _ = try await runtime.core.call("session.recover")
        await phase(runtime.core, "signed_out")
        await until { store.session == nil }
        XCTAssertNil(custody.identity())
    }

    /// A probe the server refuses ends the kept session: the person signs in again.
    func testAKeptSessionTheServerRefusesSignsOut() async throws {
        let server = FakeServer()
        server.on("GET", "/v1/comma/auth/session", status: 401, json: ["error": "unauthorized"])
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        custody.adoptEarlier(StoredBearer(token: "kept_secret", audience: custody.audience, sessionId: "session-1",
                                          userId: "user-1", email: "peng@example.com", expiresAtEpochSeconds: 4_102_444_800))
        let (store, runtime) = try await start(server, custody: custody)

        await phase(runtime.core, "signed_out")
        XCTAssertNil(store.session)
        XCTAssertNil(custody.identity())
    }

    /// A file the member attaches to the draft is uploaded to the conversation's Group at once, with its bytes.
    func testAFileAttachedToTheDraftIsUploaded() async throws {
        let server = FakeServer()
        server.on("GET", "/v1/comma/auth/session", json: session())
        server.on("POST", "/v1/comma/groups/g1/files", json: ["path": "/uploads/1", "name": "notes.txt", "size": 5])
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        custody.adoptEarlier(StoredBearer(token: "kept_secret", audience: custody.audience, sessionId: "session-1",
                                          userId: "user-1", email: "peng@example.com", expiresAtEpochSeconds: 4_102_444_800))
        let (_, runtime) = try await start(server, custody: custody)
        await phase(runtime.core, "signed_in")
        let view: [String: Any] = ["workspace": "w1", "group": "g1", "conversation": "c1", "surface": "ios"]
        var topic = view
        topic["topic"] = "chatView"
        let shown = runtime.core.subscribe(topic) { CoreJSON(value: $0) }
        let watching = Task { for await _ in shown {} }
        defer { watching.cancel() }

        var attach = view
        let photo = Data("hello".utf8) + Data(repeating: 7, count: 400_000)
        attach["files"] = [["name": "Photo.jpg", "size": photo.count, "bytes": CoreBytes.json(photo)]]
        _ = try await runtime.core.call("chatView.attach", attach)
        let upload = await server.first("POST", "/v1/comma/groups/g1/files")
        XCTAssertEqual(upload.authorization, "Bearer kept_secret")
        XCTAssertTrue(String(decoding: upload.raw, as: UTF8.self).contains("hello"))
    }

    /// When the Keychain is unreadable at launch (`indeterminate`), tapping Google/Apple/Email must not misreport
    /// `.googleLinked` / `.appleLinked` or issue network requests; once readable again, `retrySession()` recovers.
    func testUnreadableKeychainDoesNotReportProviderLinkedAndRecoversOnRetry() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/google/attempt", json: ["platform": "ios", "attempt_id": "gla_ios_rec", "client_id": "ios-client", "nonce": "server-nonce"])
        server.on("POST", "/v1/comma/auth/google", json: session("recovered_secret"))
        let record = FlakyRecord(readFailure: KeychainError.status(-25308))
        let custody = try SessionCustody(record: record, apiOrigin: server.origin)
        let google = GoogleTokenFixture { _, _ in "recovered-id-token" }
        let (store, runtime) = try await start(server, custody: custody, google: google)

        await phase(runtime.core, "indeterminate")
        await until { store.sessionProblem == .storage }

        let googleProblem = await store.signInWithGoogle()
        XCTAssertNil(googleProblem)
        let appleProblem = await store.signInWithApple()
        XCTAssertNil(appleProblem)
        let emailProblem = await store.requestEmailCode(email: "peng@example.com")
        XCTAssertNil(emailProblem)

        XCTAssertEqual(store.sessionProblem, .storage)
        XCTAssertTrue(server.requests("POST", "/v1/comma/auth/google/attempt").isEmpty)
        XCTAssertTrue(server.requests("POST", "/v1/comma/auth/apple/attempt").isEmpty)
        XCTAssertTrue(server.requests("POST", "/v1/comma/auth/email/login").isEmpty)

        record.setReadFailure(nil)
        await store.retrySession()
        await phase(runtime.core, "signed_out")
        await until { store.sessionProblem == nil }

        let signInProblem = await store.signInWithGoogle()
        XCTAssertNil(signInProblem)
        await until { store.session != nil }
        XCTAssertEqual(custody.identity()?.userId, "user-1")
    }

    /// Real server 409 `provider_already_linked` on Google sign-in and Google link verification still maps to `.googleLinked`.
    func testRealServerGoogleProviderAlreadyLinkedStillReportsGoogleLinked() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/google/attempt", json: ["platform": "ios", "attempt_id": "gla_ios_409", "client_id": "ios-client", "nonce": "nonce"])
        server.on("POST", "/v1/comma/auth/google", status: 409, json: ["error": "provider_already_linked"])
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        let (store, runtime) = try await start(server, custody: custody, google: GoogleTokenFixture { _, _ in "google-token" })

        await phase(runtime.core, "signed_out")
        let problem = await store.signInWithGoogle()
        XCTAssertEqual(problem, .googleLinked)

        server.on("POST", "/v1/comma/auth/google", json: ["status": "otp_required", "challenge_id": "google-link-409", "email": "peng@example.com"])
        server.on("POST", "/v1/comma/auth/google/link/verify", status: 409, json: ["error": "provider_already_linked"])
        let started = await store.signInWithGoogle()
        XCTAssertNil(started)
        await until { store.signIn?.challengeID == "google-link-409" }
        let verifyProblem = await store.verify(code: "123456")
        XCTAssertEqual(verifyProblem, .googleLinked)
    }

    /// Real server 409 `provider_already_linked` on Apple sign-in and Apple link verification still maps to `.appleLinked`
    /// through the production Hermes + `CoreHost` path.
    func testRealServerAppleProviderAlreadyLinkedStillReportsAppleLinked() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/apple/attempt", json: ["attempt_id": "ala_ios_409", "client_id": "surf.comma.ios", "nonce": "apple-nonce"])
        server.on("POST", "/v1/comma/auth/apple", status: 409, json: ["error": "provider_already_linked"])
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        let (store, runtime) = try await start(server, custody: custody, apple: AppleTokenFixture { _, _ in "apple-identity-token" })

        await phase(runtime.core, "signed_out")
        let problem = await store.signInWithApple()
        XCTAssertEqual(problem, .appleLinked)

        server.on("POST", "/v1/comma/auth/apple", json: ["status": "otp_required", "challenge_id": "apple-link-409", "email": "peng@example.com"])
        server.on("POST", "/v1/comma/auth/apple/link/verify", status: 409, json: ["error": "provider_already_linked"])
        let started = await store.signInWithApple()
        XCTAssertNil(started)
        await until { store.signIn?.challengeID == "apple-link-409" }
        let verifyProblem = await store.verify(code: "123456")
        XCTAssertEqual(verifyProblem, .appleLinked)
    }

    /// A Keychain write failure during sign-in moves the session to `indeterminate` (`sessionProblem == .storage`) and
    /// returns `nil` from `signInWithGoogle()` so the login screen never stacks a duplicate local error.
    func testKeychainWriteFailureEntersIndeterminateWithoutDuplicateError() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/google/attempt", json: ["platform": "ios", "attempt_id": "gla_ios_write_fail", "client_id": "ios-client", "nonce": "nonce"])
        server.on("POST", "/v1/comma/auth/google", json: session("write_fail_secret"))
        let record = FlakyRecord(writeFailure: KeychainError.status(-25308))
        let custody = try SessionCustody(record: record, apiOrigin: server.origin)
        let (store, runtime) = try await start(server, custody: custody, google: GoogleTokenFixture { _, _ in "google-token" })

        await phase(runtime.core, "signed_out")
        let problem = await store.signInWithGoogle()
        XCTAssertNil(problem)
        await phase(runtime.core, "indeterminate")
        await until { store.sessionProblem == .storage }
    }

    /// When `commit` fails to write, `quarantine` fails to read (caching `unreadable`), and `/auth/logout` returns 503,
    /// `retrySession()` must still recover to `signed_out` once the Keychain becomes readable again.
    func testCommitWriteFailureQuarantineReadFailureAndLogout503RecoversOnRetry() async throws {
        let server = FakeServer()
        server.on("POST", "/v1/comma/auth/google/attempt", json: ["platform": "ios", "attempt_id": "gla_ios_q_rec", "client_id": "ios-client", "nonce": "nonce"])
        server.on("POST", "/v1/comma/auth/google", json: session("quarantine_retry_secret"))
        server.on("POST", "/v1/comma/auth/logout", status: 503, json: ["error": "unavailable"])
        let record = FlakyRecord(
            writeFailure: KeychainError.status(-25308),
            readFailureAfterWriteFailure: KeychainError.status(-25308)
        )
        let custody = try SessionCustody(record: record, apiOrigin: server.origin)
        let (store, runtime) = try await start(server, custody: custody, google: GoogleTokenFixture { _, _ in "google-token" })

        await phase(runtime.core, "signed_out")
        let problem = await store.signInWithGoogle()
        XCTAssertNil(problem)
        await phase(runtime.core, "indeterminate")
        await until { store.sessionProblem == .storage }

        // Keychain recovers while `/auth/logout` stays 503: manual retry must quarantine and reach `signed_out`.
        record.setReadFailure(nil)
        record.setWriteFailure(nil)
        await store.retrySession()
        await phase(runtime.core, "signed_out")
        await until { store.sessionProblem == nil }
    }
}

private struct GoogleTokenFixture: GoogleIdentityTokens {
    let answer: @Sendable (String, String) throws -> String
    func request(clientId: String, nonce: String) async throws -> String { try answer(clientId, nonce) }
}

private struct AppleTokenFixture: AppleIdentityTokens {
    let answer: @Sendable (String, String) throws -> String
    func request(clientId: String, nonce: String) async throws -> String { try answer(clientId, nonce) }
}

private final class FlakyRecord: CredentialRecord, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var readFailure: (any Error)?
    private var writeFailure: (any Error)?
    private var readFailureAfterWriteFailure: (any Error)?

    init(readFailure: (any Error)? = nil, writeFailure: (any Error)? = nil,
         readFailureAfterWriteFailure: (any Error)? = nil) {
        self.readFailure = readFailure
        self.writeFailure = writeFailure
        self.readFailureAfterWriteFailure = readFailureAfterWriteFailure
    }

    func setReadFailure(_ error: (any Error)?) { lock.withLock { readFailure = error } }
    func setWriteFailure(_ error: (any Error)?) { lock.withLock { writeFailure = error } }

    func read() throws -> Data? {
        try lock.withLock {
            if let readFailure { throw readFailure }
            return data
        }
    }

    func write(_ data: Data) throws {
        try lock.withLock {
            if let writeFailure {
                if let nextReadFailure = readFailureAfterWriteFailure {
                    readFailure = nextReadFailure
                }
                throw writeFailure
            }
            self.data = data
        }
    }

    func delete() throws { lock.withLock { data = nil } }
}
