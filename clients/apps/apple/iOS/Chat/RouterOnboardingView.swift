import SwiftUI
import UIKit
import CommaCore

/// A concrete task recommendation discovered from a connected platform over the past 7 days.
struct RecommendedOnboardingTask: Identifiable, Equatable {
    let id: String
    let title: String
    let platformName: String
    let source: RecommendationSource?
    let prompt: String
}

/// A concrete starter task offered in the empty Router conversation:
/// either discovered from the member's computer or from the pure-mobile task-first starter set.
struct OnboardingStarterTask: Identifiable, Equatable {
    struct RequiredPlugin: Equatable {
        let id: String
        let name: String
        let brand: String
        let installed: Bool
    }

    let id: String
    let brandKey: String
    let title: String
    let reason: String?
    let prompt: String
    let requiredPlugins: [RequiredPlugin]

    var primaryRequiredPlugin: RequiredPlugin? { requiredPlugins.first }
}

/// Drives the task-first, chat-native onboarding shown in an empty Router conversation:
/// follows `onboardingTasks` (computer-discovered candidate tasks when the member's Desktop app has reported them,
/// otherwise the pure-mobile task-first starter set) alongside the live `plugins` catalog, triggers demand-driven OAuth
/// when a chosen task needs an unconnected app, starts Routines once connected, and auto-runs the chosen task.
@MainActor @Observable
final class RouterOnboardingModel {
    let store: CommaStore
    let workspace: Workspace
    let pluginsModel: PhonePluginsModel

    private(set) var remoteSource: String?
    private(set) var deviceName: String?
    private(set) var remoteTasks: [OnboardingStarterTask]?
    /// The task waiting on OAuth authorization to finish before auto-sending into the Router chat.
    private(set) var pendingTask: OnboardingStarterTask?
    private var routinesStarted = false
    private var lastConnectedCount = 0

    static let fallbackPluginOrder = ["github", "slack", "linear", "notion", "feishu"]

    init(store: CommaStore, workspace: Workspace) {
        self.store = store
        self.workspace = workspace
        self.pluginsModel = PhonePluginsModel(store: store, workspace: workspace)
    }

    var loaded: Bool { pluginsModel.loaded }
    var busy: Bool { pluginsModel.scope.busy }
    var error: String? { pluginsModel.scope.error }

    var isComputerDiscovered: Bool {
        remoteSource == "computer" && !(remoteTasks?.isEmpty ?? true)
    }

    var connectedPlugins: [PhonePlugin] {
        pluginsModel.plugins.filter(\.installed)
    }

    var hasConnectedApps: Bool { !connectedPlugins.isEmpty }

    /// Concrete past-7-days task recommendations scanned from authorized platforms, each carrying its platform logo.
    var recommendedTasks: [RecommendedOnboardingTask] {
        guard let feed = store.routines.feed else { return [] }
        var rows: [RecommendedOnboardingTask] = []
        var seen: Set<String> = []
        for platform in feed.platforms {
            for card in platform.cards {
                for item in card.items {
                    guard case .prompt(let prompt, _, _) = item.action else { continue }
                    let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedPrompt.isEmpty else { continue }
                    let title = (item.objective ?? item.title ?? item.text)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else { continue }
                    let key = "\(card.id):\(item.id)"
                    guard seen.insert(key).inserted else { continue }
                    rows.append(RecommendedOnboardingTask(
                        id: key,
                        title: title,
                        platformName: platform.name,
                        source: platform.source,
                        prompt: trimmedPrompt
                    ))
                }
            }
        }
        return rows
    }

    var isScanningRecommendations: Bool {
        hasConnectedApps && recommendedTasks.isEmpty &&
            (store.routines.isRefreshing || (routinesStarted && store.routines.feed?.hasSnapshot != true && store.routines.failure == nil))
    }

    private var googlePlugin: PhonePlugin? {
        pluginsModel.plugins.first { !$0.locked && Self.isGoogle($0) }
    }

    func plugin(for id: String?) -> PhonePlugin? {
        guard let id else { return nil }
        return pluginsModel.plugins.first { $0.id == id }
    }

    func unconnectedPlugin(for task: OnboardingStarterTask) -> OnboardingStarterTask.RequiredPlugin? {
        for req in task.requiredPlugins {
            if let live = plugin(for: req.id) {
                if !live.installed { return req }
            } else if !req.installed {
                return req
            }
        }
        return nil
    }

    func isConnected(_ task: OnboardingStarterTask) -> Bool {
        unconnectedPlugin(for: task) == nil
    }

    func isAuthorizing(_ task: OnboardingStarterTask) -> Bool {
        guard pendingTask?.id == task.id, let req = unconnectedPlugin(for: task) ?? task.primaryRequiredPlugin else {
            return false
        }
        let p = plugin(for: req.id)
        return p?.authorizing == true || (pluginsModel.authorizationPlugin == req.id && pluginsModel.authorizationURL != nil)
    }

    func isWorking(_ task: OnboardingStarterTask) -> Bool {
        guard pendingTask?.id == task.id, let req = unconnectedPlugin(for: task) ?? task.primaryRequiredPlugin else {
            return false
        }
        return plugin(for: req.id)?.working == true
    }

    func authorizationURL(for task: OnboardingStarterTask) -> URL? {
        guard let req = unconnectedPlugin(for: task) ?? task.primaryRequiredPlugin,
              pluginsModel.authorizationPlugin == req.id else { return nil }
        return pluginsModel.authorizationURL
    }

    /// Returns server-synthesized tasks (computer-discovered when available) or falls back to local pure-mobile tasks.
    var tasks: [OnboardingStarterTask] {
        if let remoteTasks, !remoteTasks.isEmpty {
            return remoteTasks
        }
        return localFallbackTasks
    }

    private var localFallbackTasks: [OnboardingStarterTask] {
        var list: [OnboardingStarterTask] = []
        if let google = googlePlugin {
            list.append(OnboardingStarterTask(
                id: "starter:inbox",
                brandKey: "gmail",
                title: String(localized: "Triage my inbox & draft replies"),
                reason: nil,
                prompt: String(localized: "Take a look at my emails from the past 7 days, list every thread worth turning into a task (like drafting replies or follow-ups), and ask which ones I’d like you to create."),
                requiredPlugins: [.init(id: google.id, name: String(localized: "Gmail"), brand: "gmail", installed: google.installed)]
            ))
            list.append(OnboardingStarterTask(
                id: "starter:meetings",
                brandKey: "googlecalendar",
                title: String(localized: "Prep me for upcoming meetings"),
                reason: nil,
                prompt: String(localized: "Check my meetings from the past 7 days and upcoming schedule, list every meeting worth creating a prep or follow-up task for, and ask which ones I’d like you to create."),
                requiredPlugins: [.init(id: google.id, name: String(localized: "Google Calendar"), brand: "googlecalendar", installed: google.installed)]
            ))
        } else if !loaded {
            list.append(OnboardingStarterTask(
                id: "starter:inbox",
                brandKey: "gmail",
                title: String(localized: "Triage my inbox & draft replies"),
                reason: nil,
                prompt: String(localized: "Take a look at my emails from the past 7 days, list every thread worth turning into a task (like drafting replies or follow-ups), and ask which ones I’d like you to create."),
                requiredPlugins: [.init(id: "google", name: String(localized: "Gmail"), brand: "gmail", installed: false)]
            ))
            list.append(OnboardingStarterTask(
                id: "starter:meetings",
                brandKey: "googlecalendar",
                title: String(localized: "Prep me for upcoming meetings"),
                reason: nil,
                prompt: String(localized: "Check my meetings from the past 7 days and upcoming schedule, list every meeting worth creating a prep or follow-up task for, and ask which ones I’d like you to create."),
                requiredPlugins: [.init(id: "google", name: String(localized: "Google Calendar"), brand: "googlecalendar", installed: false)]
            ))
        } else {
            let unlocked = pluginsModel.plugins.filter { !$0.locked }
            if let github = unlocked.first(where: { $0.id == "github" || $0.brand.lowercased() == "github" }) {
                list.append(OnboardingStarterTask(
                    id: "starter:github",
                    brandKey: "github",
                    title: String(localized: "Review my open PRs & issues"),
                    reason: nil,
                    prompt: String(localized: "Take a look at my GitHub pull requests and issues from the past 7 days, list every item worth turning into a task, and ask which ones I’d like you to create."),
                    requiredPlugins: [.init(id: github.id, name: github.name, brand: "github", installed: github.installed)]
                ))
            }
            if let other = Self.fallbackPluginOrder
                .compactMap({ id in unlocked.first(where: { $0.id == id && $0.id != "github" }) })
                .first ?? unlocked.first(where: { $0.id != "github" }) {
                list.append(OnboardingStarterTask(
                    id: "starter:custom:\(other.id)",
                    brandKey: other.brand,
                    title: String(localized: "Catch me up on \(other.name)"),
                    reason: nil,
                    prompt: String(localized: "Take a look at my activity in \(other.name) from the past 7 days, list every item worth turning into a task, and ask which ones I’d like you to create."),
                    requiredPlugins: [.init(id: other.id, name: other.name, brand: other.brand, installed: other.installed)]
                ))
            }
        }

        list.append(OnboardingStarterTask(
            id: "starter:news",
            brandKey: "comma",
            title: String(localized: "Brief me on today’s top tech news"),
            reason: nil,
            prompt: String(localized: "Brief me on today’s most important tech and AI news, then ask if I’d like you to create a recurring daily briefing task tailored to the topics I care about."),
            requiredPlugins: []
        ))
        return list
    }

    var otherBrandKeys: [String] {
        let excluded = Set(tasks.flatMap { $0.requiredPlugins.map(\.id) })
        let candidates = pluginsModel.plugins
            .filter { !excluded.contains($0.id) && !$0.locked }
            .map(\.brand)
        let picks = Array(candidates.prefix(3))
        if !picks.isEmpty { return picks }
        return ["github", "slack", "notion"]
    }

    static func isGoogle(_ plugin: PhonePlugin) -> Bool {
        let id = plugin.id.lowercased()
        let brand = plugin.brand.lowercased()
        return id == "google" || id == "google-workspace" || brand == "google" || brand == "google-workspace" || brand == "googleworkspace"
    }

    func follow() async {
        await pluginsModel.follow()
    }

    func notices() async {
        await pluginsModel.notices()
    }

    func followOnboardingTasks(locale: String) async {
        let topic: [String: Any] = [
            "topic": "onboardingTasks",
            "workspace": workspace.id,
            "locale": locale,
        ]
        for await value in store.core.subscribe(topic, read: { CoreJSON(value: $0) }) {
            guard !Task.isCancelled else { return }
            guard case .value(let next) = value,
                  let dict = next.value as? [String: Any] else { continue }
            remoteSource = dict["source"] as? String
            deviceName = dict["deviceName"] as? String
            if let rawTasks = dict["tasks"] as? [[String: Any]] {
                let parsed: [OnboardingStarterTask] = rawTasks.compactMap { item in
                    guard let id = item["id"] as? String,
                          let title = item["title"] as? String,
                          let prompt = item["prompt"] as? String else { return nil }
                    let brand = (item["brand"] as? String) ?? "comma"
                    let reason = item["reason"] as? String
                    let rawReqs = (item["requiredPlugins"] as? [[String: Any]]) ?? []
                    let reqs: [OnboardingStarterTask.RequiredPlugin] = rawReqs.compactMap { r in
                        guard let rid = r["id"] as? String, let rname = r["name"] as? String else { return nil }
                        return .init(
                            id: rid,
                            name: rname,
                            brand: (r["brand"] as? String) ?? rid,
                            installed: (r["installed"] as? Bool) ?? false
                        )
                    }
                    return OnboardingStarterTask(
                        id: id,
                        brandKey: brand,
                        title: title,
                        reason: reason,
                        prompt: prompt,
                        requiredPlugins: reqs
                    )
                }
                if !parsed.isEmpty { remoteTasks = parsed }
            }
        }
    }

    enum TapOutcome: Equatable {
        case startNow(String)
        case authorize(URL)
        case waiting
    }

    func tap(_ task: OnboardingStarterTask) async -> TapOutcome {
        guard let missing = unconnectedPlugin(for: task) else {
            pendingTask = nil
            return .startNow(task.prompt)
        }
        guard loaded, let plugin = plugin(for: missing.id) else { return .waiting }
        if plugin.installed {
            pendingTask = nil
            return .startNow(task.prompt)
        }
        pluginsModel.scope.error = nil
        pendingTask = task
        if let url = await pluginsModel.install(plugin, origin: "onboarding") {
            return .authorize(url)
        }
        if self.plugin(for: missing.id)?.installed == true {
            pendingTask = nil
            return .startNow(task.prompt)
        }
        return .waiting
    }

    func consumeReadyPendingPrompt() -> String? {
        guard let task = pendingTask, isConnected(task) else { return nil }
        pendingTask = nil
        return task.prompt
    }

    func cancelPending() async {
        guard let task = pendingTask,
              let req = unconnectedPlugin(for: task) ?? task.primaryRequiredPlugin,
              let plugin = plugin(for: req.id) else {
            pendingTask = nil
            return
        }
        pendingTask = nil
        await pluginsModel.cancel(plugin)
    }

    func checkAuthorization() async {
        guard pluginsModel.scope.current else { return }
        _ = try? await pluginsModel.scope.call("plugin.authorization.check", workspaceParameter: false)
    }

    func startRoutinesIfNeeded() async {
        let count = connectedPlugins.count
        guard count > 0, pluginsModel.scope.current else {
            lastConnectedCount = count
            return
        }
        let grew = count > lastConnectedCount
        lastConnectedCount = count
        if !routinesStarted {
            routinesStarted = true
            _ = try? await store.core.call("recommendations.start", [
                "workspace": workspace.id,
                "timezone": TimeZone.current.identifier,
            ])
            await store.routines.load(store: store)
        } else if grew {
            _ = try? await store.core.call("recommendations.refresh", [
                "workspace": workspace.id,
            ])
            await store.routines.load(store: store)
        }
    }
}

/// Task-first, chat-native onboarding rendered inside an empty Router conversation.
struct RouterOnboardingView: View {
    let store: CommaStore
    let workspace: Workspace
    let startTask: (String) -> Void
    let dismissKeyboard: () -> Void

    @State private var model: RouterOnboardingModel
    @State private var pluginsSheetOpen = false
    @State private var entered = false
    @State private var scanPulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    init(
        store: CommaStore,
        workspace: Workspace,
        startTask: @escaping (String) -> Void,
        dismissKeyboard: @escaping () -> Void
    ) {
        self.store = store
        self.workspace = workspace
        self.startTask = startTask
        self.dismissKeyboard = dismissKeyboard
        _model = State(initialValue: RouterOnboardingModel(store: store, workspace: workspace))
    }

    private var firstName: String? {
        if let first = store.memberName?.split(separator: " ").first { return String(first) }
        guard store.profileRead || store.profile != nil else { return nil }
        let email = store.memberEmail
        guard !email.isEmpty else { return nil }
        return String(email.split(separator: "@").first ?? Substring(email))
    }

    private var routerName: String {
        let name = store.router.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Comma" : name
    }

    private var installedPluginIDs: [String] {
        model.connectedPlugins.map(\.id)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                assistantThread

                if model.isScanningRecommendations {
                    HStack(spacing: 8) {
                        ProviderLogoStack(sources: model.connectedPlugins.prefix(4).map {
                            RecommendationSource(connectionID: $0.id, appID: $0.brand, appName: $0.name)
                        })
                        Text("Catching up on your week…")
                            .font(.footnote)
                            .foregroundStyle(CommaTheme.textTertiary)
                            .lineLimit(1)
                            .opacity(reduceMotion ? 1 : (scanPulse ? 0.5 : 1))
                            .onAppear {
                                guard !reduceMotion else { return }
                                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                                    scanPulse = true
                                }
                            }
                            .onDisappear { scanPulse = false }
                    }
                    .padding(.horizontal, 4)
                    .opacity(entered || reduceMotion ? 1 : 0)
                    .offset(y: entered || reduceMotion ? 0 : 6)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.32).delay(0.22), value: entered)
                }

                unifiedTaskCard
                    .frame(maxWidth: 560, alignment: .leading)
                    .opacity(entered || reduceMotion ? 1 : 0)
                    .offset(y: entered || reduceMotion ? 0 : 10)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.36).delay(showGreetingBubble ? 0.28 : 0.18), value: entered)
            }
            .padding(.horizontal, 16)
            .padding(.top, 20)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
        .contentShape(Rectangle())
        .onTapGesture(perform: dismissKeyboard)
        .task(id: workspace.id) { await model.follow() }
        .task(id: workspace.id) { await model.notices() }
        .task(id: "\(workspace.id):\(locale.identifier)") {
            await model.followOnboardingTasks(locale: locale.identifier)
        }
        .onChange(of: scenePhase) { _, next in
            if next == .active { Task { await model.checkAuthorization() } }
        }
        .onAppear {
            if !entered { entered = true }
        }
        .onChange(of: installedPluginIDs, initial: true) { _, _ in
            if model.hasConnectedApps {
                Task { await model.startRoutinesIfNeeded() }
            }
            if let prompt = model.consumeReadyPendingPrompt() {
                startTask(prompt)
            }
        }
        .sheet(isPresented: $pluginsSheetOpen, onDismiss: {
            Task {
                await model.checkAuthorization()
                await model.startRoutinesIfNeeded()
            }
        }) {
            NavigationStack {
                PhonePluginsView(model: PhonePluginsModel(store: store, workspace: workspace))
                    .sheetCloseButton { pluginsSheetOpen = false }
            }
            .commaSheet([.large])
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("routerOnboarding")
    }

    // MARK: - Assistant Bubbles

    private var assistantThread: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(routerName)
                .font(.footnote.weight(.medium))
                .foregroundStyle(CommaTheme.textTertiary)
                .padding(.leading, CommaTheme.avatarGutter + 12)

            HStack(alignment: .bottom, spacing: 0) {
                AgentAvatar(role: .router, size: 16)
                    .padding(.leading, 4)
                    .padding(.trailing, CommaTheme.avatarGutter - 20)
                    .padding(.bottom, 8)

                VStack(alignment: .leading, spacing: 4) {
                    if showGreetingBubble {
                        bubble(greetingText, tail: false)
                            .opacity(entered || reduceMotion ? 1 : 0)
                            .offset(y: entered || reduceMotion ? 0 : 8)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.32), value: entered)
                    }
                    bubble(valuePropText, tail: false)
                        .opacity(entered || reduceMotion ? 1 : 0)
                        .offset(y: entered || reduceMotion ? 0 : 8)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.32).delay(showGreetingBubble ? 0.12 : 0), value: entered)
                    bubble(promptText, tail: true)
                        .opacity(entered || reduceMotion ? 1 : 0)
                        .offset(y: entered || reduceMotion ? 0 : 8)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.32).delay(showGreetingBubble ? 0.24 : 0.12), value: entered)
                }
                .padding(.trailing, 20)
                .frame(maxWidth: 560, alignment: .leading)
            }
        }
    }

    private func bubble(_ text: String, tail: Bool) -> some View {
        ChatBubbleSurface(fill: CommaTheme.bubbleAssistant, tail: tail ? .leading : .none) {
            Text(text)
                .font(CommaTheme.messageFont)
                .foregroundStyle(CommaTheme.textPrimary)
                .padding(CommaTheme.bubblePadding)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var greetingText: String {
        if let firstName, !firstName.isEmpty {
            return String(localized: "Hi \(firstName), I’m \(routerName).")
        }
        return String(localized: "Hi, I’m \(routerName).")
    }

    private var showGreetingBubble: Bool {
        model.recommendedTasks.isEmpty && !model.isComputerDiscovered
    }

    private var valuePropText: String {
        if !model.recommendedTasks.isEmpty {
            return String(localized: "Looks like you’ve had a busy week — here are a few things I can help take off your plate:")
        }
        if model.isComputerDiscovered {
            if let device = model.deviceName, !device.isEmpty {
                return String(localized: "Nice to meet you — we can start with a few things from \(device) if you’d like.")
            }
            return String(localized: "Nice to meet you — here are a few things I can help you get a head start on.")
        }
        return String(localized: "I can take on tasks in the background and keep you ahead of your work.")
    }

    private var promptText: String {
        if !model.recommendedTasks.isEmpty {
            return String(localized: "Tap any below to start a task, or just tell me what you’d like help with.")
        }
        if model.isComputerDiscovered {
            return String(localized: "Pick one to try, and I’ll only ask to connect an app when we need it.")
        }
        return String(localized: "Pick a task to start with, or tell me what’s on your plate.")
    }

    // MARK: - Unified Task Card

    private var unifiedTaskCard: some View {
        let cardShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let recommended = model.recommendedTasks
        return VStack(alignment: .leading, spacing: 0) {
            if !recommended.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(recommended.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Rectangle()
                                .fill(CommaTheme.borderSecondary)
                                .frame(height: 1 / displayScale)
                                .padding(.leading, 58)
                                .padding(.trailing, 14)
                        }
                        recommendedTaskRow(item)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.tasks.enumerated()), id: \.element.id) { index, task in
                        let prevAuth = index > 0 && model.isAuthorizing(model.tasks[index - 1])
                        let currAuth = model.isAuthorizing(task)
                        if index > 0 && !prevAuth && !currAuth {
                            Rectangle()
                                .fill(CommaTheme.borderSecondary)
                                .frame(height: 1 / displayScale)
                                .padding(.leading, 58)
                                .padding(.trailing, 14)
                        }
                        starterTaskRow(task)
                    }
                }
            }

            Rectangle()
                .fill(CommaTheme.borderSecondary)
                .frame(height: 1 / displayScale)

            moreAppsFooterRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colorScheme == .dark ? CommaTheme.bgSecondary : CommaTheme.bgPrimary, in: cardShape)
        .clipShape(cardShape)
        .overlay(cardShape.strokeBorder(CommaTheme.borderPrimary, lineWidth: 1 / displayScale))
        .shadow(color: Color(red: 16 / 255, green: 24 / 255, blue: 40 / 255).opacity(0.06), radius: 8, y: 3)
    }

    private func recommendedTaskRow(_ item: RecommendedOnboardingTask) -> some View {
        let tile = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button {
            dismissKeyboard()
            startTask(item.prompt)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                ProviderLogo(source: item.source, size: 18)
                    .frame(width: 18, height: 18)
                    .frame(width: 32, height: 32)
                    .background(colorScheme == .dark ? CommaTheme.bgTertiary : CommaTheme.bgPrimary, in: tile)
                    .overlay(tile.strokeBorder(CommaTheme.borderPrimary, lineWidth: 1 / displayScale))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(CommaTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(item.platformName)
                        .font(.caption)
                        .foregroundStyle(CommaTheme.textTertiary)
                        .lineLimit(1)
                        .multilineTextAlignment(.leading)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                CentralIcon("central-chevron-right-small", size: 15, relativeTo: .footnote)
                    .foregroundStyle(CommaTheme.textQuaternary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(SurfaceRowButtonStyle())
        .accessibilityIdentifier("onboardingRecommended_\(item.id)")
    }

    private func starterTaskRow(_ task: OnboardingStarterTask) -> some View {
        let authorizing = model.isAuthorizing(task)
        let working = model.isWorking(task)
        let isPending = model.pendingTask?.id == task.id
        let connected = model.isConnected(task)
        let needsLoading = !task.requiredPlugins.isEmpty && !model.loaded

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                dismissKeyboard()
                Task {
                    switch await model.tap(task) {
                    case .startNow(let prompt):
                        startTask(prompt)
                    case .authorize(let url):
                        openURL(url)
                    case .waiting:
                        break
                    }
                }
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    taskMark(brand: task.brandKey, elevatedInDark: authorizing)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(CommaTheme.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if let reason = task.reason, !reason.isEmpty {
                            Text(reason)
                                .font(.footnote)
                                .foregroundStyle(CommaTheme.textTertiary)
                                .multilineTextAlignment(.leading)
                        }
                        if let meta = requirementMetadata(for: task, connected: connected) {
                            Text(meta)
                                .font(.caption)
                                .foregroundStyle(CommaTheme.textTertiary)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if working {
                        ProgressView()
                            .controlSize(.small)
                    } else if !authorizing {
                        trailingAffordance(for: task, connected: connected)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(minHeight: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(SurfaceRowButtonStyle())
            .disabled(needsLoading || authorizing || working)
            .opacity(needsLoading ? 0.65 : 1)
            .accessibilityIdentifier("onboardingTask_\(task.id)")

            if isPending, let error = model.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(CommaTheme.errorPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 58)
                    .padding(.trailing, 14)
                    .padding(.bottom, 10)
            } else if authorizing {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Finish authorizing in your browser…")
                        .font(.footnote)
                        .foregroundStyle(CommaTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button {
                            if let url = model.authorizationURL(for: task) {
                                openURL(url)
                            } else {
                                Task {
                                    if case .authorize(let url) = await model.tap(task) {
                                        openURL(url)
                                    }
                                }
                            }
                        } label: {
                            Text("Open again")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(CommaTheme.textPrimary)
                                .lineLimit(1)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .frame(minHeight: 34)
                                .background(colorScheme == .dark ? CommaTheme.bgQuaternary : CommaTheme.bgPrimary, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(CommaTheme.borderPrimary, lineWidth: 1 / displayScale)
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(TactileButtonStyle(scale: 0.98))

                        Button {
                            Task { await model.cancelPending() }
                        } label: {
                            Text("Cancel")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(CommaTheme.textSecondary)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .frame(minHeight: 34)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(TactileButtonStyle(scale: 0.98))
                        .disabled(model.busy)
                    }
                }
                .padding(.leading, 58)
                .padding(.trailing, 14)
                .padding(.bottom, 12)
            }
        }
        .background(authorizing ? (colorScheme == .dark ? CommaTheme.bgTertiary : CommaTheme.bgSecondary) : Color.clear)
    }

    private func requirementMetadata(for task: OnboardingStarterTask, connected: Bool) -> String? {
        guard let req = model.unconnectedPlugin(for: task) ?? task.primaryRequiredPlugin else {
            return nil
        }
        if connected {
            return req.name
        }
        return String(localized: "Requires \(req.name)")
    }

    @ViewBuilder
    private func trailingAffordance(for task: OnboardingStarterTask, connected: Bool) -> some View {
        if !task.requiredPlugins.isEmpty && !connected {
            Text("Connect")
                .font(.footnote.weight(.medium))
                .foregroundStyle(CommaTheme.textPrimary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(minHeight: 30)
                .background(colorScheme == .dark ? CommaTheme.bgTertiary : CommaTheme.bgSecondary, in: Capsule())
                .overlay(Capsule().strokeBorder(CommaTheme.borderPrimary, lineWidth: 1 / displayScale))
        } else {
            CentralIcon("central-chevron-right-small", size: 15, relativeTo: .footnote)
                .foregroundStyle(CommaTheme.textQuaternary)
        }
    }

    private func taskMark(brand: String, elevatedInDark: Bool = false) -> some View {
        let tile = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let darkFill = elevatedInDark ? CommaTheme.bgQuaternary : CommaTheme.bgTertiary
        return Group {
            if brand == "comma" {
                CommaMark(size: 16)
            } else if let image = ProviderArtwork.image(brand) {
                Image(uiImage: image).resizable().scaledToFit().foregroundStyle(CommaTheme.textPrimary)
            } else {
                CentralIcon("central-puzzle", size: 18).foregroundStyle(CommaTheme.sidebarIcon)
            }
        }
        .frame(width: 18, height: 18)
        .frame(width: 32, height: 32)
        .background(colorScheme == .dark ? darkFill : CommaTheme.bgPrimary, in: tile)
        .overlay(tile.strokeBorder(CommaTheme.borderPrimary, lineWidth: 1 / displayScale))
        .accessibilityHidden(true)
    }

    // MARK: - Integrated Card Footer

    private var moreAppsFooterRow: some View {
        Button {
            dismissKeyboard()
            pluginsSheetOpen = true
        } label: {
            HStack(spacing: 8) {
                ProviderLogoStack(sources: model.otherBrandKeys.map {
                    RecommendationSource(connectionID: $0, appID: $0, appName: $0)
                })
                Text(model.hasConnectedApps ? "Manage apps" : "Connect other apps")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(CommaTheme.textSecondary)
                Spacer(minLength: 4)
                CentralIcon("central-chevron-right-small", size: 15, relativeTo: .footnote)
                    .foregroundStyle(CommaTheme.textQuaternary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(SurfaceRowButtonStyle())
        .accessibilityIdentifier("onboardingMoreApps")
    }
}
