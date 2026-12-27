import SwiftUI
import WebKit
import MapKit
import Observation
import CommaCore

/// The page, theme and words a generated UI runs with, in its sheet and when it is drawn for the transcript.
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

    /// What the runtime starts with: the widget, what it saved on this device, and the app's look, words and clock.
    static func start(payload: CoreJSON, saved: CoreJSON, seed: String, dark: Bool, picture: Bool = false) -> [String: Any] {
        let saved = saved.object
        func decode(_ key: String) -> Any { saved?.text(key).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) } ?? NSNull() }
        var theme: [String: String] = ["scheme": dark ? "dark" : "light"]
        for (key, value) in NativeWebTokens.values(dark: dark) { theme[String(key.dropFirst("--comma-".count))] = value }
        theme["space"] = "\(GroupedSurface.margin)px"; theme["radius"] = "\(GroupedSurface.radius)px"
        let copy = ["recommended": String(localized: "Recommended"), "alternatives": String(localized: "Other options"), "high": String(localized: "High"), "low": String(localized: "Low"), "feelsLike": String(localized: "Feels like"), "humidity": String(localized: "Humidity"), "ongoing": String(localized: "Now"), "directions": String(localized: "Directions"), "range": String(localized: "Range"), "days": String(localized: "days"), "attribute": String(localized: "Attribute"), "option": String(localized: "Option"), "versus": "VS", "checklistProgress": String(localized: "{done} of {total} done"), "focus": String(localized: "Focus"), "rest": String(localized: "Break"), "paused": String(localized: "Paused"), "timeUp": String(localized: "Time’s up"), "timerCycle": String(localized: "Session {current} of {total}"), "arrivesBy": String(localized: "Arrives by {time}"), "orderHeadline": String(localized: "{status}, {arrival}"), "offline": String(localized: "Offline"), "upNext": String(localized: "Up next"), "partFailed": String(localized: "This part couldn’t be shown"), "diffRemoved": String(localized: "Removed"), "diffAdded": String(localized: "Added")]
        return ["payload": payload.value ?? NSNull(), "state": decode("state"), "cardState": decode("cards"), "seed": seed,
                "theme": theme, "tokens": [:], "icons": [:], "copy": copy, "mapSnapshots": true, "picture": picture, "mapCredit": "\u{F8FF} Maps",
                "locale": Locale.preferredLanguages.first ?? "en", "timeZone": TimeZone.current.identifier]
    }

    /// A map card's base, drawn with MapKit, as a `data:` image: the card names the area in Web Mercator pixels at zoom 0,
    /// the same projection as `MKMapRect` at a larger scale, so the pins the card draws on top line up.
    static func mapBase(_ json: NSDictionary, dark: Bool) async -> String? {
        let unit = MKMapSize.world.width / 256
        guard let rect = (json["rect"] as? [NSNumber])?.map({ $0.doubleValue * unit }), rect.count == 4, rect.allSatisfy(\.isFinite),
              let width = (json["width"] as? NSNumber)?.doubleValue, let height = (json["height"] as? NSNumber)?.doubleValue,
              (1...1200).contains(width), (1...1200).contains(height) else { return nil }
        let options = MKMapSnapshotter.Options()
        options.mapRect = MKMapRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
        options.size = CGSize(width: width, height: height)
        // A quiet base without places of its own, so the card's pins and route stand out.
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

/// Pictures of declarative generated UI for the transcript. One hidden runtime draws them, one at a time, so a chat
/// full of cards holds images and no web views. A widget with a script of its own is not drawn: a picture of a running
/// program would show a stale moment of it, so it keeps its summary and runs in its sheet.
@MainActor @Observable final class DynamicUIPictures {
    static let shared = DynamicUIPictures()
    /// Points shown in the transcript at most; a longer card is cut there and read whole in its sheet.
    static let maxHeight: CGFloat = 1200

    struct Key: Hashable {
        let state: String
        let width: Int
        let dark: Bool
        /// Counts the saves of the widget's own state, which the picture shows.
        let revision: Int
    }
    final class Picture: Sendable {
        let image: UIImage
        let size: CGSize
        let cut: Bool
        init(image: UIImage, size: CGSize, cut: Bool) { self.image = image; self.size = size; self.cut = cut }
    }

    private var revisions: [String: Int] = [:]
    /// Grows when what failed is worth another try.
    private(set) var attempt = 0
    @ObservationIgnored private var kept: [Key: Picture] = [:]
    @ObservationIgnored private var order: [Key] = []
    /// Each drawn card's size outlives its picture, so a row that comes back keeps its height while it is drawn again.
    @ObservationIgnored private var sizes: [Key: CGSize] = [:]
    /// Drawn cards their rows have grown to. A row grows when the transcript lets it, not at whatever renders it next.
    @ObservationIgnored private var placed: Set<Key> = []
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var drawing = false
    @ObservationIgnored private let painter = DynamicUIPainter()
    /// How often a card gave no picture since the app came to the front; the most there is for one that never will.
    @ObservationIgnored private var misses: [Key: Int] = [:]
    @ObservationIgnored private var account: String?
    private static let maxMisses = 2
    /// Decoded pixels kept for rows that come back; a row on screen holds its own picture.
    private static let maxBytes = 64 << 20

    init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.kept = [:]; self?.order = [] }
        }
        // What failed may have been the network: back in front, it is tried again.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.misses.values.contains(where: { $0 != .max }) else { return }
                self.misses = self.misses.filter { $0.value == .max }
                self.attempt += 1
            }
        }
    }

    func key(state: String, width: CGFloat, dark: Bool) -> Key {
        Key(state: state, width: Int(width.rounded(.down)), dark: dark, revision: revisions[state] ?? 0)
    }
    func kept(_ key: Key) -> Picture? { kept[key] }
    func size(_ key: Key) -> CGSize? { sizes[key] }
    func isPlaced(_ key: Key) -> Bool { placed.contains(key) }
    func place(_ key: Key) { placed.insert(key) }
    /// The widget saved new state: its next picture shows it, and has the last one's room until then.
    func changed(_ state: String) {
        let old = revisions[state] ?? 0
        for key in sizes.keys where key.state == state && key.revision == old {
            let next = Key(state: state, width: key.width, dark: key.dark, revision: old + 1)
            sizes[next] = sizes[key]
            if placed.contains(key) { placed.insert(next) }
        }
        revisions[state] = old + 1
    }

    /// The widget's picture; nil when it has none to show (a script, a version this app cannot draw, a failed read).
    func draw(_ ui: PhoneDynamicUI, key: Key, scope: WorkspaceSettingsScope) async -> Picture? {
        // The pictures of the account before this one are let go.
        let user = scope.store.session?.user.id
        if account != user { account = user; kept = [:]; order = [] }
        if let picture = kept[key] { return picture }
        guard key.width > 0, scope.current, misses[key, default: 0] < Self.maxMisses else { return nil }
        let core = scope.store.core
        var feed = PhoneDynamicUIModel.feedParameters(ui, workspace: scope.workspace); feed["topic"] = "dynamicUi"
        // A widget still loading has no answer yet.
        let answer = await core.first(feed, read: { value -> CoreJSON? in
            let json = CoreJSON(value: value)
            return json.object?.string("status") == "loading" ? nil : json
        })
        guard !Task.isCancelled else { return nil }
        guard let payload = answer?.object?.object("ui") else { return missed(key) }
        guard payload.object("view")?.string("type") != nil else { misses[key] = .max; return nil }
        let saved = await core.first(["topic": "dynamicUiState", "key": key.state], read: { CoreJSON(value: $0) })
        await foreground()
        await turn()
        defer { next() }
        if let picture = kept[key] { return picture }
        guard !Task.isCancelled, scope.current else { return nil }
        let start = DynamicUIRuntime.start(payload: CoreJSON(value: payload), saved: saved ?? CoreJSON(value: nil), seed: ui.id, dark: key.dark, picture: true)
        let picture = try? await painter.draw(start, width: CGFloat(key.width), dark: key.dark)
        guard scope.current else { return nil }
        guard let picture else { return missed(key) }
        misses[key] = nil
        keep(picture, key)
        return picture
    }

    /// The card shows its summary again, at the summary's height.
    private func missed(_ key: Key) -> Picture? {
        misses[key, default: 0] += 1
        sizes[key] = nil; placed.remove(key)
        return nil
    }

    /// A card asked for while the app is away is drawn once it is back.
    private func foreground() async {
        guard UIApplication.shared.applicationState != .active else { return }
        for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) { return }
    }

    private func keep(_ picture: Picture, _ key: Key) {
        kept[key] = picture; sizes[key] = picture.size
        order.removeAll { $0 == key }; order.append(key)
        var bytes = order.reduce(0) { $0 + cost($1) }
        while bytes > Self.maxBytes, order.count > 1 { let old = order.removeFirst(); bytes -= cost(old); kept[old] = nil }
    }
    private func cost(_ key: Key) -> Int {
        guard let image = kept[key]?.image else { return 0 }
        return Int(image.size.width * image.scale * image.size.height * image.scale) * 4
    }

    /// One drawing at a time. The last to ask goes first: rows mount from the top, and the reader is at the bottom.
    private func turn() async {
        guard drawing else { drawing = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    private func next() {
        if let last = waiting.popLast() { last.resume() } else { drawing = false; painter.rest() }
    }
}

/// The hidden runtime behind `DynamicUIPictures`: a web view under the app's own root view, which covers it. Nothing the
/// widget says while it is drawn has an effect: only its height, the map bases it asks for, and that it settled or failed are read.
@MainActor private final class DynamicUIPainter: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private enum Failure: Error { case noWindow, missing, stopped, timeout }
    private var web: WKWebView?
    private var loaded = false
    private var height: CGFloat = 0
    private var dark = false
    private var maps = 0
    /// Counts the drawings: a map base that comes late is not the next card's.
    private var drawing = 0
    private var waiting: CheckedContinuation<Void, Error>?
    /// What came while nothing waited for it yet.
    private var arrived: Result<Void, Error>?
    private var resting: Task<Void, Never>?

    func draw(_ start: [String: Any], width: CGFloat, dark: Bool) async throws -> DynamicUIPictures.Picture {
        resting?.cancel()
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.compactMap(\.keyWindow).first
        guard let window else { throw Failure.noWindow }
        let web = try await page(in: window)
        web.overrideUserInterfaceStyle = dark ? .dark : .light
        web.frame = CGRect(x: 0, y: 0, width: width, height: DynamicUIPictures.maxHeight)
        height = 0; maps = 0; drawing += 1; self.dark = dark
        do {
            arrived = nil
            _ = try await web.callAsyncJavaScript("globalThis.host?.stop(); globalThis.host = commaDynamicUIIOS.install(); host.start(init).catch(() => {}); return null;",
                                                  arguments: ["init": start], in: nil, contentWorld: DynamicUIRuntime.world)
            try await signal(seconds: 12)
            guard height > 0 else { throw Failure.stopped }
            let size = CGSize(width: width, height: min(height, DynamicUIPictures.maxHeight))
            web.frame.size = size
            // Two frames: the runtime lays the card out at this size, then it is painted.
            _ = try await web.callAsyncJavaScript("await new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))); return null;",
                                                  arguments: [:], in: nil, contentWorld: DynamicUIRuntime.world)
            let snapshot = WKSnapshotConfiguration()
            snapshot.rect = CGRect(origin: .zero, size: size)
            snapshot.afterScreenUpdates = true
            let image = try await web.takeSnapshot(configuration: snapshot)
            _ = try? await web.callAsyncJavaScript("globalThis.host?.stop(); return null;", arguments: [:], in: nil, contentWorld: DynamicUIRuntime.world)
            return .init(image: image, size: size, cut: height > size.height)
        } catch {
            discard()
            throw error
        }
    }

    /// Lets the web view go once no card has needed it for a while.
    func rest() {
        resting?.cancel()
        resting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { self?.discard() }
        }
    }

    private func page(in window: UIWindow) async throws -> WKWebView {
        if let web, loaded {
            if web.window !== window { window.insertSubview(web, at: 0) }
            return web
        }
        discard()
        guard let made = DynamicUIRuntime.webView(handler: self, delegate: self) else { throw Failure.missing }
        made.isUserInteractionEnabled = false
        made.accessibilityElementsHidden = true
        made.scrollView.contentInsetAdjustmentBehavior = .never
        // Under the status bar, the scroll view would blur the card's top into the picture.
        if #available(iOS 26, *) { made.scrollView.topEdgeEffect.isHidden = true; made.scrollView.bottomEdgeEffect.isHidden = true }
        web = made
        arrived = nil
        window.insertSubview(made, at: 0)
        do { try await signal(seconds: 8) } catch { discard(); throw error }
        loaded = true
        return made
    }

    private func discard() {
        web?.configuration.userContentController.removeScriptMessageHandler(forName: DynamicUIRuntime.handler, contentWorld: DynamicUIRuntime.world)
        web?.navigationDelegate = nil
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil; loaded = false
        settle(.failure(Failure.stopped))
    }

    /// Waits for the page or the runtime to say it is there.
    private func signal(seconds: Int) async throws {
        if let arrived { self.arrived = nil; return try arrived.get() }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.settle(.failure(Failure.timeout)) }
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { waiting = $0 }
    }
    private func settle(_ result: Result<Void, Error>) {
        if let waiting { self.waiting = nil; waiting.resume(with: result) } else { arrived = result }
    }

    private func base(_ json: NSDictionary) {
        guard maps < 8, let id = json.string("id"), id.count <= 16 else { return }
        maps += 1
        Task { [weak self, dark, drawing] in
            guard let src = await DynamicUIRuntime.mapBase(json, dark: dark), self?.drawing == drawing else { return }
            _ = try? await self?.web?.callAsyncJavaScript("globalThis.host?.mapSnapshot(id, src); return null;", arguments: ["id": id, "src": src], in: nil, contentWorld: DynamicUIRuntime.world)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { if webView === web, !loaded { settle(.success(())) } }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { if webView === web { discard() } }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if !loaded, action.targetFrame?.isMainFrame == true, action.request.url?.absoluteString == "about:blank" { return .allow }
        if action.targetFrame?.isMainFrame == false, action.request.url?.scheme == "blob" { return .allow }
        return .cancel
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let wire = message.body as? String, wire.utf8.count <= 40_000, let data = wire.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary else { return }
        switch json.string("type") {
        case "height": height = CGFloat((json["value"] as? NSNumber)?.doubleValue ?? 0)
        case "settled": settle(.success(()))
        case "map-snapshot": base(json)
        case "error": settle(.failure(Failure.stopped))
        default: break
        }
    }
}

/// The transcript's part in a card that grows from its summary: it waits while the reader scrolls, and holds their place
/// when the card is above it.
@MainActor final class TranscriptGrowth {
    /// The scroll view's own coordinates, where its content's top inset is measured from.
    static let space = "transcript"
    /// Asks where the card's top is in [space] once the reader has stopped scrolling; false when the change is not to be animated.
    var before: (@MainActor (@MainActor () -> CGFloat) async -> Bool)?
}
extension EnvironmentValues {
    @Entry var transcriptGrowth: TranscriptGrowth?
}

/// A generated UI in the transcript: the card itself, drawn, once it is; its summary until then or when it has no
/// picture. Either opens the live widget in its sheet.
struct DynamicUITranscriptCard: View {
    let ui: PhoneDynamicUI
    let store: CommaStore
    let workspace: Workspace
    let width: CGFloat
    /// What a press does on this page; nil shows the card without one.
    let open: (() -> Void)?
    /// What the row holds, and what it was drawn for. A row out of sight holds nothing: its size stays.
    @State private var drawn: (key: DynamicUIPictures.Key, picture: DynamicUIPictures.Picture)?
    @State private var failed: DynamicUIPictures.Key?
    @State private var grown: DynamicUIPictures.Key?
    @State private var away = false
    @State private var top = Top()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.transcriptGrowth) private var growth

    /// Where the card is in the transcript's viewport; it changes with each scroll and renders nothing.
    private final class Top { var y: CGFloat = 0 }
    private struct Need: Hashable {
        let key: DynamicUIPictures.Key
        let away: Bool
        let attempt: Int
    }

    var body: some View {
        let pictures = DynamicUIPictures.shared
        let key = pictures.key(state: PhoneDynamicUIModel.stateKey(ui, store: store, workspace: workspace),
                               width: min(width, 560), dark: colorScheme == .dark)
        let shows = failed != key && (grown == key || pictures.isPlaced(key))
        Group {
            if !away, failed != key, let picture = (shows ? pictures.kept(key) : nil) ?? held(for: key) {
                card(picture, size: picture.size)
            } else if shows, let size = pictures.size(key) {
                card(nil, size: size)
            } else {
                DynamicUIChatCard(ui: ui, disabled: open == nil || !ui.isSupported, open: { open?() }).padding(.trailing, 42)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(TranscriptGrowth.space)).minY } action: { top.y = $0 }
        .onScrollVisibilityChange(threshold: 0.01) { away = !$0 }
        .task(id: Need(key: key, away: away, attempt: pictures.attempt)) {
            guard ui.isSupported else { return }
            let placed = pictures.isPlaced(key)
            if away, placed { drawn = nil; return }
            let picture = await pictures.draw(ui, key: key, scope: WorkspaceSettingsScope(store: store, workspace: workspace))
            guard !Task.isCancelled else { return }
            guard let picture else { failed = key; return }
            let animated = placed ? false : await growth?.before?({ top.y }) ?? true
            guard !Task.isCancelled else { return }
            pictures.place(key)
            withAnimation(reduceMotion || !animated ? nil : CommaMotion.stateChange) {
                failed = nil; grown = key; drawn = away ? nil : (key, picture)
            }
        }
    }

    /// The picture from before a save stays until the new one is there; one of another width or look does not.
    private func held(for key: DynamicUIPictures.Key) -> DynamicUIPictures.Picture? {
        guard let drawn, drawn.key.state == key.state, drawn.key.width == key.width, drawn.key.dark == key.dark else { return nil }
        return drawn.picture
    }

    @ViewBuilder private func card(_ picture: DynamicUIPictures.Picture?, size: CGSize) -> some View {
        let label = Text(verbatim: [ui.title, ui.summary].compactMap(\.self).joined(separator: "\n"))
        if let open {
            Button(action: open) { face(picture, size: size) }
                .buttonStyle(TactileButtonStyle(scale: 0.98))
                .accessibilityLabel(label)
                .accessibilityIdentifier("message.dynamic-ui.\(ui.id)")
        } else {
            face(picture, size: size)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityIdentifier("message.dynamic-ui.\(ui.id)")
        }
    }

    private func face(_ picture: DynamicUIPictures.Picture?, size: CGSize) -> some View {
        Group {
            if let picture {
                Image(uiImage: picture.image)
                    .resizable()
                    .mask {
                        // A card longer than its picture fades at the cut, so it does not read as finished.
                        VStack(spacing: 0) {
                            Rectangle()
                            if picture.cut { LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 96) }
                        }
                    }
            } else {
                Color.clear
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
    }
}
