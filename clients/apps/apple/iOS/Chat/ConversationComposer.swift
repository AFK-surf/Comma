import SwiftUI
import UIKit
import CommaCore

/// The composer: attach button, growing field and Send, and while typing the @ and / menus. It is a view of its
/// own, so typing, the field growing a line and a finger on the + update only the composer, never the transcript
/// above it; the caret and the menus update only their own views.
struct ConversationComposer: View {
    let store: CommaStore
    let pane: ConversationPane
    let focus: FocusState<Bool>.Binding
    let flight: OutgoingFlightController
    /// Picked photos or files are still being read: the + shows progress until they reach the tray.
    let preparing: Bool
    /// The + button's card. Its surface lives on the model rather than in the conversation view, so opening and
    /// closing the card updates only the composer and the overlay.
    let button: AttachmentModel
    var taskActions: TaskDockActions? = nil
    @State private var fieldHeight: CGFloat = 0
    /// A pre-task's prompt is playing its fill wave over the field, which hides its own text meanwhile.
    @State private var fillHidesText = false
    @State private var menu = TriggerMenuModel()
    @State private var dictation = DictationModel()
    /// The hardware Return now pressed holds Shift or Option, which breaks the line rather than sending.
    @State private var returnBreaksLine = false
    /// VoiceOver returns here after a menu pick, instead of jumping from the row that went away.
    @AccessibilityFocusState private var fieldA11yFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    private var canAttach: Bool { !preparing && pane.target != nil && pane.attachmentRoom > 0 }

    /// Send waits for every attachment to upload; a failed one is retried or removed first.
    /// A dictation still on its way holds Send, so its words are not left behind.
    private var canSubmit: Bool {
        pane.canSend && !preparing && !pane.attachmentsBlockSend && !dictation.busy &&
            !(pane.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasDrafts)
    }

    /// Liquid Glass input: a separate attach button beside a field that grows line by line.
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Collapsed, the + sits beside a one-line field. Typing, the field grows into one card around it, as in
            // ChatGPT: the text takes a row of its own above the + and Send, which stay where they were.
            HStack(alignment: .bottom, spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    field
                    plus
                }
                .commaGlassGroup(spacing: 8)
                // The microphone, and while it records the waveform over the collapsed field, which it covers end to
                // end (the field starts 52pt in, past the +). It lies over the glass group, outside it: over one shape
                // inside the group it is drawn under its glass. Idle, only the microphone takes touches; the rest of
                // the row passes them through.
                .overlay(alignment: .bottomTrailing) {
                    DictationControl(model: dictation, phase: dictation.phase, toggle: dictate)
                        .frame(height: 44)
                        .padding(.leading, 52)
                }
                .animation(CommaMotion.composerExpand, value: expanded)
                if let taskActions, let task = store.ownTaskSummary(for: pane) {
                    TaskDockMenu(store: store, task: task, actions: taskActions)
                }
            }
        }
        // A downward drag on the composer puts the keyboard away, as one on the transcript does.
        .gesture(KeyboardSwipeAway(enabled: focus.wrappedValue) { focus.wrappedValue = false })
        .triggerMenu(store: store, pane: pane, model: menu, enabled: expanded && button.surface == nil,
                     returnFocus: { fieldA11yFocused = true })
        .animation(CommaMotion.stateChange, value: hasDrafts)
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 8)
        // The composer never gives up its height: where the conversation has less room than it needs (an empty one
        // in landscape with the keyboard up), the conversation gives way, not the field and its row of buttons.
        .fixedSize(horizontal: false, vertical: true)
        // A panel takes the keyboard's place.
        .onChange(of: button.surface) { _, surface in
            if surface == .camera || surface == .photos { focus.wrappedValue = false }
        }
        // The router keeps this composer across conversations; a caret from the last one never fits the next.
        .onChange(of: ObjectIdentifier(pane)) { _, _ in
            menu.reset()
            dictation.cancel()
        }
        // Leaving the app ends a recording, and its words still arrive; leaving the conversation drops it.
        .onChange(of: scenePhase) { _, phase in if phase != .active, dictation.phase == .recording { dictate() } }
        .onDisappear { dictation.cancel() }
        // Skills are read as the keyboard comes up, so the / menu opens on a loaded list.
        .onChange(of: expanded) { _, now in if now { Task { await store.skills.loadIfStale(store: store) } } }
    }

    /// Held, the + shows its press, and the menu grows out of it on release, as from any button. While dictating it
    /// turns into an ×, which drops the recording, or the transcription, and leaves the draft as it was.
    private var plus: some View {
        Button(action: plusTapped) {
            Group {
                if preparing && !dictation.busy { ProgressView().controlSize(.small) }
                else {
                    // The same glyph turned an eighth: the button keeps its identity, so its glass does not re-lay out.
                    CentralIcon("icon-plus", size: 22)
                        .rotationEffect(.degrees(dictation.busy ? 45 : 0))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: dictation.busy)
                }
            }
            .foregroundStyle(CommaTheme.textPrimary)
            .frame(width: 44, height: 44)
            // Expanded, the + sits inside the card, mirroring Send in the opposite corner. Keeping its glass active
            // inside the container lets it merge smoothly with the card as the card grows across the gap instead of
            // dropping the + circle before the card arrives. Not interactive glass: its touch tracking takes the
            // touch from the button, so the press shows and the menu never opens. `PlusButtonStyle` draws the press.
            .commaGlass(in: Circle().inset(by: expanded ? 3 : 0), shown: {
                if #available(iOS 26.0, *) { return true }
                return !expanded
            }())
            .contentShape(Circle())
        }
        .buttonStyle(PlusButtonStyle(onGlass: !expanded))
        .disabled(!canAttach && !dictation.busy)
        .onChange(of: canAttach, initial: true) { _, now in button.canAttach = now }
        .opacity(canAttach || dictation.busy ? 1 : 0.5)
        // While the card is out it is this button's glass grown into the menu; the two cross-fade on one spring.
        .opacity(button.surface == nil ? 1 : 0)
        .animation(reduceMotion ? AttachmentMotion.reduced : AttachmentMotion.morph, value: button.surface == nil)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            button.liveFrame = frame
            if button.surface != nil { button.pinAnchor() }
        }
        .accessibilityLabel(dictation.busy ? Text("Cancel dictation") : Text("Add attachment"))
    }

    private func plusTapped() {
        if dictation.busy { dictation.cancel() } else { openAttachments() }
    }

    private func openAttachments() {
        button.pinAnchor()
        button.surface = .menu
    }

    /// The composer is expanded while the keyboard is up, and while attachments or Routine items wait in it, which
    /// it holds above the text as ChatGPT's does.
    /// Dictating, it holds its collapsed one-row capsule whatever else is true, and the waveform fills it.
    private var expanded: Bool { !dictation.busy && (focus.wrappedValue || hasDrafts) }
    private var hasDrafts: Bool { !pane.drafts.isEmpty || !pane.draftTexts.isEmpty }
    /// Expanded in a compact height (an iPhone in landscape, where the keyboard leaves about 200pt), the card keeps
    /// to one row, as Messages does there: the text runs between the + and Send, at most two lines, and the
    /// conversation keeps room above it. A menu could not open in that room, so @ and / stay out of the row.
    /// Attachments always stack, since their tiles need the card's height.
    private var inline: Bool { expanded && verticalSizeClass == .compact && !hasDrafts }
    /// Expanded in a regular height, the card stacks the text over a row of buttons.
    private var stacked: Bool { expanded && !inline }
    private var fieldRadius: CGFloat { expanded ? 24 : 22 }

    /// The text and Send on one glass surface. Stacked it measures 92pt with one line, like ChatGPT's: 16pt
    /// above the text, and a 44pt row below it for the + (laid over it), @, / and Send.
    private var field: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(alignment: .leading, spacing: 0) {
                if hasDrafts && !dictation.busy {
                    AttachmentTray(pane: pane)
                        .padding(.top, 10)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9, anchor: .topLeading)))
                }
                TextField("", text: menu.textBinding(for: pane), selection: menu.selectionBinding(for: pane),
                          prompt: Text(pane.suggestionPlaceholder ?? String(localized: pane.replyThread != nil ? "Reply in thread"
                                       : pane.isTask ? "Reply to this task" : "Message Comma"))
                            .foregroundStyle(CommaTheme.textPlaceholder),
                          axis: .vertical)
                    .font(.body).foregroundStyle(fillHidesText ? Color.clear : CommaTheme.textPrimary)
                    // Dictating, the waveform takes the text's place, one row high.
                    .opacity(dictation.busy ? 0 : 1)
                    .autocorrectionDisabled()
                    .lineLimit(dictation.busy ? 1...1 : inline ? 1...2 : 1...6).focused(focus)
                    // A hardware keyboard's Return submits a vertical field and takes its focus; the software
                    // keyboard's still types a line break. Return sends, as Messages does on the iPad, and Shift- or
                    // Option-Return breaks the line. The key press comes before the submit and reads its modifiers.
                    .onKeyPress(keys: [.return], phases: .down) { press in
                        returnBreaksLine = !press.modifiers.isDisjoint(with: [.shift, .option])
                        return .ignored
                    }
                    .onSubmit(submitFromKeyboard)
                    .accessibilityFocused($fieldA11yFocused)
                    .onKeyPress(keys: [.tab, .rightArrow], phases: .down) { press in
                        guard press.modifiers.isEmpty else { return .ignored }
                        return pane.acceptSuggestion() ? .handled : .ignored
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGPoint.self) { $0.frame(in: .chat).origin } action: { flight.composerTextOrigin = $0 }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        // Measure for the fill overlay. Keep the field at its native height: feeding this
                        // measurement back as its frame can loop layout when a restored draft wraps.
                        if fieldHeight == 0 { fieldHeight = height }
                        else if abs(height - fieldHeight) > 0.5 { withAnimation(CommaMotion.composerLines) { fieldHeight = height } }
                    }
                    .clipped()
                    .draftFillReveal(pane: pane, active: expanded, visibleHeight: fieldHeight, hidesText: $fillHidesText,
                                     landed: { menu.placeCaretAtEnd(of: pane) })
                    .padding(.top, stacked ? (hasDrafts ? 12 : 16) : 11).padding(.bottom, stacked ? 54 : 11)
                    .padding(.leading, inline ? 44 : stacked ? 14 : 16).padding(.trailing, stacked ? 14 : 88)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("chatComposer")
            }
            // A picked Task, command or skill reads in the brand colour, as what goes as a pick.
            .pickTint(text: pane.draftText, ranges: pane.pickRanges(in: pane.draftText), hidden: fillHidesText || dictation.busy,
                      rangesIn: { pane.pickRanges(in: $0) })
            // The microphone (`DictationControl`, over the glass group) takes the 44pt just before Send.
            HStack(spacing: 0) {
                Color.clear.frame(width: 44, height: 44)
                Button(action: send) {
                    CentralIcon("central-arrow-up", size: 18)
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(canSubmit ? CommaTheme.brandSolid : CommaTheme.textPlaceholder, in: Circle())
                        .scaleEffect(canSubmit ? 1 : 0.92)
                        .animation(CommaMotion.stateChange, value: canSubmit)
                        // The visible circle is 32pt; the touch target is the full 44pt corner.
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactileButtonStyle(scale: 0.9))
                .disabled(!canSubmit)
                .accessibilityLabel("Send message").accessibilityIdentifier("sendMessage")
                // Dictating, the capsule is the waveform's from end to end.
                .opacity(dictation.busy ? 0 : 1)
                .allowsHitTesting(!dictation.busy)
            }
        }
        .frame(minHeight: 44)
        // Typing, @ and / join the + in the bottom row: glyphs on the card's glass, like Send, so the glass draws
        // under them rather than over them.
        .overlay(alignment: .bottomLeading) {
            if stacked && !dictation.busy {
                TriggerButtons(pane: pane, menu: menu, cardOpen: button.surface != nil)
                    .padding(.leading, 44)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.85, anchor: .leading)))
            }
        }
        // Collapsed, the field is the button that starts a message, and its glass answers the touch. Expanded, it is
        // a card of controls: +, @, / and Send each answer their own touch, and the card stays still under them
        // rather than swelling for every tap (interactive glass answers any touch inside its shape).
        .commaGlass(in: RoundedRectangle(cornerRadius: fieldRadius, style: .continuous), interactive: !expanded)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .chat) } action: { flight.composerFrame = $0 }
        // Collapsed, the + stands outside the glass: its 44pt and the 8pt between them.
        .padding(.leading, expanded ? 0 : 52)
    }

    /// The microphone: the words go into the draft of the conversation the recording started in.
    private func dictate() {
        // Dictating, the composer is its one-row capsule, with no keyboard under it.
        if dictation.phase == .idle { focus.wrappedValue = false }
        dictation.toggle(store: store) { [pane, menu] words in menu.insertDictation(words, pane: pane) }
    }

    /// A hardware Return: sends, or breaks the line, and the field keeps the keyboard either way.
    private func submitFromKeyboard() {
        if returnBreaksLine { menu.insertLineBreak(pane: pane) } else { send() }
        returnBreaksLine = false
        focus.wrappedValue = true
    }

    /// The composer surface lifts off as the sent bubble; delivery runs underneath it.
    private func send() {
        guard canSubmit, let attempt = pane.enqueueSend() else { return }
        if !reduceMotion, !attempt.text.isEmpty { flight.launch(id: attempt.id, text: attempt.text, radius: fieldRadius) }
        Task { await pane.deliver(attempt) }
    }
}

/// The +'s press. On its own glass it lights the glass and swells it, as interactive glass does; as a glyph on the
/// expanded card it presses in, like Send.
private struct PlusButtonStyle: ButtonStyle {
    let onGlass: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .overlay { Circle().fill(Color.white.opacity(pressed && onGlass ? 0.22 : 0)).blendMode(.plusLighter) }
            .scaleEffect(pressed ? (onGlass ? 1.15 : 0.9) : 1)
            .animation(pressed ? .spring(response: 0.2, dampingFraction: 0.7) : .spring(response: 0.35, dampingFraction: 0.6),
                       value: pressed)
    }
}

/// The pan that puts the keyboard away: a downward, mostly vertical drag that starts on the composer. Once it has
/// gone `travel` it ends the touch for the controls under it, so the drag neither sends nor attaches. It leaves the
/// field its own drags: one that scrolls a long draft back to its start, one that moves a selection's handles, and
/// one that follows a long press, which moves the caret.
private struct KeyboardSwipeAway: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let dismiss: () -> Void

    private static let travel: CGFloat = 24
    /// A touch held this long before it moves is on its way to a long press.
    private static let held: TimeInterval = 0.4

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) { pan.isEnabled = enabled }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard pan.state == .changed, pan.translation(in: pan.view).y >= Self.travel else { return }
        // One dismissal a drag: the pan ends here whether or not the field gives up its focus.
        pan.isEnabled = false
        pan.isEnabled = enabled
        dismiss()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private var touched: TimeInterval = 0

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touched = touch.timestamp
            return true
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer, let view = pan.view else { return false }
            let velocity = pan.velocity(in: view)
            guard velocity.y > 0, velocity.y > abs(velocity.x) * 1.6,
                  ProcessInfo.processInfo.systemUptime - touched < KeyboardSwipeAway.held else { return false }
            let translation = pan.translation(in: view), location = pan.location(in: view)
            let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            var under = view.hitTest(start, with: nil)
            while let candidate = under, !(candidate is UITextView) { under = candidate.superview }
            guard let text = under as? UITextView else { return true }
            if let selection = text.selectedTextRange, !selection.isEmpty { return false }
            return text.contentOffset.y <= -text.adjustedContentInset.top + 0.5
        }

        /// The drag runs beside the field's own scrolling, which has nowhere to go when this begins; any other
        /// gesture under it (a button's press) gives way to it.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other.view is UIScrollView
        }
    }
}
