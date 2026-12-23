import SwiftUI
import UIKit
import CommaCore

// MARK: Interaction

extension TaskDockViewController {
    /// The strip-above-the-sheet tap only sees touches outside the panel, so it never competes with the
    /// header's buttons or the card's own controls.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if recognizer === outsideTap {
            return state.detailsOpen && !panel.frame.contains(touch.location(in: view))
        }
        if recognizer === panGesture, recognizer.state == .possible {
            let activeFirstTouch: Bool
            if let existing = panStartTouch {
                activeFirstTouch = existing.phase == .began || existing.phase == .moved || existing.phase == .stationary
            } else {
                activeFirstTouch = false
            }
            if !activeFirstTouch {
                panStartTouch = touch
                panStartLocation = touch.location(in: panel)
            }
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
        // The open details own every touch until they close.
        if state.detailsOpen { return false }
        // The grabber and header own the drag; the transcript keeps its own scrolling.
        // Use the touch-down origin rather than the post-movement location so a fast downward
        // flick from the status subtitle still begins inside the header band.
        let location = pan.location(in: panel)
        let translation = pan.translation(in: panel)
        let origin = (pan === panGesture ? panStartLocation : nil)
            ?? CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        let velocity = pan.velocity(in: panel)
        if progress > 0.5, case .leading(let width, _) = placement, origin.x > width { return false }
        let headerLimit = Self.barHeight + (placement.isLeading ? state.topInset : 0)
        return (origin.y <= headerLimit || (placement.isLeading && progress <= 0.5)) && (placement.isLeading
            ? abs(velocity.x) >= abs(velocity.y) : abs(velocity.y) >= abs(velocity.x))
    }

    /// SwiftUI's own recognizers in the header (the title tap, the close button) must not block the drag;
    /// a tap still fails on its own once the finger moves.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        !(other.view is UIScrollView)
    }

    @objc func handlePan(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            cancelDismissal()
            settle()
            stopAtPresentation()
            state.covered = false
            dragStart = progress
            if progress <= 0.5, openingComponent(pan.velocity(in: view)) > 0 { onExpand() }
            view.endEditing(true)
        case .changed:
            let raw = dragStart + openingComponent(pan.translation(in: view)) / travel
            // Rubber-band past either end, like a sheet at its detent limits.
            apply(raw > 1 ? 1 + (raw - 1) * 0.12 : raw < 0 ? raw * 0.12 : raw)
        case .ended, .cancelled, .failed:
            panStartTouch = nil
            panStartLocation = nil
            let velocity = openingComponent(pan.velocity(in: view)) / travel
            // Where a flick would carry the sheet, with UIScrollView's normal deceleration rate, as the
            // router chat decides; the spring then carries on at the finger's speed.
            let projected = progress + velocity * 0.998 / (1 - 0.998) / 1000
            animate(to: projected > 0.5 ? 1 : 0, velocity: velocity)
        default:
            break
        }
    }

    /// Closing slides the panel off its presentation edge while the dim fades in place; the Task is
    /// removed only once the sheet is gone, so nothing behind it moves with it. `archiving` leaves the same
    /// way and archives once the sheet is gone; taking the sheet back mid-close keeps the Task unarchived.
    func dismiss(archiving task: TaskSummary? = nil, velocity: CGFloat = 0) {
        guard !dismissing else { return }
        dismissing = true
        view.endEditing(true)
        state.detailsOpen = false
        stopAtPresentation()
        let offscreen = placement.isLeading ? -(minimizedWidth + 24) / travel : -(Self.barHeight + safeBottom + 24) / travel
        let distance = offscreen - progress
        let relative = abs(distance) > 0.001 ? max(-20, min(20, velocity / distance)) : 0
        let spring = UISpringTimingParameters(mass: 1, stiffness: 320, damping: 34,
            initialVelocity: placement.isLeading ? CGVector(dx: relative, dy: 0) : CGVector(dx: 0, dy: relative))
        let reduced = placement.isLeading && UIAccessibility.isReduceMotionEnabled
        let closing = reduced ? UIViewPropertyAnimator(duration: 0.15, curve: .easeOut)
            : UIViewPropertyAnimator(duration: 0, timingParameters: spring)
        closing.addAnimations {
            if reduced { self.panel.alpha = 0; self.shadow.alpha = 0 }
            else { self.apply(offscreen) }
        }
        closing.addCompletion { [weak self] position in
            guard let self, position == .end, self.dismissing else { return }
            self.animator = nil
            guard let task else { return self.store.closeTask() }
            let store = self.store
            Task {
                // Success closes the Task; a refused archive closes it too, and the list behind shows why.
                if await !store.setTaskArchived(task, archived: true), store.task?.taskID == task.id { store.closeTask() }
            }
        }
        closing.startAnimation()
        // Held as the current animation, so a reveal or a drag can take the sheet back mid-close.
        animator = closing
        onDismissing()
    }

    func toggle() {
        if progress <= 0.5 { onExpand() }
        animate(to: progress > 0.5 ? 0 : 1, velocity: 0)
    }

    func animate(to target: CGFloat, velocity: CGFloat) {
        targetProgress = target
        // The spring's speed is relative to the distance left from where the panel is drawn, not from where
        // an interrupted spring was heading.
        stopAtPresentation()
        cancelDismissal()
        let distance = target - progress
        let relative = abs(distance) > 0.001 ? max(-20, min(20, velocity / distance)) : 0
        // Close to the system sheet spring; the finger's speed carries into the settle.
        let spring = UISpringTimingParameters(mass: 1, stiffness: 320, damping: 34,
                                              initialVelocity: placement.isLeading ? CGVector(dx: relative, dy: 0) : CGVector(dx: 0, dy: relative))
        let reduced = placement.isLeading && UIAccessibility.isReduceMotionEnabled
        let animator = reduced ? UIViewPropertyAnimator(duration: 0.15, curve: .easeOut)
            : UIViewPropertyAnimator(duration: 0, timingParameters: spring)
        if reduced {
            panel.alpha = 0
            shadow.alpha = 0
            apply(target)
        } else {
            panel.alpha = 1
            shadow.alpha = 1
        }
        animator.addAnimations {
            if reduced { self.panel.alpha = 1; self.shadow.alpha = 1 }
            else { self.apply(target) }
        }
        // The transcript wakes as soon as it may show, and rests only once the bar has covered it.
        if target > 0 { state.covered = false }
        animator.addCompletion { [weak self] position in
            guard let self else { return }
            self.animator = nil
            if position == .end, target <= 0 { self.state.covered = true }
            self.settle()
        }
        animator.startAnimation()
        self.animator = animator
        if target < 0.5 {
            view.endEditing(true)
            state.detailsOpen = false
        }
    }

    /// Stops a running spring where it currently draws the panel, so whatever follows starts from there.
    func stopAtPresentation() {
        defer { self.animator = nil }
        guard let animator, animator.isRunning else { return }
        let transform = panel.layer.presentation()?.affineTransform() ?? panel.transform
        animator.stopAnimation(true)
        let drawn = placement.isLeading ? -transform.tx : transform.ty
        apply(1 - drawn / travel)
    }

    @objc func handleOutsideTap(_ tap: UITapGestureRecognizer) {
        guard state.detailsOpen, !panel.frame.contains(tap.location(in: view)) else { return }
        state.detailsOpen = false
    }

    /// Expanded, the header opens the Task details; minimized, it raises the sheet as before.
    func headerTapped() {
        guard progress > 0.5 else { return toggle() }
        guard store.isOwnTask(pane) else { return }
        view.endEditing(true)
        state.detailsOpen.toggle()
    }

    /// A reveal or a drag during the close keeps the Task: the close is called off and the app behind
    /// makes room for the bar again once the sheet settles.
    private func cancelDismissal() {
        guard dismissing else { return }
        dismissing = false
        settled = false
        panel.alpha = 1
        shadow.alpha = 1
        if browserResizeDeferred {
            browserResizeDeferred = false
            resizeForBrowser()
        }
    }

    private func settle() {
        guard !settled else { return }
        settled = true
        onSettled()
    }

    /// A leading panel always leaves the adjacent app interactive. A raised bottom sheet owns the full screen.
    func owns(_ point: CGPoint) -> Bool {
        placement.isLeading ? panel.frame.contains(point) : progress > 0.5 || panel.frame.contains(point)
    }

    private func openingComponent(_ point: CGPoint) -> CGFloat {
        placement.isLeading ? point.x : -point.y
    }
}

// MARK: Keyboard

extension TaskDockViewController {
    func updateInsets() {
        if state.browserInline != placement.isLeading { state.browserInline = placement.isLeading }
        let browserInsets = Self.resolveBrowserSideInsets(
            safeInsets: safeInsets,
            layoutDirection: view.effectiveUserInterfaceLayoutDirection
        )
        if state.browserLeadingInset != browserInsets.leading { state.browserLeadingInset = browserInsets.leading }
        if state.browserTrailingInset != browserInsets.trailing { state.browserTrailingInset = browserInsets.trailing }
        let topInset = placement.isLeading ? (view.window?.safeAreaInsets.top ?? view.safeAreaInsets.top) : 0
        if state.topInset != topInset { state.topInset = topInset }
        let inset = max(keyboardOverlap, safeBottom)
        if state.bottomInset != inset { state.bottomInset = inset }
        if state.keyboardOverlap != keyboardOverlap { state.keyboardOverlap = keyboardOverlap }
        let sideInsets = safeSideInsets
        if state.leadingInset != sideInsets.leading { state.leadingInset = sideInsets.leading }
        if state.trailingInset != sideInsets.trailing { state.trailingInset = sideInsets.trailing }
        let actionsByComposer = usesVerticalBar && !placement.isLeading
        if state.actionsByComposer != actionsByComposer { state.actionsByComposer = actionsByComposer }
    }

    /// Only the transcript's bottom inset follows the keyboard. SwiftUI lays the conversation out once at the
    /// new inset on its own update and moves it on the keyboard's curve; nothing is laid out in this call.
    @objc func keyboardWillChange(_ note: Notification) {
        guard let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
              let window = view.window else { return }
        let overlap = max(0, window.bounds.maxY - window.convert(end, from: nil).minY)
        guard abs(overlap - keyboardOverlap) > 0.5 else { return }
        keyboardOverlap = overlap
        withAnimation(Self.keyboardAnimation(note)) { updateInsets() }
    }

    /// A finger dragging the keyboard down from the transcript moves it with no notification until it lets go. The
    /// keyboard layout guide follows the finger; a view hung from it reports each step, and the inset follows at
    /// once. A step inside an animation is the keyboard's own show or hide, which `keyboardWillChange` animates.
    func trackKeyboard() {
        let tracker = KeyboardTrackerView()
        tracker.isUserInteractionEnabled = false
        tracker.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tracker)
        NSLayoutConstraint.activate([
            tracker.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tracker.widthAnchor.constraint(equalToConstant: 1),
            tracker.topAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            tracker.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        tracker.onMove = { [weak self, weak tracker] in
            guard let self, let tracker, let window = view.window, UIView.inheritedAnimationDuration == 0 else { return }
            let top = tracker.convert(CGPoint.zero, to: window).y
            // The guide rests on the bottom safe area while the keyboard is down.
            var overlap = max(0, window.bounds.maxY - top)
            if overlap <= safeBottom + 0.5 { overlap = 0 }
            guard abs(overlap - keyboardOverlap) > 0.5 else { return }
            keyboardOverlap = overlap
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { updateInsets() }
        }
    }

    /// The keyboard's own motion, for SwiftUI. UIKit builds curve 7 as a spring of mass 3, stiffness 1000 and
    /// damping 500 (critically damped, response 0.34) whatever the notification's duration; a zero duration
    /// means the keyboard jumps, and so does the transcript.
    private static func keyboardAnimation(_ note: Notification) -> Animation? {
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int ?? 7
        guard duration > 0 else { return nil }
        return curve == 7 ? .spring(Spring(mass: 3, stiffness: 1000, damping: 500)) : .easeInOut(duration: duration)
    }
}

/// Hangs from the keyboard layout guide's top and reports each change of its height.
final class KeyboardTrackerView: UIView {
    var onMove: () -> Void = {}

    override func layoutSubviews() {
        super.layoutSubviews()
        onMove()
    }
}

/// A full-screen container that only keeps the touches the dock wants.
final class PassthroughView: UIView {
    weak var dock: TaskDockViewController?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let dock, dock.owns(point) else { return nil }
        return super.hitTest(point, with: event) ?? self
    }
}

/// Hosts the chrome and passes through touches the chrome does not claim.
final class ChromeLayerView: UIView {
    var accepts: (CGPoint) -> Bool = { _ in true }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard accepts(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}
