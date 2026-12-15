import AVKit
import CommaCore
import SwiftUI
import UIKit

/// The call's status line: what is happening, the running duration, or how it ended.
struct CallStatus: View {
    let call: CallController

    var body: some View {
        if let connectedAt = call.connectedAt, call.phase == .connected, !call.endingRequested {
            Text(timerInterval: connectedAt...Date.distantFuture, countsDown: false).monospacedDigit()
        } else {
            Text(label)
        }
    }

    private var label: LocalizedStringKey {
        switch call.phase {
        case .ended, .failed:
            switch call.notice {
            case .microphone?: return "Allow microphone access in Settings, then try again."
            case .output?: return "Could not change audio output."
            case nil: break
            }
            guard call.phase == .failed else { return Self.ended(call) }
            switch call.result {
            case .busy?, .unavailable?: return "Call not connected"
            case .disabled?: return "Voice calls are disabled for this workspace."
            case .interrupted?: return "Call interrupted"
            default: return "Call failed"
            }
        case .ending: return "Ending…"
        default: return call.endingRequested ? "Ending…" : "Calling…"
        }
    }

    private static func ended(_ call: CallController) -> LocalizedStringKey {
        guard let start = call.connectedAt, let end = call.endedAt else { return "Call ended" }
        return "\(CallDuration.format(end.timeIntervalSince(start))) · Call ended"
    }
}

// MARK: Page

/// Laid out at the window's full size by `CallSurfaceController`, which passes the safe area in.
///
/// One view tree serves the voice call and the split call with a computer's screen. The Computer button and the
/// stage are one surface: tapping the button grows it into the stage while the call slides down (portrait) or right
/// (landscape) and its controls shrink, as a FaceTime call opens its video; closing the stage folds it back. Every
/// element keeps its identity, so a tap in the middle of the motion springs on from where things are.
struct CallPage: View {
    let call: CallController
    let insets: EdgeInsets
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var stageSpace
    /// The top of the call's controls, on screen; the floating task card keeps above it.
    @State private var controlsTop: CGFloat = 0
    @State private var showsTasks = false

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 640
            let landscape = proxy.size.width > proxy.size.height
            // Another account signed in sees no computer of the call's: neither its stage nor its button.
            let split = call.cuaScreenActive && call.scopeIsCurrent
            let showsComputer = split || (call.quickControlEnabled && call.scopeIsCurrent && call.activeComputer != nil && call.busy)
            ZStack {
                page(width: proxy.size.width, compact: compact, landscape: landscape, split: split, showsComputer: showsComputer)
                if showsComputer {
                    CallCUAShell(call: call, split: split)
                        .matchedGeometryEffect(id: CallStageID.shell, in: stageSpace, properties: .frame, isSource: false)
                        .transition(.modifier(active: CallReveal(progress: 0, scale: 0.5), identity: CallReveal(progress: 1, scale: 0.5)))
                }
            }
            // Left and right insets go inside, so a card stashed on a side reaches the screen's own edge in landscape.
            .padding(.top, insets.top).padding(.bottom, insets.bottom).frame(maxWidth: .infinity, maxHeight: .infinity)
            // The work floats as a picture-in-picture card between the top bar and the controls.
            .overlay {
                // Stays mounted while the page shows; the card itself comes and goes with the work (`visible`).
                if controlsTop > 0 {
                    CallTaskPipHost(call: call, visible: call.showsWorkCard && !split && call.expanded && call.scopeIsCurrent,
                                    area: CGRect(x: insets.leading + 12, y: insets.top + 52,
                                                 width: proxy.size.width - insets.leading - insets.trailing - 24,
                                                 height: max(0, controlsTop - 12 - insets.top - 52))) {
                        // Only delegated work has a list; thinking alone opens nothing.
                        if call.canShowTasks { showsTasks = true }
                    }
                }
            }
            // Up only while there is delegated work and the page shows; it closes itself otherwise.
            .sheet(isPresented: Binding(get: { showsTasks && call.expanded && !split && call.canShowTasks },
                                        set: { showsTasks = $0 })) {
                CallTasksSheetRoot(call: call) { showsTasks = false }
            }
            .onChange(of: call.visibleDelegations.isEmpty) { _, empty in if empty { showsTasks = false } }
            .background(CommaTheme.bgPrimary)
            .animation(reduceMotion ? .easeInOut(duration: 0.22) : .spring(duration: 0.46, bounce: 0.1), value: split)
        }
        .accessibilityAction(.escape) { call.expanded = false }
        .onTapGesture { if !call.busy { call.dismiss() } }
    }

    /// Portrait stacks the top bar, the stage, the call and its controls; landscape puts the stage left of the call.
    /// The stage slot only reserves space: the shell above follows it.
    private func page(width: CGFloat, compact: Bool, landscape: Bool, split: Bool, showsComputer: Bool) -> some View {
        let side = split && landscape
        let controlSide: CGFloat = side ? 56 : split ? (compact ? 58 : 64) : (compact ? 64 : CallControlSize.page)
        // The column's own sides keep clear of the notch; with the stage beside it, the whole row does.
        let sides = EdgeInsets(top: 0, leading: side ? 0 : insets.leading, bottom: 0, trailing: side ? 0 : insets.trailing)
        return HStack(spacing: 12) {
            if side { stageSlot.padding(.vertical, 8) }
            VStack(spacing: 0) {
                topBar(split: split, showsComputer: showsComputer).padding(sides)
                if split && !side { stageSlot.padding(.horizontal, 12).padding(sides) }
                ScrollView(.vertical, showsIndicators: false) {
                    identity(row: split, compact: compact, avatar: split ? (side ? 44 : 46) : (compact ? 60 : 112))
                    .padding(.vertical, split ? 0 : (compact ? 8 : 24))
                    .padding(sides)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.center, for: .alignment)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: split && !side ? (compact ? 76 : 86) : nil)
                controlsRow(side: controlSide)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { controlsTop = $0 }
                    .padding(.horizontal, side ? 0 : 24)
                    .padding(sides)
                    .padding(.top, compact || split ? 8 : 0)
                    .padding(.bottom, side ? 8 : split ? (compact ? 10 : 18) : (compact ? 12 : 40))
            }
            .frame(width: side ? 248 : nil)
        }
        .padding(.horizontal, side ? 12 : 0)
        .padding(.leading, side ? insets.leading : 0).padding(.trailing, side ? insets.trailing : 0)
    }

    private var stageSlot: some View {
        Color.clear
            .matchedGeometryEffect(id: CallStageID.shell, in: stageSpace)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
            .transition(.identity)
    }

    private func topBar(split: Bool, showsComputer: Bool) -> some View {
        HStack(spacing: 0) {
            minimizeButton
            Spacer(minLength: 0)
            if showsComputer {
                // Where the shell rests as the Computer button.
                CallComputerLabel().hidden()
                    .matchedGeometryEffect(id: split ? CallStageID.button : CallStageID.shell, in: stageSpace)
                    .padding(.trailing, 8)
            }
        }
        .padding(.horizontal, 8)
    }

    private var minimizeButton: some View {
        Button { call.expanded = false } label: {
            CallSymbol("arrow.down.right.and.arrow.up.left", size: 20)
                .foregroundStyle(CommaTheme.textPrimary).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle()).accessibilityLabel("Minimize call").accessibilityIdentifier("minimizeCall")
    }

    private func controlsRow(side: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            CallMuteButton(call: call, style: .page, side: side).frame(maxWidth: .infinity)
            CallEndButton(call: call, style: .page, side: side).frame(maxWidth: .infinity)
            CallOutputButton(call: call, style: .page, side: side).frame(maxWidth: .infinity)
        }
    }

    /// The avatar over the name and status, or beside them in a row under the stage.
    private func identity(row: Bool, compact: Bool, avatar: CGFloat) -> some View {
        let outer = row ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 0))
        let text = row ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(VStackLayout(spacing: 0))
        return outer {
            CallAvatar(level: call.agentLevel, size: avatar)
            text {
                // Name and timer keep one font each and scale to the row's size, so a turn in mid-motion moves them as
                // plain geometry instead of re-setting text.
                Text(verbatim: "Comma").font(.title3.weight(.semibold)).foregroundStyle(CommaTheme.textPrimary)
                    .scaleEffect(row ? 17.0 / 20 : 1, anchor: .topLeading)
                    .padding(.top, row ? 0 : (compact ? 10 : 28))
                CallStatus(call: call).font(.body).foregroundStyle(CommaTheme.textSecondary)
                    .multilineTextAlignment(row ? .leading : .center)
                    .scaleEffect(row ? 15.0 / 17 : 1, anchor: .topLeading)
                    .padding(.top, row ? 0 : (compact ? 4 : 6)).padding(.horizontal, row ? 0 : (compact ? 12 : 32))
                    .accessibilityIdentifier("callStatus")
            }
        }
    }
}

private enum CallStageID: Hashable { case shell, button }

/// Fades content in over `range` of `progress` and grows it from `scale`. With the default range the opacity follows
/// the scale: zero at half size or less, one at full size.
private struct CallReveal: ViewModifier, @preconcurrency Animatable {
    var progress: CGFloat
    var range: ClosedRange<CGFloat> = 0...1
    var scale: CGFloat = 1
    var anchor: UnitPoint = .center
    var animatableData: CGFloat { get { progress } set { progress = newValue } }

    func body(content: Content) -> some View {
        let t = min(max((progress - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
        content.opacity(t).scaleEffect(scale + (1 - scale) * t, anchor: anchor)
    }
}

private struct CallComputerLabel: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "desktopcomputer").font(.system(size: 14, weight: .medium))
            Text("Computer").font(.footnote.weight(.semibold)).lineLimit(1)
        }
        .foregroundStyle(CommaTheme.textPrimary)
        .padding(.horizontal, 14).frame(height: 36)
    }
}

/// The Computer button and the live stage, one surface laid out at whatever frame it follows. The stage's picture
/// shows only past half the morph, and its controls only once it has landed, so nothing is drawn squeezed.
private struct CallCUAShell: View {
    let call: CallController
    let split: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let progress: CGFloat = split ? 1 : 0
        let shape = RoundedRectangle(cornerRadius: split ? 20 : 18, style: .continuous)
        // The surface takes exactly the frame it follows; what it holds never sizes it.
        Color(hex: 0x111214).modifier(CallReveal(progress: progress, range: 0.12...0.5))
            .overlay {
                CallCUAScreenStage(call: call, landed: split)
                    .modifier(CallReveal(progress: progress, range: 0.5...1, scale: reduceMotion ? 1 : 0.94))
                    .allowsHitTesting(split)
                    .accessibilityHidden(!split)
            }
            .overlay {
                Button { call.activateCUAScreen() } label: {
                    CallComputerLabel().fixedSize().frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(shape)
                }
                .buttonStyle(GlassButtonStyle(scale: 0.96))
                .modifier(CallReveal(progress: 1 - progress, range: 0.8...1))
                .allowsHitTesting(!split)
                .accessibilityHidden(split)
                .accessibilityIdentifier("callActivateCUA")
            }
            .clipShape(shape)
            .commaGlass(in: shape, interactive: !split, shown: !split)
            .overlay(shape.stroke(CommaTheme.borderPrimary.opacity(split ? 0.45 : 0), lineWidth: 0.5))
    }
}

// MARK: Bubble

/// The minimized call: the avatar over its duration, beside the work it leads with, or the open computer's live screen
/// with its duration and work. `CallSurfaceController` sizes it for `layout`, draws its background and takes its taps.
struct CallBubbleFace: View {
    let call: CallController
    let layout: CallBubbleLayout

    var body: some View {
        // Another account's work or screen leaves at once: not even a fade shows it.
        let own = call.scopeIsCurrent
        let shown = own ? layout : .call
        ZStack {
            switch shown {
            case .call:
                VStack(spacing: 6) {
                    CallAvatarSmall(level: call.agentLevel, working: own && call.hasActiveWork)
                    timer.font(.system(size: 12, weight: .medium)).foregroundStyle(CommaTheme.textPrimary)
                }
                .padding(.horizontal, 4)
                .transition(.opacity)
            case .work: work.transition(.opacity)
            case .screen: screen.transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(own ? .easeInOut(duration: 0.2) : nil, value: shown)
        // Only the surface takes touches: a tap expands the call and never reaches the computer.
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Expand call")
        .accessibilityValue(own && call.hasActiveWork ? Text("Working…") : Text(verbatim: ""))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { call.expanded = true }
        .accessibilityIdentifier("callBubble")
    }

    private var timer: some View {
        Group {
            if let start = call.connectedAt {
                Text(timerInterval: start...(call.endedAt ?? Date.distantFuture), countsDown: false)
            } else {
                Text(verbatim: "0:00")
            }
        }
        .monospacedDigit()
    }

    private var work: some View {
        let all = CallWorkStatus.all(call)
        return HStack(spacing: 10) {
            CallAvatarSmall(level: call.agentLevel, working: false)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    CallWorkGlyph(state: all[0].state, size: 12, tint: CommaTheme.textPrimary).frame(width: 14, height: 14)
                    Text(verbatim: all[0].title).font(.footnote.weight(.semibold)).foregroundStyle(CommaTheme.textPrimary).lineLimit(1)
                }
                HStack(spacing: 6) {
                    timer.font(.caption.weight(.medium)).foregroundStyle(CommaTheme.textSecondary)
                    Spacer(minLength: 4)
                    if all.count > 1 { count(all.count, color: CommaTheme.textSecondary, fill: CommaTheme.textPrimary.opacity(0.08)) }
                }
                .frame(height: 18)
            }
        }
        .padding(.leading, 14).padding(.trailing, 12)
    }

    /// The picture fills the bubble; the call's duration sits in its corner and the work it leads with along its foot.
    private var screen: some View {
        Color(hex: 0x111214)
            .overlay { picture }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 5) {
                    Circle().fill(Color(hex: 0x34C759)).frame(width: 6, height: 6)
                    timer
                }
                .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 8).frame(height: 22)
                .background(Color.black.opacity(0.55), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.5))
                .padding(6)
            }
            .overlay(alignment: .bottom) {
                if call.hasVisibleWork {
                    let all = CallWorkStatus.all(call)
                    HStack(spacing: 6) {
                        CallWorkGlyph(state: all[0].state, size: 11, tint: .white).frame(width: 14, height: 14)
                        Text(verbatim: all[0].title).font(.caption2.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                        Spacer(minLength: 4)
                        if all.count > 1 { count(all.count, color: .white, fill: .white.opacity(0.18)) }
                    }
                    .padding(.leading, 7).padding(.trailing, 4).frame(height: 26)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.5))
                    .environment(\.colorScheme, .dark)
                    .padding(6)
                    .transition(.opacity)
                }
            }
    }

    /// The stream the page's stage shows; the bubble holds its picture while the page is away.
    @ViewBuilder
    private var picture: some View {
        if let model = call.screenModel {
            PhoneMeshScreenView(model: model, shows: call.screenInBubble).id(ObjectIdentifier(model))
        } else if call.lostComputer != nil {
            Image(systemName: "desktopcomputer.trianglebadge.exclamationmark").font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
        } else {
            #if DEBUG
            if call.previewScreenActive {
                // The fixture's desktop past its own inset, as a stream fills the bubble.
                CallCUAPreviewDesktop().frame(width: 400, height: 250).scaleEffect(0.52).frame(width: 200, height: 125)
            } else {
                ProgressView().tint(.white)
            }
            #else
            ProgressView().tint(.white)
            #endif
        }
    }

    private func count(_ value: Int, color: Color, fill: Color) -> some View {
        Text(verbatim: "\(value)").font(.caption2.weight(.bold)).monospacedDigit().foregroundStyle(color)
            .padding(.horizontal, 6).frame(minWidth: 18, minHeight: 18).background(fill, in: Capsule())
    }
}

private struct CallAvatarSmall: View {
    let level: Double
    let working: Bool
    var body: some View {
        ZStack {
            CallRipples(level: level, size: 34, spread: 0.6)
            Circle().fill(CommaTheme.bgTertiary).frame(width: 34, height: 34)
            CommaMark(size: 18).foregroundStyle(CommaTheme.textPrimary)
            if working {
                Circle().fill(CommaTheme.brandSolid).frame(width: 8, height: 8)
                    .overlay(Circle().stroke(CommaTheme.cardPrimary, lineWidth: 1.5)).offset(x: 13, y: -13)
            }
        }
        .frame(width: 40, height: 40)
        .accessibilityHidden(true)
    }
}

/// What the work card and the stage's task bar say about one piece of the call's work: by default the one it leads
/// with, or the work it is doing before anything is delegated.
struct CallWorkStatus: Identifiable {
    /// `idle`: nothing runs and no finished task is known, so nothing claims to be working.
    enum State: Equatable { case thinking, working, done, failed, stopped, idle }
    let delegation: VoiceDelegation?
    let state: State
    /// Why stopping failed; shown before the summary.
    let error: String?
    var id: String { delegation?.id ?? "" }

    /// Every visible delegation, or the call's own work when there is none.
    @MainActor static func all(_ call: CallController) -> [CallWorkStatus] {
        let visible = call.visibleDelegations
        if !visible.isEmpty { return visible.map { CallWorkStatus(call: call, delegation: $0) } }
        // The card stays once shown: between tasks it shows what the call is doing, or the last task.
        guard !call.hasActiveWork, let last = call.lastDelegation, !last.status.isActive else { return [CallWorkStatus(call: call)] }
        return [CallWorkStatus(call: call, delegation: last)]
    }

    @MainActor init(call: CallController) { self.init(call: call, delegation: call.activeDelegation) }

    @MainActor init(call: CallController, delegation: VoiceDelegation?) {
        self.delegation = delegation
        error = delegation?.taskID.flatMap { call.stopErrors[$0] }
        if let delegation, !delegation.status.isActive, let taskID = delegation.taskID, call.stoppedTaskIDs.contains(taskID) {
            state = .stopped
        } else {
            switch delegation?.status {
            case .done?: state = .done
            case .failed?: state = .failed
            default:
                if delegation == nil && !call.hasActiveWork { state = .idle }
                else { state = call.workState == .thinking ? .thinking : .working }
            }
        }
    }

    var label: LocalizedStringResource {
        switch state {
        case .stopped: "Stopped"
        case .done: "Done"
        case .failed: "Task failed"
        case .thinking: "Thinking…"
        case .working: "Working…"
        case .idle: "No tasks"
        }
    }

    /// The task's title, or what it is doing when it has none.
    var title: String { delegation?.taskTitle ?? String(localized: label) }
}

/// Stopped, done, failed or a spinner, at `size` points.
struct CallWorkGlyph: View {
    let state: CallWorkStatus.State
    let size: CGFloat
    let tint: Color

    var body: some View {
        switch state {
        case .stopped: Image(systemName: "stop.circle.fill").font(.system(size: size, weight: .medium)).foregroundStyle(tint.opacity(0.7))
        case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: size, weight: .medium)).foregroundStyle(CommaTheme.successPrimary)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: size - 1, weight: .medium)).foregroundStyle(CommaTheme.attention)
        case .thinking, .working: ProgressView().controlSize(size < 16 ? .mini : .small).tint(tint)
        case .idle: Image(systemName: "checklist").font(.system(size: size - 1, weight: .medium)).foregroundStyle(tint.opacity(0.5))
        }
    }
}

// MARK: Controls

/// Live zero-buffer Mesh VNC stage shown in the upper half (portrait) or left half (landscape) during a CUA call.
/// Its controls follow the stage in a beat after it lands and leave at once when it closes.
private struct CallCUAScreenStage: View {
    let call: CallController
    let landed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsTasks = false

    var body: some View {
        ZStack {
            screenContent
            VStack(spacing: 0) {
                topHUD
                Spacer(minLength: 0)
                // Nothing of the call's account shows once another one signs in.
                VStack(spacing: 8) {
                    if call.scopeIsCurrent && (call.hasActiveWork || call.activeDelegation != nil) {
                        taskBar
                    }
                    if call.scopeIsCurrent && call.quickControlEnabled {
                        CallQuickCommandBar(call: call, landed: landed)
                    }
                }
                .modifier(CallKeyboardLift())
            }
            .padding(10)
            .animation(reduceMotion ? .easeInOut(duration: 0.22) : landed ? .easeOut(duration: 0.2).delay(0.3) : .easeOut(duration: 0.1)) {
                $0.opacity(landed ? 1 : 0)
            }
        }
        // Up only while the stage shows the call's own account and delegated work; it closes itself otherwise.
        .sheet(isPresented: Binding(get: { showsTasks && landed && call.expanded && call.canShowTasks },
                                    set: { showsTasks = $0 })) {
            CallTasksSheetRoot(call: call) { showsTasks = false }
        }
        .onChange(of: landed) { _, now in if !now { showsTasks = false } }
        .onChange(of: call.expanded) { _, now in if !now { showsTasks = false } }
        .onChange(of: call.scopeIsCurrent) { _, now in if !now { showsTasks = false } }
        .onChange(of: call.visibleDelegations.isEmpty) { _, empty in if empty { showsTasks = false } }
        .accessibilityIdentifier("callCUAScreenStage")
    }

    /// Nothing of the computer shows while another account is signed in.
    @ViewBuilder
    private var screenContent: some View {
        if !call.scopeIsCurrent {
            Color.clear
        } else if let lost = call.lostComputer {
            offlineView(lost)
        } else if let model = call.screenModel {
            ZStack {
                // A new stream is a new picture layer: rebuild the view for each model, so a switch or a retry never
                // keeps the old one's (now empty) layer on screen.
                PhoneMeshScreenView(model: model, shows: !call.screenInBubble).id(ObjectIdentifier(model))
                if model.phase == .connecting {
                    VStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("Connecting…").font(.footnote).foregroundStyle(.white.opacity(0.8))
                    }
                } else if case .failed(let message) = model.phase {
                    failureView(message)
                } else if model.phase == .unavailable {
                    failureView(String(localized: "Computer is out of reach."))
                }
            }
            .overlay(alignment: .top) {
                if let refused = model.refused, !refused.isEmpty {
                    Text(verbatim: refused).font(.caption2.weight(.medium)).foregroundStyle(.white.opacity(0.9)).lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.black.opacity(0.62), in: Capsule())
                        .padding(.top, 48).padding(.horizontal, 16)
                        .accessibilityIdentifier("callCUARefused")
                }
            }
        } else {
            #if DEBUG
            if call.previewScreenActive {
                CallCUAPreviewDesktop()
            } else {
                ProgressView().tint(.white)
            }
            #else
            ProgressView().tint(.white)
            #endif
        }
    }

    /// The open computer went offline. Its screen stops here; another computer opens only when the user picks it.
    private func offlineView(_ lost: CallController.CallComputer) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "desktopcomputer.trianglebadge.exclamationmark").font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
            Text("\(lost.name.isEmpty ? String(localized: "This computer") : lost.name) is offline.")
                .font(.footnote).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center).padding(.horizontal, 20)
            if !call.availableComputers.isEmpty {
                Menu {
                    ForEach(call.availableComputers) { computer in
                        Button { call.selectCUAComputer(computer.id) } label: { Text(verbatim: computer.name) }
                    }
                } label: {
                    Text("Switch Computer").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 14).frame(height: 32)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                .accessibilityIdentifier("callSwitchComputer")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("callCUAOffline")
    }

    private func failureView(_ message: String) -> some View {
        VStack(spacing: 10) {
            Text(verbatim: message).font(.footnote).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center).padding(.horizontal, 20)
            Button("Retry") { call.retryCUAScreen() }
                .font(.footnote.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 14).frame(height: 32)
                .background(.white.opacity(0.18), in: Capsule())
        }
    }

    private var topHUD: some View {
        HStack(spacing: 8) {
            if call.scopeIsCurrent { computerChip }
            Spacer(minLength: 4)
            let controlling = call.isCUAControlling
            // Control needs a live picture to aim at.
            let controlOff = !call.scopeIsCurrent || call.lostComputer != nil || call.screenModel.map { $0.phase != .live } ?? false
            Button { call.toggleCUAControl() } label: {
                HStack(spacing: 5) {
                    Image(systemName: controlling ? "hand.tap.fill" : "eye.fill").font(.system(size: 11, weight: .semibold))
                    Text(controlling ? "Control" : "Watch").font(.caption.weight(.semibold)).lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10).frame(height: 28)
                .background(controlling ? CommaTheme.brandSolid : Color.black.opacity(0.55), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.5))
            }
            .buttonStyle(TactileButtonStyle())
            .disabled(controlOff)
            .opacity(controlOff ? 0.45 : 1)
            .accessibilityLabel("Screen control")
            .accessibilityValue(controlling ? Text("Control") : Text("Watch"))
            .accessibilityIdentifier("callToggleCUAControl")

            Button { call.deactivateCUAScreen() } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.black.opacity(0.55), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.16), lineWidth: 0.5))
            }
            .buttonStyle(TactileButtonStyle())
            .accessibilityLabel("Close screen")
            .accessibilityIdentifier("callCloseCUA")
        }
    }

    @ViewBuilder
    private var computerChip: some View {
        let label = HStack(spacing: 6) {
            Circle().fill(viaColor).frame(width: 7, height: 7)
            Text(verbatim: call.activeComputer?.name ?? call.lostComputer.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? "Mac").font(.caption.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
            if let viaText {
                Text(viaText).font(.caption2.weight(.medium)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
            }
            if call.availableComputers.count > 1 {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 10).frame(height: 28)
        .background(Color.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.5))

        if call.availableComputers.count > 1 {
            Menu {
                ForEach(call.availableComputers) { computer in
                    Button { call.selectCUAComputer(computer.id) } label: {
                        if computer.id == call.activeComputer?.id { Label(computer.name, systemImage: "checkmark") }
                        else { Text(verbatim: computer.name) }
                    }
                }
            } label: { label }
        } else {
            label
        }
    }

    private var viaColor: Color {
        switch call.screenVia {
        case "direct": Color(hex: 0x34C759)
        case "relay", "salix": CommaTheme.attention
        default: .white.opacity(0.45)
        }
    }

    private var viaText: LocalizedStringKey? {
        switch call.screenVia {
        case "direct": "Direct"
        case "relay", "salix": "Relay"
        default: nil
        }
    }

    /// One line for the leading task. With more, its count opens every task in a sheet, so the picture stays whole.
    private var taskBar: some View {
        let all = CallWorkStatus.all(call)
        return CallTaskRow(call: call, status: all[0], style: .stage, count: all.count > 1 ? all.count : nil) { showsTasks = true }
            .padding(.horizontal, 10).frame(height: 42)
            .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.14), lineWidth: 0.5))
            .accessibilityIdentifier("callTaskBar")
    }
}

/// Typed requests for the open computer (`call.command`), under the stage's task bar. A request that is not taken
/// gives its words back for another try; once taken, its work shows in the task bar with its Stop.
private struct CallQuickCommandBar: View {
    let call: CallController
    let landed: Bool
    @State private var text = ""
    /// The words the field got back from a failed request, while unedited: if that request is taken after all, they go,
    /// so a second tap cannot run it twice.
    @State private var restored: (id: String, text: String)?
    @FocusState private var focused: Bool

    var body: some View {
        let ready = call.canSendQuickCommand
        let state = call.quickCommand?.state
        let sending = state == .sending
        let failed = state == .sendFailed || state == .timedOut
        let typed = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canSend = ready && call.fitsQuickCommand(text)
        VStack(alignment: .leading, spacing: 6) {
            if let notice = notice(state: state, tooLong: ready && typed && !canSend) {
                Label { Text(notice) } icon: { Image(systemName: "exclamationmark.circle.fill") }
                    .font(.caption.weight(.medium)).foregroundStyle(CommaTheme.attention)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.black.opacity(0.62), in: Capsule())
                    .transition(.opacity)
                    .accessibilityIdentifier("callQuickCommandNotice")
            }
            HStack(spacing: 8) {
                TextField(text: $text, prompt: Text("Tell your computer what to do").foregroundStyle(.white.opacity(0.5))) {
                    Text("Request for your computer")
                }
                .font(.subheadline).foregroundStyle(.white).tint(.white)
                .submitLabel(.send).onSubmit(send)
                .focused($focused)
                .disabled(!ready)
                .accessibilityIdentifier("callQuickCommandField")
                Button(action: send) {
                    ZStack {
                        if sending {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: failed ? "arrow.clockwise" : "arrow.up").font(.system(size: 13, weight: .bold))
                        }
                    }
                    // Dark on the amber of a retry, which white does not read on.
                    .foregroundStyle(failed && canSend ? Color.black.opacity(0.85) : .white.opacity(canSend || sending ? 1 : 0.5))
                    .frame(width: 30, height: 30)
                    .background(failed && canSend ? CommaTheme.attention : canSend ? CommaTheme.brandSolid : .white.opacity(0.16), in: Circle())
                }
                .buttonStyle(TactileButtonStyle())
                .disabled(!canSend)
                .accessibilityLabel(failed ? Text("Try again") : Text("Send"))
                .accessibilityIdentifier("callQuickCommandSend")
            }
            .padding(.leading, 14).padding(.trailing, 5).frame(height: 40)
            .background(Color.black.opacity(0.62), in: Capsule())
            .overlay(Capsule().stroke(failed ? CommaTheme.attention.opacity(0.9) : .white.opacity(0.14), lineWidth: failed ? 1 : 0.5))
        }
        .animation(.easeOut(duration: 0.18), value: state)
        .onChange(of: failed) { _, now in
            // The words come back to send again.
            guard now, text.isEmpty, let command = call.quickCommand else { return }
            text = command.text
            restored = (command.id, command.text)
        }
        .onChange(of: call.quickCommand?.id) { _, now in
            // Taken after all, or gone with its computer: its unedited words go with it.
            guard let back = restored, now != back.id else { return }
            if text == back.text { text = "" }
            restored = nil
        }
        .onChange(of: text) { _, now in
            guard let back = restored, now != back.text else { return }
            // Edited: the words are the user's again, and the failed request is done with.
            restored = nil
            if failed { call.clearQuickCommand() }
        }
        .onChange(of: landed) { _, now in if !now { focused = false } }
        .onChange(of: call.expanded) { _, now in if !now { focused = false } }
    }

    private func notice(state: CallController.QuickCommand.State?, tooLong: Bool) -> LocalizedStringKey? {
        if !call.callScopeIsCurrent { return "Switch back to the call’s workspace to type." }
        if call.lostComputer != nil { return "Computer offline." }
        if call.routerCall == false { return "Typed commands are unavailable on this call." }
        if call.routerCall == nil { return "Waiting for the call to accept commands…" }
        if tooLong { return "Too long to send." }
        switch state {
        case .timedOut?: return "Timed out. Check Tasks before retrying."
        case .sendFailed?: return "Not sent. Try again."
        default: return nil
        }
    }

    private func send() {
        restored = nil
        // Words that cannot go now stay in the field.
        guard call.sendQuickCommand(text) else { return }
        text = ""
        // The screen is what to watch once the request is out.
        focused = false
    }
}

/// The call's window lays its page out without keyboard avoidance, so the stage's bottom bars move themselves, by
/// what the keyboard covers of them.
private struct CallKeyboardLift: ViewModifier {
    @State private var keyboard = CGRect.null
    @State private var frame = CGRect.zero

    func body(content: Content) -> some View {
        content
            .offset(y: -lift)
            // Measured outside the offset, so the lift never moves what it is worked out from.
            .background(Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 })
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                withAnimation(.easeOut(duration: 0.25)) { keyboard = end }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                withAnimation(.easeOut(duration: 0.25)) { keyboard = .null }
            }
    }

    /// What the keyboard covers of the bars, and a gap. The call's window fills the screen, so its global space is the
    /// screen's, in which the keyboard's frame comes; a keyboard beside or above the bars (floating, split) lifts nothing.
    private var lift: CGFloat {
        guard !keyboard.isNull, keyboard.height > 0, keyboard.minX < frame.maxX, keyboard.maxX > frame.minX,
              keyboard.maxY > frame.minY else { return 0 }
        return max(0, frame.maxY + 10 - keyboard.minY)
    }
}

/// Every task of the call as a native grouped list: running first, then finished. A row opens its Task or the chat;
/// a running one has Stop beside it and on a swipe, a finished one is dismissed with a swipe. Closes itself once
/// there is none.
/// The call's tasks in a sheet over the call. A Task opens in the same sheet, its conversation pushed over the list,
/// so the call (and its screen) stays as it is underneath; back returns to the list, and dragging down closes both.
struct CallTasksSheetRoot: View {
    let call: CallController
    let close: () -> Void
    /// The Task shown over the list.
    @State var opened: String?
    @State private var detent: PresentationDetent = .medium

    var body: some View {
        NavigationStack {
            CallTasksSheet(call: call, opened: $opened)
                .sheetCloseButton(id: "callTasksClose", close)
                .navigationDestination(item: $opened) { id in CallTaskConversation(call: call, taskID: id) }
        }
        .commaSheet([.medium, .large], selection: $detent)
        // A conversation reads at full height.
        .onChange(of: opened) { _, id in if id != nil { withAnimation { detent = .large } } }
    }
}

/// A delegated Task's conversation, the app's own Task view, opened over the call. It follows the conversation
/// while it is on screen and lets it go when it leaves.
struct CallTaskConversation: View {
    let call: CallController
    let taskID: String
    @State private var pane: ConversationPane?

    var body: some View {
        Group {
            if let pane { PhoneConversationView(store: call.commaStore, pane: pane) } else { Color.clear }
        }
        .background(CommaTheme.bgPrimary)
        .navigationTitle(Text(verbatim: pane?.summary?.title ?? call.delegations.first { $0.taskID == taskID }?.taskTitle ?? ""))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard pane == nil else { return }
            pane = call.taskPane(taskID)
        }
        .onDisappear { if let pane { call.returnTaskPane(pane) }; pane = nil }
        .accessibilityIdentifier("callTaskConversation")
    }
}

struct CallTasksSheet: View {
    let call: CallController
    @Binding var opened: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let all = call.visibleDelegations.map { CallWorkStatus(call: call, delegation: $0) }
        let running = all.filter { $0.delegation?.status.isActive == true }
        let finished = all.filter { $0.delegation?.status.isActive != true }
        List {
            if !running.isEmpty {
                Section("Running") { ForEach(running) { row($0) } }
            }
            if !finished.isEmpty {
                Section("Finished") { ForEach(finished) { row($0) } }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Tasks").navigationBarTitleDisplayMode(.inline)
        .onChange(of: all.isEmpty) { _, empty in if empty { dismiss() } }
        .accessibilityIdentifier("callTasksSheet")
    }

    private func row(_ status: CallWorkStatus) -> some View {
        let delegation = status.delegation
        let taskID = delegation?.taskID
        let active = delegation?.status.isActive == true
        let stopping = taskID.map(call.isStopping) ?? false
        return HStack(spacing: 12) {
            Button { open(taskID) } label: {
                HStack(spacing: 12) {
                    CallWorkGlyph(state: status.state, size: 20, tint: CommaTheme.textPrimary).frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: status.title).font(.body).foregroundStyle(CommaTheme.textPrimary).lineLimit(1)
                        if let error = status.error {
                            Text(verbatim: error).font(.subheadline).foregroundStyle(CommaTheme.errorPrimary).lineLimit(2)
                        } else if let summary = delegation?.summary {
                            Text(verbatim: summary).font(.subheadline).foregroundStyle(CommaTheme.textSecondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(status.label))
            .accessibilityHint(taskID == nil ? Text("Open Chat") : Text("Open Task"))
            if active, let taskID {
                Button(role: .destructive) { Task { await call.stopDelegationTask(taskID) } } label: {
                    if stopping { ProgressView().controlSize(.small) } else { Text("Stop") }
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).tint(.red)
                .disabled(stopping)
                .accessibilityIdentifier("callStopTask")
            } else {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(CommaTheme.textTertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if active, let taskID {
                Button(role: .destructive) { Task { await call.stopDelegationTask(taskID) } } label: { Label("Stop", systemImage: "stop.fill") }
                    .disabled(stopping)
            } else if !active, let delegation {
                Button { call.dismissDelegation(delegation.id) } label: { Label("Dismiss", systemImage: "xmark") }
            }
        }
        .contextMenu {
            Button { open(taskID) } label: {
                taskID == nil ? Label("Open Chat", systemImage: "bubble.left.and.text.bubble.right") : Label("Open Task", systemImage: "arrow.up.right.square")
            }
            if active, let taskID {
                Button(role: .destructive) { Task { await call.stopDelegationTask(taskID) } } label: { Label("Stop", systemImage: "stop.fill") }
                    .disabled(stopping)
            } else if !active, let delegation {
                Button { call.dismissDelegation(delegation.id) } label: { Label("Dismiss", systemImage: "xmark") }
            }
        }
    }

    /// A Task opens over the list, in the sheet; a delegation without one has only the call's chat to show.
    private func open(_ taskID: String?) {
        if let taskID { opened = taskID; return }
        dismiss()
        Task { await call.openChat() }
    }
}

/// One task in a line: its state, title and what it says or why stopping failed, and its own actions. The first line
/// of a list carries the count that opens or closes it.
private struct CallTaskRow: View {
    enum Style { case stage, card }
    let call: CallController
    let status: CallWorkStatus
    let style: Style
    var count: Int?
    var showAll: () -> Void = {}

    var body: some View {
        let delegation = status.delegation
        let stage = style == .stage
        let primary: Color = stage ? .white : CommaTheme.textPrimary
        let secondary: Color = stage ? .white.opacity(0.7) : CommaTheme.textSecondary
        let fill: Color = stage ? .white.opacity(0.18) : CommaTheme.textPrimary.opacity(0.08)
        HStack(spacing: 8) {
            CallWorkGlyph(state: status.state, size: 14, tint: primary).frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: status.title).font(.caption.weight(.semibold)).foregroundStyle(primary).lineLimit(1)
                if let error = status.error {
                    Text(verbatim: error).font(.caption2).foregroundStyle(stage ? Color(hex: 0xFF8A80) : CommaTheme.errorPrimary).lineLimit(1)
                } else if let summary = delegation?.summary {
                    Text(verbatim: summary).font(.caption2).foregroundStyle(secondary).lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(Text(status.label))
            Spacer(minLength: 4)
            if let count {
                Button(action: showAll) {
                    HStack(spacing: 3) {
                        Text(verbatim: "\(count)").font(.caption2.weight(.bold)).monospacedDigit()
                        Image(systemName: "chevron.up").font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(primary).padding(.horizontal, 8).frame(height: 22).background(fill, in: Capsule())
                    .frame(minWidth: 44, minHeight: 36).contentShape(Rectangle())
                }
                .buttonStyle(TactileButtonStyle())
                .accessibilityLabel(Text("Show all tasks"))
                .accessibilityValue(Text(verbatim: "\(count)"))
                .accessibilityIdentifier("callTaskCount")
            }
            if let delegation, let taskID = delegation.taskID {
                pill("Open Task", fill: fill, color: primary, id: "callOpenTask") { Task { await call.openDelegationTask(taskID) } }
                if delegation.status.isActive {
                    let stopping = call.isStopping(taskID)
                    Button { Task { await call.stopDelegationTask(taskID) } } label: {
                        HStack(spacing: 4) {
                            if stopping { ProgressView().controlSize(.mini).tint(.white) }
                            else { Image(systemName: "stop.fill").font(.system(size: 9, weight: .bold)) }
                            Text("Stop").font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.white).padding(.horizontal, 10).frame(height: 26)
                        .background(Color(.systemRed), in: Capsule())
                    }.buttonStyle(TactileButtonStyle()).disabled(stopping).accessibilityIdentifier("callStopTask")
                }
            } else if delegation != nil {
                pill("Open Chat", fill: fill, color: primary, id: "callOpenChat") { Task { await call.openChat() } }
            }
            if let delegation, !delegation.status.isActive {
                Button { call.dismissDelegation(delegation.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(secondary)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.buttonStyle(TactileButtonStyle()).accessibilityLabel("Dismiss").accessibilityIdentifier("callDismissWorkCard")
            }
        }
    }

    private func pill(_ title: LocalizedStringKey, fill: Color, color: Color, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(color)
                .padding(.horizontal, 10).frame(height: 26).background(fill, in: Capsule())
        }.buttonStyle(TactileButtonStyle()).accessibilityIdentifier(id)
    }
}

#if DEBUG
/// Lightweight macOS desktop stage placeholder used only in offline Debug screenshot previews.
private struct CallCUAPreviewDesktop: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x1A2438), Color(hex: 0x121722), Color(hex: 0x1E293B)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "apple.logo").font(.system(size: 10))
                    Text(verbatim: "Keynote").font(.system(size: 10, weight: .semibold))
                    Text(verbatim: "File   Edit   Export").font(.system(size: 10)).opacity(0.7)
                    Spacer()
                    Text(verbatim: "10:42").font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.85)).padding(.horizontal, 12).frame(height: 22)
                .background(.black.opacity(0.35))
                Spacer(minLength: 16)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Circle().fill(Color(hex: 0xFF5F56)).frame(width: 8, height: 8)
                        Circle().fill(Color(hex: 0xFFBD2E)).frame(width: 8, height: 8)
                        Circle().fill(Color(hex: 0x27C93F)).frame(width: 8, height: 8)
                        Spacer()
                        Text(verbatim: "Q4-Board-Deck.key").font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                        Spacer()
                    }
                    HStack(spacing: 10) {
                        VStack(spacing: 6) {
                            ForEach(1..<4) { idx in
                                RoundedRectangle(cornerRadius: 4).fill(idx == 2 ? CommaTheme.brandSolid.opacity(0.35) : .white.opacity(0.08))
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(idx == 2 ? CommaTheme.brandSolid : .clear, lineWidth: 1))
                                    .frame(width: 44, height: 28)
                            }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: "Q4 Revenue & Growth").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                            Text(verbatim: "Exporting 18 slides to PDF…").font(.system(size: 10)).foregroundStyle(.white.opacity(0.7))
                            ProgressView(value: 0.68).tint(CommaTheme.brandSolid)
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(12).background(Color(hex: 0x1F2430).opacity(0.95), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.14), lineWidth: 0.5))
                .padding(.horizontal, 20)
                Spacer(minLength: 24)
            }
            Circle().fill(CommaTheme.brandSolid.opacity(0.35)).frame(width: 28, height: 28)
                .overlay(Circle().stroke(.white, lineWidth: 1.5).frame(width: 10, height: 10))
                .offset(x: 68, y: 18)
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 6)
    }
}
#endif

private enum CallControlStyle { case page, card }

private enum CallControlSize { static let page: CGFloat = 80 }

/// A round glass control: an 80 pt circle with its label under it on the page, a 40 pt circle on the card.
/// End is red glass; a control that is on (muted, on the speaker) is dark glass.
private struct CallControl<Glyph: View>: View {
    let style: CallControlStyle
    var pageSide: CGFloat = CallControlSize.page
    let label: LocalizedStringKey
    let active: Bool
    let destructive: Bool
    @ViewBuilder let glyph: () -> Glyph

    var body: some View {
        let side: CGFloat = style == .page ? pageSide : 40
        VStack(spacing: 8) {
            // Drawn at the full-size glyph and scaled, so it shrinks with the circle instead of jumping a point size.
            glyph()
                .scaleEffect(style == .page ? side / CallControlSize.page : 1)
                .foregroundStyle(foreground)
                .frame(width: side, height: side)
                .commaGlass(in: Circle(), interactive: true, tint: tint)
                .contentShape(Circle())
            if style == .page {
                Text(label).font(.footnote).foregroundStyle(CommaTheme.textSecondary).lineLimit(1)
            }
        }
    }

    private var tint: Color? {
        if destructive { return Color(.systemRed) }
        return active ? CommaTheme.textPrimary : nil
    }

    private var foreground: Color {
        if destructive { return .white }
        return active ? CommaTheme.bgPrimary : CommaTheme.textPrimary
    }
}

private struct CallMuteButton: View {
    let call: CallController
    let style: CallControlStyle
    var side: CGFloat = CallControlSize.page

    var body: some View {
        Button { Task { await call.setMuted(!call.muted) } } label: {
            CallControl(style: style, pageSide: side, label: "Mute", active: call.muted, destructive: false) {
                CallSymbol(call.muted ? "mic.slash.fill" : "mic.fill", size: style == .page ? CallControlSize.page * 0.375 : 17)
            }
        }
        .buttonStyle(GlassButtonStyle(scale: 0.92))
        .disabled(!call.busy)
        .accessibilityLabel(call.muted ? Text("Unmute") : Text("Mute"))
        .accessibilityIdentifier("muteCall")
    }
}

private struct CallEndButton: View {
    let call: CallController
    let style: CallControlStyle
    var side: CGFloat = CallControlSize.page

    var body: some View {
        Button { call.hangUp() } label: {
            CallControl(style: style, pageSide: side, label: "End", active: false, destructive: true) {
                CallSymbol("phone.down.fill", size: style == .page ? CallControlSize.page * 0.4 : 17)
            }
        }
        .buttonStyle(GlassButtonStyle(scale: 0.92))
        .disabled(!call.busy)
        .opacity(call.busy ? 1 : 0.4)
        .accessibilityLabel("End call")
        .accessibilityIdentifier("endCall")
    }
}

/// Speaker on or off. With a headset or Bluetooth device the same button opens the system's route picker,
/// which lists every output the call can use.
private struct CallOutputButton: View {
    let call: CallController
    let style: CallControlStyle
    var side: CGFloat = CallControlSize.page

    var body: some View {
        let control = CallControl(style: style, pageSide: side, label: label, active: call.output == .speaker, destructive: false) {
            CallSymbol(glyph, size: style == .page ? CallControlSize.page * 0.375 : 17)
        }
        Group {
            if call.externalOutputs {
                control.overlay(alignment: .top) {
                    RoutePicker().frame(width: style == .page ? side : 40, height: style == .page ? side : 40)
                }
            } else {
                Button { call.setSpeaker(call.output != .speaker) } label: { control }
                    .buttonStyle(GlassButtonStyle(scale: 0.92))
            }
        }
        .disabled(!call.busy)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityAddTraits(call.output == .speaker ? .isSelected : [])
        .accessibilityIdentifier("callOutput")
    }

    private var label: LocalizedStringKey {
        switch call.output {
        case .bluetooth: "Bluetooth"
        case .headphones: "Headphones"
        case .phone: call.externalOutputs ? "iPhone" : "Speaker"
        default: "Speaker"
        }
    }

    private var glyph: String {
        switch call.output {
        case .bluetooth: "airpods"
        case .headphones: "headphones"
        case .phone: call.externalOutputs ? "iphone" : "speaker.wave.2.fill"
        default: "speaker.wave.2.fill"
        }
    }
}

/// The system route picker, invisible over the output button so its own glyph does not show.
private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        picker.backgroundColor = .clear
        return picker
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

// MARK: Chat bar

/// The router chat's Call button: starts a call, or opens the one in progress. Filled while a call is live.
/// Its glyph is Central's, at the 24 pt the bar draws the Remote browser glyph beside it, so both strokes match.
struct CallToolbarButton: View {
    let call: CallController
    @Environment(\.usesVerticalToolbar) private var verticalToolbar

    var body: some View {
        Group {
            // A long press offers Quick Control Computer while it is on.
            if call.quickControlEnabled {
                Menu {
                    Button { Task { await call.startQuickControl() } } label: {
                        Label("Quick Control Computer", systemImage: "desktopcomputer")
                    }
                    .accessibilityIdentifier("startQuickControlComputer")
                } label: { label } primaryAction: { Task { await call.start() } }
            } else {
                Button { Task { await call.start() } } label: { label }
            }
        }
        .accessibilityLabel("Call")
        .accessibilityValue(call.busy ? Text("Call in progress") : Text(verbatim: ""))
        .accessibilityIdentifier("startCall")
    }

    @ViewBuilder private var label: some View {
        let glyph = call.busy ? "central-call-fill" : "central-call"
        if verticalToolbar {
            Label("Call", image: glyph)
        } else {
            CentralIcon(glyph, size: 24)
                .foregroundStyle(call.busy ? .white : CommaTheme.textPrimary)
                .frame(width: 32, height: 32)
                .background(Circle().fill(call.busy ? CommaTheme.brandSolid : .clear))
        }
    }
}
