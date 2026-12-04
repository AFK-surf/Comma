import CommaCore
import Foundation
import Observation

/**
 * The share sheet's state: whose account, what was shared, what the person wrote, and the send. The message goes to
 * the member's Router chat ("Comma") as a Quick Chat.
 *
 * The account is the app's, read when the sheet opens (`SharedSessionReader`), with the Workspace and Router chat the
 * app last wrote (`ShareExtensionSnapshot`). With that snapshot the sheet is ready in its first frame and takes the
 * session as its own meanwhile (`adopt`), which every request waits for; without it the sheet asks the server for the
 * Workspace first.
 *
 * A send uploads the photos and files once, opens the Router chat when the snapshot names none (or the one it names is
 * gone), and sends with one `client_request_id`, which a retry keeps, so the server takes the message once; a retry of
 * something changed since is a new request.
 */
@MainActor @Observable
final class ShareComposerModel {
    enum Account: Equatable {
        case loading
        /// No session of this backend on this iPhone.
        case signedOut
        /// The server ended the session the app kept: the app signs in again.
        case expired
        /// The server could not be reached, and nothing kept names the Workspace.
        case offline
        case ready
    }

    enum Sending: Equatable {
        case idle
        case sending
        case sent
        case failed(String)
    }

    private(set) var account: Account
    var payload: SharePayload? {
        didSet { if payload != oldValue { editedAfterFailure() } }
    }
    /// The shared items are still being read: nothing is sent until they are.
    var isLoadingPayload = false
    /// Shared items left out, and why.
    var skipped: [SkippedAttachment] = []
    private(set) var workspace: Workspace?
    var text = "" {
        didSet { if text != oldValue { editedAfterFailure() } }
    }
    private(set) var sending: Sending = .idle
    let dictation = DictationModel()
    /// The dictation's phase as the sheet draws it, when a test stages one; else the model's.
    var stagedDictation: (phase: DictationPhase, level: () -> CGFloat)?
    /// Advances when the sheet should give the field the keyboard (the extension appeared).
    private(set) var focusRequests = 0
    /// Why the last dictation gave no words, until the next one starts.
    private(set) var dictationFailure: DictationFailure?

    @ObservationIgnored private let client: CommaClient?
    @ObservationIgnored private var routerConversationID: String?
    @ObservationIgnored private let store: ShareExtensionStore?
    /// Kept from the first try of a send until it succeeds, so the server takes the message once.
    @ObservationIgnored private var requestID: String?
    /// The uploads of the payload's files (and the page's text), for `uploadedGroup`; a retry does not upload them again.
    @ObservationIgnored private var uploaded: [ContentBlock]?
    @ObservationIgnored private var uploadedGroup: String?
    /// Taking the app's session as the client's: once, and every request waits for it.
    @ObservationIgnored private var adoption: Task<Bool, Never>?
    /// Where the sheet keeps its files (shared photos and files, the page's text); removed with `discardFiles`.
    @ObservationIgnored var directory: URL?

    var dictationPhase: DictationPhase { stagedDictation?.phase ?? dictation.phase }
    var canSend: Bool {
        account == .ready && workspace != nil && !isLoadingPayload && sending != .sending && sending != .sent &&
            dictation.phase == .idle && ShareMessageFormatter.canSend(note: text, payload: payload)
    }
    /// What closing the sheet would lose: words, a recording, or a send under way.
    var holdsWork: Bool {
        sending == .sending || dictation.phase != .idle || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The sheet as a test or a preview sets it: no client, nothing sent.
    init(account: Account, payload: SharePayload?, snapshot: ShareExtensionSnapshot?, sending: Sending = .idle) {
        self.account = account
        self.payload = payload
        self.sending = sending
        workspace = snapshot?.workspace
        routerConversationID = snapshot?.routerConversationID
        client = nil
        store = nil
    }

    /// The sheet of the app's account at `client`'s backend: signed in when `reader` has its session.
    init(client: CommaClient, reader: SharedSessionReader?, store: ShareExtensionStore) {
        self.client = client
        self.store = store
        let credential = reader?.credential()
        let snapshot = credential.flatMap { store.snapshot(userID: $0.session.user.id, origin: client.baseURL.absoluteString) }
        workspace = snapshot?.workspace
        routerConversationID = snapshot?.routerConversationID
        // The snapshot names the Workspace: nothing is left to ask before the field shows.
        account = credential == nil ? .signedOut : snapshot?.workspace == nil ? .loading : .ready
    }

    /// Takes the app's session, and finds the Workspace when no snapshot named it. Again, it does nothing more.
    func start() async {
        guard client != nil, account == .loading || account == .ready else { return }
        guard await adopt() else { account = .signedOut; return }
        guard let client, workspace == nil else { account = .ready; return }
        do {
            // The account's default Workspace, as the Watch finds it.
            workspace = try await client.bootstrapWorkspace().workspace
        } catch {
            account = Self.unauthorized(error) ? .expired : .offline
            return
        }
        account = .ready
    }

    /// The app's session as the client's, without asking the server; false when it is gone. Taken once: later calls
    /// wait for the first.
    private func adopt() async -> Bool {
        guard let client else { return false }
        if let adoption { return await adoption.value }
        let task = Task { (try? await client.adoptStoredSession()) != nil }
        adoption = task
        return await task.value
    }

    /// After `offline`: tries again.
    func retryStart() async {
        guard account == .offline else { return }
        account = .loading
        await start()
    }

    func requestFocus() { focusRequests += 1 }

    /// Sends the message to the Router chat. True once the server took it.
    @discardableResult
    func send() async -> Bool {
        guard canSend, let client, let workspace else { return false }
        sending = .sending
        // Ready from the snapshot, the session may still be on its way to the client.
        guard await adopt() else {
            account = .signedOut
            sending = .idle
            return false
        }
        let requestID = requestID ?? "ios-share-" + UUID().uuidString.lowercased()
        self.requestID = requestID
        do {
            try await deliver(client: client, workspace: workspace, requestID: requestID, reopenRouter: true)
            self.requestID = nil
            sending = .sent
            return true
        } catch {
            if Self.unauthorized(error) {
                account = .expired
                sending = .idle
            } else {
                sending = .failed(Self.message(for: error))
            }
            return false
        }
    }

    private func deliver(client: CommaClient, workspace: Workspace, requestID: String, reopenRouter: Bool) async throws {
        let target = try await conversation(client: client, workspace: workspace)
        let attachments = try await upload(client: client, workspace: workspace, groupID: target.groupID)
        let message = ShareMessageFormatter.message(note: text, payload: payload)
        do {
            _ = try await client.send(target: target, text: message, requestID: requestID, attachments: attachments,
                                      messageType: .quickChat)
        } catch CommaError.http(404, _, _) where reopenRouter {
            // The Router chat the app last knew is gone: open the Workspace's own and send there, once.
            routerConversationID = nil
            try await deliver(client: client, workspace: workspace, requestID: requestID, reopenRouter: false)
        }
    }

    /// The microphone: records, then the server writes the words out into the field after what is there.
    func toggleDictation() {
        guard let client else { return }
        dictationFailure = nil
        dictation.toggle(DictationModel.Handlers(
            transcribe: { [weak self] audio in
                guard await self?.adopt() == true else {
                    self?.account = .signedOut
                    throw CommaError.notSignedIn
                }
                do { return try await client.transcribeDictation(audio: audio) } catch {
                    // Heard nothing: the model says so as the app's composer does.
                    if case CommaError.transcriptionFailed(let reason) = error, reason == CommaClient.noSpeechMessage { return "" }
                    if Self.unauthorized(error) { self?.account = .expired }
                    throw error
                }
            },
            insert: { [weak self] words in self?.append(words) },
            fail: { [weak self] failure in self?.dictationFailure = failure }))
    }

    func cancelDictation() {
        dictation.cancel()
    }

    /// Adds dictated words after the text, a space between.
    func append(_ words: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        text = trimmed.isEmpty ? words : trimmed + (trimmed.hasSuffix("\n") ? "" : " ") + words
    }

    /// Removes the sheet's files: what was shared, copied, and the page's text.
    func discardFiles() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }

    // MARK: Sending

    /// Something changed after a failed send: the retry is a new message, not the failed one again.
    private func editedAfterFailure() {
        guard case .failed = sending else { return }
        requestID = nil
        uploaded = nil
        uploadedGroup = nil
    }

    private func conversation(client: CommaClient, workspace: Workspace) async throws -> ConversationTarget {
        if let routerConversationID {
            return ConversationTarget(workspaceID: workspace.id, groupID: workspace.groupID, conversationID: routerConversationID)
        }
        let router = try await client.openRouter(workspace: workspace)
        routerConversationID = router.id
        return ConversationTarget(workspaceID: workspace.id, groupID: workspace.groupID, conversationID: router.id)
    }

    /// The photos and files, from disk, and the page's text as `shared-page.md` when it says enough and there is room.
    private func upload(client: CommaClient, workspace: Workspace, groupID: String) async throws -> [ContentBlock] {
        if let uploaded, uploadedGroup == groupID { return uploaded }
        var files = (payload?.attachments ?? []).map { ($0.filename, $0.contentType, $0.fileURL) }
        if files.count < 8, let document = ShareMessageFormatter.pageDocument(payload), let file = writePageDocument(document) {
            files.append((ShareMessageFormatter.pageDocumentName, "text/markdown", file))
        }
        guard !files.isEmpty else { return [] }
        let group = Workspace(id: workspace.id, groupID: groupID, name: workspace.name)
        var blocks: [ContentBlock] = []
        for (name, type, url) in files {
            blocks.append(try await client.uploadFile(workspace: group, filename: name, contentType: type, fileURL: url))
        }
        uploaded = blocks
        uploadedGroup = groupID
        return blocks
    }

    private func writePageDocument(_ document: String) -> URL? {
        let folder = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("comma-share-\(UUID().uuidString)")
        directory = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(ShareMessageFormatter.pageDocumentName)
        return (try? Data(document.utf8).write(to: file)) == nil ? nil : file
    }

    /// The failure, in words for the person.
    static func message(for error: any Error) -> String {
        if error is URLError { return String(localized: "Couldn’t reach Comma. Check your connection and try again.") }
        switch error as? CommaError {
        case .transport?, .cancelled?:
            return String(localized: "Couldn’t reach Comma. Check your connection and try again.")
        case .http(let status, _, _)?:
            switch status {
            case 400, 413, 422: return String(localized: "This message can’t be sent. Shorten it and try again.")
            case 429: return String(localized: "Too many messages. Try again in a moment.")
            default: return String(localized: "Comma couldn’t take the message. Try again.")
            }
        case .invalidInput?:
            return String(localized: "A shared file couldn’t be read.")
        default:
            return String(localized: "Couldn’t send. Try again.")
        }
    }

    private static func unauthorized(_ error: any Error) -> Bool {
        if case CommaError.http(401, _, _) = error { return true }
        return (error as? CommaError) == .notSignedIn
    }
}
