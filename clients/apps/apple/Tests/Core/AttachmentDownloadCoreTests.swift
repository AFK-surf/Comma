import Foundation
import XCTest
@testable import Comma

/// A message attachment over the 10 MB a whole read allows, downloaded by the client core the app carries into its
/// download directory and opened from there, against a fake Comma API.
@MainActor
final class AttachmentDownloadCoreTests: XCTestCase {
    private var directory: URL?
    private var runtime: CoreRuntime?

    override func tearDown() async throws {
        await runtime?.core.closed()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// The parts the core read itself (a file of a Task a station hosts) take their place as a download does.
    func testPartsTheCoreReadTakeTheirPlaceAsADownloadDoes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.directory = directory
        let downloads = HostDownloads(root: directory.appendingPathComponent("downloads", isDirectory: true))
        let bytes = Data((0 ..< 70_000).map { UInt8(truncatingIfNeeded: $0 &* 3) })
        let id = try downloads.create("account/key/shot.png")
        XCTAssertEqual(try downloads.append(id, bytes.prefix(40_000))["received"] as? Int64, 40_000)
        XCTAssertEqual(try downloads.append(id, bytes.suffix(30_000))["received"] as? Int64, 70_000)
        let saved = try downloads.finish(id)
        XCTAssertEqual(saved["size"] as? Int64, Int64(bytes.count))
        XCTAssertEqual((saved["sha256"] as? String)?.count, 64)
        let file = try XCTUnwrap(downloads.file("account/key/shot.png"))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["shot.png"])
        XCTAssertThrowsError(try downloads.create("../outside.png"))
        // Given up part way, nothing of it stays.
        let givenUp = try downloads.create("account/key/b.bin")
        _ = try downloads.append(givenUp, bytes)
        downloads.close(givenUp)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["shot.png"])
    }

    func testAnAttachmentOver10MBDownloadsWholeIntoTheDownloadDirectory() async throws {
        let video = Data((0 ..< 12_000_000).map { UInt8(truncatingIfNeeded: $0) })
        let server = FakeServer()
        server.on("GET", "/v1/comma/auth/session", json: [
            "expires_at": 4_102_444_800, "session_id": "download-session",
            "user": ["email": "download@example.com", "id": "download-user", "status": "active"],
        ])
        server.on("GET", "/v1/comma/groups/g/conversations/c/messages/m/attachments/1") { _ in (200, video) }
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        custody.adoptEarlier(StoredBearer(token: "download-bearer", audience: custody.audience,
                                          sessionId: "download-session", userId: "download-user",
                                          email: "download@example.com", expiresAtEpochSeconds: 4_102_444_800))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.directory = directory
        let downloads = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let runtime = try CoreRuntime.make(custody: custody, dataDirectory: directory.appendingPathComponent("core"),
                                           downloadRoot: downloads, configuration: server.configuration)
        self.runtime = runtime
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: server.origin)!,
                                                               credentialService: "AttachmentDownloadCoreTests"),
                               runtime: runtime, workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        await store.start()
        // The kept account shows while the core checks it; requests go out once its lifecycle confirms the session.
        let phases = runtime.core.subscribe(["topic": "session"]) { value in
            ((value as? NSDictionary)?["lifecycle"] as? NSDictionary)?["phase"] as? String
        }
        for await phase in phases {
            if case .value("signed_in") = phase { break }
        }

        let path = try await AttachmentDownload.path(
            core: runtime.core,
            source: ["source": "attachment", "group": "g", "conversation": "c", "message": "m", "index": 1],
            name: "clip.mp4")

        let file = try XCTUnwrap(store.downloadedFile(path))
        XCTAssertEqual(file.lastPathComponent, "clip.mp4")
        XCTAssertTrue(file.path.hasPrefix(downloads.standardizedFileURL.path))
        XCTAssertEqual(try Data(contentsOf: file), video)
        let read = try XCTUnwrap(server.requests("GET", "/v1/comma/groups/g/conversations/c/messages/m/attachments/1").first)
        XCTAssertEqual(read.authorization, "Bearer download-bearer")
    }

    func testAttachmentReadsAndDownloadsDirectlyFromSignedMediaURLWithoutBearer() async throws {
        let clip = Data((0 ..< 256_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let apiServer = FakeServer()
        let blobServer = FakeServer()
        let attachmentPath = "/v1/comma/groups/g/conversations/c/messages/m/attachments/1"
        let signedURL = "\(blobServer.origin)/blobs/signed-clip?sig=ok"
        apiServer.on("GET", "/v1/comma/auth/session", json: [
            "expires_at": 4_102_444_800, "session_id": "direct-session",
            "user": ["email": "direct@example.com", "id": "direct-user", "status": "active"],
        ])
        apiServer.on("POST", "\(attachmentPath)/media", json: [
            "url": signedURL,
            "expires_at": 4_102_444_800,
        ])
        apiServer.on("GET", attachmentPath) { _ in (200, clip) }
        blobServer.on("GET", "/blobs/signed-clip") { _ in (200, clip) }

        // Oversized direct media must fail closed as too_large without hitting the API proxy.
        let oversizedPath = "/v1/comma/groups/g/conversations/c/messages/m/attachments/2"
        let oversizedURL = "\(blobServer.origin)/blobs/too-big?sig=ok"
        apiServer.on("POST", "\(oversizedPath)/media", json: [
            "url": oversizedURL,
            "expires_at": 4_102_444_800,
        ])
        let tooBig = Data(count: 10_500_000)
        blobServer.on("GET", "/blobs/too-big") { _ in (200, tooBig) }

        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: apiServer.origin)
        custody.adoptEarlier(StoredBearer(token: "direct-bearer", audience: custody.audience,
                                          sessionId: "direct-session", userId: "direct-user",
                                          email: "direct@example.com", expiresAtEpochSeconds: 4_102_444_800))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.directory = directory
        let downloads = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let runtime = try CoreRuntime.make(custody: custody, dataDirectory: directory.appendingPathComponent("core"),
                                           downloadRoot: downloads, configuration: apiServer.configuration)
        self.runtime = runtime
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: apiServer.origin)!,
                                                               credentialService: "AttachmentDownloadDirectTests"),
                               runtime: runtime, workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        await store.start()
        let phases = runtime.core.subscribe(["topic": "session"]) { value in
            ((value as? NSDictionary)?["lifecycle"] as? NSDictionary)?["phase"] as? String
        }
        for await phase in phases {
            if case .value("signed_in") = phase { break }
        }

        // 1. files.read uses direct media.fetch (credential-free) and zero API proxy GETs.
        let source: [String: Any] = ["source": "attachment", "group": "g", "conversation": "c", "message": "m", "index": 1]
        let readResult = try await runtime.core.object("files.read", source)
        XCTAssertEqual(CoreBytes.read(readResult["bytes"]), clip)
        XCTAssertTrue(apiServer.requests("GET", attachmentPath).isEmpty, "Direct media read must bypass the API proxy")

        // 2. downloads.start reuses the cached signed URL via download.openUrl (credential-free, zero API proxy GETs).
        let path = try await AttachmentDownload.path(core: runtime.core, source: source, name: "clip.mp4")
        let file = try XCTUnwrap(store.downloadedFile(path))
        XCTAssertEqual(try Data(contentsOf: file), clip)
        XCTAssertEqual(apiServer.requests("POST", "\(attachmentPath)/media").count, 1, "Signed URL must be cached across read and download")
        XCTAssertTrue(apiServer.requests("GET", attachmentPath).isEmpty, "Direct download must bypass the API proxy")
        let blobRequests = blobServer.requests("GET", "/blobs/signed-clip")
        XCTAssertEqual(blobRequests.count, 2)
        XCTAssertTrue(blobRequests.allSatisfy { $0.authorization == nil }, "Signed URL requests must never carry bearer tokens")

        // 3. Oversized direct media fails with too_large and never falls back to the API proxy.
        let oversizedSource: [String: Any] = ["source": "attachment", "group": "g", "conversation": "c", "message": "m", "index": 2]
        do {
            _ = try await runtime.core.object("files.read", oversizedSource)
            XCTFail("Oversized media must fail with too_large")
        } catch let error as CoreError {
            XCTAssertEqual(error.code, "too_large")
        }
        XCTAssertTrue(apiServer.requests("GET", oversizedPath).isEmpty)
    }

    func testDirectDownload403FallsBackToApiProxyAndCancelLeaksNoPartialFiles() async throws {
        let clip = Data((0 ..< 131_072).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        let apiServer = FakeServer()
        let blobServer = FakeServer()
        let fallbackPath = "/v1/comma/groups/g/conversations/c/messages/m/attachments/10"
        let cancelPath = "/v1/comma/groups/g/conversations/c/messages/m/attachments/11"
        apiServer.on("GET", "/v1/comma/auth/session", json: [
            "expires_at": 4_102_444_800, "session_id": "direct-cancel-session",
            "user": ["email": "cancel@example.com", "id": "cancel-user", "status": "active"],
        ])
        apiServer.on("POST", "\(fallbackPath)/media", json: [
            "url": "\(blobServer.origin)/blobs/forbidden?sig=expired",
            "expires_at": 4_102_444_800,
        ])
        blobServer.on("GET", "/blobs/forbidden") { _ in (403, ["error": "expired"]) }
        apiServer.on("GET", fallbackPath) { _ in (200, clip) }

        let releaseBlob = DispatchSemaphore(value: 0)
        apiServer.on("POST", "\(cancelPath)/media", json: [
            "url": "\(blobServer.origin)/blobs/slow?sig=ok",
            "expires_at": 4_102_444_800,
        ])
        blobServer.on("GET", "/blobs/slow") { _ in
            _ = releaseBlob.wait(timeout: .now() + 5)
            return (200, clip)
        }

        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: apiServer.origin)
        custody.adoptEarlier(StoredBearer(token: "cancel-bearer", audience: custody.audience,
                                          sessionId: "direct-cancel-session", userId: "cancel-user",
                                          email: "cancel@example.com", expiresAtEpochSeconds: 4_102_444_800))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.directory = directory
        let downloads = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let runtime = try CoreRuntime.make(custody: custody, dataDirectory: directory.appendingPathComponent("core"),
                                           downloadRoot: downloads, configuration: apiServer.configuration)
        self.runtime = runtime
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: apiServer.origin)!,
                                                               credentialService: "AttachmentDownloadCancelTests"),
                               runtime: runtime, workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        await store.start()
        let phases = runtime.core.subscribe(["topic": "session"]) { value in
            ((value as? NSDictionary)?["lifecycle"] as? NSDictionary)?["phase"] as? String
        }
        for await phase in phases {
            if case .value("signed_in") = phase { break }
        }

        // 1. Direct download 403 falls back cleanly to the authenticated API proxy.
        let fallbackSource: [String: Any] = ["source": "attachment", "group": "g", "conversation": "c", "message": "m", "index": 10]
        let savedPath = try await AttachmentDownload.path(core: runtime.core, source: fallbackSource, name: "fallback.mp4")
        let savedFile = try XCTUnwrap(store.downloadedFile(savedPath))
        XCTAssertEqual(try Data(contentsOf: savedFile), clip)
        let proxyReqs = apiServer.requests("GET", fallbackPath)
        XCTAssertEqual(proxyReqs.count, 1)
        XCTAssertEqual(proxyReqs.first?.authorization, "Bearer cancel-bearer")

        // 2. Cancelling download.openUrl while waiting on response headers must not create or leak a .partial file.
        let arrived = Task { await blobServer.first("GET", "/blobs/slow") }
        let downloadTask = Task {
            let source: [String: Any] = ["source": "attachment", "group": "g", "conversation": "c", "message": "m", "index": 11]
            return try await AttachmentDownload.path(core: runtime.core, source: source, name: "cancelled.mp4")
        }
        _ = await arrived.value
        let cancelSource: [String: Any] = ["source": "attachment", "group": "g", "conversation": "c", "message": "m", "index": 11]
        _ = try? await runtime.core.object("downloads.cancel", ["source": cancelSource])
        downloadTask.cancel()
        releaseBlob.signal()
        _ = try? await downloadTask.value
        try await Task.sleep(for: .milliseconds(250))

        let allFiles = FileManager.default.enumerator(at: downloads, includingPropertiesForKeys: nil)?
            .compactMap { ($0 as? URL)?.lastPathComponent } ?? []
        XCTAssertFalse(allFiles.contains(where: { $0.contains(".partial-") }),
                       "Cancelled download.openUrl must never leave leaked .partial files behind: \(allFiles)")
    }
}
