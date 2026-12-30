import SwiftUI
import WebKit
import Observation
import CommaCore

@MainActor @Observable final class PhoneDynamicUIModel {
    let scope: WorkspaceSettingsScope
    let ui: PhoneDynamicUI
    let feed: WorkspaceTopic
    private(set) var saved = CoreJSON(value: nil)
    var proposal: String?
    var link: URL?
    var failure: String?
    private(set) var runtimeReady = false
    @ObservationIgnored private var decodedCir: CirPayload?
    @ObservationIgnored private var decodedSourceIdentity: ObjectIdentifier?
    init(store: CommaStore, workspace: Workspace, ui: PhoneDynamicUI, initialProposal: String? = nil) {
        scope = WorkspaceSettingsScope(store: store, workspace: workspace); self.ui = ui
        feed = WorkspaceTopic(store: store, workspace: workspace, topic: "dynamicUi", parameters: Self.feedParameters(ui, workspace: workspace))
        let key = Self.stateKey(ui, store: store, workspace: workspace)
        let staged = initialProposal ?? DynamicUIPictures.shared.consumeProposal(for: key)
        if let staged, !staged.isEmpty, staged.count <= 4000 {
            proposal = staged
        }
    }
    /// Decodes and caches the CIR payload once per feed update, avoiding repeated JSON decoding in `body`.
    func resolveCir(from payload: Any) -> CirPayload? {
        if let obj = payload as AnyObject?, decodedSourceIdentity == ObjectIdentifier(obj) {
            return decodedCir
        }
        let parsed = CirPayloadDecoder.decode(raw: payload)
        decodedCir = parsed
        decodedSourceIdentity = (payload as AnyObject?).map(ObjectIdentifier.init)
        return parsed
    }
    static func feedParameters(_ ui: PhoneDynamicUI, workspace: Workspace) -> [String: Any] {
        ["group": workspace.groupID, "conversation": ui.conversation, "message": ui.message, "index": String(ui.index)]
    }
    var stateKey: String { Self.stateKey(ui, store: scope.store, workspace: scope.workspace) }
    static func stateKey(_ ui: PhoneDynamicUI, store: CommaStore, workspace: Workspace) -> String {
        let parts = ["comma-ui:1", store.configuration.baseURL.absoluteString, store.session?.user.id ?? "", workspace.id, ui.id]
        let data = try? JSONSerialization.data(withJSONObject: parts, options: [.withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
    func loadState() async {
        guard scope.current else { return }
        let key = stateKey
        let coordinator = DynamicUIPictures.shared
        _ = await coordinator.flushPendingSave(for: key)
        guard scope.current, !Task.isCancelled else { return }
        let versionBeforeRead = coordinator.currentVersion(for: key)
        let value = await scope.store.core.first(["topic": "dynamicUiState", "key": key], read: { CoreJSON(value: $0) })
        guard scope.current, !Task.isCancelled else { return }
        if let latestText = coordinator.latestStateText(for: key),
           coordinator.currentVersion(for: key) > versionBeforeRead || coordinator.hasPendingWrite(for: key) {
            var merged: [String: Any] = (value?.object as? [String: Any]) ?? [:]
            merged["state"] = latestText
            saved = CoreJSON(value: merged)
        } else {
            saved = value ?? CoreJSON(value: nil)
        }
    }
    func receive(_ json: NSDictionary) {
        guard scope.current else { return }
        switch json.string("type") {
        case "ready": runtimeReady = true
        case "request": if let text = json.string("value"), text.count <= 4000 { proposal = text }
        case "open-link":
            if let text = json.string("url"), CirSecurity.isSafeHttpsUrl(text), let url = URL(string: text) { link = url }
        case "error": failure = String((json.string("reason") ?? String(localized: "Interactive content failed")).prefix(200))
        case "save", "card-state":
            guard let value = json["value"], JSONSerialization.isValidJSONObject([value]), let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]), data.count <= 32768,
                  let text = String(data: data, encoding: .utf8) else { return }
            let key = stateKey
            if json.string("type") == "save" {
                DynamicUIPictures.shared.enqueueImmediateSave(text, for: key, scope: scope)
                var merged: [String: Any] = (saved.object as? [String: Any]) ?? [:]
                merged["state"] = text
                saved = CoreJSON(value: merged)
                Task { [weak self] in
                    guard let err = await DynamicUIPictures.shared.flushPendingSave(for: key) else { return }
                    if let self, self.scope.current { self.failure = err.localizedDescription }
                }
            } else {
                Task { [weak self] in
                    guard let self, self.scope.current else { return }
                    do {
                        _ = try await self.scope.call("dynamicUiState.save", ["key": key, "kind": "cards", "text": text], workspaceParameter: false)
                        DynamicUIPictures.shared.changed(key)
                    } catch is CancellationError {
                        return
                    } catch {
                        if self.scope.current { self.failure = error.localizedDescription }
                    }
                }
            }
        default: break
        }
    }
    nonisolated static func sheetTitle(
        for payload: NSDictionary?,
        preferredTitle: String? = nil,
        fallback: String = String(localized: "Interactive content")
    ) -> String {
        if let title = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }
        if let data = payload?["data"] as? NSDictionary {
            if let title = data.string("title")?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                return title
            }
            if data.count == 1,
               let child = data.allValues.first as? NSDictionary,
               let title = child.string("title")?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                return title
            }
        }
        return fallback
    }
    var sheetTitle: String { Self.sheetTitle(for: feed.value.object?["ui"] as? NSDictionary, preferredTitle: ui.title) }
    func addProposal(to pane: ConversationPane) { guard scope.current, !pane.closed, let proposal else { return }; pane.fillDraft(proposal); self.proposal = nil }
}

struct PhoneDynamicUIView: View {
    @State var model: PhoneDynamicUIModel
    let pane: ConversationPane
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @State private var stateLoaded = false
    var body: some View {
        VStack(spacing: GroupedSurface.groupSpacing) {
            if let payload = model.feed.value.object?["ui"], model.feed.value.object?.string("status") == "ready", stateLoaded {
                if let cir = model.resolveCir(from: payload) {
                    ScrollView {
                        CirCardView(
                            payload: cir,
                            size: .expanded,
                            savedState: DynamicUIPictures.decodeSavedState(model.saved),
                            store: model.scope.store,
                            callbacks: CirActionCallbacks(
                                onStateChange: { nextState in
                                    model.receive(["type": "save", "value": CirValue.object(nextState).toJSON()] as NSDictionary)
                                },
                                onRequest: { req in
                                    model.receive(["type": "request", "value": req] as NSDictionary)
                                },
                                onOpenUrl: { url in
                                    model.receive(["type": "open-link", "url": url.absoluteString] as NSDictionary)
                                }
                            )
                        )
                        .padding(.vertical, GroupedSurface.margin)
                    }
                    .onAppear { model.receive(["type": "ready"] as NSDictionary) }
                } else {
                    PhoneDynamicUIHost(model: model, payload: CoreJSON(value: payload), dark: colorScheme == .dark)
                }
            } else if model.feed.value.object?.string("status") == "failed" {
                InlineError(message: model.feed.value.object?.string("reason") ?? String(localized: "Couldn’t load interactive content"), dismiss: { dismiss() })
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            if let proposal = model.proposal {
                VStack(alignment: .leading, spacing: GroupedSurface.groupSpacing) {
                    Text(verbatim: proposal).lineLimit(6)
                    Button("Add to draft") { model.addProposal(to: pane); dismiss() }
                    Button("Cancel", role: .cancel) { model.proposal = nil }
                }.padding(GroupedSurface.margin).background(CommaTheme.bgSecondary, in: RoundedRectangle(cornerRadius: GroupedSurface.radius))
            }
            if let failure = model.failure { InlineError(message: failure, dismiss: { dismiss() }) }
        }.padding(.horizontal, GroupedSurface.margin).background(CommaTheme.cardPrimary)
            .pageTitle(verbatim: model.sheetTitle).sheetCloseButton { dismiss() }
            .task { await model.feed.follow() }
            .task { await model.loadState(); stateLoaded = true }
            .confirmationDialog("Open this link?", isPresented: Binding(get: { model.link != nil }, set: { if !$0 { model.link = nil } }), titleVisibility: .visible) {
                if let link = model.link { Button("Open link") { openURL(link); model.link = nil } }
            } message: { Text(verbatim: model.link?.absoluteString ?? "") }
            .disabled(!model.scope.current)
    }
}

private struct PhoneDynamicUIHost: UIViewRepresentable {
    let model: PhoneDynamicUIModel
    let payload: CoreJSON
    let dark: Bool
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let view = DynamicUIRuntime.webView(handler: context.coordinator, delegate: context.coordinator)
        if view == nil { model.failure = String(localized: "The interactive runtime is missing.") }
        let shown = view ?? WKWebView()
        context.coordinator.webView = shown
        return shown
    }
    func updateUIView(_ view: WKWebView, context: Context) { }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { coordinator.stop(); view.configuration.userContentController.removeScriptMessageHandler(forName: DynamicUIRuntime.handler, contentWorld: DynamicUIRuntime.world) }
    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let owner: PhoneDynamicUIHost
        weak var webView: WKWebView?
        var closed = false
        var started = false
        var initialNavigation = true
        init(_ owner: PhoneDynamicUIHost) { self.owner = owner }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !started, !closed else { return }; started = true
            Task {
                do {
                    let start = DynamicUIRuntime.start(payload: owner.payload, saved: owner.model.saved, seed: owner.model.ui.id, dark: owner.dark)
                    _ = try await webView.callAsyncJavaScript("globalThis.host = commaDynamicUIIOS.install(); await host.start(init); return null;", arguments: ["init": start], in: nil, contentWorld: DynamicUIRuntime.world)
                } catch { if !closed { owner.model.failure = error.localizedDescription } }
            }
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard !closed, message.frameInfo.isMainFrame, let wire = message.body as? String, wire.utf8.count <= 40_000, let data = wire.data(using: .utf8), let json = (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary else { return }
            if json.string("type") == "map-snapshot" { snapshot(json); return }
            owner.model.receive(json)
        }
        private var snapshotsRunning = 0
        private func snapshot(_ json: NSDictionary) {
            guard snapshotsRunning < 8, let id = json.string("id"), id.count <= 16 else { return }
            snapshotsRunning += 1
            Task {
                defer { snapshotsRunning -= 1 }
                guard let src = await DynamicUIRuntime.mapBase(json, dark: owner.dark), !closed else { return }
                _ = try? await webView?.callAsyncJavaScript("globalThis.host?.mapSnapshot(id, src); return null;", arguments: ["id": id, "src": src], in: nil, contentWorld: DynamicUIRuntime.world)
            }
        }
        func stop() { closed = true; webView?.callAsyncJavaScript("globalThis.host?.stop(); return null;", arguments: [:], in: nil, in: DynamicUIRuntime.world, completionHandler: nil); webView?.stopLoading() }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if initialNavigation, action.targetFrame?.isMainFrame == true, action.request.url?.absoluteString == "about:blank" {
                initialNavigation = false; return .allow
            }
            if !closed, action.targetFrame?.isMainFrame == false, action.request.url?.scheme == "blob" { return .allow }
            return .cancel
        }
    }
}
