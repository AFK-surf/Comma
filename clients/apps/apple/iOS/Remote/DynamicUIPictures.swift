import SwiftUI
import WebKit
import MapKit
import Observation
import CommaCore

/// Legacy WebView runtime configuration retained exclusively for v1–v3 HTML/script widgets in `PhoneDynamicUIView`.
/// Declarative v4/v5 and CIR v1 (`version: 6, format: "cir/1"`) widgets render natively in SwiftUI via `CirCardView`
/// with zero hidden WebViews or screenshot queues.
@MainActor enum DynamicUIRuntime {
    static let world = WKContentWorld.world(name: "CommaDynamicUIHost")
    static let handler = "dynamicUI"

    /// A web view loading the fixed host page; nil in a build without the runtime's script.
    static func webView(handler: WKScriptMessageHandler, delegate: WKNavigationDelegate) -> WKWebView? {
        guard let url = Bundle.main.url(forResource: "dynamic-ui-host", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.add(handler, contentWorld: world, name: Self.handler)
        configuration.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false; view.backgroundColor = .clear; view.navigationDelegate = delegate
        view.loadHTMLString("<!doctype html><html><head><meta name='viewport' content='width=device-width, initial-scale=1'><meta http-equiv='Content-Security-Policy' content=\"default-src 'none'; script-src 'unsafe-inline' https:; worker-src blob:; style-src 'unsafe-inline' https:; img-src https: data:; font-src https:; frame-src blob:; connect-src 'none'; form-action 'none'; base-uri 'none'\"></head><body></body></html>", baseURL: nil)
        return view
    }

    /// What the legacy script runtime starts with: the widget, what it saved on this device, and the app's look, words and clock.
    static func start(payload: CoreJSON, saved: CoreJSON, seed: String, dark: Bool) -> [String: Any] {
        let saved = saved.object
        func decode(_ key: String) -> Any { saved?.text(key).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) } ?? NSNull() }
        var theme: [String: String] = ["scheme": dark ? "dark" : "light"]
        for (key, value) in NativeWebTokens.values(dark: dark) { theme[String(key.dropFirst("--comma-".count))] = value }
        theme["space"] = "\(GroupedSurface.margin)px"; theme["radius"] = "\(GroupedSurface.radius)px"
        let copy = ["recommended": String(localized: "Recommended"), "alternatives": String(localized: "Other options"), "high": String(localized: "High"), "low": String(localized: "Low"), "feelsLike": String(localized: "Feels like"), "humidity": String(localized: "Humidity"), "ongoing": String(localized: "Now"), "directions": String(localized: "Directions"), "range": String(localized: "Range"), "days": String(localized: "days"), "attribute": String(localized: "Attribute"), "option": String(localized: "Option"), "versus": "VS", "checklistProgress": String(localized: "{done} of {total} done"), "focus": String(localized: "Focus"), "rest": String(localized: "Break"), "paused": String(localized: "Paused"), "timeUp": String(localized: "Time’s up"), "timerCycle": String(localized: "Session {current} of {total}"), "arrivesBy": String(localized: "Arrives by {time}"), "orderHeadline": String(localized: "{status}, {arrival}"), "offline": String(localized: "Offline"), "upNext": String(localized: "Up next"), "partFailed": String(localized: "This part couldn’t be shown"), "diffRemoved": String(localized: "Removed"), "diffAdded": String(localized: "Added")]
        return ["payload": payload.value ?? NSNull(), "state": decode("state"), "cardState": decode("cards"), "seed": seed,
                "theme": theme, "tokens": [:], "icons": [:], "copy": copy, "mapSnapshots": true, "mapCredit": "\u{F8FF} Maps",
                "locale": Locale.preferredLanguages.first ?? "en", "timeZone": TimeZone.current.identifier]
    }

    /// A map card's base, drawn with MapKit, as a `data:` image for legacy map widgets.
    static func mapBase(_ json: NSDictionary, dark: Bool) async -> String? {
        let unit = MKMapSize.world.width / 256
        guard let rect = (json["rect"] as? [NSNumber])?.map({ $0.doubleValue * unit }), rect.count == 4, rect.allSatisfy(\.isFinite),
              let width = (json["width"] as? NSNumber)?.doubleValue, let height = (json["height"] as? NSNumber)?.doubleValue,
              (1...1200).contains(width), (1...1200).contains(height) else { return nil }
        let options = MKMapSnapshotter.Options()
        options.mapRect = MKMapRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
        options.size = CGSize(width: width, height: height)
        let configuration = MKStandardMapConfiguration(emphasisStyle: .muted)
        configuration.pointOfInterestFilter = .excludingAll
        options.preferredConfiguration = configuration
        options.traitCollection = UITraitCollection { traits in
            traits.userInterfaceStyle = dark ? .dark : .light
            traits.displayScale = 3
        }
        guard let shot = try? await MKMapSnapshotter(options: options).start(), let data = shot.image.jpegData(compressionQuality: 0.8) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }
}

/// Lightweight native CIR payload & state-revision coordinator for inline transcript cards.
/// Replaces the retired hidden `WKWebView` screenshot queue (`DynamicUIPainter`) with zero-WebView
/// native SwiftUI rendering via `CirCardView`, serialized 160ms debounced state persistence,
/// optimistic cache updates, and inline-to-sheet `request` proposal handoff.
@MainActor @Observable final class DynamicUIPictures {
    static let shared = DynamicUIPictures()

    struct Entry: Equatable, Sendable {
        let payload: CirPayload
        let savedState: CirState?
    }

    private struct PendingWrite {
        let version: Int
        let text: String
        let scope: WorkspaceSettingsScope
    }

    private struct StateSnapshot {
        let version: Int
        let state: CirState
        let text: String
    }

    private var revisions: [String: Int] = [:]
    private(set) var attempt = 0
    @ObservationIgnored private var cache: [String: Entry] = [:]
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var misses: [String: Int] = [:]
    @ObservationIgnored private var account: String?
    @ObservationIgnored private var pendingProposals: [String: String] = [:]
    @ObservationIgnored private var stateVersions: [String: Int] = [:]
    @ObservationIgnored private var latestSnapshots: [String: StateSnapshot] = [:]
    @ObservationIgnored private var pendingWrites: [String: PendingWrite] = [:]
    @ObservationIgnored private var debounceTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeFlushes: [String: Task<Error?, Never>] = [:]
    private static let maxEntries = 64
    private static let maxMisses = 2
    private static let saveDebounceMs = 160

    init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cache = [:]; self?.order = [] }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.misses.values.contains(where: { $0 != .max }) else { return }
                self.misses = self.misses.filter { $0.value == .max }
                self.attempt += 1
            }
        }
    }

    func revision(for stateKey: String) -> Int {
        revisions[stateKey] ?? 0
    }

    func cached(_ stateKey: String) -> Entry? {
        cache[stateKey]
    }

    func currentVersion(for stateKey: String) -> Int {
        stateVersions[stateKey] ?? 0
    }

    func latestState(for stateKey: String) -> CirState? {
        latestSnapshots[stateKey]?.state
    }

    func latestStateText(for stateKey: String) -> String? {
        latestSnapshots[stateKey]?.text
    }

    func hasPendingWrite(for stateKey: String) -> Bool {
        pendingWrites[stateKey] != nil
    }

    /// Invalidates cached state when the widget saves new state externally (e.g. from its sheet).
    func changed(_ stateKey: String) {
        cache[stateKey] = nil
        order.removeAll { $0 == stateKey }
        if pendingWrites[stateKey] == nil {
            latestSnapshots[stateKey] = nil
        }
        revisions[stateKey, default: 0] += 1
    }

    /// Stages a `request` proposal from an inline card so opening `PhoneDynamicUIView` shows the draft confirmation bar immediately.
    func stageProposal(_ text: String, for stateKey: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4000 else { return }
        pendingProposals[stateKey] = trimmed
    }

    func consumeProposal(for stateKey: String) -> String? {
        pendingProposals.removeValue(forKey: stateKey)
    }

    /// Optimistically updates the single in-memory snapshot and persists via serialized 160ms debounce per `stateKey`,
    /// preventing out-of-order writes and avoiding reload clobber during continuous typing/sliding.
    func scheduleSave(_ state: CirState, for stateKey: String, scope: WorkspaceSettingsScope) {
        let jsonObj = CirValue.object(state).toJSON()
        guard JSONSerialization.isValidJSONObject(jsonObj),
              let data = try? JSONSerialization.data(withJSONObject: jsonObj),
              data.count <= CirLimits.maxStateBytes,
              let text = String(data: data, encoding: .utf8) else { return }

        let nextVer = (stateVersions[stateKey] ?? 0) + 1
        stateVersions[stateKey] = nextVer
        latestSnapshots[stateKey] = StateSnapshot(version: nextVer, state: state, text: text)
        if let existing = cache[stateKey] {
            keep(Entry(payload: existing.payload, savedState: state), for: stateKey)
        }
        pendingWrites[stateKey] = PendingWrite(version: nextVer, text: text, scope: scope)

        debounceTasks[stateKey]?.cancel()
        debounceTasks[stateKey] = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.saveDebounceMs))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            _ = await self.flushPendingSave(for: stateKey)
        }
    }

    /// Synchronously allocates the next monotonic version, updates the single in-memory snapshot and cache,
    /// cancels any older debounced inline write, and enqueues `text` into the single per-`stateKey` write queue.
    @discardableResult
    func enqueueImmediateSave(_ text: String, for stateKey: String, scope: WorkspaceSettingsScope) -> Int {
        debounceTasks[stateKey]?.cancel()
        debounceTasks[stateKey] = nil

        let parsedState: CirState? = {
            guard let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                  let obj = CirValue.from(json: json).objectValue else { return nil }
            return obj
        }()

        let nextVer = (stateVersions[stateKey] ?? 0) + 1
        stateVersions[stateKey] = nextVer
        if let parsedState {
            latestSnapshots[stateKey] = StateSnapshot(version: nextVer, state: parsedState, text: text)
            if let existing = cache[stateKey] {
                keep(Entry(payload: existing.payload, savedState: parsedState), for: stateKey)
            }
        }
        pendingWrites[stateKey] = PendingWrite(version: nextVer, text: text, scope: scope)
        revisions[stateKey, default: 0] += 1
        return nextVer
    }

    /// Cancels any pending debounce timer for `stateKey` and flushes the latest queued state write to Core synchronously
    /// on the per-`stateKey` serialized writer queue. Preserves `pendingWrites[stateKey]` if Core save fails.
    @discardableResult
    func flushPendingSave(for stateKey: String) async -> Error? {
        debounceTasks[stateKey]?.cancel()
        debounceTasks[stateKey] = nil

        if let existingFlush = activeFlushes[stateKey] {
            let err = await existingFlush.value
            if pendingWrites[stateKey] == nil || err != nil {
                return err
            }
        }

        guard pendingWrites[stateKey] != nil else { return nil }

        let flushTask = Task<Error?, Never> { [weak self] in
            guard let self else { return nil }
            while let pending = self.pendingWrites[stateKey] {
                guard pending.scope.current else { return nil }
                do {
                    _ = try await pending.scope.call(
                        "dynamicUiState.save",
                        ["key": stateKey, "kind": "state", "text": pending.text],
                        workspaceParameter: false
                    )
                    if let cur = self.pendingWrites[stateKey], cur.version <= pending.version {
                        self.pendingWrites[stateKey] = nil
                    }
                } catch is CancellationError {
                    return nil
                } catch {
                    // Keep pendingWrites[stateKey] intact so subsequent flushes/reads do not lose the unsaved edit.
                    return error
                }
            }
            return nil
        }
        activeFlushes[stateKey] = flushTask
        let result = await flushTask.value
        if activeFlushes[stateKey] == flushTask {
            activeFlushes[stateKey] = nil
        }
        return result
    }

    /// Loads and decodes a CIR v1 or legacy declarative v4/v5 payload from Core without spawning any WebView.
    /// Returns `nil` for script-only v1–v3 widgets (which stay as summary cards and open in `PhoneDynamicUIView`),
    /// invalid payloads, or transient load failures.
    func load(_ ui: PhoneDynamicUI, stateKey: String, scope: WorkspaceSettingsScope) async -> Entry? {
        let user = scope.store.session?.user.id
        if account != user {
            account = user
            cache = [:]
            order = []
            misses = [:]
            pendingProposals = [:]
            stateVersions = [:]
            latestSnapshots = [:]
            pendingWrites = [:]
            for t in debounceTasks.values { t.cancel() }
            debounceTasks = [:]
            for t in activeFlushes.values { t.cancel() }
            activeFlushes = [:]
        }
        if let hit = cache[stateKey] { return hit }
        guard scope.current, misses[stateKey, default: 0] < Self.maxMisses else { return nil }

        let core = scope.store.core
        var feed = PhoneDynamicUIModel.feedParameters(ui, workspace: scope.workspace)
        feed["topic"] = "dynamicUi"
        let answer = await core.first(feed, read: { value -> CoreJSON? in
            let json = CoreJSON(value: value)
            return json.object?.string("status") == "loading" ? nil : json
        })
        guard !Task.isCancelled, scope.current else { return nil }
        guard let rawPayload = answer?.object?.object("ui") else {
            misses[stateKey, default: 0] += 1
            return nil
        }
        guard let cir = CirPayloadDecoder.decode(raw: rawPayload) else {
            misses[stateKey] = .max
            return nil
        }
        let versionBeforeRead = stateVersions[stateKey] ?? 0
        let saved = await core.first(["topic": "dynamicUiState", "key": stateKey], read: { CoreJSON(value: $0) })
        guard !Task.isCancelled, scope.current else { return nil }
        let savedState: CirState?
        if let snap = latestSnapshots[stateKey],
           snap.version > versionBeforeRead || pendingWrites[stateKey] != nil {
            savedState = snap.state
        } else {
            savedState = Self.decodeSavedState(saved)
        }
        let entry = Entry(payload: cir, savedState: savedState)
        misses[stateKey] = nil
        keep(entry, for: stateKey)
        return entry
    }

    static func decodeSavedState(_ saved: CoreJSON?) -> CirState? {
        guard let text = saved?.object?.text("state"),
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let obj = CirValue.from(json: json).objectValue else {
            return nil
        }
        return obj
    }

    private func keep(_ entry: Entry, for key: String) {
        cache[key] = entry
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > Self.maxEntries {
            let oldest = order.removeFirst()
            cache[oldest] = nil
        }
    }
}

/// The transcript's part in a card that grows from its summary: it waits while the reader scrolls, and holds their place
/// when the card is above it.
@MainActor final class TranscriptGrowth {
    static let space = "transcript"
    var before: (@MainActor (@MainActor () -> CGFloat) async -> Bool)?
}
extension EnvironmentValues {
    @Entry var transcriptGrowth: TranscriptGrowth?
}

/// Native SwiftUI inline CIR card in the chat transcript.
/// Renders `CIR v1` and legacy declarative `v4/v5` payloads directly in SwiftUI with zero hidden WebViews;
/// falls back to `DynamicUIChatCard` summary for script-only v1–v3 widgets or while loading.
struct DynamicUITranscriptCard: View {
    let ui: PhoneDynamicUI
    let store: CommaStore
    let workspace: Workspace
    let width: CGFloat
    /// Opens the full interactive widget in its sheet; nil disables expansion.
    let open: (() -> Void)?

    @State private var entry: DynamicUIPictures.Entry?
    @State private var loadedKey: String?
    @State private var pendingURL: URL?
    @State private var top = Top()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.transcriptGrowth) private var growth

    private final class Top { var y: CGFloat = 0 }

    private struct LoadKey: Hashable {
        let stateKey: String
        let revision: Int
        let attempt: Int
    }

    var body: some View {
        let pictures = DynamicUIPictures.shared
        let stateKey = PhoneDynamicUIModel.stateKey(ui, store: store, workspace: workspace)
        let loadKey = LoadKey(stateKey: stateKey, revision: pictures.revision(for: stateKey), attempt: pictures.attempt)
        let activeEntry = entry ?? pictures.cached(stateKey)

        Group {
            if let activeEntry {
                CirCardView(
                    payload: activeEntry.payload,
                    size: .chat,
                    savedState: activeEntry.savedState,
                    store: store,
                    containerWidth: min(width, 560),
                    callbacks: CirActionCallbacks(
                        onStateChange: { nextState in
                            let scope = WorkspaceSettingsScope(store: store, workspace: workspace)
                            pictures.scheduleSave(nextState, for: stateKey, scope: scope)
                        },
                        onRequest: { proposal in
                            pictures.stageProposal(proposal, for: stateKey)
                            open?()
                        },
                        onOpenUrl: { url in
                            pendingURL = url
                        },
                        onExpand: open
                    )
                )
                .frame(maxWidth: min(width, 560), alignment: .leading)
                .accessibilityIdentifier("message.dynamic-ui.\(ui.id)")
            } else {
                DynamicUIChatCard(ui: ui, disabled: open == nil || !ui.isSupported, open: { open?() })
                    .padding(.trailing, 42)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(TranscriptGrowth.space)).minY } action: { top.y = $0 }
        .task(id: loadKey) {
            guard ui.isSupported else { return }
            let scope = WorkspaceSettingsScope(store: store, workspace: workspace)
            let loaded = await pictures.load(ui, stateKey: stateKey, scope: scope)
            guard !Task.isCancelled else { return }
            if let loaded {
                let alreadyShown = loadedKey == stateKey && entry != nil
                let animated = alreadyShown ? false : (await growth?.before?({ top.y }) ?? true)
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion || !animated ? nil : CommaMotion.stateChange) {
                    entry = loaded
                    loadedKey = stateKey
                }
            } else if loadedKey == stateKey {
                entry = nil
            }
        }
        .confirmationDialog(
            "Open this link?",
            isPresented: Binding(get: { pendingURL != nil }, set: { if !$0 { pendingURL = nil } }),
            titleVisibility: .visible
        ) {
            if let url = pendingURL {
                Button("Open link") {
                    UIApplication.shared.open(url)
                    pendingURL = nil
                }
            }
        } message: {
            Text(verbatim: pendingURL?.absoluteString ?? "")
        }
    }
}
