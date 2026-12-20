import XCTest
import SwiftUI
import UIKit
@testable import Comma

/// Production native views over synthetic values (`RouterThreadFixtures`): the Router chat folded and inline, a thread
/// pushed over it, the Inbox's two lists and the Router setting, in light and dark, at the device's native scale.
/// `COMMA_EVIDENCE_DIR` names where the pictures go.
@MainActor final class RouterThreadScreenshotTests: XCTestCase {
    func testRouterThreadScreenshots() async throws {
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            let harness = try StoreHarness(routerThreads: true); RouterThreadFixtures.configure(harness.core); await harness.start()
            let store = harness.store
            RouterThreadFixtures.listTasks(store)
            let navigation = AppNavigation(routerOpen: true)
            let chat = try show(RouterLayerContent(store: store, navigation: navigation), dark: dark)
            try await ready { store.router.pane?.state.loaded == true }
            try await settle(chat)
            save(chat, "after-router-folded-\(suffix)")

            store.router.openThread("u1")
            try await settle(chat)
            save(chat, "after-thread-\(suffix)")
            store.router.threadPath = []
            try await settle(chat)

            store.router.showsThreadRepliesInMain = true
            try await ready { store.router.pane?.state.appliedScope == .all }
            try await settle(chat)
            save(chat, "after-router-expanded-\(suffix)")
            store.router.showsThreadRepliesInMain = false
            try await ready { store.router.pane?.state.appliedScope == .main }
            close(chat)

            let inbox = InboxModel()
            inbox.load(account: "phone-user", store: store)
            let inboxWindow = try show(InboxView(store: store).environment(inbox).environment(AppNavigation(tab: .inbox))
                .providingInboxForTests(inbox, store: store), dark: dark)
            try await settle(inboxWindow)
            save(inboxWindow, "after-inbox-all-\(suffix)")
            inbox.category = .threads
            try await ready { inbox.threads.list.status == .ready }
            try await settle(inboxWindow)
            save(inboxWindow, "after-inbox-threads-\(suffix)")
            close(inboxWindow)

            let workspace = try XCTUnwrap(store.workspace)
            let settings = PhoneRouterSettingsModel(store: store, workspace: workspace)
            let settingsWindow = try show(NavigationStack { PhoneRouterSettingsView(model: settings) }, dark: dark)
            try await ready { settings.loaded }
            try await settle(settingsWindow)
            save(settingsWindow, "after-router-settings-\(suffix)")
            close(settingsWindow)
        }
    }

    /// The flow at its own pace, for a screen recording: the folded chat, the thread pushed and popped, then the
    /// setting turned on and the replies inline.
    func testRouterThreadFlowForRecording() async throws {
        guard ProcessInfo.processInfo.environment["COMMA_EVIDENCE_DIR"] != nil else { throw XCTSkip("Recording only") }
        let harness = try StoreHarness(routerThreads: true); RouterThreadFixtures.configure(harness.core); await harness.start()
        let store = harness.store
        let chat = try show(RouterLayerContent(store: store, navigation: AppNavigation(routerOpen: true)), dark: false)
        defer { close(chat) }
        try await ready { store.router.pane?.state.loaded == true }
        try await Task.sleep(for: .seconds(1.5))
        store.router.openThread("u1")
        try await Task.sleep(for: .seconds(2.5))
        store.router.threadPath = []
        try await Task.sleep(for: .seconds(1.5))
        store.router.showsThreadRepliesInMain = true
        try await ready { store.router.pane?.state.appliedScope == .all }
        try await Task.sleep(for: .seconds(2))
        store.router.showsThreadRepliesInMain = false
        try await ready { store.router.pane?.state.appliedScope == .main }
        // The simulator's recorder runs seconds behind: the last state stays up long enough to reach it.
        try await Task.sleep(for: .seconds(6))
    }

    // MARK: Capture

    private var windows: [UIWindow] = []

    private func show<V: View>(_ view: V, dark: Bool) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .max { $0.coordinateSpace.bounds.width < $1.coordinateSpace.bounds.width })
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
        window.makeKeyAndVisible()
        windows.append(window)
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
        windows.removeAll { $0 === window }
    }

    private func ready(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }

    private func settle(_ window: UIWindow) async throws {
        try await Task.sleep(for: .milliseconds(1200)); window.layoutIfNeeded()
    }

    private func save(_ window: UIWindow, _ name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        let directory = ProcessInfo.processInfo.environment["COMMA_EVIDENCE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("router-thread-evidence", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? image.pngData()?.write(to: directory.appendingPathComponent(name + ".png"))
    }
}

private extension View {
    /// The Inbox reads its model from the environment the shell gives it; here the test's own, following `store`'s
    /// Router chat as the shell's would.
    func providingInboxForTests(_ inbox: InboxModel, store: CommaStore) -> some View {
        task {
            if let pane = store.router.pane {
                inbox.threads.follow(.init(workspaceID: pane.workspace.id, groupID: pane.workspace.groupID,
                                           conversationID: pane.conversationID), store: store)
            }
        }
    }
}
