import SwiftUI
import UIKit

// MARK: - Host Action Callbacks

struct CirActionCallbacks {
    var onStateChange: ((CirState) -> Void)?
    var onCopy: ((String) -> Void)?
    var onRequest: ((String) -> Void)?
    var onOpenUrl: ((URL) -> Void)?
    var onExpand: (() -> Void)?
    var onRefresh: (() -> Void)?
}

// MARK: - Top-Level Native SwiftUI CIR Card View

/// Pure native Apple HIG SwiftUI renderer for validated `CIR v1` payloads (and v4/v5 payloads via `CirV5Adapter`).
/// Replaces the legacy hidden `WKWebView` snapshot queue with direct SwiftUI layout, dynamic Light/Dark tokens,
/// Dynamic Type support, and zero bitmap caching overhead.
struct CirCardView: View {
    let payload: CirPayload
    var size: CirSize = .chat
    var savedState: CirState? = nil
    var store: CommaStore? = nil
    var nowOverrideMs: Double? = nil
    var containerWidth: CGFloat? = nil
    var callbacks: CirActionCallbacks = CirActionCallbacks()

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight

    @State private var cirState: CirState
    @State private var localTabs: [String: String] = [:]
    @State private var localPages: [String: Int] = [:]
    @State private var localCollapse: [String: Bool] = [:]
    @State private var localSwipe: [String: Double] = [:]
    @State private var copiedNodePath: String?
    @State private var clockNowMs: Double
    @State private var measuredWidth: CGFloat = 0

    init(
        payload: CirPayload,
        size: CirSize = .chat,
        savedState: CirState? = nil,
        store: CommaStore? = nil,
        nowOverrideMs: Double? = nil,
        containerWidth: CGFloat? = nil,
        callbacks: CirActionCallbacks = CirActionCallbacks()
    ) {
        self.payload = payload
        self.size = size
        self.savedState = savedState
        self.store = store
        self.nowOverrideMs = nowOverrideMs
        self.containerWidth = containerWidth
        self.callbacks = callbacks
        _cirState = State(initialValue: CirVM.initState(payload, savedState: savedState))
        _clockNowMs = State(initialValue: Self.quantize(nowOverrideMs ?? Date().timeIntervalSince1970 * 1000.0, mode: payload.clock))
    }

    var body: some View {
        let env = CirEnv(
            size: size,
            nowMs: nowOverrideMs ?? clockNowMs,
            state: cirState
        )
        let leadTraits = UITraitCollection(traitsFrom: [
            UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize)),
            UITraitCollection(legibilityWeight: legibilityWeight == .bold ? .bold : .regular),
        ])
        let leadFont = CirLeadRail.captionTabularFont(compatibleWith: leadTraits)
        let context = CirRenderContext(
            payload: payload,
            env: env,
            store: store,
            budget: CirRenderBudget(),
            leadFont: leadFont,
            leadTraits: leadTraits,
            localTabs: $localTabs,
            localPages: $localPages,
            localCollapse: $localCollapse,
            localSwipe: $localSwipe,
            copiedNodePath: $copiedNodePath,
            onInvokeHandler: invokeHandler,
            onBindChange: applyBindChange,
            onOpenUrl: { url in callbacks.onOpenUrl?(url) },
            onExpand: callbacks.onExpand,
            onRefresh: callbacks.onRefresh
        )
        let explicitOrMeasured: CGFloat = if let cw = containerWidth, cw > 0 { cw } else { measuredWidth }
        let hasMeasuredRoom = explicitOrMeasured > 0
        let rootRoom = hasMeasuredRoom ? explicitOrMeasured : CirLeadRail.defaultRoom(for: size)
        let rootLeadWidth: CGFloat? = {
            guard payload.root >= 0, payload.root < payload.nodes.count,
                  payload.nodes[payload.root].type != .surface else { return nil }
            return CirLeadRail.scopeWidth(
                payload: payload,
                rootIndex: payload.root,
                rootPath: "r",
                env: env,
                localCollapse: localCollapse,
                room: rootRoom,
                includeSelf: true,
                font: leadFont
            )
        }()
        CirNodeView(context: context, nodeIndex: payload.root, nodePath: "r", depth: 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.cirScopeRoom, rootRoom)
            .environment(\.cirHasMeasuredRoom, hasMeasuredRoom)
            .environment(\.cirInsideSurface, false)
            .environment(\.cirLeadRailWidth, rootLeadWidth)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { w in
                if containerWidth == nil, w > 0, abs(w - measuredWidth) > 0.5 {
                    measuredWidth = w
                }
            }
            .onChange(of: payload) { _, newPayload in
                cirState = CirVM.mergeUpdatedPayload(newPayload, existing: cirState)
            }
            .onChange(of: savedState) { _, newSaved in
                guard let newSaved else { return }
                // Merge only persistable slots so non-persistable ephemeral slots (`persist: false`) are never clobbered.
                var merged = cirState
                for (key, raw) in newSaved {
                    guard CirSecurity.isValidStateKey(key), let slot = payload.state[key], slot.persist else { continue }
                    merged[key] = raw
                }
                if merged != cirState {
                    cirState = merged
                }
            }
            .task(id: payload.clock) {
                guard nowOverrideMs == nil, payload.clock != .none else { return }
                let stepMs: Double = payload.clock == .oneSecond ? 1_000 : 60_000
                let currentMs = Date().timeIntervalSince1970 * 1000.0
                clockNowMs = Self.quantize(currentMs, mode: payload.clock)
                let remMs = max(50, stepMs - currentMs.truncatingRemainder(dividingBy: stepMs))
                try? await Task.sleep(for: .milliseconds(CirSafeInt.clamped(remMs, min: 50, max: 60_000)))
                while !Task.isCancelled {
                    clockNowMs = Self.quantize(Date().timeIntervalSince1970 * 1000.0, mode: payload.clock)
                    try? await Task.sleep(for: .milliseconds(Int(stepMs)))
                }
            }
    }

    private static func quantize(_ ms: Double, mode: CirClock) -> Double {
        switch mode {
        case .oneSecond: floor(ms / 1000.0) * 1000.0
        case .oneMinute: floor(ms / 60_000.0) * 60_000.0
        case .none: ms
        }
    }

    private func invokeHandler(_ handlerIndex: Int?, nodePath: String, item: CirValue, index: Int, eventValue: CirValue) {
        guard let handlerIndex else { return }
        var env = CirEnv(size: size, nowMs: nowOverrideMs ?? clockNowMs, state: cirState)
        env.item = item
        env.index = index
        env.eventValue = eventValue
        let outcome = CirVM.runHandler(payload, handlerIndex: handlerIndex, env: env)
        if outcome.stateChanged {
            withAnimation(CommaMotion.stateChange) {
                cirState = outcome.nextState
            }
            callbacks.onStateChange?(CirVM.persistableState(payload, state: outcome.nextState))
        }
        deliverSideEffects(outcome, nodePath: nodePath)
    }

    /// Atomically applies a bound control update plus optional `onChange` handler in a single state commit.
    /// Continuous controls (`Input`, `Slider`, `Diff` swipe) pass `animate: false` to avoid layout-level animation jank.
    private func applyBindChange(
        _ key: String,
        value: CirValue,
        onChange: Int?,
        nodePath: String,
        item: CirValue,
        index: Int,
        animate: Bool
    ) {
        var nextState = cirState
        var changed = false
        if CirSecurity.isValidStateKey(key) {
            var candidate = nextState
            candidate[key] = value
            if CirSecurity.isStateWithinBudget(candidate), !CirVM.deepEqual(nextState[key] ?? .null, value) {
                nextState = candidate
                changed = true
            }
        }
        var handlerOutcome: CirHandlerOutcome?
        if let onChange {
            var env = CirEnv(size: size, nowMs: nowOverrideMs ?? clockNowMs, state: nextState)
            env.item = item
            env.index = index
            env.eventValue = value
            let outcome = CirVM.runHandler(payload, handlerIndex: onChange, env: env)
            handlerOutcome = outcome
            if outcome.stateChanged {
                nextState = outcome.nextState
                changed = true
            }
        }
        if changed {
            if animate {
                withAnimation(CommaMotion.stateChange) { cirState = nextState }
            } else {
                cirState = nextState
            }
            callbacks.onStateChange?(CirVM.persistableState(payload, state: nextState))
        }
        if let outcome = handlerOutcome {
            deliverSideEffects(outcome, nodePath: nodePath)
        }
    }

    private func deliverSideEffects(_ outcome: CirHandlerOutcome, nodePath: String) {
        if let copied = outcome.copied {
            UIPasteboard.general.string = copied
            copiedNodePath = nodePath
            callbacks.onCopy?(copied)
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if copiedNodePath == nodePath { copiedNodePath = nil }
            }
        }
        if let req = outcome.request {
            callbacks.onRequest?(req)
        }
        if let urlStr = outcome.openUrl, let url = URL(string: urlStr) {
            callbacks.onOpenUrl?(url)
        }
        if outcome.expand {
            callbacks.onExpand?()
        }
        if outcome.refresh {
            callbacks.onRefresh?()
        }
    }
}

// MARK: - Internal Render Context & Bounded Node Budget

/// Per-render bounded node budget (`CIR_MAX_RENDERED_NODES = 2048`) to guarantee O(1) bounded work.
final class CirRenderBudget {
    private(set) var rendered = 0
    let limit: Int

    init(limit: Int = CirLimits.maxRenderedNodes) {
        self.limit = limit
    }

    func claim() -> Bool {
        guard rendered < limit else { return false }
        rendered += 1
        return true
    }
}

private struct CirRenderContext {
    let payload: CirPayload
    let env: CirEnv
    let store: CommaStore?
    let budget: CirRenderBudget
    let leadFont: UIFont
    let leadTraits: UITraitCollection
    let localTabs: Binding<[String: String]>
    let localPages: Binding<[String: Int]>
    let localCollapse: Binding<[String: Bool]>
    let localSwipe: Binding<[String: Double]>
    let copiedNodePath: Binding<String?>
    let onInvokeHandler: (Int?, String, CirValue, Int, CirValue) -> Void
    let onBindChange: (String, CirValue, Int?, String, CirValue, Int, Bool) -> Void
    let onOpenUrl: (URL) -> Void
    let onExpand: (() -> Void)?
    let onRefresh: (() -> Void)?

    func withItem(_ item: CirValue, index: Int) -> CirRenderContext {
        var nextEnv = env
        nextEnv.item = item
        nextEnv.index = index
        return CirRenderContext(
            payload: payload, env: nextEnv, store: store, budget: budget,
            leadFont: leadFont, leadTraits: leadTraits,
            localTabs: localTabs, localPages: localPages, localCollapse: localCollapse,
            localSwipe: localSwipe, copiedNodePath: copiedNodePath,
            onInvokeHandler: onInvokeHandler, onBindChange: onBindChange,
            onOpenUrl: onOpenUrl, onExpand: onExpand, onRefresh: onRefresh
        )
    }

    func evalProp(_ raw: CirValue?) -> CirValue {
        guard let raw else { return .null }
        if let obj = raw.objectValue, let exprRaw = obj["$expr"] {
            return CirVM.evalExpr(payload, expr: CirExprRef.parse(exprRaw), env: env).value
        }
        return raw
    }

    func str(_ raw: CirValue?) -> String {
        CirVM.toStr(evalProp(raw))
    }

    func optStr(_ raw: CirValue?) -> String? {
        guard let raw, !raw.isNull else { return nil }
        let s = str(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    func num(_ raw: CirValue?, fallback: Double = 0) -> Double {
        let v = evalProp(raw)
        return v.isNull ? fallback : CirVM.toNum(v)
    }

    func when(_ node: CirNode) -> Bool {
        guard let whenRef = node.when else { return true }
        return CirVM.toBool(CirVM.evalExpr(payload, expr: whenRef, env: env).value)
    }

    func whenValue(_ raw: CirValue?) -> Bool {
        guard let raw, !raw.isNull else { return true }
        return CirVM.toBool(CirVM.evalExpr(payload, expr: CirExprRef.parse(raw), env: env).value)
    }

    func resolvedChildren(of node: CirNode) -> [(nodeIndex: Int, item: CirValue, index: Int)] {
        if let each = node.each {
            let listVal = CirVM.evalExpr(payload, expr: each.listExpr, env: env).value
            guard case .array(let items) = listVal else { return [] }
            return items.prefix(CirLimits.maxListItems).enumerated().map { (each.templateNode, $0.element, $0.offset) }
        }
        return node.children.enumerated().map { ($0.element, env.item, env.index) }
    }

    /// Supports both object array `[{"name": "...", "src": "..."}]` and string array `["Lin", "Alex"]`.
    func people(from raw: CirValue?) -> [CirPersonItem] {
        guard let arr = evalProp(raw).arrayValue else { return [] }
        return arr.compactMap { entry in
            if let s = entry.stringValue {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : CirPersonItem(name: trimmed, src: nil)
            }
            if let obj = entry.objectValue {
                if obj["$expr"] != nil {
                    let s = str(entry).trimmingCharacters(in: .whitespacesAndNewlines)
                    return s.isEmpty ? nil : CirPersonItem(name: s, src: nil)
                }
                let name = str(obj["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                return CirPersonItem(name: name, src: optStr(obj["src"]))
            }
            return nil
        }
    }

    /// Whether a button's handler is solely `[["expand"]]`, in which case it should be hidden when `onExpand == nil`.
    func isExpandOnlyHandler(_ handlerIndex: Int?) -> Bool {
        guard let idx = handlerIndex, idx >= 0, idx < payload.handlers.count else { return false }
        let ops = payload.handlers[idx]
        guard !ops.isEmpty else { return false }
        return ops.allSatisfy { $0.arrayValue?.first?.stringValue == "expand" }
    }

    /// Whether a button's handler is solely `[["refresh"]]`, in which case it should be hidden when `onRefresh == nil`.
    func isRefreshOnlyHandler(_ handlerIndex: Int?) -> Bool {
        guard let idx = handlerIndex, idx >= 0, idx < payload.handlers.count else { return false }
        let ops = payload.handlers[idx]
        guard !ops.isEmpty else { return false }
        return ops.allSatisfy { $0.arrayValue?.first?.stringValue == "refresh" }
    }
}

// MARK: - Match Size Resolver (aligned 1:1 with chat-contract viewTree.ts MATCH_CASE_FALLBACK)

/// Single-source `Match.cases` size fallback order matching `MATCH_CASE_FALLBACK` in `viewTree.ts`:
/// - `small`: `["small", "regular", "default"]`
/// - `medium`: `["medium", "regular", "small", "default", "large"]`
/// - `large`: `["large", "default"]`
/// - `expanded`: `["expanded", "default", "large"]`
/// - `chat`: `["chat", "default", "expanded", "large"]`
enum CirMatchResolver {
    static func fallbackKeys(for size: CirSize) -> [String] {
        switch size {
        case .small: ["small", "regular", "default"]
        case .medium: ["medium", "regular", "small", "default", "large"]
        case .large: ["large", "default"]
        case .expanded: ["expanded", "default", "large"]
        case .chat: ["chat", "default", "expanded", "large"]
        }
    }

    static func resolve(cases: [String: [Int]], size: CirSize) -> [Int]? {
        for key in fallbackKeys(for: size) {
            if let matched = cases[key] { return matched }
        }
        return nil
    }
}

// MARK: - Recursive Node Dispatcher

private struct CirNodeView: View {
    let context: CirRenderContext
    let nodeIndex: Int
    let nodePath: String
    let depth: Int

    @Environment(\.displayScale) private var displayScale
    @Environment(\.cirListHasLeadingSlot) private var listHasLeadingSlot
    @Environment(\.cirLeadRailWidth) private var envLeadRailWidth
    @Environment(\.cirScopeRoom) private var envScopeRoom
    @Environment(\.cirHasMeasuredRoom) private var envHasMeasuredRoom
    @Environment(\.cirInsideSurface) private var envInsideSurface
    @Environment(\.cirListMarker) private var envListMarker
    @Environment(\.cirListEffectiveLeadWidth) private var envListEffectiveLeadWidth
    @Environment(\.cirMetricFontSize) private var envMetricFontSize
    @Environment(\.cirMetricHideUnit) private var envMetricHideUnit

    var body: some View {
        if depth <= CirLimits.maxDepth,
           nodeIndex >= 0, nodeIndex < context.payload.nodes.count,
           context.budget.claim() {
            let node = context.payload.nodes[nodeIndex]
            if context.when(node) {
                renderNode(node)
            }
        }
    }

    @ViewBuilder private func renderNode(_ node: CirNode) -> some View {
        let p = node.props
        switch node.type {
        case .match:
            renderMatch(node)
        case .surface:
            renderSurface(node)
        case .inset:
            renderInset(node)
        case .stack:
            renderStack(node)
        case .row:
            renderRow(node)
        case .grid:
            renderGrid(node)
        case .divider:
            Divider().overlay(CommaTheme.borderSecondary)
        case .text:
            renderText(p)
        case .metric:
            renderMetric(p)
        case .badge:
            CirBadgePill(
                label: context.str(p["label"] ?? p["text"]),
                tone: CirTone(raw: context.optStr(p["tone"])),
                status: context.optStr(p["status"])
            )
        case .progress:
            renderProgress(p)
        case .gauge:
            renderGauge(p)
        case .kv:
            renderKv(p)
        case .table:
            renderTable(p)
        case .list:
            renderList(node)
        case .item:
            renderItem(
                props: p,
                onPress: node.onPress,
                marker: envListMarker,
                markerText: nil,
                sharedLeadingSlot: false,
                effectiveLeadWidth: envListEffectiveLeadWidth
            )
        case .chart:
            renderChart(p)
        case .rangeBar:
            renderRangeBar(p)
        case .clock:
            renderClock(p)
        case .svg:
            renderSvg(p)
        case .media:
            renderMedia(p)
        case .linkCard:
            renderLinkCard(p)
        case .diff:
            renderDiff(node)
        case .tabs:
            renderTabs(node)
        case .tab:
            renderChildrenStack(node, spacing: 10)
        case .collapse:
            renderCollapse(node)
        case .toggle:
            renderToggle(node)
        case .slider:
            renderSlider(node)
        case .stepper:
            renderStepper(node)
        case .segmented:
            renderSegmented(node)
        case .input:
            renderInput(node)
        case .button:
            renderButton(node)
        }
    }

    // MARK: - Match

    @ViewBuilder private func renderMatch(_ node: CirNode) -> some View {
        if let targets = CirMatchResolver.resolve(cases: node.cases, size: context.env.size) {
            VStack(alignment: .leading, spacing: spacingFor("md")) {
                ForEach(Array(targets.enumerated()), id: \.offset) { idx, childIdx in
                    CirNodeView(context: context, nodeIndex: childIdx, nodePath: "\(nodePath).m\(idx)", depth: depth + 1)
                }
            }
        }
    }

    // MARK: - Surface (Header + Body + Footer)

    @ViewBuilder private func renderSurface(_ node: CirNode) -> some View {
        let p = node.props
        let size = context.env.size
        let isTile = size.isTile
        let isSmall = size == .small
        let isRoot = nodeIndex == context.payload.root

        let title = context.optStr(p["title"]) ?? (isRoot ? context.payload.title : nil)
        let subtitle = isTile ? nil : context.optStr(p["subtitle"])
        let meta = isSmall ? nil : context.optStr(p["meta"])
        let badge = isSmall ? nil : context.optStr(p["badge"])
        let status = context.optStr(p["status"])
        let tone = CirTone(raw: context.optStr(p["tone"]))
        let people = isSmall ? [] : context.people(from: p["people"])
        let iconName = context.optStr(p["icon"]) ?? (isRoot ? context.payload.icon : nil)
        let rawSource = context.optStr(p["source"]) ?? (isRoot ? context.payload.source : nil)
        let source = CirSemanticDedup.isRedundantBrandSource(icon: iconName, source: rawSource) ? nil : rawSource
        let observedRaw = context.optStr(p["observedAt"]) ?? (isRoot ? context.payload.observedAt : nil)
        let observed = observedRaw.flatMap { Self.formatObservedAt($0, nowMs: context.env.nowMs) }
        let showExpandInHeader = isRoot && size == .chat && context.onExpand != nil

        let cornerRadius: CGFloat = isTile ? 16 : CommaTheme.bubbleRadius
        let pad: CGFloat = isSmall ? 12 : (isTile ? 14 : 16)
        let bodyGap: CGFloat = isSmall ? 8 : (isTile ? 10 : 12)
        let hasHeader = iconName != nil || title != nil || subtitle != nil || meta != nil || badge != nil || status != nil || !people.isEmpty || (isRoot && context.payload.streaming) || showExpandInHeader

        VStack(alignment: .leading, spacing: bodyGap) {
            if hasHeader {
                let headerContent = HStack(alignment: .top, spacing: 8) {
                    if let iconName {
                        CirMarkIcon(name: iconName, tone: tone, size: isTile ? 16 : 20)
                            .padding(.top, isTile ? 1 : 2)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            if let title {
                                Text(verbatim: title)
                                    .font(isSmall ? .footnote.weight(.semibold) : (isTile ? .subheadline.weight(.semibold) : .headline))
                                    .foregroundStyle(isSmall ? CommaTheme.textSecondary : CommaTheme.textPrimary)
                                    .lineLimit(isTile ? 1 : 2)
                                    .truncationMode(.tail)
                            }
                            if isRoot && context.payload.streaming {
                                Circle()
                                    .fill(CommaTheme.brandSolid)
                                    .frame(width: 6, height: 6)
                                    .accessibilityLabel(String(localized: "Updating"))
                            }
                        }
                        if let subtitle {
                            Text(verbatim: subtitle)
                                .font(.footnote)
                                .foregroundStyle(CommaTheme.textTertiary)
                                .lineLimit(2)
                        } else if isTile && !isSmall, let source {
                            Text(verbatim: source)
                                .font(.caption2)
                                .foregroundStyle(CommaTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if meta != nil || badge != nil || status != nil || !people.isEmpty || showExpandInHeader {
                        HStack(spacing: 6) {
                            if let meta {
                                Text(verbatim: meta)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(CommaTheme.textTertiary)
                                    .lineLimit(1)
                            }
                            if let badge {
                                CirBadgePill(label: badge, tone: tone, status: status)
                            } else if let status {
                                CirStatusGlyph(status: status)
                            }
                            if !people.isEmpty {
                                CirFacesView(people: people, store: context.store, size: 20)
                            }
                            if showExpandInHeader {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(CommaTheme.textTertiary)
                            }
                        }
                    }
                }
                .contentShape(Rectangle())

                if showExpandInHeader, let expand = context.onExpand {
                    Button(action: expand) {
                        headerContent
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(String(localized: "Opens interactive view"))
                } else {
                    headerContent
                }
            }

            let baseRoom = envScopeRoom > 0 ? envScopeRoom : CirLeadRail.defaultRoom(for: size)
            let shouldDeductPad = envHasMeasuredRoom || envInsideSurface
            let scopeRoom = shouldDeductPad ? max(1, baseRoom - pad * 2) : baseRoom
            let scopeLeadWidth = CirLeadRail.scopeWidth(
                payload: context.payload,
                rootIndex: nodeIndex,
                rootPath: nodePath,
                env: context.env,
                localCollapse: context.localCollapse.wrappedValue,
                room: scopeRoom,
                includeSelf: false,
                font: context.leadFont
            )
            renderChildrenStack(node, spacing: bodyGap)
                .environment(\.cirScopeRoom, scopeRoom)
                .environment(\.cirHasMeasuredRoom, false)
                .environment(\.cirInsideSurface, true)
                .environment(\.cirLeadRailWidth, scopeLeadWidth)
                .environment(\.cirMetricFontSize, nil)
                .environment(\.cirMetricHideUnit, false)

            if (!isTile && (source != nil || observed != nil)) || (isTile && !isSmall && observed != nil) {
                HStack(spacing: 8) {
                    if !isTile, let source {
                        Text(verbatim: source)
                            .font(.caption)
                            .foregroundStyle(CommaTheme.textQuaternary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if let observed {
                        Text(verbatim: observed)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(CommaTheme.textQuaternary)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(pad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CommaTheme.cardPrimary, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(CommaTheme.borderPrimary, lineWidth: 1 / displayScale)
        )
    }

    // MARK: - Inset (Well — stretches to equal height inside Grid rows)

    @ViewBuilder private func renderInset(_ node: CirNode) -> some View {
        let gap = spacingFor(node.props["gap"]?.stringValue ?? "sm")
        let isCompact = context.env.size.isTile
        let outerRoom = envScopeRoom > 0 ? envScopeRoom : CirLeadRail.defaultRoom(for: context.env.size)
        let insetRoom = max(1, outerRoom - CirMetricLayout.insetHorizontalPadding)
        VStack(alignment: .leading, spacing: gap) {
            renderChildren(node)
                .environment(\.cirScopeRoom, insetRoom)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isCompact ? 10 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(CommaTheme.bgTertiary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Stack / Row / Grid

    @ViewBuilder private func renderStack(_ node: CirNode) -> some View {
        let gap = spacingFor(node.props["gap"]?.stringValue ?? "md")
        let align: HorizontalAlignment = switch node.props["align"]?.stringValue {
        case "center": .center
        case "end": .trailing
        default: .leading
        }
        VStack(alignment: align, spacing: gap) {
            renderChildren(node)
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: align, vertical: .center))
    }

    @ViewBuilder private func renderRow(_ node: CirNode) -> some View {
        let gap = spacingFor(node.props["gap"]?.stringValue ?? "md")
        let align: VerticalAlignment = switch node.props["align"]?.stringValue {
        case "start": .top
        case "end": .bottom
        default: .center
        }
        let justify = node.props["justify"]?.stringValue
        let kids = context.resolvedChildren(of: node)
        let outerRoom = envScopeRoom > 0 ? envScopeRoom : CirLeadRail.defaultRoom(for: context.env.size)
        let visibleCount = kids.filter { entry in
            guard entry.nodeIndex >= 0, entry.nodeIndex < context.payload.nodes.count else { return false }
            return context.withItem(entry.item, index: entry.index).when(context.payload.nodes[entry.nodeIndex])
        }.count
        let childRoom: CGFloat = {
            guard visibleCount > 1 else { return outerRoom }
            let totalGap: CGFloat = switch justify {
            case "between": gap * CGFloat(visibleCount - 1) * 2
            case "end": gap * CGFloat(visibleCount)
            default: gap * CGFloat(visibleCount - 1)
            }
            return max(1, floor((outerRoom - totalGap) / CGFloat(visibleCount)))
        }()
        let rowMetricPlan = CirMetricLayout.planRow(
            payload: context.payload,
            rowNode: node,
            env: context.env,
            childRoom: childRoom,
            traits: context.leadTraits
        )
        HStack(alignment: align, spacing: gap) {
            if justify == "end" { Spacer(minLength: 0) }
            ForEach(Array(kids.enumerated()), id: \.offset) { idx, entry in
                if justify == "between" && idx > 0 { Spacer(minLength: 0) }
                let childCtx = context.withItem(entry.item, index: entry.index)
                let childPath = "\(nodePath).c\(idx)"
                let childLead = CirLeadRail.scopeWidth(
                    payload: context.payload,
                    rootIndex: entry.nodeIndex,
                    rootPath: childPath,
                    env: childCtx.env,
                    localCollapse: context.localCollapse.wrappedValue,
                    room: childRoom,
                    includeSelf: true,
                    font: context.leadFont
                )
                CirNodeView(
                    context: childCtx,
                    nodeIndex: entry.nodeIndex,
                    nodePath: childPath,
                    depth: depth + 1
                )
                .environment(\.cirScopeRoom, childRoom)
                .environment(\.cirLeadRailWidth, childLead)
                .environment(\.cirMetricFontSize, rowMetricPlan?.fontSize)
                .environment(\.cirMetricHideUnit, rowMetricPlan?.hideInlineUnit ?? false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func renderGrid(_ node: CirNode) -> some View {
        let gap = spacingFor(node.props["gap"]?.stringValue ?? "sm")
        let kids = context.resolvedChildren(of: node)
        let outerRoom = envScopeRoom > 0 ? envScopeRoom : CirLeadRail.defaultRoom(for: context.env.size)
        let plan = CirMetricLayout.planGrid(
            payload: context.payload,
            gridNode: node,
            env: context.env,
            outerRoom: outerRoom,
            gap: gap,
            traits: context.leadTraits
        )
        let columns = Array(repeating: GridItem(.flexible(), spacing: gap, alignment: .top), count: plan.effectiveCols)
        LazyVGrid(columns: columns, alignment: .leading, spacing: gap) {
            ForEach(Array(kids.enumerated()), id: \.offset) { idx, entry in
                let childCtx = context.withItem(entry.item, index: entry.index)
                let childPath = "\(nodePath).g\(idx)"
                let colLead = CirLeadRail.scopeWidth(
                    payload: context.payload,
                    rootIndex: entry.nodeIndex,
                    rootPath: childPath,
                    env: childCtx.env,
                    localCollapse: context.localCollapse.wrappedValue,
                    room: plan.colRoom,
                    includeSelf: true,
                    font: context.leadFont
                )
                CirNodeView(
                    context: childCtx,
                    nodeIndex: entry.nodeIndex,
                    nodePath: childPath,
                    depth: depth + 1
                )
                .environment(\.cirScopeRoom, plan.colRoom)
                .environment(\.cirLeadRailWidth, colLead)
                .environment(\.cirMetricFontSize, plan.sharedFontSize)
                .environment(\.cirMetricHideUnit, plan.hideInlineUnit)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            }
        }
    }

    // MARK: - Text

    @ViewBuilder private func renderText(_ p: [String: CirValue]) -> some View {
        let role = p["role"]?.stringValue ?? "body"
        let bold = p["bold"]?.boolValue == true
        let muted = p["muted"]?.boolValue == true
        let tone = CirTone(raw: context.optStr(p["tone"]))
        let words = context.str(p["text"])
        let lines = p["lines"]?.numberValue.map { CirSafeInt.clamped($0, min: 1, max: 100) }
        let emphasis = p["emphasis"]?.arrayValue?.map { context.str($0) }.filter { !$0.isEmpty } ?? []

        let font: Font = switch role {
        case "title": .title3.weight(.semibold)
        case "heading": .headline
        case "label": .caption.weight(.medium)
        case "caption": .caption
        case "mono": .caption.monospaced()
        default: bold ? .subheadline.weight(.semibold) : .subheadline
        }

        let color: Color = if muted {
            CommaTheme.textTertiary
        } else if tone != .neutral {
            tone.foreground
        } else {
            switch role {
            case "title", "heading": CommaTheme.textPrimary
            case "label", "caption": CommaTheme.textTertiary
            default: bold ? CommaTheme.textPrimary : CommaTheme.textSecondary
            }
        }

        emphasizedText(words, emphasis: emphasis)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(lines)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emphasizedText(_ text: String, emphasis: [String]) -> Text {
        guard !emphasis.isEmpty else { return Text(verbatim: text) }
        var attributed = AttributedString(text)
        for token in emphasis {
            var searchStart = attributed.startIndex
            while searchStart < attributed.endIndex,
                  let range = attributed[searchStart..<attributed.endIndex].range(of: token) {
                attributed[range].font = .subheadline.weight(.semibold)
                attributed[range].foregroundColor = CommaTheme.textPrimary
                searchStart = range.upperBound
            }
        }
        return Text(attributed)
    }

    // MARK: - Metric (Tight Line Height + Tabular Digits + Zero-Truncation Delta)

    @ViewBuilder private func renderMetric(_ p: [String: CirValue]) -> some View {
        let label = context.optStr(p["label"])
        let rawVal = context.evalProp(p["value"])
        let displayVal = rawVal.numberValue.map(CirVM.formatFiniteNumber) ?? CirVM.toStr(rawVal)
        let unit = context.optStr(p["unit"])
        let caption = context.optStr(p["caption"])
        let isSmall = context.env.size == .small

        let deltaObj = p["delta"]?.objectValue
        let deltaVal = deltaObj.flatMap { context.optStr($0["value"]) }
        let deltaDir = deltaObj?["direction"]?.stringValue ?? "flat"
        let deltaGood = deltaObj?["good"]?.boolValue

        let deltaColor: Color = {
            if let deltaGood { return deltaGood ? CommaTheme.successPrimary : CommaTheme.errorPrimary }
            switch deltaDir {
            case "up": return CommaTheme.successPrimary
            case "down": return CommaTheme.errorPrimary
            default: return CommaTheme.textTertiary
            }
        }()
        let deltaPrefix: String = switch deltaDir {
        case "up": "↑ "
        case "down": "↓ "
        default: ""
        }

        let resolvedMetricFit: (fontSize: CGFloat, hideUnit: Bool) = {
            if let shared = envMetricFontSize {
                return (shared, envMetricHideUnit)
            }
            let room = envScopeRoom > 0 ? envScopeRoom : CirLeadRail.defaultRoom(for: context.env.size)
            let fit = CirMetricLayout.fitSingle(
                displayValue: displayVal,
                unit: unit,
                room: room,
                size: context.env.size,
                traits: context.leadTraits
            )
            return (fit.fontSize, fit.hideInlineUnit)
        }()
        let visibleUnit = resolvedMetricFit.hideUnit ? nil : unit

        VStack(alignment: .leading, spacing: 2) {
            if let label {
                Text(verbatim: label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(CommaTheme.textTertiary)
                    .lineLimit(1)
            }
            if let deltaVal {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        metricValueAndUnit(displayVal: displayVal, unit: visibleUnit, fullUnit: unit, fontSize: resolvedMetricFit.fontSize, fixedHorizontal: true)
                        metricDeltaPill(text: deltaPrefix + deltaVal, color: deltaColor)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        CirHorizontalClipLayout {
                            metricValueAndUnit(displayVal: displayVal, unit: visibleUnit, fullUnit: unit, fontSize: resolvedMetricFit.fontSize, fixedHorizontal: false)
                        }
                        .clipped()
                        metricDeltaPill(text: deltaPrefix + deltaVal, color: deltaColor)
                    }
                }
            } else {
                CirHorizontalClipLayout {
                    metricValueAndUnit(displayVal: displayVal, unit: visibleUnit, fullUnit: unit, fontSize: resolvedMetricFit.fontSize, fixedHorizontal: false)
                }
                .clipped()
            }
            if let caption {
                Text(verbatim: caption)
                    .font(.caption)
                    .foregroundStyle(CommaTheme.textTertiary)
                    .lineLimit(isSmall ? 1 : 2)
            }
        }
        .clipped()
    }

    @ViewBuilder private func metricValueAndUnit(displayVal: String, unit: String?, fullUnit: String?, fontSize: CGFloat, fixedHorizontal: Bool) -> some View {
        let a11yText = fullUnit.map { "\(displayVal) \($0)" } ?? displayVal
        HStack(alignment: .firstTextBaseline, spacing: CirMetricLayout.unitSpacing) {
            if fixedHorizontal {
                Text(verbatim: displayVal)
                    .font(.system(size: fontSize, weight: .semibold, design: .default).monospacedDigit())
                    .foregroundStyle(CommaTheme.textPrimary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .contentTransition(.numericText())
            } else {
                Text(verbatim: displayVal)
                    .font(.system(size: fontSize, weight: .semibold, design: .default).monospacedDigit())
                    .foregroundStyle(CommaTheme.textPrimary)
                    .lineLimit(1)
                    .allowsTightening(false)
                    .contentTransition(.numericText())
            }
            if let unit {
                Text(verbatim: unit)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(CommaTheme.textTertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: fixedHorizontal, vertical: false)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: a11yText))
    }

    @ViewBuilder private func metricDeltaPill(text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
            .lineLimit(1)
            .truncationMode(.tail)
    }

    // MARK: - Progress / Gauge / Chart / RangeBar / Svg

    @ViewBuilder private func renderProgress(_ p: [String: CirValue]) -> some View {
        let segments: [CirProgressSegment] = (p["segments"]?.arrayValue ?? []).compactMap { raw in
            guard let obj = raw.objectValue else { return nil }
            return CirProgressSegment(
                label: context.str(obj["label"]),
                value: context.num(obj["value"]),
                valueText: context.optStr(obj["valueText"]),
                tone: CirTone(raw: context.optStr(obj["tone"]))
            )
        }
        CirProgressView(
            label: context.optStr(p["label"]),
            value: context.num(p["value"]),
            maxVal: p["max"]?.numberValue ?? 100,
            valueText: context.optStr(p["valueText"]),
            tone: CirTone(raw: context.optStr(p["tone"])),
            steps: p["steps"]?.numberValue.map { CirSafeInt.clamped($0, min: 1, max: 20) },
            segments: segments,
            size: context.env.size
        )
    }

    @ViewBuilder private func renderGauge(_ p: [String: CirValue]) -> some View {
        CirGaugeView(
            value: context.num(p["value"]),
            minVal: p["min"]?.numberValue ?? 0,
            maxVal: p["max"]?.numberValue ?? 100,
            valueText: context.optStr(p["valueText"]),
            label: context.optStr(p["label"]),
            ends: (p["ends"]?.arrayValue ?? []).map { context.str($0) },
            isArc: p["style"]?.stringValue == "arc",
            tone: CirTone(raw: context.optStr(p["tone"])),
            size: context.env.size
        )
    }

    @ViewBuilder private func renderChart(_ p: [String: CirValue]) -> some View {
        let chartKind = CirChartView.ChartKind(rawValue: p["chart"]?.stringValue ?? "bar") ?? .bar
        let labels = (p["labels"]?.arrayValue ?? []).map { context.str($0) }
        let values = (p["values"]?.arrayValue ?? []).map { context.num($0) }
        let fromVals = p["from"]?.arrayValue?.map { context.num($0) }
        let series: [CirChartSeries] = (p["series"]?.arrayValue ?? []).compactMap { raw in
            guard let obj = raw.objectValue else { return nil }
            let name = context.str(obj["name"] ?? obj["label"])
            let vals = (obj["values"]?.arrayValue ?? []).map { context.num($0) }
            return CirChartSeries(name: name, values: vals, tone: CirTone(raw: context.optStr(obj["tone"])))
        }
        CirChartView(
            kind: chartKind,
            title: context.optStr(p["title"]),
            unit: context.optStr(p["unit"]),
            labels: labels,
            values: values,
            fromValues: fromVals,
            maxOverride: p["max"]?.numberValue,
            highlight: context.optStr(p["highlight"]),
            tone: CirTone(raw: context.optStr(p["tone"])),
            series: series,
            size: context.env.size
        )
    }

    @ViewBuilder private func renderRangeBar(_ p: [String: CirValue]) -> some View {
        let ranges: [CirRangeItem] = (p["ranges"]?.arrayValue ?? []).compactMap { raw in
            guard let obj = raw.objectValue else { return nil }
            return CirRangeItem(
                label: context.str(obj["label"]),
                start: context.num(obj["start"] ?? obj["from"]),
                end: context.num(obj["end"] ?? obj["to"]),
                tone: CirTone(raw: context.optStr(obj["tone"])),
                meta: context.optStr(obj["meta"])
            )
        }
        CirRangeBarView(
            label: context.optStr(p["label"]),
            minVal: p["min"]?.numberValue ?? 0,
            maxVal: p["max"]?.numberValue ?? 100,
            ticks: (p["ticks"]?.arrayValue ?? []).map { context.str($0) },
            ranges: ranges
        )
    }

    @ViewBuilder private func renderSvg(_ p: [String: CirValue]) -> some View {
        CirSvgView(
            viewBox: p["viewBox"]?.stringValue ?? "0 0 24 24",
            width: p["width"]?.numberValue.map { CGFloat($0) },
            height: p["height"]?.numberValue.map { CGFloat($0) },
            ariaLabel: p["ariaLabel"]?.stringValue,
            shapes: p["shapes"]?.arrayValue ?? []
        )
    }

    // MARK: - Kv (Key-Value List)

    @ViewBuilder private func renderKv(_ p: [String: CirValue]) -> some View {
        let items = p["items"]?.arrayValue ?? []
        let isTile = context.env.size.isTile
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { idx, raw in
                if let obj = raw.objectValue {
                    if idx > 0 { Divider().overlay(CommaTheme.borderSecondary) }
                    let label = context.str(obj["label"])
                    let rawV = context.evalProp(obj["value"])
                    let valStr = rawV.numberValue.map(CirVM.formatFiniteNumber) ?? CirVM.toStr(rawV)
                    let mono = obj["mono"]?.boolValue == true
                    let tone = CirTone(raw: context.optStr(obj["tone"]))
                    let badge = context.optStr(obj["badge"])
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(verbatim: label)
                            .font(.subheadline)
                            .foregroundStyle(CommaTheme.textTertiary)
                            .lineLimit(isTile ? 1 : 2)
                        Spacer(minLength: 8)
                        HStack(spacing: 6) {
                            Text(verbatim: valStr)
                                .font(mono ? .caption.monospaced() : .subheadline.weight(.medium).monospacedDigit())
                                .foregroundStyle(tone == .neutral ? CommaTheme.textPrimary : tone.foreground)
                                .multilineTextAlignment(.trailing)
                                .lineLimit(isTile ? 1 : 2)
                            if let badge {
                                CirBadgePill(label: badge, tone: tone, status: nil)
                            }
                        }
                    }
                    .padding(.vertical, isTile ? 6 : 8)
                }
            }
        }
    }

    // MARK: - List & Item (`each -> props["items"] -> children`, filter `when` before cap, `marker`/`lead`/`at`/`people`)

    @ViewBuilder private func renderList(_ node: CirNode) -> some View {
        let marker = node.props["marker"]?.stringValue
        let maxItems = CirLeadRail.scanLimit(for: context.env.size)
        let allEntries = CirListEntries.resolve(payload: context.payload, node: node, env: context.env)
        let capped = Array(allEntries.prefix(maxItems))
        let room = envScopeRoom > 0 ? envScopeRoom : CirLeadRail.defaultRoom(for: context.env.size)
        let listRawLead = CirLeadRail.measureEntriesRawWidth(payload: context.payload, entries: capped, size: context.env.size, font: context.leadFont)
        let effectiveLeadWidth: CGFloat = {
            guard listRawLead > 0 else { return 0 }
            if let scopeW = envLeadRailWidth, scopeW > 0 { return scopeW }
            return CirLeadRail.clampWidth(listRawLead, size: context.env.size, room: room)
        }()
        let nonBarMarker = marker?.lowercased() != "bar" && marker != nil
        let hasLeadingGlyph = nonBarMarker || capped.contains { entry in
            entry.props["icon"] != nil || entry.props["status"] != nil
        }

        VStack(spacing: 0) {
            ForEach(Array(capped.enumerated()), id: \.offset) { idx, entry in
                if idx > 0 { Divider().overlay(CommaTheme.borderSecondary) }
                let markerText = Self.markerText(marker: marker, index: idx)
                if let childNodeIndex = entry.nodeIndex,
                   childNodeIndex >= 0,
                   childNodeIndex < context.payload.nodes.count,
                   context.payload.nodes[childNodeIndex].type != .item {
                    CirNodeView(
                        context: context.withItem(entry.env.item, index: entry.env.index),
                        nodeIndex: childNodeIndex,
                        nodePath: "\(nodePath).i\(idx)",
                        depth: depth + 1
                    )
                } else {
                    renderItem(
                        props: entry.props,
                        onPress: entry.onPress,
                        marker: marker,
                        markerText: markerText,
                        sharedLeadingSlot: hasLeadingGlyph,
                        effectiveLeadWidth: effectiveLeadWidth,
                        overrideEnv: entry.env
                    )
                }
            }
        }
    }

    @Environment(\.cirListMarkerText) private var envMarkerText

    private static func markerText(marker: String?, index: Int) -> String? {
        switch marker?.lowercased() {
        case "number", "numbered", "ordered": return "\(index + 1)."
        case "bullet", "dot": return "•"
        default: return nil
        }
    }

    @ViewBuilder private func renderItem(
        props p: [String: CirValue],
        onPress: Int?,
        marker: String?,
        markerText: String?,
        sharedLeadingSlot: Bool,
        effectiveLeadWidth: CGFloat,
        overrideEnv: CirEnv? = nil
    ) -> some View {
        let itemCtx = overrideEnv.map { context.withItem($0.item, index: $0.index) } ?? context
        let title = itemCtx.str(p["title"] ?? p["label"])
        let detail = itemCtx.optStr(p["detail"] ?? p["subtitle"])
        let lead = itemCtx.optStr(p["lead"])
        let meta = itemCtx.optStr(p["meta"] ?? p["value"])
        let atText = itemCtx.optStr(p["at"]).flatMap { Self.formatObservedAt($0, nowMs: itemCtx.env.nowMs) }
        let people = itemCtx.people(from: p["people"])
        let rawIcon = itemCtx.optStr(p["icon"])
        let rawStatus = itemCtx.optStr(p["status"])
        let rawBadge = itemCtx.optStr(p["badge"])
        let tone = CirTone(raw: itemCtx.optStr(p["tone"]))

        let showStatusGlyph = rawStatus != nil && !CirSemanticDedup.isRedundantStatusMark(icon: rawIcon, status: rawStatus)
        let badge = CirSemanticDedup.isRedundantStatusBadge(badge: rawBadge, icon: rawIcon, status: rawStatus) ? nil : rawBadge
        let isBarMarker = marker?.lowercased() == "bar"
        let effectiveMarker = markerText ?? envMarkerText
        let hasGlyphLeading = rawIcon != nil || showStatusGlyph || effectiveMarker != nil
        let useGlyphSlot = sharedLeadingSlot || listHasLeadingSlot || hasGlyphLeading
        let isTile = itemCtx.env.size.isTile
        let isSmall = itemCtx.env.size == .small
        let titleLineHeight = UIFont.preferredFont(forTextStyle: .subheadline).lineHeight
        let resolvedLeadW: CGFloat = {
            if effectiveLeadWidth > 0 { return effectiveLeadWidth }
            guard let lead else { return 0 }
            if envListEffectiveLeadWidth > 0 { return envListEffectiveLeadWidth }
            if let scopeW = envLeadRailWidth, scopeW > 0 { return scopeW }
            let display = isSmall ? CirLeadRail.spanStart(lead) : lead
            let room = envScopeRoom > 0 ? envScopeRoom : CirLeadRail.defaultRoom(for: itemCtx.env.size)
            return CirLeadRail.clampWidth(CirLeadRail.measureText(display, font: itemCtx.leadFont), size: itemCtx.env.size, room: room)
        }()

        let rowStack = HStack(alignment: .top, spacing: 8) {
            if resolvedLeadW > 0 {
                Group {
                    if let lead {
                        Text(verbatim: isSmall ? CirLeadRail.spanStart(lead) : lead)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(tone == .neutral ? CommaTheme.textTertiary : tone.foreground)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: resolvedLeadW, height: titleLineHeight, alignment: .leading)
            }

            if isBarMarker {
                Color.clear
                    .frame(width: 3, height: 1)
            }

            if useGlyphSlot {
                ZStack {
                    if let rawIcon {
                        CirMarkIcon(name: rawIcon, tone: tone, size: 15)
                    } else if let rawStatus, showStatusGlyph {
                        CirStatusGlyph(status: rawStatus)
                    } else if let effectiveMarker {
                        Text(verbatim: effectiveMarker)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(CommaTheme.textTertiary)
                    }
                }
                .frame(minWidth: 18, minHeight: titleLineHeight, alignment: .center)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CommaTheme.textPrimary)
                    .lineLimit(isTile ? 1 : 2)
                    .truncationMode(.tail)
                if let detail {
                    Text(verbatim: detail)
                        .font(.caption)
                        .foregroundStyle(CommaTheme.textTertiary)
                        .lineLimit(isTile ? 1 : 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if meta != nil || atText != nil || badge != nil || !people.isEmpty || onPress != nil {
                HStack(spacing: 6) {
                    if !people.isEmpty {
                        CirFacesView(people: people, store: itemCtx.store, size: 18, maxVisible: 3)
                    }
                    if let meta {
                        Text(verbatim: meta)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(CommaTheme.textSecondary)
                            .lineLimit(1)
                    }
                    if let atText {
                        Text(verbatim: atText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(CommaTheme.textTertiary)
                            .lineLimit(1)
                    }
                    if let badge {
                        CirBadgePill(label: badge, tone: tone, status: rawStatus)
                    }
                    if onPress != nil {
                        SettingsChevron()
                    }
                }
                .frame(minHeight: titleLineHeight)
            }
        }
        let row = rowStack
            .overlay(alignment: .leading) {
                if isBarMarker {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(tone == .neutral ? CommaTheme.borderPrimary : tone.foreground)
                        .frame(width: 3)
                        .frame(maxHeight: .infinity)
                        .padding(.leading, resolvedLeadW > 0 ? resolvedLeadW + 8 : 0)
                }
            }
            .padding(.vertical, isTile ? 6 : 8)
            .contentShape(Rectangle())

        if let onPress {
            Button {
                context.onInvokeHandler(onPress, nodePath, context.env.item, context.env.index, .null)
            } label: {
                row
            }
            .buttonStyle(.plain)
        } else {
            row
        }
    }

    // MARK: - Table (Compact Automatic Pagination + 44×44pt Touch Targets + "—" Empty Cell)

    @ViewBuilder private func renderTable(_ p: [String: CirValue]) -> some View {
        let columns = (p["columns"]?.arrayValue ?? []).map { context.str($0) }
        let aligns = (p["align"]?.arrayValue ?? []).map { $0.stringValue ?? "left" }
        let allRows = (p["rows"]?.arrayValue ?? []).compactMap { $0.arrayValue }

        let pageSize: Int = switch context.env.size {
        case .small: 3
        case .medium: 4
        case .large, .chat: 6
        case .expanded: 10
        }
        let totalPages = max(1, (allRows.count + pageSize - 1) / pageSize)
        let pageKey = "\(nodePath).page"
        let currentPage = max(0, min(totalPages - 1, context.localPages.wrappedValue[pageKey] ?? 0))
        let startIdx = currentPage * pageSize
        let endIdx = min(allRows.count, startIdx + pageSize)
        let pageRows = startIdx < endIdx ? Array(allRows[startIdx..<endIdx]) : []

        VStack(alignment: .leading, spacing: 6) {
            if !columns.isEmpty {
                HStack(spacing: 8) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { colIdx, colTitle in
                        let colAlign = columnAlignment(aligns, index: colIdx)
                        Text(verbatim: colTitle)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(CommaTheme.textTertiary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: colAlign)
                    }
                }
                .padding(.bottom, 2)
                Divider().overlay(CommaTheme.borderPrimary)
            }

            ForEach(Array(pageRows.enumerated()), id: \.offset) { rowIdx, rowCells in
                if rowIdx > 0 { Divider().overlay(CommaTheme.borderSecondary) }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ForEach(0..<max(columns.count, rowCells.count), id: \.self) { colIdx in
                        let colAlign = columnAlignment(aligns, index: colIdx)
                        let cell = colIdx < rowCells.count ? rowCells[colIdx] : .null
                        renderTableCell(cell)
                            .frame(maxWidth: .infinity, alignment: colAlign)
                    }
                }
                .padding(.vertical, 5)
            }

            if totalPages > 1 {
                HStack(spacing: 4) {
                    Text(verbatim: "\(currentPage + 1) / \(totalPages)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(CommaTheme.textTertiary)
                    Spacer(minLength: 0)
                    Button {
                        context.localPages.wrappedValue[pageKey] = max(0, currentPage - 1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                            .frame(width: 28, height: 28)
                            .background(CommaTheme.bgTertiary, in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(currentPage == 0)
                    .opacity(currentPage == 0 ? 0.35 : 1)
                    .accessibilityLabel(String(localized: "Previous page"))

                    Button {
                        context.localPages.wrappedValue[pageKey] = min(totalPages - 1, currentPage + 1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .frame(width: 28, height: 28)
                            .background(CommaTheme.bgTertiary, in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(currentPage >= totalPages - 1)
                    .opacity(currentPage >= totalPages - 1 ? 0.35 : 1)
                    .accessibilityLabel(String(localized: "Next page"))
                }
                .padding(.vertical, -6)
            }
        }
    }

    @ViewBuilder private func renderTableCell(_ cell: CirValue) -> some View {
        if let obj = cell.objectValue, obj["$expr"] == nil {
            let rawText = context.str(obj["text"])
            let text = rawText.isEmpty ? "—" : rawText
            let mono = obj["mono"]?.boolValue == true
            let tone = CirTone(raw: context.optStr(obj["tone"]))
            let badge = context.optStr(obj["badge"])
            HStack(spacing: 4) {
                Text(verbatim: text)
                    .font(mono ? .caption.monospaced() : .footnote.monospacedDigit())
                    .foregroundStyle(rawText.isEmpty ? CommaTheme.textTertiary : (tone == .neutral ? CommaTheme.textPrimary : tone.foreground))
                    .lineLimit(1)
                if let badge {
                    CirBadgePill(label: badge, tone: tone, status: nil)
                }
            }
        } else {
            let val = context.evalProp(cell)
            let rawText = val.isNull ? "" : (val.numberValue.map(CirVM.formatFiniteNumber) ?? CirVM.toStr(val))
            let text = rawText.isEmpty ? "—" : rawText
            Text(verbatim: text)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(rawText.isEmpty ? CommaTheme.textTertiary : CommaTheme.textPrimary)
                .lineLimit(1)
        }
    }

    private func columnAlignment(_ aligns: [String], index: Int) -> Alignment {
        guard index < aligns.count else { return .leading }
        switch aligns[index] {
        case "right": return .trailing
        case "center": return .center
        default: return .leading
        }
    }

    // MARK: - Tabs (Single-Line Horizontal Scroll + `Tabs.active` + `"\(offset)"` default ID)

    @ViewBuilder private func renderTabs(_ node: CirNode) -> some View {
        let tabEntries: [(origIdx: Int, nodeIdx: Int)] = node.children.enumerated().compactMap { origIdx, idx in
            guard idx >= 0, idx < context.payload.nodes.count,
                  context.payload.nodes[idx].type == .tab,
                  context.when(context.payload.nodes[idx]) else { return nil }
            return (origIdx, idx)
        }
        let bindKey = node.props["bind"]?.stringValue
        let defaultActive = context.optStr(node.props["active"])
        let tabIDs: [String] = tabEntries.map { entry in
            context.optStr(context.payload.nodes[entry.nodeIdx].props["id"]) ?? "\(entry.origIdx)"
        }
        let activeID: String = {
            if let bindKey, let stateVal = context.env.state[bindKey]?.stringValue, tabIDs.contains(stateVal) {
                return stateVal
            }
            if let local = context.localTabs.wrappedValue[nodePath], tabIDs.contains(local) {
                return local
            }
            if let defaultActive, tabIDs.contains(defaultActive) {
                return defaultActive
            }
            return tabIDs.first ?? ""
        }()

        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(tabEntries.enumerated()), id: \.offset) { idx, entry in
                        let tabNode = context.payload.nodes[entry.nodeIdx]
                        let tabID = tabIDs[idx]
                        let label = context.str(tabNode.props["label"] ?? tabNode.props["title"])
                        let badge = context.optStr(tabNode.props["badge"])
                        let selected = tabID == activeID
                        Button {
                            if let bindKey {
                                context.onBindChange(bindKey, .string(tabID), node.onChange, nodePath, context.env.item, context.env.index, true)
                            } else {
                                withAnimation(CommaMotion.stateChange) {
                                    context.localTabs.wrappedValue[nodePath] = tabID
                                }
                                if let onChange = node.onChange {
                                    context.onInvokeHandler(onChange, nodePath, context.env.item, context.env.index, .string(tabID))
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(verbatim: label)
                                    .font(.footnote.weight(.medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                if let badge {
                                    Text(verbatim: badge)
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(CommaTheme.textTertiary)
                                }
                            }
                            .foregroundStyle(selected ? CommaTheme.textPrimary : CommaTheme.textTertiary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(selected ? CommaTheme.bgQuaternary : Color.clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let selectedIdx = tabIDs.firstIndex(of: activeID), selectedIdx < tabEntries.count {
                let entry = tabEntries[selectedIdx]
                CirNodeView(
                    context: context,
                    nodeIndex: entry.nodeIdx,
                    nodePath: "\(nodePath).t\(entry.origIdx)",
                    depth: depth + 1
                )
                .environment(\.cirMetricFontSize, nil)
                .environment(\.cirMetricHideUnit, false)
            }
        }
    }

    // MARK: - Media / LinkCard / Clock / Diff (text / split / interactive swipe) / Collapse

    @ViewBuilder private func renderMedia(_ p: [String: CirValue]) -> some View {
        let aspect: CGFloat? = p["aspectRatio"]?.stringValue.flatMap { raw in
            let parts = raw.split(separator: "/").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 2, parts[1] > 0 else { return nil }
            return CGFloat(parts[0] / parts[1])
        }
        CirMediaImageView(
            src: context.optStr(p["src"]),
            alt: context.optStr(p["alt"]),
            caption: context.optStr(p["caption"]),
            width: p["width"]?.numberValue.map { CGFloat($0) },
            height: p["height"]?.numberValue.map { CGFloat($0) },
            aspectRatio: aspect,
            isTile: context.env.size.isTile,
            store: context.store
        )
    }

    @ViewBuilder private func renderLinkCard(_ p: [String: CirValue]) -> some View {
        let title = context.str(p["title"] ?? p["label"])
        let href = context.str(p["href"] ?? p["url"])
        let detail = context.optStr(p["detail"])
        let domain = context.optStr(p["domain"]) ?? URL(string: href)?.host
        let safeURL: URL? = CirSecurity.isSafeHttpsUrl(href) ? URL(string: href) : nil

        Button {
            if let safeURL { context.onOpenUrl(safeURL) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title.isEmpty ? (domain ?? href) : title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(CommaTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let detail {
                        Text(verbatim: detail)
                            .font(.caption)
                            .foregroundStyle(CommaTheme.textSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    if let domain {
                        Text(verbatim: domain)
                            .font(.caption2)
                            .foregroundStyle(CommaTheme.textTertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CommaTheme.textTertiary)
            }
            .padding(12)
            .background(CommaTheme.bgSecondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(CommaTheme.borderPrimary, lineWidth: 1 / displayScale)
            )
        }
        .buttonStyle(.plain)
        .disabled(safeURL == nil)
    }

    @ViewBuilder private func renderClock(_ p: [String: CirValue]) -> some View {
        let timeMs = p["time"] != nil ? context.num(p["time"], fallback: context.env.nowMs) : context.env.nowMs
        let showSeconds = p["showSeconds"]?.boolValue == true || context.payload.clock == .oneSecond
        let label = context.optStr(p["label"])
        let date = Date(timeIntervalSince1970: timeMs / 1000.0)
        VStack(alignment: .leading, spacing: 2) {
            if let label {
                Text(verbatim: label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(CommaTheme.textTertiary)
            }
            Text(verbatim: Self.formatClock(date, showSeconds: showSeconds))
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(CommaTheme.textPrimary)
                .contentTransition(.numericText())
        }
    }

    @ViewBuilder private func renderDiff(_ node: CirNode) -> some View {
        let p = node.props
        let mode = p["mode"]?.stringValue ?? "text"
        let title = context.optStr(p["title"])
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(verbatim: title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(CommaTheme.textPrimary)
            }
            if mode == "swipe" {
                let beforeLabel = context.optStr(p["beforeLabel"]) ?? String(localized: "Before")
                let afterLabel = context.optStr(p["afterLabel"]) ?? String(localized: "After")
                let bindKey = p["bind"]?.stringValue
                let initialRatio = max(0.05, min(0.95, p["initial"]?.numberValue ?? 0.5))
                let ratio: Double = {
                    if let bindKey, let v = context.env.state[bindKey]?.numberValue, v.isFinite {
                        return max(0.05, min(0.95, v))
                    }
                    return context.localSwipe.wrappedValue[nodePath] ?? initialRatio
                }()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(verbatim: beforeLabel).font(.caption.weight(.medium)).foregroundStyle(CommaTheme.textTertiary)
                        Spacer(minLength: 0)
                        Text(verbatim: afterLabel).font(.caption.weight(.medium)).foregroundStyle(CommaTheme.textTertiary)
                    }
                    ZStack(alignment: .leading) {
                        diffPane(node: node, childSlot: 1, fallbackText: context.str(p["after"]))
                        diffPane(node: node, childSlot: 0, fallbackText: context.str(p["before"]))
                            .mask {
                                GeometryReader { geo in
                                    Rectangle().frame(width: geo.size.width * ratio)
                                }
                            }
                        GeometryReader { geo in
                            let x = geo.size.width * ratio
                            ZStack {
                                Rectangle()
                                    .fill(CommaTheme.brandSolid)
                                    .frame(width: 2)
                                Circle()
                                    .fill(CommaTheme.cardPrimary)
                                    .frame(width: 22, height: 22)
                                    .overlay(Circle().strokeBorder(CommaTheme.brandSolid, lineWidth: 2))
                                    .overlay(
                                        Image(systemName: "chevron.left.chevron.right")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(CommaTheme.brandSolid)
                                    )
                            }
                            .frame(width: 44, height: geo.size.height)
                            .contentShape(Rectangle())
                            .position(x: x, y: geo.size.height / 2)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        guard geo.size.width > 0 else { return }
                                        let next = max(0.05, min(0.95, Double(value.location.x / geo.size.width)))
                                        if let bindKey {
                                            context.onBindChange(bindKey, .number(next), node.onChange, nodePath, context.env.item, context.env.index, false)
                                        } else {
                                            context.localSwipe.wrappedValue[nodePath] = next
                                        }
                                    }
                            )
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(CommaTheme.borderPrimary, lineWidth: 1 / displayScale)
                    )
                }
            } else if mode == "split" {
                let beforeLabel = context.optStr(p["beforeLabel"]) ?? String(localized: "Before")
                let afterLabel = context.optStr(p["afterLabel"]) ?? String(localized: "After")
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: beforeLabel).font(.caption.weight(.medium)).foregroundStyle(CommaTheme.textTertiary)
                        diffPane(node: node, childSlot: 0, fallbackText: context.str(p["before"]))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: afterLabel).font(.caption.weight(.medium)).foregroundStyle(CommaTheme.textTertiary)
                        diffPane(node: node, childSlot: 1, fallbackText: context.str(p["after"]))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                let segments = p["segments"]?.arrayValue ?? []
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                        if let obj = seg.objectValue {
                            let kind = obj["kind"]?.stringValue ?? "same"
                            let text = context.str(obj["text"])
                            let prefix = kind == "add" ? "+ " : (kind == "del" ? "− " : "  ")
                            let fg = kind == "add" ? CommaTheme.successPrimary : (kind == "del" ? CommaTheme.errorPrimary : CommaTheme.textSecondary)
                            let bg = kind == "add" ? CommaTheme.successPrimary.opacity(0.10) : (kind == "del" ? CommaTheme.errorPrimary.opacity(0.10) : Color.clear)
                            Text(verbatim: prefix + text)
                                .font(.caption.monospaced())
                                .foregroundStyle(fg)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(bg, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func diffPane(node: CirNode, childSlot: Int, fallbackText: String) -> some View {
        let isSplit = node.props["mode"]?.stringValue == "split"
        let outerRoom = envScopeRoom > 0 ? envScopeRoom : CirLeadRail.defaultRoom(for: context.env.size)
        let paneRoom = isSplit ? max(1, floor((outerRoom - 8) / 2 - 20)) : max(1, outerRoom - 20)
        Group {
            if node.children.count > childSlot {
                let childIdx = node.children[childSlot]
                let childPath = "\(nodePath).d\(childSlot)"
                let paneLead = CirLeadRail.scopeWidth(
                    payload: context.payload,
                    rootIndex: childIdx,
                    rootPath: childPath,
                    env: context.env,
                    localCollapse: context.localCollapse.wrappedValue,
                    room: paneRoom,
                    includeSelf: true,
                    font: context.leadFont
                )
                CirNodeView(context: context, nodeIndex: childIdx, nodePath: childPath, depth: depth + 1)
                    .environment(\.cirScopeRoom, paneRoom)
                    .environment(\.cirLeadRailWidth, paneLead)
                    .environment(\.cirMetricFontSize, nil)
                    .environment(\.cirMetricHideUnit, false)
            } else {
                Text(verbatim: fallbackText).font(.subheadline).foregroundStyle(CommaTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(CommaTheme.bgSecondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder private func renderCollapse(_ node: CirNode) -> some View {
        let p = node.props
        let label = context.str(p["label"] ?? p["title"])
        let bindKey = p["bind"]?.stringValue
        let defaultOpen = p["open"]?.boolValue == true
        let isOpen: Bool = {
            if let bindKey, let stateVal = context.env.state[bindKey] {
                return CirVM.toBool(stateVal)
            }
            return context.localCollapse.wrappedValue[nodePath] ?? defaultOpen
        }()
        VStack(alignment: .leading, spacing: 8) {
            Button {
                let next = !isOpen
                if let bindKey {
                    context.onBindChange(bindKey, .bool(next), node.onChange, nodePath, context.env.item, context.env.index, true)
                } else {
                    withAnimation(CommaMotion.stateChange) {
                        context.localCollapse.wrappedValue[nodePath] = next
                    }
                    if let onChange = node.onChange {
                        context.onInvokeHandler(onChange, nodePath, context.env.item, context.env.index, .bool(next))
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(verbatim: label)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(CommaTheme.textPrimary)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CommaTheme.textTertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                renderChildrenStack(node, spacing: 8)
                    .environment(\.cirMetricFontSize, nil)
                    .environment(\.cirMetricHideUnit, false)
            }
        }
    }

    // MARK: - Interactive Controls (Toggle / Slider / Stepper / Segmented / Input / Button)

    @ViewBuilder private func renderToggle(_ node: CirNode) -> some View {
        let p = node.props
        let key = p["bind"]?.stringValue ?? ""
        let checked = !key.isEmpty && CirVM.toBool(context.env.state[key] ?? .bool(false))
        let label = context.str(p["label"])
        let note = context.optStr(p["note"])
        Toggle(isOn: Binding(
            get: { checked },
            set: { next in context.onBindChange(key, .bool(next), node.onChange, nodePath, context.env.item, context.env.index, true) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: label).font(.subheadline).foregroundStyle(CommaTheme.textPrimary)
                if let note {
                    Text(verbatim: note).font(.caption).foregroundStyle(CommaTheme.textTertiary)
                }
            }
        }
        .tint(CommaTheme.brandSolid)
    }

    @ViewBuilder private func renderSlider(_ node: CirNode) -> some View {
        let p = node.props
        let key = p["bind"]?.stringValue ?? ""
        let minV = p["min"]?.numberValue ?? 0
        let maxV = max(minV + 0.0001, p["max"]?.numberValue ?? 100)
        let stepV = max(0.0001, p["step"]?.numberValue ?? 1)
        let raw = key.isEmpty ? nil : context.env.state[key]
        let current = max(minV, min(maxV, raw.map(CirVM.toNum) ?? minV))
        let label = context.str(p["label"])
        let unit = context.optStr(p["unit"])
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: label).font(.subheadline).foregroundStyle(CommaTheme.textSecondary)
                Spacer(minLength: 0)
                Text(verbatim: CirVM.formatFiniteNumber(current) + (unit.map { " \($0)" } ?? ""))
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(CommaTheme.textPrimary)
            }
            Slider(
                value: Binding(
                    get: { current },
                    set: { next in context.onBindChange(key, .number(next), node.onChange, nodePath, context.env.item, context.env.index, false) }
                ),
                in: minV...maxV,
                step: stepV
            )
            .tint(CommaTheme.brandSolid)
        }
    }

    @ViewBuilder private func renderStepper(_ node: CirNode) -> some View {
        let p = node.props
        let key = p["bind"]?.stringValue ?? ""
        let minV = p["min"]?.numberValue ?? 0
        let maxV = p["max"]?.numberValue ?? 100
        let stepV = max(0.0001, p["step"]?.numberValue ?? 1)
        let raw = key.isEmpty ? nil : context.env.state[key]
        let current = max(minV, min(maxV, raw.map(CirVM.toNum) ?? minV))
        let label = context.str(p["label"])
        let unit = context.optStr(p["unit"])
        HStack(spacing: 4) {
            Text(verbatim: label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(CommaTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                let next = max(minV, CirVM.cleanNum(current - stepV))
                context.onBindChange(key, .number(next), node.onChange, nodePath, context.env.item, context.env.index, true)
            } label: {
                Image(systemName: "minus")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 32, height: 32)
                    .background(CommaTheme.bgTertiary, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(current <= minV)
            .opacity(current <= minV ? 0.4 : 1)
            .accessibilityLabel("\(label) −")

            Text(verbatim: CirVM.formatFiniteNumber(current) + (unit.map { " \($0)" } ?? ""))
                .font(.headline.monospacedDigit())
                .foregroundStyle(CommaTheme.textPrimary)
                .frame(minWidth: 36)
                .multilineTextAlignment(.center)
                .contentTransition(.numericText())

            Button {
                let next = min(maxV, CirVM.cleanNum(current + stepV))
                context.onBindChange(key, .number(next), node.onChange, nodePath, context.env.item, context.env.index, true)
            } label: {
                Image(systemName: "plus")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(CommaTheme.brandSolid, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(current >= maxV)
            .opacity(current >= maxV ? 0.4 : 1)
            .accessibilityLabel("\(label) +")
        }
    }

    @ViewBuilder private func renderSegmented(_ node: CirNode) -> some View {
        let p = node.props
        let key = p["bind"]?.stringValue ?? ""
        let options: [(value: String, label: String)] = (p["options"]?.arrayValue ?? []).compactMap { raw in
            guard let obj = raw.objectValue, let v = obj["value"]?.stringValue else { return nil }
            return (v, context.str(obj["label"]))
        }
        let current = context.env.state[key]?.stringValue ?? options.first?.value ?? ""
        let label = context.optStr(p["label"])
        VStack(alignment: .leading, spacing: 6) {
            if let label {
                Text(verbatim: label).font(.caption.weight(.medium)).foregroundStyle(CommaTheme.textTertiary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(options, id: \.value) { opt in
                        let selected = opt.value == current
                        Button {
                            context.onBindChange(key, .string(opt.value), node.onChange, nodePath, context.env.item, context.env.index, true)
                        } label: {
                            Text(verbatim: opt.label)
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                                .foregroundStyle(selected ? CommaTheme.textPrimary : CommaTheme.textTertiary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(selected ? CommaTheme.bgQuaternary : Color.clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(CommaTheme.bgSecondary, in: Capsule())
            }
        }
    }

    @ViewBuilder private func renderInput(_ node: CirNode) -> some View {
        let p = node.props
        let key = p["bind"]?.stringValue ?? ""
        let value = key.isEmpty ? "" : CirVM.toStr(context.env.state[key] ?? .string(""))
        let label = context.optStr(p["label"])
        let placeholder = context.optStr(p["placeholder"]) ?? ""
        VStack(alignment: .leading, spacing: 4) {
            if let label {
                Text(verbatim: label).font(.caption.weight(.medium)).foregroundStyle(CommaTheme.textTertiary)
            }
            TextField(placeholder, text: Binding(
                get: { value },
                set: { next in context.onBindChange(key, .string(next), node.onChange, nodePath, context.env.item, context.env.index, false) }
            ))
            .font(.subheadline)
            .foregroundStyle(CommaTheme.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(CommaTheme.bgTertiary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    @ViewBuilder private func renderButton(_ node: CirNode) -> some View {
        if (context.onExpand == nil && context.isExpandOnlyHandler(node.onPress))
            || (context.onRefresh == nil && context.isRefreshOnlyHandler(node.onPress)) {
            EmptyView()
        } else {
            let p = node.props
            let isCopied = context.copiedNodePath.wrappedValue == nodePath
            let label = isCopied ? String(localized: "Copied") : context.str(p["label"])
            let variant = p["variant"]?.stringValue ?? "secondary"
            let hierarchy: CommaButtonStyle.Hierarchy = switch variant {
            case "primary": .primary
            case "ghost", "tertiary": .tertiary
            default: .secondary
            }
            Button {
                context.onInvokeHandler(node.onPress, nodePath, context.env.item, context.env.index, .null)
            } label: {
                Text(verbatim: label)
                    .lineLimit(1)
            }
            .buttonStyle(CommaButtonStyle(hierarchy: hierarchy, compact: true))
        }
    }

    // MARK: - Helpers

    @ViewBuilder private func renderChildren(_ node: CirNode) -> some View {
        let kids = context.resolvedChildren(of: node)
        ForEach(Array(kids.enumerated()), id: \.offset) { idx, entry in
            CirNodeView(
                context: context.withItem(entry.item, index: entry.index),
                nodeIndex: entry.nodeIndex,
                nodePath: "\(nodePath).c\(idx)",
                depth: depth + 1
            )
        }
    }

    @ViewBuilder private func renderChildrenStack(_ node: CirNode, spacing: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            renderChildren(node)
        }
    }

    private func spacingFor(_ token: String) -> CGFloat {
        switch token {
        case "none", "0": 0
        case "xxs": 2
        case "xs": 4
        case "sm": 6
        case "md": 8
        case "lg": 12
        case "xl": 16
        case "2xl": 20
        default: 8
        }
    }

    private static let clockHHMM: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private static let clockHHMMSS: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    private static func formatClock(_ date: Date, showSeconds: Bool) -> String {
        (showSeconds ? clockHHMMSS : clockHHMM).string(from: date)
    }

    private static func formatObservedAt(_ iso: String, nowMs: Double) -> String? {
        let rel = CirVM.formatRelTime(.string(iso), nowMs: nowMs)
        return rel.isEmpty ? nil : rel
    }
}

// MARK: - Supporting Views & Semantic Deduplication

private struct CirListHasLeadingSlotKey: EnvironmentKey {
    static let defaultValue = false
}

private struct CirListMarkerTextKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private struct CirListMarkerKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private struct CirLeadRailWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct CirListEffectiveLeadWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct CirScopeRoomKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct CirHasMeasuredRoomKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct CirInsideSurfaceKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct CirMetricFontSizeKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct CirMetricHideUnitKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    fileprivate var cirListHasLeadingSlot: Bool {
        get { self[CirListHasLeadingSlotKey.self] }
        set { self[CirListHasLeadingSlotKey.self] = newValue }
    }
    fileprivate var cirListMarkerText: String? {
        get { self[CirListMarkerTextKey.self] }
        set { self[CirListMarkerTextKey.self] = newValue }
    }
    fileprivate var cirListMarker: String? {
        get { self[CirListMarkerKey.self] }
        set { self[CirListMarkerKey.self] = newValue }
    }
    fileprivate var cirLeadRailWidth: CGFloat? {
        get { self[CirLeadRailWidthKey.self] }
        set { self[CirLeadRailWidthKey.self] = newValue }
    }
    fileprivate var cirListEffectiveLeadWidth: CGFloat {
        get { self[CirListEffectiveLeadWidthKey.self] }
        set { self[CirListEffectiveLeadWidthKey.self] = newValue }
    }
    fileprivate var cirScopeRoom: CGFloat {
        get { self[CirScopeRoomKey.self] }
        set { self[CirScopeRoomKey.self] = newValue }
    }
    fileprivate var cirHasMeasuredRoom: Bool {
        get { self[CirHasMeasuredRoomKey.self] }
        set { self[CirHasMeasuredRoomKey.self] = newValue }
    }
    fileprivate var cirInsideSurface: Bool {
        get { self[CirInsideSurfaceKey.self] }
        set { self[CirInsideSurfaceKey.self] = newValue }
    }
    fileprivate var cirMetricFontSize: CGFloat? {
        get { self[CirMetricFontSizeKey.self] }
        set { self[CirMetricFontSizeKey.self] = newValue }
    }
    fileprivate var cirMetricHideUnit: Bool {
        get { self[CirMetricHideUnitKey.self] }
        set { self[CirMetricHideUnitKey.self] = newValue }
    }
}

// MARK: - Single-Source List Entry Resolution & True CoreText LeadRail

struct CirListEntry {
    let props: [String: CirValue]
    let onPress: Int?
    let env: CirEnv
    let nodeIndex: Int?
}

enum CirListEntries {
    /// Single source of truth for visible `List` entries (`each -> props["items"] -> children`, `when` filter, `CirLimits.maxListItems` cap).
    static func resolve(payload: CirPayload, node: CirNode, env: CirEnv) -> [CirListEntry] {
        var entries: [CirListEntry] = []
        if let each = node.each {
            let listVal = CirVM.evalExpr(payload, expr: each.listExpr, env: env).value
            if case .array(let items) = listVal,
               each.templateNode >= 0, each.templateNode < payload.nodes.count {
                let tpl = payload.nodes[each.templateNode]
                let lim = min(items.count, CirLimits.maxListItems)
                for i in 0..<lim {
                    var itemEnv = env
                    itemEnv.item = items[i]
                    itemEnv.index = i
                    if let whenRef = tpl.when, !CirVM.toBool(CirVM.evalExpr(payload, expr: whenRef, env: itemEnv).value) {
                        continue
                    }
                    entries.append(CirListEntry(props: tpl.props, onPress: tpl.onPress, env: itemEnv, nodeIndex: each.templateNode))
                }
            }
        } else if let propItems = node.props["items"]?.arrayValue, !propItems.isEmpty {
            let lim = min(propItems.count, CirLimits.maxListItems)
            for i in 0..<lim {
                guard let obj = propItems[i].objectValue else { continue }
                if let rawWhen = obj["when"], !rawWhen.isNull {
                    if !CirVM.toBool(CirVM.evalExpr(payload, expr: CirExprRef.parse(rawWhen), env: env).value) {
                        continue
                    }
                }
                let onPress = obj["onPress"]?.numberValue.flatMap(CirSafeInt.exact)
                entries.append(CirListEntry(props: obj, onPress: onPress, env: env, nodeIndex: nil))
            }
        } else {
            for childIdx in node.children {
                if entries.count >= CirLimits.maxListItems { break }
                guard childIdx >= 0, childIdx < payload.nodes.count else { continue }
                let child = payload.nodes[childIdx]
                if let whenRef = child.when, !CirVM.toBool(CirVM.evalExpr(payload, expr: whenRef, env: env).value) {
                    continue
                }
                entries.append(CirListEntry(props: child.props, onPress: child.onPress, env: env, nodeIndex: childIdx))
            }
        }
        return entries
    }
}

enum CirLeadRail {
    static let minLead: CGFloat = 40
    static let maxSmall: CGFloat = 72
    static let maxRegular: CGFloat = 96
    private static let cacheLimit = 512

    private struct CacheKey: Hashable {
        let text: String
        let pointSizeTenths: Int
        let isBold: Bool
    }

    private final class WidthCache: @unchecked Sendable {
        private let lock = NSLock()
        private var store: [CacheKey: CGFloat] = [:]

        func get(_ key: CacheKey) -> CGFloat? {
            lock.lock()
            defer { lock.unlock() }
            return store[key]
        }

        func set(_ key: CacheKey, value: CGFloat) {
            lock.lock()
            defer { lock.unlock() }
            if store.count >= CirLeadRail.cacheLimit {
                store.removeAll(keepingCapacity: true)
            }
            store[key] = value
        }
    }

    private static let widthCache = WidthCache()

    static func defaultRoom(for size: CirSize) -> CGFloat {
        switch size {
        case .small: 146
        case .medium: 312
        case .large: 312
        case .chat: 360
        case .expanded: 400
        }
    }

    static func scanLimit(for size: CirSize) -> Int {
        switch size {
        case .small: 3
        case .medium: 5
        default: CirLimits.maxListItems
        }
    }

    /// True CoreText font matching SwiftUI `.font(.caption.monospacedDigit())` and Dynamic Type.
    static func captionTabularFont(compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        let desc = base.fontDescriptor.addingAttributes([
            .featureSettings: [[
                UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
            ]]
        ])
        return UIFont(descriptor: desc, size: 0)
    }

    static func measureText(_ text: String, font: UIFont? = nil) -> CGFloat {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        let f = font ?? captionTabularFont()
        let key = CacheKey(
            text: trimmed,
            pointSizeTenths: Int((f.pointSize * 10).rounded()),
            isBold: f.fontDescriptor.symbolicTraits.contains(.traitBold)
        )
        if let cached = widthCache.get(key) {
            return cached
        }
        let w = ceil(NSAttributedString(string: trimmed, attributes: [.font: f]).size().width) + 1
        widthCache.set(key, value: w)
        return w
    }

    static func spanStart(_ lead: String) -> String {
        let trimmed = lead.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: #"^\d{1,2}:\d{2}(?=\s*[-–—~～至])"#, options: .regularExpression) else {
            return trimmed
        }
        return String(trimmed[range])
    }

    static func clampWidth(_ rawWidth: CGFloat, size: CirSize, room: CGFloat) -> CGFloat {
        guard rawWidth > 0 else { return 0 }
        let isSmall = size == .small
        let hardCap = isSmall ? maxSmall : maxRegular
        let ratio: CGFloat = isSmall ? 0.45 : 0.32
        let roomCap = room > 0 ? floor(room * ratio) : hardCap
        let maxLead = max(minLead, min(hardCap, roomCap))
        return max(minLead, min(maxLead, rawWidth))
    }

    private static func evalOptStr(_ payload: CirPayload, _ raw: CirValue?, _ env: CirEnv) -> String? {
        guard let raw, !raw.isNull else { return nil }
        let val: CirValue
        if let obj = raw.objectValue, let exprRaw = obj["$expr"] {
            val = CirVM.evalExpr(payload, expr: CirExprRef.parse(exprRaw), env: env).value
        } else {
            val = raw
        }
        let s = CirVM.toStr(val).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    static func measureEntriesRawWidth(
        payload: CirPayload,
        entries: [CirListEntry],
        size: CirSize,
        font: UIFont? = nil
    ) -> CGFloat {
        let lim = scanLimit(for: size)
        let isSmall = size == .small
        var maxW: CGFloat = 0
        var taken = 0
        for entry in entries {
            if taken >= lim { break }
            if let idx = entry.nodeIndex, idx >= 0, idx < payload.nodes.count, payload.nodes[idx].type != .item {
                continue
            }
            taken += 1
            guard let lead = evalOptStr(payload, entry.props["lead"], entry.env) else { continue }
            let display = isSmall ? spanStart(lead) : lead
            let w = measureText(display, font: font)
            if w > maxW { maxW = w }
        }
        return maxW
    }

    /// Computes the shared `lead` rail width for one alignment scope.
    /// Penetrates `Stack`, `Inset`, matched `Match`, all visible `Tab`s in `Tabs`, and currently open `Collapse`.
    /// Stops at isolated width-splitting boundaries (`Surface`, `Grid`, `Row`, `Diff`).
    static func scopeWidth(
        payload: CirPayload,
        rootIndex: Int,
        rootPath: String,
        env: CirEnv,
        localCollapse: [String: Bool],
        room: CGFloat,
        includeSelf: Bool = false,
        font: UIFont? = nil
    ) -> CGFloat {
        guard rootIndex >= 0, rootIndex < payload.nodes.count else { return 0 }
        var maxRaw: CGFloat = 0
        var visited = 0

        func resolveChildren(_ node: CirNode, _ curEnv: CirEnv) -> [(nodeIndex: Int, item: CirValue, index: Int)] {
            if let each = node.each {
                let listVal = CirVM.evalExpr(payload, expr: each.listExpr, env: curEnv).value
                guard case .array(let items) = listVal else { return [] }
                return items.prefix(CirLimits.maxListItems).enumerated().map { (each.templateNode, $0.element, $0.offset) }
            }
            return node.children.enumerated().map { ($0.element, curEnv.item, curEnv.index) }
        }

        func visitChildren(_ node: CirNode, _ path: String, _ curEnv: CirEnv, _ depth: Int) {
            guard depth <= CirLimits.maxDepth, visited < CirLimits.maxRenderedNodes else { return }
            let kids = resolveChildren(node, curEnv)
            for (idx, entry) in kids.enumerated() {
                var childEnv = curEnv
                childEnv.item = entry.item
                childEnv.index = entry.index
                visitNode(entry.nodeIndex, "\(path).c\(idx)", childEnv, depth + 1)
            }
        }

        func visitNode(_ idx: Int, _ path: String, _ curEnv: CirEnv, _ depth: Int) {
            guard depth <= CirLimits.maxDepth,
                  visited < CirLimits.maxRenderedNodes,
                  idx >= 0, idx < payload.nodes.count else { return }
            visited += 1
            let node = payload.nodes[idx]
            if let whenRef = node.when, !CirVM.toBool(CirVM.evalExpr(payload, expr: whenRef, env: curEnv).value) {
                return
            }
            switch node.type {
            case .item:
                if let lead = evalOptStr(payload, node.props["lead"], curEnv) {
                    let display = curEnv.size == .small ? spanStart(lead) : lead
                    let w = measureText(display, font: font)
                    if w > maxRaw { maxRaw = w }
                }
            case .list:
                let entries = CirListEntries.resolve(payload: payload, node: node, env: curEnv)
                let w = measureEntriesRawWidth(payload: payload, entries: entries, size: curEnv.size, font: font)
                if w > maxRaw { maxRaw = w }
            case .surface, .grid, .row, .diff:
                return
            case .match:
                if let targets = CirMatchResolver.resolve(cases: node.cases, size: curEnv.size) {
                    for (mIdx, childIdx) in targets.enumerated() {
                        visitNode(childIdx, "\(path).m\(mIdx)", curEnv, depth + 1)
                    }
                }
            case .tabs:
                for (tIdx, childIdx) in node.children.enumerated() {
                    guard childIdx >= 0, childIdx < payload.nodes.count else { continue }
                    let tab = payload.nodes[childIdx]
                    guard tab.type == .tab else { continue }
                    if let whenRef = tab.when, !CirVM.toBool(CirVM.evalExpr(payload, expr: whenRef, env: curEnv).value) {
                        continue
                    }
                    visitChildren(tab, "\(path).t\(tIdx)", curEnv, depth + 1)
                }
            case .collapse:
                let bindKey = node.props["bind"]?.stringValue
                let defaultOpen = node.props["open"]?.boolValue == true
                let isOpen: Bool = {
                    if let bindKey, let stateVal = curEnv.state[bindKey] {
                        return CirVM.toBool(stateVal)
                    }
                    return localCollapse[path] ?? defaultOpen
                }()
                if isOpen {
                    visitChildren(node, path, curEnv, depth + 1)
                }
            case .stack, .inset, .tab:
                visitChildren(node, path, curEnv, depth + 1)
            default:
                return
            }
        }

        if includeSelf {
            visitNode(rootIndex, rootPath, env, 0)
        } else {
            visitChildren(payload.nodes[rootIndex], rootPath, env, 0)
        }
        return clampWidth(maxRaw, size: env.size, room: room)
    }
}

/// Clips a single-line Metric horizontally to the proposed width without ellipsizing digits.
private struct CirHorizontalClipLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let ideal = subview.sizeThatFits(ProposedViewSize(width: nil, height: proposal.height))
        let width = proposal.width.map { min(ideal.width, $0) } ?? ideal.width
        return CGSize(width: max(0, width), height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: nil, height: bounds.height)
        )
    }
}

// MARK: - True CoreText Metric Autoshrink & Narrow Grid Column Folding

/// Measures `Metric` values with real CoreText tabular metrics and computes a unified font size
/// across all visible `Metric` nodes in the same `Grid` or `Row` (penetrating `Inset`, `Stack`, and active `Match`,
/// stopping at nested `Grid`, `Row`, `Tabs`, `Surface`, or `Diff`).
enum CirMetricLayout {
    static let fontSteps: [CGFloat] = [36, 30, 24, 20, 18, 15, 13, 12]
    static let minFontSize: CGFloat = 12
    static let emergencyMinFontSize: CGFloat = 7
    static let safetyMargin: CGFloat = 2
    static let unitSpacing: CGFloat = 3
    static let insetHorizontalPadding: CGFloat = 24
    private static let cacheLimit = 512

    struct MetricEntry: Equatable {
        let value: String
        let unit: String?
        let insetPadding: CGFloat
    }

    struct GridPlan: Equatable {
        let effectiveCols: Int
        let colRoom: CGFloat
        let sharedFontSize: CGFloat?
        let hideInlineUnit: Bool
        let isPureMetricGrid: Bool
        let fitsAll: Bool
    }

    struct RowPlan: Equatable {
        let fontSize: CGFloat
        let hideInlineUnit: Bool
        let fitsAll: Bool
    }

    private struct ValueCacheKey: Hashable {
        let text: String
        let pointSizeTenths: Int
        let isBold: Bool
    }

    private final class WidthCache: @unchecked Sendable {
        private let lock = NSLock()
        private var store: [ValueCacheKey: CGFloat] = [:]

        func get(_ key: ValueCacheKey) -> CGFloat? {
            lock.lock()
            defer { lock.unlock() }
            return store[key]
        }

        func set(_ key: ValueCacheKey, value: CGFloat) {
            lock.lock()
            defer { lock.unlock() }
            if store.count >= CirMetricLayout.cacheLimit {
                store.removeAll(keepingCapacity: true)
            }
            store[key] = value
        }
    }

    private static let valueCache = WidthCache()

    static func valueFont(size: CGFloat, compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        let isBold = traits?.legibilityWeight == .bold
        return UIFont.monospacedDigitSystemFont(ofSize: size, weight: isBold ? .bold : .semibold)
    }

    static func unitFont(compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        let isBold = traits?.legibilityWeight == .bold
        return UIFont.systemFont(ofSize: base.pointSize, weight: isBold ? .semibold : .medium)
    }

    static func measureValue(_ text: String, fontSize: CGFloat, traits: UITraitCollection? = nil) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let isBold = traits?.legibilityWeight == .bold
        let key = ValueCacheKey(text: text, pointSizeTenths: Int((fontSize * 10).rounded()), isBold: isBold)
        if let cached = valueCache.get(key) {
            return cached
        }
        let w = ceil(NSAttributedString(string: text, attributes: [.font: valueFont(size: fontSize, compatibleWith: traits)]).size().width)
        valueCache.set(key, value: w)
        return w
    }

    static func measureUnit(_ text: String, traits: UITraitCollection? = nil) -> CGFloat {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        let f = unitFont(compatibleWith: traits)
        let isBold = traits?.legibilityWeight == .bold
        let key = ValueCacheKey(text: "u:\(trimmed)", pointSizeTenths: Int((f.pointSize * 10).rounded()), isBold: isBold)
        if let cached = valueCache.get(key) {
            return cached
        }
        let w = ceil(NSAttributedString(string: trimmed, attributes: [.font: f]).size().width)
        valueCache.set(key, value: w)
        return w
    }

    static func maxFontSize(for size: CirSize, cols: Int) -> CGFloat {
        if size == .small || cols >= 2 { return 24 }
        return 30
    }

    private static func evalProp(_ payload: CirPayload, _ raw: CirValue?, _ env: CirEnv) -> CirValue {
        guard let raw else { return .null }
        if let obj = raw.objectValue, let exprRaw = obj["$expr"] {
            return CirVM.evalExpr(payload, expr: CirExprRef.parse(exprRaw), env: env).value
        }
        return raw
    }

    private static func evalOptStr(_ payload: CirPayload, _ raw: CirValue?, _ env: CirEnv) -> String? {
        guard let raw, !raw.isNull else { return nil }
        let s = CirVM.toStr(evalProp(payload, raw, env)).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private static func resolvedChildren(_ payload: CirPayload, _ node: CirNode, _ env: CirEnv) -> [(nodeIndex: Int, item: CirValue, index: Int)] {
        if let each = node.each {
            let listVal = CirVM.evalExpr(payload, expr: each.listExpr, env: env).value
            guard case .array(let items) = listVal else { return [] }
            return items.prefix(CirLimits.maxListItems).enumerated().map { (each.templateNode, $0.element, $0.offset) }
        }
        return node.children.enumerated().map { ($0.element, env.item, env.index) }
    }

    static func collectGridMetrics(
        payload: CirPayload,
        gridNode: CirNode,
        env: CirEnv
    ) -> (metrics: [MetricEntry], isPureMetricGrid: Bool) {
        var metrics: [MetricEntry] = []
        var isPure = true
        var visited = 0

        func visit(_ idx: Int, _ curEnv: CirEnv, _ insetPad: CGFloat, _ depth: Int) {
            guard depth <= CirLimits.maxDepth,
                  visited < CirLimits.maxRenderedNodes,
                  idx >= 0, idx < payload.nodes.count else { return }
            visited += 1
            let node = payload.nodes[idx]
            if let whenRef = node.when, !CirVM.toBool(CirVM.evalExpr(payload, expr: whenRef, env: curEnv).value) {
                return
            }
            switch node.type {
            case .metric:
                let rawVal = evalProp(payload, node.props["value"], curEnv)
                let displayVal = rawVal.numberValue.map(CirVM.formatFiniteNumber) ?? CirVM.toStr(rawVal)
                let unit = evalOptStr(payload, node.props["unit"], curEnv)
                metrics.append(MetricEntry(value: displayVal, unit: unit, insetPadding: insetPad))
            case .inset:
                for entry in resolvedChildren(payload, node, curEnv) {
                    var childEnv = curEnv
                    childEnv.item = entry.item
                    childEnv.index = entry.index
                    visit(entry.nodeIndex, childEnv, insetPad + insetHorizontalPadding, depth + 1)
                }
            case .stack:
                for entry in resolvedChildren(payload, node, curEnv) {
                    var childEnv = curEnv
                    childEnv.item = entry.item
                    childEnv.index = entry.index
                    visit(entry.nodeIndex, childEnv, insetPad, depth + 1)
                }
            case .match:
                if let targets = CirMatchResolver.resolve(cases: node.cases, size: curEnv.size) {
                    for childIdx in targets {
                        visit(childIdx, curEnv, insetPad, depth + 1)
                    }
                }
            case .grid, .row, .tabs, .surface, .diff:
                isPure = false
                return
            default:
                isPure = false
                return
            }
        }

        for entry in resolvedChildren(payload, gridNode, env) {
            var childEnv = env
            childEnv.item = entry.item
            childEnv.index = entry.index
            visit(entry.nodeIndex, childEnv, 0, 0)
        }
        return (metrics, isPure && !metrics.isEmpty)
    }

    private static func fitEntries(
        _ entries: [MetricEntry],
        colRoom: CGFloat,
        maxSize: CGFloat,
        includeUnit: Bool,
        traits: UITraitCollection? = nil
    ) -> (fontSize: CGFloat, fitsAll: Bool) {
        for step in fontSteps where step <= maxSize {
            var allFit = true
            for entry in entries {
                let avail = max(1, colRoom - entry.insetPadding - safetyMargin)
                var needed = measureValue(entry.value, fontSize: step, traits: traits)
                if includeUnit, let unit = entry.unit, !unit.isEmpty {
                    needed += unitSpacing + measureUnit(unit, traits: traits)
                }
                if needed > avail {
                    allFit = false
                    break
                }
            }
            if allFit {
                return (step, true)
            }
        }
        return (minFontSize, false)
    }

    private static func fitEntriesProportional(
        _ entries: [MetricEntry],
        colRoom: CGFloat,
        includeUnit: Bool,
        traits: UITraitCollection? = nil
    ) -> (fontSize: CGFloat, fitsAll: Bool) {
        var minScale: CGFloat = 1
        for entry in entries {
            let avail = max(1, colRoom - entry.insetPadding - safetyMargin)
            var needed = measureValue(entry.value, fontSize: minFontSize, traits: traits)
            if includeUnit, let unit = entry.unit, !unit.isEmpty {
                needed += unitSpacing + measureUnit(unit, traits: traits)
            }
            if needed > avail {
                minScale = min(minScale, avail / needed)
            }
        }
        var pt = max(emergencyMinFontSize, floor((minFontSize * minScale) * 2) / 2)
        while pt > emergencyMinFontSize {
            var allFit = true
            for entry in entries {
                let avail = max(1, colRoom - entry.insetPadding - safetyMargin)
                var needed = measureValue(entry.value, fontSize: pt, traits: traits)
                if includeUnit, let unit = entry.unit, !unit.isEmpty {
                    needed += unitSpacing + measureUnit(unit, traits: traits)
                }
                if needed > avail {
                    allFit = false
                    break
                }
            }
            if allFit { return (pt, true) }
            pt = max(emergencyMinFontSize, pt - 0.5)
        }
        var fitsAtFloor = true
        for entry in entries {
            let avail = max(1, colRoom - entry.insetPadding - safetyMargin)
            var needed = measureValue(entry.value, fontSize: emergencyMinFontSize, traits: traits)
            if includeUnit, let unit = entry.unit, !unit.isEmpty {
                needed += unitSpacing + measureUnit(unit, traits: traits)
            }
            if needed > avail {
                fitsAtFloor = false
                break
            }
        }
        return (emergencyMinFontSize, fitsAtFloor)
    }

    static func planRow(
        payload: CirPayload,
        rowNode: CirNode,
        env: CirEnv,
        childRoom: CGFloat,
        traits: UITraitCollection? = nil
    ) -> RowPlan? {
        let collected = collectGridMetrics(payload: payload, gridNode: rowNode, env: env)
        guard !collected.metrics.isEmpty else { return nil }
        let hasAnyUnit = collected.metrics.contains { $0.unit != nil }
        let maxSize: CGFloat = 24
        let withUnit = fitEntries(collected.metrics, colRoom: childRoom, maxSize: maxSize, includeUnit: true, traits: traits)
        if withUnit.fitsAll {
            return RowPlan(fontSize: withUnit.fontSize, hideInlineUnit: false, fitsAll: true)
        }
        if hasAnyUnit {
            let withoutUnit = fitEntries(collected.metrics, colRoom: childRoom, maxSize: maxSize, includeUnit: false, traits: traits)
            if withoutUnit.fitsAll {
                return RowPlan(fontSize: withoutUnit.fontSize, hideInlineUnit: true, fitsAll: true)
            }
        }
        let emerg = fitEntriesProportional(collected.metrics, colRoom: childRoom, includeUnit: false, traits: traits)
        return RowPlan(fontSize: emerg.fontSize, hideInlineUnit: hasAnyUnit, fitsAll: emerg.fitsAll)
    }

    static func fitSingle(
        displayValue: String,
        unit: String?,
        room: CGFloat,
        size: CirSize,
        traits: UITraitCollection? = nil
    ) -> (fontSize: CGFloat, hideInlineUnit: Bool, fits: Bool) {
        let entry = MetricEntry(value: displayValue, unit: unit, insetPadding: 0)
        let maxSize = maxFontSize(for: size, cols: 1)
        let withUnit = fitEntries([entry], colRoom: room, maxSize: maxSize, includeUnit: true, traits: traits)
        if withUnit.fitsAll {
            return (withUnit.fontSize, false, true)
        }
        if unit != nil {
            let withoutUnit = fitEntries([entry], colRoom: room, maxSize: maxSize, includeUnit: false, traits: traits)
            if withoutUnit.fitsAll {
                return (withoutUnit.fontSize, true, true)
            }
        }
        let emerg = fitEntriesProportional([entry], colRoom: room, includeUnit: false, traits: traits)
        return (emerg.fontSize, unit != nil, emerg.fitsAll)
    }

    static func planGrid(
        payload: CirPayload,
        gridNode: CirNode,
        env: CirEnv,
        outerRoom: CGFloat,
        gap: CGFloat,
        traits: UITraitCollection? = nil
    ) -> GridPlan {
        let rawCols = CirSafeInt.clamped(gridNode.props["cols"]?.numberValue ?? 2, min: 1, max: 8)
        let initialCols = max(1, min(env.size == .small ? 2 : 4, rawCols))
        let initialColRoom = max(1, floor((outerRoom - gap * CGFloat(initialCols - 1)) / CGFloat(initialCols)))
        let collected = collectGridMetrics(payload: payload, gridNode: gridNode, env: env)
        guard !collected.metrics.isEmpty else {
            return GridPlan(
                effectiveCols: initialCols,
                colRoom: initialColRoom,
                sharedFontSize: nil,
                hideInlineUnit: false,
                isPureMetricGrid: false,
                fitsAll: true
            )
        }

        let hasAnyUnit = collected.metrics.contains { $0.unit != nil }

        func tryCols(_ cols: Int) -> GridPlan? {
            let colRoom = max(1, floor((outerRoom - gap * CGFloat(cols - 1)) / CGFloat(cols)))
            let maxSize = maxFontSize(for: env.size, cols: cols)
            let withUnit = fitEntries(collected.metrics, colRoom: colRoom, maxSize: maxSize, includeUnit: true, traits: traits)
            if withUnit.fitsAll {
                return GridPlan(
                    effectiveCols: cols,
                    colRoom: colRoom,
                    sharedFontSize: withUnit.fontSize,
                    hideInlineUnit: false,
                    isPureMetricGrid: collected.isPureMetricGrid,
                    fitsAll: true
                )
            }
            if hasAnyUnit {
                let withoutUnit = fitEntries(collected.metrics, colRoom: colRoom, maxSize: maxSize, includeUnit: false, traits: traits)
                if withoutUnit.fitsAll {
                    return GridPlan(
                        effectiveCols: cols,
                        colRoom: colRoom,
                        sharedFontSize: withoutUnit.fontSize,
                        hideInlineUnit: true,
                        isPureMetricGrid: collected.isPureMetricGrid,
                        fitsAll: true
                    )
                }
            }
            return nil
        }

        // Stage 1 & 2: requested columns (with unit, then without inline unit).
        if let fit = tryCols(initialCols) { return fit }

        // Stage 3a: 3/4-column Grid containing Metrics overflows at 12pt -> fold to 2 columns.
        if initialCols >= 3, let fit2 = tryCols(2) { return fit2 }

        // Stage 3b: still overflows at 2 columns -> fold to 1 column.
        if initialCols >= 2, let fit1 = tryCols(1) { return fit1 }

        // Stage 4: single-column proportional shrink down to 7pt so digits never ellipsize or clip.
        let finalColRoom = max(1, outerRoom)
        let emerg = fitEntriesProportional(collected.metrics, colRoom: finalColRoom, includeUnit: false, traits: traits)
        return GridPlan(
            effectiveCols: 1,
            colRoom: finalColRoom,
            sharedFontSize: emerg.fontSize,
            hideInlineUnit: hasAnyUnit,
            isPureMetricGrid: collected.isPureMetricGrid,
            fitsAll: emerg.fitsAll
        )
    }
}

enum CirSemanticDedup {
    private static let brandSources: [String: Set<String>] = [
        "github": ["github"],
        "jira": ["jira"],
        "linear": ["linear"],
        "slack": ["slack"],
        "notion": ["notion"],
        "figma": ["figma"],
        "stripe": ["stripe"],
        "google": ["google"],
        "gmail": ["gmail"],
        "google-calendar": ["googlecalendar", "gcal"],
        "google-drive": ["googledrive", "drive"],
        "google-meet": ["googlemeet", "meet"],
        "zoom": ["zoom"],
        "microsoft-teams": ["microsoftteams", "teams"],
        "outlook": ["outlook"],
        "telegram": ["telegram"],
        "wechat": ["wechat", "微信"],
        "feishu": ["feishu", "lark", "飞书"],
        "dropbox": ["dropbox"],
        "hubspot": ["hubspot"],
        "monoid": ["monoid", "stillfail", "still.fail"],
    ]

    private static let statusIconRedundantBadges: [String: Set<String>] = [
        "git-merge": ["merged", "merge"],
        "check-circle": ["done", "ready", "pass", "passed", "ok", "completed"],
        "alert-circle": ["failed", "error", "blocked", "warning"],
    ]

    private static let statusRedundantBadges: [String: Set<String>] = [
        "done": ["done", "completed", "passed", "pass", "ok", "ready", "merged"],
        "waiting": ["waiting", "pending"],
        "active": ["active", "running", "in progress"],
        "todo": ["todo", "open"],
        "failed": ["failed", "error", "blocked", "warning"],
    ]

    static func isRedundantBrandSource(icon: String?, source: String?) -> Bool {
        guard let icon, let source, let names = brandSources[icon.lowercased()] else { return false }
        let norm = source.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        return names.contains(norm)
    }

    static func isRedundantStatusMark(icon: String?, status: String?) -> Bool {
        guard let icon = icon?.lowercased(), let st = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        if (icon == "git-merge" || icon == "check-circle") && st == "done" { return true }
        if icon == "alert-circle" && (st == "waiting" || st == "failed" || st == "blocked") { return true }
        return false
    }

    static func isRedundantStatusBadge(badge: String?, icon: String?, status: String?) -> Bool {
        guard let norm = badge?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !norm.isEmpty else { return false }
        if let icon = icon?.lowercased(), statusIconRedundantBadges[icon]?.contains(norm) == true { return true }
        if let status = status?.lowercased(), statusRedundantBadges[status]?.contains(norm) == true { return true }
        return false
    }
}

private struct CirBadgePill: View {
    let label: String
    let tone: CirTone
    let status: String?

    private var effectiveTone: CirTone {
        if tone != .neutral { return tone }
        switch status?.lowercased() {
        case "done": return .success
        case "waiting": return .warning
        case "failed": return .error
        case "active": return .brand
        default: return .neutral
        }
    }

    var body: some View {
        Text(verbatim: label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(effectiveTone == .neutral ? CommaTheme.textSecondary : effectiveTone.foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(effectiveTone.washBackground, in: Capsule())
            .lineLimit(1)
    }
}

private struct CirStatusGlyph: View {
    let status: String

    var body: some View {
        let (symbol, color): (String, Color) = switch status.lowercased() {
        case "done": ("checkmark.circle.fill", CommaTheme.successPrimary)
        case "active": ("circle.inset.filled", CommaTheme.brandSolid)
        case "waiting": ("clock.fill", CommaTheme.textWarning)
        case "failed": ("exclamationmark.circle.fill", CommaTheme.errorPrimary)
        default: ("circle", CommaTheme.textTertiary)
        }
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(color)
    }
}

/// Renders a brand artwork logo, validated public `https://` App Logo URL, or any glyph from `VIEW_ICONS`.
private struct CirMarkIcon: View {
    let name: String
    let tone: CirTone
    let size: CGFloat

    var body: some View {
        if let brandImg = ProviderArtwork.image(name) {
            Image(uiImage: brandImg)
                .resizable()
                .scaledToFit()
                .foregroundStyle(CommaTheme.textPrimary)
                .frame(width: size, height: size)
        } else if CirSecurity.isSafeHttpsUrl(name), let url = URL(string: name) {
            AsyncImage(url: url) { phase in
                if let img = phase.image {
                    img.resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: max(3, size * 0.2), style: .continuous))
                } else {
                    fallbackSymbol
                }
            }
            .frame(width: size, height: size)
        } else {
            fallbackSymbol
        }
    }

    private var fallbackSymbol: some View {
        Image(systemName: Self.sfSymbol(for: name))
            .font(.system(size: size * 0.88, weight: .medium))
            .foregroundStyle(tone == .neutral ? CommaTheme.textSecondary : tone.foreground)
            .frame(width: size, height: size)
    }

    /// Complete coverage of all 27 `VIEW_ICONS` glyphs in `viewTree.ts` plus common aliases.
    private static func sfSymbol(for name: String) -> String {
        switch name.lowercased() {
        case "sun", "weather": "sun.max.fill"
        case "moon": "moon.fill"
        case "cloud": "cloud.fill"
        case "partly-cloudy": "cloud.sun.fill"
        case "rain": "cloud.rain.fill"
        case "snow": "snowflake"
        case "clock", "timer": "clock"
        case "calendar": "calendar"
        case "location", "map-pin": "mappin.and.ellipse"
        case "bell": "bell.fill"
        case "check": "checkmark"
        case "info": "info.circle.fill"
        case "tag": "tag.fill"
        case "train": "tram.fill"
        case "airplane": "airplane"
        case "car": "car.fill"
        case "shopping-bag": "bag.fill"
        case "git-pr", "git-pull-request", "pr": "arrow.triangle.pull"
        case "git-merge": "arrow.triangle.merge"
        case "git-commit": "circle.fill"
        case "git-branch": "arrow.triangle.branch"
        case "circle-dot": "circle.inset.filled"
        case "file-text", "file", "doc": "doc.text"
        case "users", "people": "person.2.fill"
        case "message-square", "message", "chat": "bubble.left"
        case "check-circle": "checkmark.circle.fill"
        case "alert-circle", "alert", "warning": "exclamationmark.circle.fill"
        case "mail", "email": "envelope"
        case "chart", "trending-up": "chart.line.uptrend.xyaxis"
        case "folder": "folder"
        case "link": "link"
        case "star": "star.fill"
        case "sparkles", "ai": "sparkles"
        case "bolt", "zap": "bolt.fill"
        case "shield": "shield.fill"
        default: "square.grid.2x2"
        }
    }
}
