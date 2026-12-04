import SwiftUI

/// The composer's microphone in the app: the client core writes the recording out (`recordings.transcribe` with the
/// `dictation` purpose). The words go into the draft at the caret; a failure says why in a toast and leaves the draft
/// as it was.
extension DictationModel {
    private static let toastID = "composer.dictation"

    /// Starts a recording, or ends one and transcribes it into `insert`.
    func toggle(store: CommaStore, insert: @escaping @MainActor (String) -> Void) {
        toggle(Handlers(
            transcribe: { [weak store] audio in
                guard let store else { throw CancellationError() }
                let answer = try await store.core.call("recordings.transcribe", ["audio": CoreBytes.json(audio), "purpose": "dictation"])
                return (answer.value as? NSDictionary)?["transcript"] as? String ?? ""
            },
            insert: insert,
            fail: { [weak store] failure in
                let action = failure.openSettings ? Toast.Action(title: String(localized: "Settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                } : nil
                store?.toasts.show(Toast(id: Self.toastID, intent: .error, message: failure.message, action: action, answersMember: true))
            }))
    }
}
