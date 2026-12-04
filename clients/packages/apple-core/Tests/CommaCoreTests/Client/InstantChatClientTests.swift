import Foundation
import Testing
@testable import CommaCore

/// Answers the stream request with a scripted status, content type and body, and records what was sent.
private actor StreamScript: CommaTransport {
    private let status: Int
    private let contentType: String
    private let chunks: [String]
    private(set) var sent: [URLRequest] = []
    init(status: Int = 200, contentType: String = "text/event-stream", chunks: [String] = []) {
        self.status = status; self.contentType = contentType; self.chunks = chunks
    }
    func data(for request: URLRequest) async throws -> HTTPResponse { sent.append(request); throw CommaError.transport }
    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        sent.append(request)
        let chunks = chunks
        return HTTPStreamResponse(status: status, url: request.url, headers: ["content-type": contentType], chunks:
            AsyncThrowingStream { continuation in
                for chunk in chunks { continuation.yield(Data(chunk.utf8)) }
                continuation.finish()
            })
    }
}

/// A store that hands out the app's session and ignores changes, as the share extension's does.
private final class ReadOnlyCredentials: CredentialStore, @unchecked Sendable {
    let stored: StoredCredential
    init(_ stored: StoredCredential) { self.stored = stored }
    func load(origin: String) throws -> StoredCredential? { origin == stored.origin ? stored : nil }
    func save(_ credential: StoredCredential) throws {}
    func delete(origin: String) throws {}
}

private func appSession() -> StoredCredential {
    StoredCredential(origin: origin, token: "app-bearer", session:
        CommaSession(id: "s1", expiresAt: 9_999_999_999, user: CommaUser(id: "u1", email: "u@example.com")))
}

private func dictationClient(_ transport: StreamScript) throws -> (CommaClient, ReadOnlyCredentials) {
    let store = ReadOnlyCredentials(appSession())
    let client = try CommaClient(baseURL: URL(string: origin)!, credentialStore: store, transport: transport)
    return (client, store)
}

private let audio = Data([0, 0, 0, 24, 102, 116, 121, 112])

@Suite("Instant Chat: quick_chat sends and dictation")
struct InstantChatClientTests {
    @Test func quickChatSendCarriesTheDesktopMessageType() async throws {
        let store = MemoryCredentials(); try storedSession(store)
        let transport = FixtureTransport([response(sessionJSON), response(conversationJSON)])
        let client = try CommaClient(baseURL: URL(string: origin)!, credentialStore: store, transport: transport)
        _ = try await client.restoreSession()
        _ = try await client.send(target: target, text: "Look at this", requestID: "share-1", messageType: .quickChat)
        let body = try JSONDecoder().decode([String: JSONValue].self, from: try #require(await transport.requests().last?.httpBody))
        #expect(body == ["message": .object(["type": .string("text"), "text": .string("Look at this")]),
                         "client_request_id": .string("share-1"), "message_type": .string("quick_chat")])
    }

    @Test func adoptedSessionAuthorizesWithoutAskingTheServer() async throws {
        let transport = StreamScript(chunks: ["event: transcription\n", "data: {\"status\":\"ready\",\"result\":{\"transcript\":\"hi\",\"duration_seconds\":1,\"chunks\":[]}}\n\n"])
        let (client, _) = try dictationClient(transport)
        #expect(try await client.adoptStoredSession()?.user.id == "u1")
        _ = try await client.transcribeDictation(audio: audio)
        let sent = await transport.sent
        #expect(sent.count == 1, "No session check went before the dictation")
        #expect(sent.first?.value(forHTTPHeaderField: "Authorization") == "Bearer app-bearer")
    }

    @Test func readyTranscriptIsTrimmedAndTheRequestMatchesTheCore() async throws {
        let transport = StreamScript(chunks: [
            ": keep-alive\n\n",
            "event: progress\ndata: {\"stage\":\"asr\"}\n\n",
            "event: transcription\ndata: {\"status\":\"ready\",\"result\":{\"transcript\":\"  Compare these prices \\n\",",
            "\"duration_seconds\":3,\"chunks\":[]}}\n\n",
        ])
        let (client, _) = try dictationClient(transport)
        try await client.adoptStoredSession()
        #expect(try await client.transcribeDictation(audio: audio) == "Compare these prices")
        let request = try #require(await transport.sent.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == origin + "/v1/comma/me/recordings/transcribe?purpose=dictation")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "audio/mp4")
        #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        #expect(request.httpBody == audio)
        #expect(request.timeoutInterval == 15)
    }

    @Test func serverErrorAndEmptyWordsAreTranscriptionFailures() async throws {
        let failed = StreamScript(chunks: ["event: transcription\ndata: {\"status\":\"error\",\"reason\":\"asr down\"}\n\n"])
        let (client, _) = try dictationClient(failed)
        try await client.adoptStoredSession()
        await #expect(throws: CommaError.transcriptionFailed("The recording could not be transcribed. Try again.")) {
            try await client.transcribeDictation(audio: audio)
        }
        let silent = StreamScript(chunks: ["event: transcription\ndata: {\"status\":\"ready\",\"result\":{\"transcript\":\"  \",\"duration_seconds\":1,\"chunks\":[]}}\n\n"])
        let (quiet, _) = try dictationClient(silent)
        try await quiet.adoptStoredSession()
        await #expect(throws: CommaError.transcriptionFailed("No speech was recognized. Try again.")) {
            try await quiet.transcribeDictation(audio: audio)
        }
        let ended = StreamScript(chunks: ["event: progress\ndata: {}\n\n"])
        let (cut, _) = try dictationClient(ended)
        try await cut.adoptStoredSession()
        await #expect(throws: CommaError.transcriptionFailed("The recording could not be transcribed. Try again.")) {
            try await cut.transcribeDictation(audio: audio)
        }
    }

    @Test func aBodyThatIsNotAnEventStreamIsRefused() async throws {
        let transport = StreamScript(contentType: "application/json", chunks: ["{\"transcript\":\"hi\"}"])
        let (client, _) = try dictationClient(transport)
        try await client.adoptStoredSession()
        await #expect(throws: CommaError.invalidResponse) { try await client.transcribeDictation(audio: audio) }
    }

    @Test func emptyOrOversizedAudioNeverLeavesTheDevice() async throws {
        let transport = StreamScript()
        let (client, _) = try dictationClient(transport)
        try await client.adoptStoredSession()
        await #expect(throws: CommaError.invalidInput("Recordings must be at most 10 MB.")) { try await client.transcribeDictation(audio: Data()) }
        await #expect(throws: CommaError.invalidInput("Recordings must be at most 10 MB.")) {
            try await client.transcribeDictation(audio: Data(count: CommaClient.maxDictationBytes + 1))
        }
        #expect(await transport.sent.isEmpty)
    }

    /// The extension borrows the app's session: a 401 ends it for this client until it is adopted again.
    @Test func unauthorizedEndsTheBorrowedSession() async throws {
        let transport = StreamScript(status: 401, contentType: "application/json")
        let (client, _) = try dictationClient(transport)
        try await client.adoptStoredSession()
        await #expect(throws: CommaError.http(status: 401, code: "http_error", retryAfter: nil)) {
            try await client.transcribeDictation(audio: audio)
        }
        #expect(await client.session == nil)
        await #expect(throws: CommaError.notSignedIn) { try await client.transcribeDictation(audio: audio) }
    }

    @Test func dictationNeedsASession() async throws {
        let transport = StreamScript()
        let client = try CommaClient(baseURL: URL(string: origin)!, credentialStore: MemoryCredentials(), transport: transport)
        #expect(try await client.adoptStoredSession() == nil)
        await #expect(throws: CommaError.notSignedIn) { try await client.transcribeDictation(audio: audio) }
    }

    @Test func fileUploadStreamsTheFormFromDiskAndRemovesIt() async throws {
        let store = MemoryCredentials(); try storedSession(store)
        let transport = FixtureTransport([response(sessionJSON), response(#"{"path":"/uploads/a.pdf","name":"a.pdf","size":4}"#)])
        let client = try CommaClient(baseURL: URL(string: origin)!, credentialStore: store, transport: transport)
        _ = try await client.restoreSession()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString).pdf")
        try Data("%PDF".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let before = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()).filter { $0.hasPrefix("comma-upload-") }
        let block = try await client.uploadFile(workspace: workspace, filename: "a.pdf", contentType: "application/pdf", fileURL: file)
        #expect(block.fields["path"]?.string == "/uploads/a.pdf")
        let request = try #require(await transport.requests().last)
        #expect(request.url?.path == "/v1/comma/groups/g1/files")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary=Comma-"))
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(body.contains("filename=\"a.pdf\"\r\nContent-Type: application/pdf\r\n\r\n%PDF\r\n--Comma-"))
        let after = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()).filter { $0.hasPrefix("comma-upload-") }
        #expect(after.count == before.count, "The form file is removed once sent")
    }

    @Test func fileUploadRefusesAFileOverTenMegabytesBeforeSending() async throws {
        let store = MemoryCredentials(); try storedSession(store)
        let transport = FixtureTransport([response(sessionJSON)])
        let client = try CommaClient(baseURL: URL(string: origin)!, credentialStore: store, transport: transport)
        _ = try await client.restoreSession()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("big-\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file); try handle.truncate(atOffset: 10_000_001); try handle.close()
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: CommaError.invalidInput("Files must be at most 10 MB with a valid name.")) {
            try await client.uploadFile(workspace: workspace, filename: "big.bin", contentType: "application/octet-stream", fileURL: file)
        }
        #expect(await transport.requests().count == 1, "Only the session request was sent")
    }
}
