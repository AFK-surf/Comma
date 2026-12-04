import CommaCore
import UniformTypeIdentifiers
import XCTest
@testable import Comma

/// Answers each request with the next scripted response for its path, and records what was sent.
private actor RouteTransport: CommaTransport {
    private var routes: [(path: String, response: HTTPResponse)]
    private(set) var sent: [URLRequest] = []
    init(_ routes: [(String, String, Int)]) {
        self.routes = routes.map { ($0.0, HTTPResponse(data: Data($0.1.utf8), status: $0.2)) }
    }
    func data(for request: URLRequest) async throws -> HTTPResponse {
        sent.append(request)
        if failing { failing = false; throw URLError(.notConnectedToInternet) }
        let path = request.url?.path ?? ""
        guard let index = routes.firstIndex(where: { path.hasSuffix($0.path) }) else { throw CommaError.transport }
        return routes.remove(at: index).response
    }
    func stream(for request: URLRequest) async throws -> HTTPStreamResponse { throw CommaError.transport }
    private var failing = false
    /// The next request finds no server.
    func failNext() { failing = true }
    func bodies(_ suffix: String) -> [[String: JSONValue]] {
        sent.filter { $0.url?.path.hasSuffix(suffix) == true }.compactMap { request in
            request.httpBody.flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) }
        }
    }
    func count(_ suffix: String) -> Int { sent.filter { $0.url?.path.hasSuffix(suffix) == true }.count }
}

private let shareOrigin = "https://share.comma.test"
private let workspace = Workspace(id: "w1", groupID: "g1", name: "Home")

/// The credential store record `SessionCustody` writes, with one active credential.
private func custodyRecord(audience: String = shareOrigin, userID: String = "u1", expires: Int64 = 9_999_999_999,
                           token: String = "app-bearer") -> Data {
    try! JSONSerialization.data(withJSONObject: [
        "active": ["token": token, "audience": audience, "sessionId": "s1", "userId": userID, "email": "u@example.com",
                   "expiresAtEpochSeconds": expires],
        "pending": [],
    ])
}

private func snapshot(router: String? = "router-c", user: String = "u1") -> ShareExtensionSnapshot {
    ShareExtensionSnapshot(backendOrigin: shareOrigin, accountUserID: user, workspace: workspace, routerConversationID: router)
}

private func freshStore() -> ShareExtensionStore {
    ShareExtensionStore(defaults: UserDefaults(suiteName: "share-tests-" + UUID().uuidString)!)
}

private let conversation = #"{"id":"%@","group_id":"%@","title":"Chat","status":"open","kind":"%@","messages":[]}"#
private func conversationJSON(_ id: String, group: String = "g1", kind: String = "user_chat") -> String {
    String(format: conversation, id, group, kind)
}

@MainActor final class ShareExtensionTests: XCTestCase {
    // MARK: Message

    /// A temporary file of `bytes` bytes (zeros), for an attachment.
    private func file(_ name: String, bytes: Int = 1) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data(count: bytes).write(to: url)
        return url
    }

    private func attachment(_ name: String, type: String = "image/jpeg", bytes: Int = 1) throws -> ShareAttachment {
        ShareAttachment(filename: name, contentType: type, fileURL: try file(name, bytes: bytes), byteSize: bytes)
    }

    func testWebPageMessageCarriesTheNoteTitleLinkAndSelection() {
        let page = SharePayload(page: ["url": "https://shop.example.com/p/42", "title": "  Trail Runner  2 ",
                                       "description": "Light shoe", "selection": "Price: $129\n\n\n\nShips free", "pageText": "x"])
        XCTAssertEqual(ShareMessageFormatter.message(note: " Is this a good deal? ", payload: page), """
        Is this a good deal?

        Trail Runner 2
        https://shop.example.com/p/42

        > Price: $129
        >
        > Ships free
        """)
    }

    /// The page's own text is not the person's words: it goes as a file beside the message, never in it.
    func testWithoutASelectionThePageTextGoesAsAFileNotInTheMessage() throws {
        let text = String(repeating: "Aero Runner 2 weighs 248 g. ", count: 40)
        let page = SharePayload(url: URL(string: "https://news.example.com/a")!, title: "Story", summary: "What happened", pageText: text)
        XCTAssertEqual(ShareMessageFormatter.message(note: "", payload: page), "Story\nhttps://news.example.com/a")
        let document = try XCTUnwrap(ShareMessageFormatter.pageDocument(page))
        XCTAssertTrue(document.hasPrefix("# Story\n\nhttps://news.example.com/a\n\n> What happened\n\n"))
        XCTAssertTrue(document.contains(text.trimmingCharacters(in: .whitespaces)))
        var short = page
        short.pageText = "Sign in"
        XCTAssertNil(ShareMessageFormatter.pageDocument(short), "A page that says little sends no file")
    }

    /// The server takes a message of at most 16,000 UTF-8 bytes: a long Chinese selection and note are cut, between
    /// characters, the quote first.
    func testLongChineseStaysUnderTheServersLimit() {
        let page = SharePayload(url: URL(string: "https://shop.example.com/p/42")!, title: "跑鞋",
                                selection: String(repeating: "这是一段很长的中文选区。", count: 500))
        let note = String(repeating: "比去年那款轻了多少？", count: 100)
        let message = ShareMessageFormatter.message(note: note, payload: page)
        XCTAssertLessThanOrEqual(message.utf8.count, ShareMessageFormatter.maxMessageBytes)
        XCTAssertNotNil(String(data: Data(message.utf8), encoding: .utf8))
        XCTAssertTrue(message.hasPrefix(note), "The person's words stay whole while the quote can give way")
        XCTAssertTrue(message.contains("https://shop.example.com/p/42"))
        XCTAssertTrue(message.hasSuffix("…"))
        let huge = ShareMessageFormatter.message(note: String(repeating: "长", count: 6_000), payload: page)
        XCTAssertLessThanOrEqual(huge.utf8.count, ShareMessageFormatter.maxMessageBytes)
        // With 8 attachment lines (CommaClient.send) the message is still under the server's limit.
        XCTAssertLessThan(huge.utf8.count + 8 * 300, 16_000)
    }

    func testSharedTextAloneIsTheMessageAndANoteQuotesIt() {
        let text = SharePayload(text: "Meet at 6")
        XCTAssertEqual(ShareMessageFormatter.message(note: "", payload: text), "Meet at 6")
        XCTAssertEqual(ShareMessageFormatter.message(note: "Add this", payload: text), "Add this\n\n> Meet at 6")
    }

    func testPhotosAloneCanBeSentWithoutWords() throws {
        let photo = SharePayload(attachments: [try attachment("a.jpg")])
        XCTAssertTrue(ShareMessageFormatter.canSend(note: "", payload: photo))
        XCTAssertEqual(ShareMessageFormatter.message(note: "", payload: photo), "", "CommaClient.send words the attachments")
        XCTAssertFalse(ShareMessageFormatter.canSend(note: "  ", payload: SharePayload()))
        XCTAssertFalse(ShareMessageFormatter.canSend(note: "", payload: nil))
    }

    func testPagePayloadKeepsOnlyWebLinksAndCapsItsText() {
        let page = SharePayload(page: ["url": "javascript:alert(1)", "imageURL": "file:///etc/passwd",
                                       "selection": String(repeating: "s", count: 5_000), "pageText": String(repeating: "p ", count: 4_000)])
        XCTAssertNil(page.url)
        XCTAssertNil(page.imageURL)
        XCTAssertEqual(page.selection?.count, SharePayload.maxSelection)
        XCTAssertEqual(page.pageText?.count, SharePayload.maxPageText)
    }

    // MARK: Loading

    func testLoaderReadsSafarisPageTextAndALinkSharedAsText() async {
        let page = NSItemProvider(item: [NSExtensionJavaScriptPreprocessingResultsKey: ["url": "https://shop.example.com/p/42", "title": "Trail Runner"]] as NSDictionary,
                                  typeIdentifier: UTType.propertyList.identifier)
        let note = NSItemProvider(item: "Bring water" as NSString, typeIdentifier: UTType.plainText.identifier)
        let directory = SharePayloadLoader.directoryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let loaded = await SharePayloadLoader.load([page, note], into: directory)
        XCTAssertEqual(loaded.payload.url?.absoluteString, "https://shop.example.com/p/42")
        XCTAssertEqual(loaded.payload.title, "Trail Runner")
        XCTAssertEqual(loaded.payload.text, "Bring water")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "Nothing to write, so no directory is made")
        let link = await SharePayloadLoader.load([NSItemProvider(item: "https://example.com/x" as NSString, typeIdentifier: UTType.plainText.identifier)],
                                                 into: directory)
        XCTAssertEqual(link.payload.url?.absoluteString, "https://example.com/x")
        XCTAssertNil(link.payload.text)
    }

    /// A property list without Safari's results is nothing to send, not a file.
    func testAPropertyListWithoutPageResultsIsLeftOut() async {
        let list = NSItemProvider(item: ["other": "value"] as NSDictionary, typeIdentifier: UTType.propertyList.identifier)
        let directory = SharePayloadLoader.directoryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let loaded = await SharePayloadLoader.load([list], into: directory)
        XCTAssertTrue(loaded.payload.isEmpty)
        XCTAssertTrue(loaded.payload.attachments.isEmpty)
        XCTAssertTrue(loaded.skipped.isEmpty)
    }

    /// Photos and files go from disk to disk: a JPEG or PNG under 10 MB as it is, anything else made a JPEG beside it,
    /// an image nothing can read named as such rather than as too large.
    func testPhotosAreKeptOrMadeAJPEGOnDisk() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image { context in
            UIColor.systemBlue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        let png = try XCTUnwrap(image.pngData())
        let original = try file("IMG_1.png", bytes: 0)
        try png.write(to: original)
        let kept = try SharePayloadLoader.uploadable(at: original, type: .png, name: "IMG_1.png")
        XCTAssertEqual(kept, ShareAttachment(filename: "IMG_1.png", contentType: "image/png", fileURL: original, byteSize: png.count))
        let heic = try file("IMG_2.HEIC", bytes: 0)
        try png.write(to: heic)
        let converted = try SharePayloadLoader.uploadable(at: heic, type: .heic, name: "IMG_2.HEIC")
        XCTAssertEqual(converted.filename, "IMG_2.jpg")
        XCTAssertEqual(converted.contentType, "image/jpeg")
        XCTAssertLessThanOrEqual(converted.byteSize, ShareAttachment.maxBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: converted.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: heic.path), "The original goes once converted")
        let svg = try file("logo.svg", bytes: 0)
        try Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8).write(to: svg)
        XCTAssertThrowsError(try SharePayloadLoader.uploadable(at: svg, type: .svg, name: "logo.svg")) { error in
            XCTAssertEqual(error as? SharePayloadLoader.Failure, .unsupported("logo.svg"))
        }
    }

    func testFilesOverTheLimitAreRefusedBeforeTheyAreCopied() async throws {
        let big = try file("big.pdf", bytes: ShareAttachment.maxBytes + 1)
        let small = try file("small.pdf", bytes: 10)
        let directory = SharePayloadLoader.directoryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        // As the Files app shares them: the file, and the name it has there (the system's copy is named otherwise).
        nonisolated(unsafe) let providers = try [big, small].map { url in
            let provider = try XCTUnwrap(NSItemProvider(contentsOf: url))
            provider.suggestedName = url.lastPathComponent
            return provider
        }
        let loaded = await SharePayloadLoader.load(providers, into: directory)
        XCTAssertEqual(loaded.skipped, [SkippedAttachment(name: "big.pdf", reason: .tooLarge)])
        XCTAssertEqual(loaded.payload.files.map(\.filename), ["small.pdf"])
        XCTAssertTrue(loaded.payload.files[0].fileURL.path.hasPrefix(directory.path), "Kept in the sheet's own directory")
    }

    /// The items are read at once, but go into the payload in the order they were shared.
    func testItemsReadTogetherKeepTheOrderShared() async throws {
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.systemRed.setFill(); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }.pngData())
        let first = try file("first.png", bytes: 0), last = try file("last.png", bytes: 0)
        try png.write(to: first); try png.write(to: last)
        // The middle one is the largest, so it is copied last while the others are done.
        let middle = try file("middle.pdf", bytes: 4_000_000)
        let directory = SharePayloadLoader.directoryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        nonisolated(unsafe) let providers = try [first, middle, last].map { url in
            let provider = try XCTUnwrap(NSItemProvider(contentsOf: url))
            provider.suggestedName = url.lastPathComponent
            return provider
        }
        let loaded = await SharePayloadLoader.load(providers, into: directory)
        XCTAssertEqual(loaded.payload.attachments.map(\.filename), ["first.png", "middle.pdf", "last.png"])
        XCTAssertNotNil(loaded.payload.thumbnail, "The first photo is the preview")
    }

    func testDiscardingTheSheetRemovesItsFiles() throws {
        let model = ShareComposerModel(account: .ready, payload: nil, snapshot: nil)
        let directory = SharePayloadLoader.directoryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: directory.appendingPathComponent("a.jpg"))
        model.directory = directory
        model.discardFiles()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testNothingIsSentWhileTheSharedItemsLoad() {
        let model = ShareComposerModel(account: .ready, payload: nil, snapshot: snapshot())
        model.text = "Hello"
        XCTAssertTrue(model.canSend)
        model.isLoadingPayload = true
        XCTAssertFalse(model.canSend, "Photos still loading would be lost")
    }

    // MARK: Session

    /// The extension reads exactly what the app's credential store writes, and never changes it.
    func testReaderReadsTheAppsCustodyRecordAndNeverWritesIt() async throws {
        let record = MemoryRecord()
        let custody = try SessionCustody(record: record, apiOrigin: shareOrigin)
        XCTAssertTrue(custody.adoptEarlier(StoredBearer(token: "app-bearer", audience: shareOrigin, sessionId: "s1", userId: "u1",
                                                        email: "u@example.com", expiresAtEpochSeconds: 9_999_999_999)))
        let before = try XCTUnwrap(record.read())
        let reader = SharedSessionReader(audience: shareOrigin) { try record.read() }
        let credential = try XCTUnwrap(reader.credential())
        XCTAssertEqual(credential.token, "app-bearer")
        XCTAssertEqual(credential.origin, shareOrigin)
        XCTAssertEqual(credential.session.user.id, "u1")
        let store = SharedSessionCredentials(reader: reader)
        try store.save(StoredCredential(origin: shareOrigin, token: "other", session: credential.session))
        try store.delete(origin: shareOrigin)
        XCTAssertEqual(try record.read(), before, "SessionCustody stays the record's one writer")
        XCTAssertEqual(custody.identity()?.userId, "u1")
        XCTAssertNil(try store.load(origin: "https://other.comma.test"))
    }

    func testReaderRefusesAnExpiredForeignOrPartialCredential() {
        func read(_ data: Data?) -> StoredCredential? { SharedSessionReader(audience: shareOrigin) { data }.credential() }
        XCTAssertNil(read(nil))
        XCTAssertNil(read(Data("not json".utf8)))
        XCTAssertNil(read(custodyRecord(expires: Int64(Date().timeIntervalSince1970) - 1)))
        XCTAssertNil(read(custodyRecord(audience: "https://salix.comma.surf")))
        XCTAssertNil(read(custodyRecord(userID: "")))
        XCTAssertNil(read(custodyRecord(token: "")))
        XCTAssertNotNil(read(custodyRecord()))
        XCTAssertNil(SharedSessionReader(audience: shareOrigin) { throw CommaError.credentialStorage(-34018) }.credential())
    }

    func testAudienceMatchesSessionCustody() throws {
        for value in ["https://Salix.Comma.Surf:443/v1", "http://localhost:8080/", "https://salix-staging.comma.surf"] {
            XCTAssertEqual(SharedSessionReader.canonicalAudience(URL(string: value)!), try SessionCustody.canonicalAudience(value))
        }
    }

    // MARK: Snapshot

    func testSnapshotIsUsedOnlyForItsAccountAndBackend() {
        let store = freshStore()
        store.write(snapshot())
        XCTAssertEqual(store.snapshot(userID: "u1", origin: shareOrigin)?.routerConversationID, "router-c")
        XCTAssertNil(store.snapshot(userID: "u2", origin: shareOrigin), "Another account never sends to this one's Workspace")
        XCTAssertNil(store.snapshot(userID: "u1", origin: "https://salix.comma.surf"))
        store.write(nil)
        XCTAssertNil(store.read())
    }

    /// A snapshot an earlier build wrote, with its recent Tasks, still reads.
    func testASnapshotOfAnEarlierBuildStillReads() throws {
        let store = freshStore()
        let earlier = #"{"backendOrigin":"\#(shareOrigin)","accountUserID":"u1","workspace":{"id":"w1","group_id":"g1","name":"Home"},"routerConversationID":"router-c","recentTasks":[{"id":"t1","groupID":"g1","title":"Trip","status":"active"}],"updatedAt":1}"#
        store.defaults?.set(Data(earlier.utf8), forKey: ShareExtensionStore.snapshotKey)
        XCTAssertEqual(store.snapshot(userID: "u1", origin: shareOrigin)?.routerConversationID, "router-c")
    }

    /// The app writes what it shows, newest Tasks first, and clears it when the account goes.
    func testStoreWritesTheSnapshotAndClearsItAtSignOut() async throws {
        let h = try StoreHarness()
        h.store.shareSnapshots = freshStore()
        await h.start()
        let written = try XCTUnwrap(h.store.shareSnapshots.read())
        XCTAssertEqual(written.accountUserID, "phone-user")
        XCTAssertEqual(written.backendOrigin, testOrigin)
        XCTAssertEqual(written.workspace.id, "w1")
        XCTAssertEqual(written.routerConversationID, "router")
        h.store.clearProduct()
        XCTAssertNil(h.store.shareSnapshots.read())
    }

    // MARK: Sending

    private func model(_ transport: RouteTransport, snapshot value: ShareExtensionSnapshot? = snapshot()) throws -> ShareComposerModel {
        let store = freshStore()
        store.write(value)
        let reader = SharedSessionReader(audience: shareOrigin) { custodyRecord() }
        let client = try CommaClient(baseURL: URL(string: shareOrigin)!, credentialStore: SharedSessionCredentials(reader: reader),
                                     transport: transport)
        return ShareComposerModel(client: client, reader: reader, store: store)
    }

    /// With the app's snapshot the field shows in the first frame, and a send right away still goes as the app's
    /// session: it waits for the client to take it.
    func testWithASnapshotTheSheetIsReadyAtOnceAndASendWaitsForTheSession() async throws {
        let transport = RouteTransport([("/router-c/messages", conversationJSON("router-c"), 200)])
        let model = try model(transport)
        XCTAssertEqual(model.account, .ready)
        model.text = "Hello"
        // No start(): the person sent before the session was taken.
        let sent = await model.send()
        XCTAssertTrue(sent)
        let requests = await transport.sent
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer app-bearer")
        await model.start()
        XCTAssertEqual(model.account, .ready, "Starting after is nothing more")
    }

    /// Without a snapshot the sheet waits for the Workspace before the field shows.
    func testWithoutASnapshotTheSheetLoadsTheWorkspaceFirst() async throws {
        let transport = RouteTransport([("/me/bootstrap", #"{"status":"ready","workspace":{"id":"w1","group_id":"g1","name":"Home"}}"#, 200)])
        let model = try model(transport, snapshot: nil)
        XCTAssertEqual(model.account, .loading)
        XCTAssertFalse(model.canSend)
        await model.start()
        XCTAssertEqual(model.account, .ready)
        XCTAssertEqual(model.workspace?.id, "w1")
    }

    func testSendToCommaOpensTheRouterWhenTheSnapshotHasNoneAndMarksItQuickChat() async throws {
        let transport = RouteTransport([("/assistant-chat", conversationJSON("router-new"), 200),
                                        ("/router-new/messages", conversationJSON("router-new"), 200)])
        let model = try model(transport, snapshot: snapshot(router: nil))
        await model.start()
        XCTAssertEqual(model.account, .ready)
        model.payload = SharePayload(url: URL(string: "https://shop.example.com/p/42")!, title: "Trail Runner")
        model.text = "Is this a good deal?"
        let sent = await model.send()
        XCTAssertTrue(sent)
        XCTAssertEqual(model.sending, .sent)
        let bodies = await transport.bodies("/router-new/messages")
        let body = try XCTUnwrap(bodies.first)
        XCTAssertEqual(body["message_type"], .string("quick_chat"))
        XCTAssertEqual(body["message"]?.object?["text"], .string("Is this a good deal?\n\nTrail Runner\nhttps://shop.example.com/p/42"))
        let sentRequests = await transport.sent
        XCTAssertEqual(sentRequests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer app-bearer")
    }

    func testRetryKeepsTheRequestAndUploadsTheFilesOnce() async throws {
        let transport = RouteTransport([("/files", #"{"path":"/uploads/a.jpg","name":"a.jpg","size":1}"#, 200),
                                        ("/router-c/messages", #"{"error":"unavailable"}"#, 503),
                                        ("/router-c/messages", conversationJSON("router-c"), 200)])
        let model = try model(transport)
        await model.start()
        model.payload = SharePayload(attachments: [try attachment("a.jpg")])
        let first = await model.send()
        XCTAssertFalse(first)
        guard case .failed = model.sending else { return XCTFail("The failure shows with Retry") }
        let second = await model.send()
        XCTAssertTrue(second)
        let bodies = await transport.bodies("/router-c/messages")
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0]["client_request_id"], bodies[1]["client_request_id"])
        XCTAssertEqual(bodies[1]["message_type"], .string("quick_chat"))
        let uploads = await transport.count("/files")
        XCTAssertEqual(uploads, 1)
    }

    /// Changed after a failure, the message is a new one: the server must not take the retry as the failed send.
    func testAnEditAfterAFailureIsANewRequest() async throws {
        let transport = RouteTransport([("/router-c/messages", #"{"error":"unavailable"}"#, 503),
                                        ("/router-c/messages", conversationJSON("router-c"), 200)])
        let model = try model(transport)
        await model.start()
        model.text = "Hello"
        _ = await model.send()
        model.text = "Hello, with more"
        let sent = await model.send()
        XCTAssertTrue(sent)
        let bodies = await transport.bodies("/router-c/messages")
        XCTAssertNotEqual(bodies[0]["client_request_id"], bodies[1]["client_request_id"])
    }

    /// The Router chat the snapshot named is gone: the sheet opens the Workspace's own and sends there, once.
    func testAGoneRouterChatIsOpenedAgain() async throws {
        let transport = RouteTransport([("/router-c/messages", #"{"error":"not_found"}"#, 404),
                                        ("/assistant-chat", conversationJSON("router-new"), 200),
                                        ("/router-new/messages", conversationJSON("router-new"), 200)])
        let model = try model(transport)
        await model.start()
        model.text = "Hello"
        let sent = await model.send()
        XCTAssertTrue(sent)
        let healed = await transport.bodies("/router-new/messages")
        XCTAssertEqual(healed.count, 1)
    }

    /// A page with enough text sends it as `shared-page.md` beside the message, not in it.
    func testThePageTextGoesAsAFile() async throws {
        let transport = RouteTransport([("/files", #"{"path":"/uploads/shared-page.md","name":"shared-page.md","size":900}"#, 200),
                                        ("/router-c/messages", conversationJSON("router-c"), 200)])
        let model = try model(transport)
        model.directory = SharePayloadLoader.directoryURL()
        defer { model.discardFiles() }
        await model.start()
        model.payload = SharePayload(url: URL(string: "https://shop.example.com/p/42")!, title: "Trail Runner",
                                     pageText: String(repeating: "Weighs 248 g. ", count: 40))
        let sent = await model.send()
        XCTAssertTrue(sent)
        let uploads = await transport.sent.filter { $0.url?.path.hasSuffix("/files") == true }
        let form = String(decoding: try XCTUnwrap(uploads.first?.httpBody), as: UTF8.self)
        XCTAssertTrue(form.contains("filename=\"shared-page.md\"\r\nContent-Type: text/markdown"))
        XCTAssertTrue(form.contains("# Trail Runner"))
        let messages = await transport.bodies("/router-c/messages")
        let text = try XCTUnwrap(messages.first?["message"]?.object?["text"]?.string)
        XCTAssertFalse(text.contains("Weighs 248 g."), "The page's text is not in the person's message")
        XCTAssertTrue(text.contains("shared-page.md"))
    }

    func testWithoutTheServerOrASnapshotTheSheetSaysSoAndRetries() async throws {
        let transport = RouteTransport([("/me/bootstrap", #"{"status":"ready","workspace":{"id":"w1","group_id":"g1","name":"Home"}}"#, 200)])
        let model = try model(transport, snapshot: nil)
        // The first try finds no server (the transport has nothing for it), the second the Workspace.
        await transport.failNext()
        await model.start()
        XCTAssertEqual(model.account, .offline)
        await model.retryStart()
        XCTAssertEqual(model.account, .ready)
        XCTAssertEqual(model.workspace?.id, "w1")
    }

    func testFailuresSayWhatHappenedInWords() {
        XCTAssertEqual(ShareComposerModel.message(for: CommaError.transport), String(localized: "Couldn’t reach Comma. Check your connection and try again."))
        XCTAssertEqual(ShareComposerModel.message(for: URLError(.notConnectedToInternet)),
                       String(localized: "Couldn’t reach Comma. Check your connection and try again."))
        XCTAssertEqual(ShareComposerModel.message(for: CommaError.http(status: 429, code: "rate_limited", retryAfter: nil)),
                       String(localized: "Too many messages. Try again in a moment."))
    }

    func testRejectedSessionAsksToOpenComma() async throws {
        let transport = RouteTransport([("/router-c/messages", #"{"error":"unauthorized"}"#, 401)])
        let model = try model(transport)
        await model.start()
        model.text = "Hello"
        let sent = await model.send()
        XCTAssertFalse(sent)
        XCTAssertEqual(model.account, .expired)
        XCTAssertFalse(model.canSend)
    }

    func testWithoutTheAppsSessionTheSheetIsSignedOut() throws {
        let reader = SharedSessionReader(audience: shareOrigin) { nil }
        let client = try CommaClient(baseURL: URL(string: shareOrigin)!, credentialStore: SharedSessionCredentials(reader: reader),
                                     transport: RouteTransport([]))
        let model = ShareComposerModel(client: client, reader: reader, store: freshStore())
        XCTAssertEqual(model.account, .signedOut)
    }
}
