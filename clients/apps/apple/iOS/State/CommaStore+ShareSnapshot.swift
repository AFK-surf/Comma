import CommaCore
import Foundation

/// What the share extension routes by (`ShareExtensionSnapshot`): the app writes it to the App Group as the account,
/// Workspace and Router chat change, and clears it when the account goes. It holds no credential.
extension CommaStore {
    /// Writes the snapshot of what the app shows now. Signed out, it is cleared; while the Workspace is still being
    /// found, the last one stays.
    func publishShareSnapshot() {
        shareSnapshots.write(backend: configuration.environment)
        guard let session else {
            if initialized { shareSnapshots.write(nil) }
            return
        }
        guard let workspace, let origin = SharedSessionReader.canonicalAudience(configuration.baseURL) else { return }
        shareSnapshots.write(ShareExtensionSnapshot(
            backendOrigin: origin, accountUserID: session.user.id,
            workspace: Workspace(id: workspace.id, groupID: workspace.groupID, name: workspace.name),
            routerConversationID: router.pane?.conversationID))
    }
}
