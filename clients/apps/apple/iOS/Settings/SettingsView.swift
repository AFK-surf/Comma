import SwiftUI
import UIKit
import CommaCore
@preconcurrency import ActivityKit

enum SettingsRoute: Hashable { case profile, workspace, apps, notifications, labels, devices, myDevices, deleteAccount, changeEmail, plugins, models, router, routines, usage, drive, requests, shares, voice, channels, routerKeys, compute, meetings, debug }

/// Settings follows the desktop groups. Comma holds desktop navigation entries without a phone tab.
/// Selecting this tab again returns to the top of the list.
struct SettingsView: View {
    let store: CommaStore
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.openURL) private var openURL
    @Environment(\.shellColumnsFolded) private var columnsFolded
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingSignOut = false
    @State private var archivedOpen = false
    /// The hidden backend switch: Version tapped seven times shows it, in TestFlight and development builds.
    @AppStorage("comma.backend-switch-shown") private var backendSwitchShown = false
    /// Debug feature flag for the personal cloud meeting bot, off by default.
    @AppStorage(DebugFeatureFlags.personalMeetingBotKey) private var personalMeetingBotEnabled = false
    @State private var versionTaps = 0
    @State private var choosingBackend = false
    @State private var perfShareFile: SharedPerfLog?

    private static let top = "settings-top"

    var body: some View {
        @Bindable var navigation = navigation
        GeometryReader { geometry in
            let split = columnsFolded != nil && !navigation.settingsPath.isEmpty
            let columns = ShellColumnLayout(size: geometry.size, folded: columnsFolded ?? false,
                                            division: geometry.shellFoldDivision)
            ZStack(alignment: .leading) {
                // The native push owns detail entry, back navigation, and nested pages.
                NavigationStack(path: $navigation.settingsPath) {
                    Group {
                        if columnsFolded == nil { settingsList.pageTitle("Settings") }
                        else { GroupedSurface.page.navigationTitle("Settings") }
                    }
                    .navigationDestination(for: SettingsRoute.self) { route in
                        destination(route)
                            .background(SettingsPopGesturePolicy(blocked: columnsFolded != nil))
                    }
                }
                .padding(.leading, columnsFolded != nil ? columns.leadingWidth + columns.gap : 0)
                .accessibilityHidden(columnsFolded != nil && !split)
                .accessibilityIdentifier("settingsDetailColumn")
                if columnsFolded != nil {
                    NavigationStack {
                        settingsList.pageTitle("Settings")
                    }
                        .background(GroupedSurface.page)
                        .frame(width: split ? columns.leadingWidth : columns.trailingWidth)
                        .offset(x: split ? 0 : columns.leadingWidth + columns.gap)
                        .animation(reduceMotion ? nil : CommaMotion.release, value: split)
                        .accessibilityIdentifier("settingsMasterColumn")
                }
            }
        }
        .sheet(isPresented: $archivedOpen) {
            ArchivedTasksView(store: store) { task in Task { await store.openTask(id: task.id, group: task.groupID) } }
                .environment(\.inSheet, true)
        }
        .sheet(item: $perfShareFile) { file in
            PerfLogShareSheet(url: file.url)
        }
        .task(whileShowing: .settings) { await store.loadProfile() }
        .onChange(of: navigation.reselect[.settings]) { _, _ in navigation.settingsPath = [] }
        // The app badge depends on whether message notifications are on.
        .onChange(of: store.taskNotifications?.intent) { _, _ in store.router.onVisibilityChanged?() }
    }

    private var settingsList: some View {
        ScrollViewReader { scroller in
            SettingsPage {
                VStack(spacing: 24) {
                    issues
                    SettingsSection {
                        link(.profile, id: "openProfile") { SettingsAccountRow(store: store) }
                    }
                }
                .id(Self.top)
                workspace
                comma
                preferences
                work
                system
                archived
                shared
                advanced
                if PerformanceRecord.isAvailable {
                    diagnostics
                }
                accounts
                signOut
                danger
            }
            .onChange(of: navigation.reselect[.settings]) { _, _ in
                withAnimation(CommaMotion.spatialMove) { scroller.scrollTo(Self.top, anchor: .top) }
            }
        }
    }

    /// A device that can't receive pushes, which the avatar's attention dot points to. Failures of Settings' own
    /// actions (switching workspace, signing out) are the app's toast.
    @ViewBuilder private var issues: some View {
        if let failure = store.pushRegistrationError {
            InlineError(message: String(localized: "Notifications can’t reach this iPhone") + "\n" + failure,
                        retry: {
                            store.dismissPushRegistrationError()
                            UIApplication.shared.registerForRemoteNotifications()
                        })
        }
    }

    /// A page to choose from when there is a choice to make, the name alone otherwise.
    @ViewBuilder private var workspace: some View {
        let name = Text(store.workspace?.name ?? String(localized: "Choose a workspace"))
        SettingsSection {
            if store.workspaces.count > 1 {
                link(.workspace, id: "chooseWorkspace") {
                    SettingsRow(Text("Workspace"), icon: "central-buildings", value: name) { SettingsChevron() }
                }
            } else if store.workspace != nil {
                SettingsRow(Text("Workspace"), icon: "central-buildings", value: name)
            }
        }
    }

    /// Before iOS 26 only: from iOS 26 these are pages of the tab bar's menu.
    @ViewBuilder private var comma: some View {
        if #unavailable(iOS 26.0) {
            SettingsSection(Text("Comma")) {
                if store.workspace != nil {
                    link(.apps, id: "openApps") {
                        SettingsRow(Text("Apps"), icon: "icon-square-grid") { SettingsChevron() }
                    }
                    link(.drive, id: "openDrive") {
                        SettingsRow(Text("Drive and System Files"), icon: "central-file-bend") { SettingsChevron() }
                    }
                    link(.plugins, id: "openPlugins") {
                        SettingsRow(Text("Plugins"), icon: "central-puzzle") { SettingsChevron() }
                    }
                }
            }
        }
    }

    private var preferences: some View {
        SettingsSection(Text("settings_group_preferences")) {
            if store.workspace != nil {
                link(.router, id: "openRouterSettings") {
                    SettingsRow(Text("Router settings"), icon: "central-sparkles-two") { SettingsChevron() }
                }
            }
            link(.notifications, id: "openNotificationSettings") {
                let attention = store.taskNotifications?.needsAttention == true
                SettingsRow(Text("Notifications"), icon: "icon-bell",
                            value: attention ? nil : store.taskNotifications.map { Text($0.intent ? "On" : "Off") }) {
                    if attention {
                        CentralIcon("central-exclamation-triangle", size: 20, relativeTo: .body)
                            .foregroundStyle(CommaTheme.errorPrimary)
                            // The glyph is decorative; VoiceOver reads what it means in its place.
                            .accessibilityRepresentation { Text("Needs attention") }
                    }
                    SettingsChevron()
                }
            }
            locationSharing
            // iOS keeps the per-app language on Comma's page in the Settings app.
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                SettingsRow(Text("Language"), icon: "icon-globe", value: Text(Self.language)) {
                    CentralIcon("central-arrow-up-right", size: 16, relativeTo: .body)
                        .foregroundStyle(CommaTheme.textQuaternary)
                }
            }
            .buttonStyle(SurfaceRowButtonStyle())
            .accessibilityHint("Opens Comma in the Settings app")
            .accessibilityIdentifier("openLanguageSettings")
            if store.workspace != nil {
                link(.usage, id: "openUsage") {
                    SettingsRow(Text("Usage"), icon: "icon-info") { SettingsChevron() }
                }
            }
        }
    }

    /// On: each message carries where this iPhone is, so the Agent can suggest things nearby without asking.
    @ViewBuilder private var locationSharing: some View {
        let sharing = store.locationSharing
        if let enabled = sharing.enabled {
            SettingsToggle(title: Text("Share location"), icon: "central-map-pin",
                           isOn: Binding(get: { enabled }, set: { on in Task { await sharing.set(on) } }))
                .accessibilityIdentifier("locationSharingToggle")
                .accessibilityHint("Sends this iPhone’s location with your messages so Comma can suggest things nearby.")
            // Refused now, or allowed once and turned off in iOS Settings since.
            if sharing.denied || (enabled && !DeviceLocation.allowed) {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: {
                    SettingsNote(icon: "central-map-pin") {
                        Text("Location is off for Comma. Allow it in Settings, then turn this on again.")
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var work: some View {
        SettingsSection(Text("settings_group_work")) {
            if store.workspace != nil {
                link(.routines, id: "openRoutinesSettings") {
                    SettingsRow(Text("Routines"), icon: "central-sparkles-two") { SettingsChevron() }
                }
                link(.channels, id: "openChannels") {
                    SettingsRow(Text("Channels"), icon: "central-chain-link-4") { SettingsChevron() }
                }
                // The cloud meeting bot is gated behind Settings › Advanced › Debug and is personal-workspace only.
                if personalMeetingBotEnabled, store.workspace?.offersPersonalMeetingBot == true {
                    link(.meetings, id: "openMeetings") {
                        SettingsRow(Text("Meetings"), icon: "central-calendar-days") { SettingsChevron() }
                    }
                }
                link(.labels, id: "openTaskLabels") {
                    SettingsRow(Text("Task labels"), icon: "icon-tag") { SettingsChevron() }
                }
                link(.models, id: "openModels") {
                    SettingsRow(Text("Models"), icon: "central-brain") { SettingsChevron() }
                }
            }
        }
    }

    private var system: some View {
        SettingsSection(Text("settings_group_system")) {
            if store.workspace != nil {
                link(.voice, id: "openVoiceSettings") {
                    SettingsRow(Text("Voice settings"), icon: "icon-info") { SettingsChevron() }
                }
            }
            SettingsRow(Text("Version"), icon: "icon-info", value: version.isEmpty ? nil : Text(version))
                .textSelection(.enabled)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard BackendEnvironment.switchAvailable, !backendSwitchShown else { return }
                    versionTaps += 1
                    if versionTaps >= 7 { backendSwitchShown = true }
                }
            if BackendEnvironment.switchAvailable, backendSwitchShown || store.configuration.storageSuffix != "" {
                backendSwitch
            }
        }
    }

    private var shared: some View {
        SettingsSection(Text("settings_group_shared")) {
            if store.workspace != nil {
                link(.shares, id: "openSharedTasks") {
                    SettingsRow(Text("Shared tasks"), icon: "central-chain-link-4") { SettingsChevron() }
                }
                link(.requests, id: "openTaskRequests") {
                    SettingsRow(Text("Task requests"), icon: "central-share-os") { SettingsChevron() }
                }
            }
        }
    }

    private var archived: some View {
        SettingsSection(Text("Archived")) {
            if store.workspace != nil {
                Button { archivedOpen = true } label: {
                    SettingsRow(Text("Archived tasks"), icon: "icon-archive") { SettingsChevron() }
                }
                .buttonStyle(SurfaceRowButtonStyle())
                .accessibilityIdentifier("openArchivedTasks")
            }
        }
    }

    private var advanced: some View {
        SettingsSection(Text("settings_group_advanced"), footer: Text("Open Comma on your Apple Watch and it connects to this iPhone by itself. After connecting, the watch can load tasks and send messages directly.")) {
            if store.workspace != nil {
                link(.routerKeys, id: "openRouterKeys") {
                    SettingsRow(Text("Router API keys"), icon: "icon-info") { SettingsChevron() }
                }
            }
            link(.myDevices, id: "openMyDevices") {
                SettingsRow(Text("My devices"), icon: "central-circle-dashed") { SettingsChevron() }
            }
            if store.workspace != nil {
                link(.compute, id: "openCompute") {
                    SettingsRow(Text("Compute resources"), icon: "icon-devices") { SettingsChevron() }
                }
            }
            link(.devices, id: "openSignedInDevices") {
                SettingsRow(Text("Signed-in devices"), icon: "icon-devices") { SettingsChevron() }
            }
            link(.debug, id: "openDebug") {
                SettingsRow(Text("Debug"), icon: "central-console-simple") { SettingsChevron() }
            }
        }
    }

    /// This device's local performance record (CPU, threads, power, thermal state, core activity). Never uploaded.
    private var diagnostics: some View {
        let perf = PerformanceRecord.shared
        return SettingsSection(
            Text("Diagnostics"),
            footer: Text("Every 5 s, writes CPU use, busiest threads, power, thermal state, and core activity to \(PerformanceRecord.storageLocationLabel) on this device (\(PerformanceRecord.formattedByteCount(perf.recordedBytes)) so far). Never uploaded.")
        ) {
            SettingsToggle(
                title: Text("Performance recording"),
                icon: "central-console-simple",
                isOn: Binding(get: { perf.isEnabled }, set: { perf.setEnabled($0) })
            )
            .accessibilityIdentifier("performanceRecordingToggle")
            if perf.recordedBytes > 0 {
                Button {
                    if let url = perf.exportFileURL() {
                        perfShareFile = SharedPerfLog(url: url)
                    }
                } label: {
                    SettingsRow(Text("Share recording"), icon: "central-share-os", role: .action)
                }
                .buttonStyle(SurfaceRowButtonStyle())
                .accessibilityIdentifier("sharePerformanceRecording")
            }
        }
    }

    /// The other accounts signed in on this iPhone (switch to one, or sign it out), and adding another.
    private var accounts: some View {
        SettingsSection(Text("Other accounts")) {
            ForEach(store.otherAccounts) { account in
                Menu {
                    Button("Switch to this account") { run { await store.switchAccount(to: account.id) } }
                    Button("Sign out of this account", role: .destructive) { run { await store.signOutAccount(account.id) } }
                } label: {
                    SettingsRow(Text(verbatim: account.email), icon: "central-people-circle", value: Text("Switch")) { SettingsChevron() }
                }
                .buttonStyle(SurfaceRowButtonStyle())
                .disabled(store.loading)
                .accessibilityIdentifier("otherAccount")
            }
            Button { run { await store.addAccount() } } label: {
                SettingsRow(Text("Add account"), icon: "central-plus-small")
            }
            .buttonStyle(SurfaceRowButtonStyle())
            .disabled(store.loading)
            .accessibilityIdentifier("addAccount")
        }
    }

    /// An account action, its failure said as the app's other Settings failures are.
    private func run(_ action: @escaping () async -> SignInProblem?) {
        Task { if let problem = await action() { store.error = problem.message } }
    }

    private var signOut: some View {
        SettingsSection {
            Button { confirmingSignOut = true } label: {
                SettingsRow(Text("Sign out"), icon: "central-arrow-box-left", role: .destructive)
            }
            .buttonStyle(SurfaceRowButtonStyle())
            .disabled(store.loading)
            .accessibilityIdentifier("signOut")
            .confirmationDialog("Sign out of Comma?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                Button("Sign out", role: .destructive) { Task { await store.logout() } }
            } message: {
                Text("Signing out a device also signs out the Apple Watch connected through it.")
            }
        }
    }

    /// Kept apart, last: what cannot be undone.
    private var danger: some View {
        SettingsSection(Text("Danger zone")) {
            link(.deleteAccount, id: "openAccountDeletion") {
                SettingsRow(Text("Delete account"), icon: "central-trash-can", role: .destructive) { SettingsChevron() }
            }
        }
    }

    private func link<Label: View>(_ route: SettingsRoute, id: String, @ViewBuilder label: () -> Label) -> some View {
        let selected = columnsFolded != nil && navigation.settingsPath.first == route
        return Button { navigation.settingsPath = [route] } label: {
            label().background(selected ? GroupedSurface.ink : .clear)
        }
            .buttonStyle(SurfaceRowButtonStyle())
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(id)
    }

    @ViewBuilder private func destination(_ route: SettingsRoute) -> some View {
        switch route {
        case .profile: ProfileView(store: store)
        case .workspace: WorkspacePickerView(store: store)
        case .notifications: NotificationSettingsView(store: store)
        case .labels: TaskLabelsView(store: store)
        case .devices: SessionsView(store: store)
        case .myDevices: CommaDevicesView(store: store)
        case .deleteAccount: AccountDeletionView(store: store)
        case .changeEmail: EmailChangeView(store: store)
        case .routines:
            if let workspace = store.workspace {
                PhoneRoutinesSettingsView(model: PhoneRoutinesSettingsModel(store: store, workspace: workspace))
                    .id("routines-\(store.boundaryToken)-\(workspace.id)")
            }
        case .usage:
            if let workspace = store.workspace {
                PhoneUsageView(model: PhoneUsageModel(store: store, workspace: workspace))
                    .id("usage-\(store.boundaryToken)-\(workspace.id)")
            }
        case .apps:
            if let workspace = store.workspace {
                MiniAppsView(store: store, workspace: workspace)
                    .id("apps-\(store.boundaryToken)-\(workspace.id)")
            }
        case .drive:
            if let workspace = store.workspace {
                PhoneDriveView(model: PhoneDriveModel(store: store, workspace: workspace))
                    .id("drive-\(store.boundaryToken)-\(workspace.id)")
            }
        case .requests:
            if let workspace = store.workspace {
                PhoneTaskRequestsView(model: PhoneTaskRequestsModel(store: store, workspace: workspace))
                    .id("requests-\(store.boundaryToken)-\(workspace.id)")
            }
        case .shares:
            if let workspace = store.workspace {
                PhoneSharedTasksView(feed: WorkspaceTopic(store: store, workspace: workspace, topic: "taskShares", parameters: ["workspace": workspace.id], workspaceField: true))
                    .id("shares-\(store.boundaryToken)-\(workspace.id)")
            }
        case .voice:
            if let workspace = store.workspace {
                PhoneVoiceSettingsView(model: PhoneVoiceModel(store: store, workspace: workspace))
                    .id("voice-\(store.boundaryToken)-\(workspace.id)")
            }
        case .channels:
            if let workspace = store.workspace {
                PhoneChannelsView(store: store, workspace: workspace)
                    .id("channels-\(store.boundaryToken)-\(workspace.id)")
            }
        case .compute:
            if let workspace = store.workspace {
                PhoneComputeView(feed: WorkspaceTopic(store: store, workspace: workspace, topic: "compute", parameters: ["prefer": workspace.id], workspaceField: true))
                    .id("compute-\(store.boundaryToken)-\(workspace.id)")
            }
        case .routerKeys:
            if let workspace = store.workspace {
                PhoneAPIKeysView(model: PhoneAPIKeysModel(store: store, workspace: workspace, voice: false))
                    .id("routerKeys-\(store.boundaryToken)-\(workspace.id)")
            }
        case .plugins:
            if let workspace = store.workspace {
                PhonePluginsView(model: PhonePluginsModel(store: store, workspace: workspace))
                    .id("plugins-\(store.boundaryToken)-\(workspace.id)")
            }
        case .models:
            if let workspace = store.workspace {
                PhoneModelsView(model: PhoneModelsModel(store: store, workspace: workspace))
                    .id("models-\(store.boundaryToken)-\(workspace.id)")
            }
        case .router:
            if let workspace = store.workspace {
                PhoneRouterSettingsView(model: PhoneRouterSettingsModel(store: store, workspace: workspace))
                    .id("router-\(store.boundaryToken)-\(workspace.id)")
            }
        case .meetings:
            if let workspace = store.workspace {
                PhoneMeetingsSettingsView(model: PhonePersonalMeetingsModel(store: store, workspace: workspace))
                    .id("meetings-\(store.boundaryToken)-\(workspace.id)")
            }
        case .debug:
            PhoneDebugSettingsView(store: store)
        }
    }

    /// The version, and the backend when it is not production, so a tester sees which one the app uses.
    private var version: String {
        guard let environment = store.configuration.environment, environment != .production else { return Self.version }
        return Self.version + " · " + environment.name
    }

    /// Moving to the other backend takes effect on the next launch, so the app closes once the choice is kept.
    private var backendSwitch: some View {
        let current = store.configuration.environment
        return Button { choosingBackend = true } label: {
            SettingsRow(Text("Server"), icon: "icon-globe", value: Text(current?.name ?? store.configuration.baseURL.host ?? ""))
        }
        .buttonStyle(SurfaceRowButtonStyle())
        .disabled(store.loading)
        .accessibilityIdentifier("chooseBackend")
        .confirmationDialog("Switch server?", isPresented: $choosingBackend, titleVisibility: .visible) {
            ForEach(BackendEnvironment.allCases.filter { $0 != current }, id: \.self) { environment in
                Button("Use \(environment.name)") { Task { await switchBackend(to: environment) } }
            }
        } message: {
            Text("Comma closes now. Open it again to use the other server. Each server keeps its own sign-in.")
        }
    }

    private func switchBackend(to environment: BackendEnvironment) async {
        await store.chooseBackend(environment)
        PhonePairingBridge.shared.backendChanged(to: environment)
        // The current backend's activities would keep updating from it: end them before the app closes.
        for activity in Activity<TaskActivityAttributes>.activities { await activity.end(nil, dismissalPolicy: .immediate) }
        for activity in Activity<LiveStatusAttributes>.activities { await activity.end(nil, dismissalPolicy: .immediate) }
        exit(0)
    }

    /// The app's version and build, as iOS shows them: "1.0 (5)".
    private static var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        guard let build = info?["CFBundleVersion"] as? String, !build.isEmpty else { return version }
        return "\(version) (\(build))"
    }

    /// The language Comma is showing, named in that language.
    private static var language: String {
        let code = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale(identifier: code).localizedString(forIdentifier: code) ?? code
    }
}

private struct SharedPerfLog: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct PerfLogShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

enum DebugFeatureFlags {
    static let personalMeetingBotKey = "comma.debug.personal-meeting-bot"
    /// Quick Control Computer (`quickControlComputerEnabled` on the desktop): the call's computer screen, typed
    /// commands and the shortcut. Read by `CallController`.
    static let quickControlComputerKey = "comma.debug.quick-control-computer"
}

/// Settings › Advanced › Debug: device-local feature flags, matching desktop Settings › Debug. Off by default.
struct PhoneDebugSettingsView: View {
    let store: CommaStore
    @AppStorage(DebugFeatureFlags.personalMeetingBotKey) private var personalMeetingBotEnabled = false
    @AppStorage(DebugFeatureFlags.quickControlComputerKey) private var quickControlComputerEnabled = false

    var body: some View {
        SettingsPage {
            SettingsSection(
                Text("Cloud meeting bot"),
                footer: Text("Shows personal cloud meeting bot settings and the active bot bar on Home. Off by default.")
            ) {
                SettingsToggle(title: Text("Enable cloud meeting bot"), isOn: $personalMeetingBotEnabled)
                    .accessibilityIdentifier("debugPersonalMeetingBotToggle")
            }
            SettingsSection(
                Text("Quick Control Computer"),
                footer: Text("Shows your computer’s screen during a call, takes typed requests for it, and adds Quick Control Computer to the Call button and Shortcuts. Off by default.")
            ) {
                SettingsToggle(title: Text("Enable Quick Control Computer"), isOn: $quickControlComputerEnabled)
                    .accessibilityIdentifier("debugQuickControlComputerToggle")
            }
        }
        .pageTitle("Debug")
        .onChange(of: personalMeetingBotEnabled) { _, nextEnabled in
            guard let workspace = store.workspace, workspace.offersPersonalMeetingBot else { return }
            let groupID = workspace.groupID
            Task {
                _ = try? await store.core.call(
                    "personalMeetings.updateSettings",
                    ["groupId": groupID, "enabled": nextEnabled]
                )
            }
        }
    }
}
