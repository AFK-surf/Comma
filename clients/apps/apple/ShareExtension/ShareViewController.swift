import CommaCore
import SwiftUI
import UIKit

/**
 * The share extension's principal class (`NSExtensionPrincipalClass`): the sheet's content (`ShareSheetView`), what was
 * shared read from the extension context into the sheet's own temporary directory, the app's session and snapshot from
 * the shared Keychain group and App Group. Nothing is read from disk or the GPU before the first frame but the session
 * and the snapshot: what was shared is read off the main thread, the waveform's shader when the microphone is pressed.
 *
 * A sent message shows for `sentPause`, then the sheet closes: the extension never opens the app. While words, a
 * recording or a send would be lost, a swipe does not close the sheet (`isModalInPresentation`), nor does × during a
 * send. Closing removes the sheet's files.
 */
final class ShareViewController: UIViewController {
    private static let sentPause: Duration = .milliseconds(900)

    private var model: ShareComposerModel?
    private var finished = false
    /// The pause after a send.
    private var closing: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        // The sheet's colour from its first frame, before SwiftUI draws.
        view.backgroundColor = UIColor(CommaTheme.bgPrimary)
        let model = Self.makeModel()
        // Only a path: the directory is made when a file goes in it.
        let directory = SharePayloadLoader.directoryURL()
        model.directory = directory
        model.isLoadingPayload = true
        self.model = model
        let host = UIHostingController(rootView: ShareSheetView(
            model: model,
            close: { [weak self] in self?.cancel() },
            send: { [weak self] in self?.send() }))
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.didMove(toParent: self)
        followWork()
        // Read once here and only by the loader.
        nonisolated(unsafe) let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task { @MainActor in
            async let started: Void = model.start()
            let loaded = await SharePayloadLoader.load(providers, into: directory)
            model.payload = loaded.payload
            model.skipped = loaded.skipped
            model.isLoadingPayload = false
            model.payload = await SharePayloadLoader.enrich(loaded.payload)
            await started
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The system's sheet is up: the field can take the keyboard now.
        model?.requestFocus()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Gone, not half-swiped: a swipe let go of keeps the recording.
        model?.cancelDictation()
        if finished { model?.discardFiles() }
    }

    /// Keeps the sheet from a swipe while it holds work, as the model says it does.
    private func followWork() {
        guard let model else { return }
        isModalInPresentation = withObservationTracking { model.holdsWork } onChange: { [weak self] in
            Task { @MainActor in self?.followWork() }
        }
    }

    /// The account and Workspace of the backend the app uses (its hidden switch included).
    private static func makeModel() -> ShareComposerModel {
        let store = ShareExtensionStore.appGroup()
        guard let value = Bundle.main.object(forInfoDictionaryKey: "COMMA_API_BASE_URL") as? String,
              let built = URL(string: value) else {
            return ShareComposerModel(account: .signedOut, payload: nil, snapshot: nil)
        }
        let configuration = AppConfiguration.resolve(built: built, chosen: store.backend, credentialService: "")
        guard let reader = SharedSessionReader.keychain(origin: configuration.baseURL),
              let client = try? CommaClient(baseURL: configuration.baseURL, platform: .ios,
                                            credentialStore: SharedSessionCredentials(reader: reader)) else {
            return ShareComposerModel(account: .signedOut, payload: nil, snapshot: nil)
        }
        return ShareComposerModel(client: client, reader: reader, store: store)
    }

    private func send() {
        guard let model else { return }
        Task { @MainActor in
            guard await model.send() else { return }
            closing = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.sentPause)
                guard !Task.isCancelled else { return }
                self?.complete()
            }
        }
    }

    private func cancel() {
        guard !finished, model?.sending != .sending else { return }
        finished = true
        model?.cancelDictation()
        model?.discardFiles()
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    private func complete() {
        guard !finished else { return }
        finished = true
        closing?.cancel()
        model?.discardFiles()
        extensionContext?.completeRequest(returningItems: nil)
    }
}
