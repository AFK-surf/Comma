import SwiftUI
import UIKit
import CommaCore

#if !GESTURE_FIXTURE
@main
#endif
struct CommaApp: App {
    @UIApplicationDelegateAdaptor(PhoneAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var incomingLink = IncomingAppLink()
    @State private var shellEntered = false
    @State private var launchTimedOut = false
    private var store: CommaStore? { appDelegate.store }
    private var activity: TaskActivityCoordinator { appDelegate.activity }

    private enum RootStage: Equatable { case loading, signedIn, signedOut, failed }

    private var rootStage: RootStage {
        guard let store else {
            return appDelegate.configurationError == nil ? .loading : .failed
        }
        guard store.initialized else { return .loading }
        guard store.session != nil else { return .signedOut }
        return (shellEntered || store.isLaunchChatReady || launchTimedOut) ? .signedIn : .loading
    }

    private var launchTimeoutKey: String? {
        guard rootStage == .loading, let store, store.initialized, let session = store.session else { return nil }
        return "\(store.boundaryToken):\(session.user.id):\(session.id)"
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                switch rootStage {
                case .loading:
                    LaunchLoading()
                        .transition(.opacity)
                        .zIndex(1)
                case .signedIn:
                    if let store {
                        // Comma opens on the chat. The shell keeps where the member is from then on, so coming back
                        // from the background finds the same page; only a fresh launch or sign-in starts here again.
                        AppShellView(store: store, activity: activity, navigation: AppNavigation(routerOpen: true))
                            .environment(appDelegate.call)
                            .transition(.opacity)
                    }
                case .signedOut:
                    if let store {
                        PhoneLoginView(store: store).transition(.opacity)
                    }
                case .failed:
                    if let configurationError = appDelegate.configurationError {
                        EmptyState(Text("Unable to start"), icon: "central-exclamation-triangle",
                                   description: Text(configurationError))
                    }
                }
            }
            // Launch, sign-in and sign-out cross-fade smoothly instead of cutting.
            .animation(CommaMotion.stageExit, value: rootStage)
            .onChange(of: rootStage, initial: true) { _, stage in
                if stage == .signedIn { shellEntered = true }
            }
            .task(id: launchTimeoutKey) {
                guard launchTimeoutKey != nil else { return }
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                launchTimedOut = true
            }
            #if DEBUG
            // A device's live page without a station, to look at in a simulator (`DeviceScreenPreviewPage`).
            .overlay { if let request = DeviceScreenPreviewPage.requested { DeviceScreenPreviewPage(request) } }
            #endif
            .task {
                await appDelegate.bootstrap()
                if scenePhase == .active { await appDelegate.startForeground() }
                await consumeLink()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task {
                        await appDelegate.startForeground()
                        await consumeLink()
                    }
                }
                else { appDelegate.background() }
            }
            .onChange(of: store?.boundaryToken) { _, _ in
                if store?.session != nil { incomingLink.clear() }
                shellEntered = false
                launchTimedOut = false
            }
            .onChange(of: store?.session?.user.id) { previous, current in
                incomingLink.identityChanged(from: previous, to: current)
                if current == nil || previous != current {
                    shellEntered = false
                    launchTimedOut = false
                }
                Task { await consumeLink() }
            }
            .onChange(of: store?.workspace?.id) { _, _ in Task { await consumeLink() } }
            .onOpenURL { url in
                incomingLink.receive(url, accountID: store?.session?.user.id)
                Task { await consumeLink() }
            }
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                guard let url = activity.webpageURL else { return }
                incomingLink.receive(url, accountID: store?.session?.user.id)
                Task { await consumeLink() }
            }
        }
    }

    static func projection(_ tasks: [TaskActivityTask], workspace: Workspace) -> TaskActivityProjection {
        TaskActivityProjection(workspaceID: workspace.id, groupID: workspace.groupID, tasks: tasks.map {
            .init(id: $0.id, title: String($0.title.prefix(160)), status: $0.status,
                  updatedAtEpochSeconds: Int($0.updatedAt.map { Date(wireTimestamp: $0).timeIntervalSince1970 } ?? 0))
        })
    }

    private func consumeLink() async {
        guard scenePhase == .active, UIApplication.shared.applicationState == .active,
              let store, let url = incomingLink.take(accountID: store.session?.user.id, hasWorkspace: !store.workspaces.isEmpty) else { return }
        await open(url, store: store)
    }

    private func open(_ url: URL, store: CommaStore) async {
        if store.openMiniApp(url) { return }
        guard UIApplication.shared.applicationState == .active else { return }
        if await Self.handleLiveStatusDeepLink(url, store: store) { return }
        _ = await Self.handleTaskDeepLink(url, store: store, isActive: { UIApplication.shared.applicationState == .active })
    }

    @discardableResult
    static func handleTaskDeepLink(_ url: URL, store: CommaStore, isActive: @MainActor () -> Bool = { true }) async -> Bool {
        guard let session = store.session, ["comma", "comma-staging", "comma-ios-dev"].contains(url.scheme), url.host == "task",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let taskID = components.queryItems?.first(where: { $0.name == "task" })?.value, !taskID.isEmpty,
              let workspaceID = components.queryItems?.first(where: { $0.name == "workspace" })?.value,
              let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else { return false }
        let groupID = components.queryItems?.first(where: { $0.name == "group" })?.value.flatMap { $0.isEmpty ? nil : $0 }
        let boundary = store.boundaryToken
        if store.workspace?.id != workspace.id { await store.chooseWorkspace(workspace) }
        guard isActive() else { store.suspend(); return true }
        guard store.isCurrent(boundary), store.session?.id == session.id,
              store.session?.user.id == session.user.id, store.workspace?.id == workspace.id else { return true }
        await store.openTask(id: taskID, group: groupID)
        guard isActive() else { store.suspend(); return true }
        guard store.isCurrent(boundary), store.session?.id == session.id else { return true }
        return true
    }

    @discardableResult
    static func handleLiveStatusDeepLink(_ url: URL, store: CommaStore) async -> Bool {
        guard let link = LiveStatusDeepLink.parse(url: url),
              let session = store.session,
              let workspace = store.workspaces.first(where: { $0.id == link.workspaceID }) else {
            return false
        }
        let boundary = store.boundaryToken
        if store.workspace?.id != workspace.id {
            await store.chooseWorkspace(workspace)
        }
        guard store.isCurrent(boundary), store.session?.id == session.id,
              store.session?.user.id == session.user.id, store.workspace?.id == workspace.id else {
            return true
        }
        let targetGroup = link.groupID.isEmpty ? workspace.groupID : link.groupID
        if let conversationID = link.conversationID {
            var matchesTask = store.taskSummary(id: conversationID) != nil
            if !matchesTask {
                matchesTask = (try? await store.isTask(conversationID, group: targetGroup)) == true
            }
            guard store.isCurrent(boundary), store.session?.id == session.id,
                  store.workspace?.id == workspace.id else { return true }
            if matchesTask {
                await store.openTask(id: conversationID, group: targetGroup)
                return true
            }
        }
        if workspace.groupID == targetGroup {
            store.revealRouter()
        }
        return true
    }
}

/// While Comma opens: the thinking comma alone, in grey, centred on the app's surface.
private struct LaunchLoading: View {
    var body: some View {
        CommaLogoAnimation(ink: CommaTheme.textPlaceholder, cadence: .continuous())
            .frame(width: 44, height: 44)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CommaTheme.bgPrimary.ignoresSafeArea())
            .accessibilityElement()
            .accessibilityLabel(Text("Loading…"))
    }
}
