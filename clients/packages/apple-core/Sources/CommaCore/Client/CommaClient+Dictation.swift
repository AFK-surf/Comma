import Foundation

// A dictation's words from the server's ASR, as the client core's `recordings.transcribe` asks for them with the
// `dictation` purpose (clients/packages/core/src/recordings.ts): the recording's bytes go up as `audio/mp4`, the server
// answers an event stream, and its first `transcription` event is the transcript or why there is none.
//
// Bounds: one request, at most `maxDictationBytes` of audio, given up after `dictationTimeout` from the start of the
// upload; the stream is let go at the first `transcription` event.
extension CommaClient {
    /// What `transcriptionFailed` says when the server heard no speech, as the app's composer says it.
    public static let noSpeechMessage = "No speech was recognized. Try again."
    /// The longest recording a dictation sends: a minute of 16 kHz AAC is well under 1 MB.
    public static let maxDictationBytes = 10_000_000
    /// The core gives a dictation up after 10 s once it is admitted; the upload is counted here as well.
    static let dictationTimeout: Duration = .seconds(15)

    /// The words of a recording (an `.m4a` file's bytes), trimmed. Throws `transcriptionFailed` when the server
    /// recognized nothing, said why it could not, or took too long.
    public func transcribeDictation(audio: Data) async throws -> String {
        guard !audio.isEmpty, audio.count <= Self.maxDictationBytes else {
            throw CommaError.invalidInput("Recordings must be at most 10 MB.")
        }
        let expected = generation
        var request = try makeRequest("POST", ["me", "recordings", "transcribe"],
                                      query: [URLQueryItem(name: "purpose", value: "dictation")],
                                      body: audio, contentType: "audio/mp4")
        request.timeoutInterval = 15
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let transport = self.transport
        let deadline = TimeoutFlag()
        let operation = Task { try await Self.readTranscription(transport: transport, request: request) }
        let timer = Task {
            try await Task.sleep(for: Self.dictationTimeout)
            deadline.fire()
            operation.cancel()
        }
        let id = UUID()
        cancellation[id] = { operation.cancel() }
        defer { cancellation.removeValue(forKey: id); timer.cancel() }
        let read: TranscriptionRead
        do {
            read = try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
        } catch {
            if deadline.fired { throw CommaError.transcriptionFailed("Transcription took too long. Try again.") }
            try assertCurrent(expected)
            if error is CancellationError || Task.isCancelled { throw CommaError.cancelled }
            if let typed = error as? CommaError { throw typed }
            throw CommaError.transport
        }
        try assertCurrent(expected)
        try validateHTTP(read.head, authenticated: true)
        guard read.eventStream else { throw CommaError.invalidResponse }
        guard let payload = read.payload else { throw CommaError.transcriptionFailed("The recording could not be transcribed. Try again.") }
        let event = try decode(TranscriptionEvent.self, data: payload)
        switch event.status {
        case "ready":
            let words = event.result?.transcript.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !words.isEmpty else { throw CommaError.transcriptionFailed(Self.noSpeechMessage) }
            return words
        case "error":
            throw CommaError.transcriptionFailed("The recording could not be transcribed. Try again.")
        default:
            throw CommaError.invalidResponse
        }
    }

    private struct TranscriptionEvent: Decodable {
        struct Result: Decodable { let transcript: String }
        let status: String
        let result: Result?
    }

    /// What came back: the response head, whether it is an event stream, and the first `transcription` event's data
    /// (nil when the stream ended without one, or was not read).
    private struct TranscriptionRead: Sendable {
        let head: HTTPResponse
        let eventStream: Bool
        let payload: Data?
    }

    private static func readTranscription(transport: any CommaTransport, request: URLRequest) async throws -> TranscriptionRead {
        let stream = try await transport.stream(for: request)
        defer { stream.cancel() }
        let head = HTTPResponse(data: Data(), status: stream.status, url: stream.url, headers: stream.headers)
        let eventStream = stream.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true
        guard (200..<300).contains(stream.status), eventStream else { return TranscriptionRead(head: head, eventStream: eventStream, payload: nil) }
        return try await withTaskCancellationHandler {
            var parser = SSEParser()
            for try await chunk in stream.chunks {
                try Task.checkCancellation()
                if let frame = try parser.append(chunk).first(where: { $0.event == "transcription" }) {
                    return TranscriptionRead(head: head, eventStream: true, payload: frame.data)
                }
            }
            try Task.checkCancellation()
            return TranscriptionRead(head: head, eventStream: true, payload: nil)
        } onCancel: { stream.cancel() }
    }
}

/// Set once the dictation's deadline passed, so its cancellation reads as a timeout rather than the caller's.
private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var fired: Bool { lock.withLock { value } }
    func fire() { lock.withLock { value = true } }
}
