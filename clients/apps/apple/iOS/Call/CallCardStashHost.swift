import SwiftUI
import UIKit

/// The call's work as a picture-in-picture card floating over the full page: its state, title, what it says, and Stop
/// while it runs. A tap opens every task.
struct CallTaskPip: View {
    let call: CallController
    let width: CGFloat
    let openAll: () -> Void
    /// The card's height as its content lays out, so the floating card follows what it says.
    var sized: (CGSize) -> Void = { _ in }
    /// Another task joined the call's work.
    var added: () -> Void = {}

    var body: some View {
        let all = CallWorkStatus.all(call)
        let status = all[0], delegation = status.delegation
        let shape = RoundedRectangle(cornerRadius: CallTaskPipView.radius, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                CallWorkGlyph(state: status.state, size: 14, tint: CommaTheme.textPrimary).frame(width: 16, height: 16)
                Spacer(minLength: 0)
                if all.count > 1 {
                    // Every task, one tap away.
                    Button(action: openAll) {
                        HStack(spacing: 2) {
                            Text(verbatim: "\(all.count)").monospacedDigit()
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.mini).tint(CommaTheme.textPrimary)
                    .accessibilityLabel(Text("Show all tasks"))
                    .accessibilityValue(Text("\(all.count) tasks"))
                    .accessibilityIdentifier("callTaskCount")
                }
            }
            Text(verbatim: status.title).font(.footnote.weight(.semibold)).foregroundStyle(CommaTheme.textPrimary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if let error = status.error {
                Text(verbatim: error).font(.caption2).foregroundStyle(CommaTheme.errorPrimary).lineLimit(2)
            } else if let summary = delegation?.summary {
                Text(verbatim: summary).font(.caption2).foregroundStyle(CommaTheme.textSecondary).lineLimit(2)
            }
            if let delegation, delegation.status.isActive, let taskID = delegation.taskID {
                let stopping = call.isStopping(taskID)
                Button(role: .destructive) { Task { await call.stopDelegationTask(taskID) } } label: {
                    Group {
                        if stopping { ProgressView().controlSize(.mini) } else { Label("Stop", systemImage: "stop.fill") }
                    }
                    .font(.caption.weight(.semibold)).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.small).tint(.red)
                .disabled(stopping).padding(.top, 2)
                .accessibilityIdentifier("callStopTask")
            }
        }
        .padding(12)
        .frame(width: width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { sized($0) }
        // The first task brings the card in; each one after it springs the card.
        .onChange(of: call.visibleDelegations.count) { before, now in if before > 0, now > before { added() } }
        .commaGlass(in: shape)
        .contentShape(shape)
        .onTapGesture(perform: openAll)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Show all tasks"), openAll)
        .accessibilityIdentifier("callWorkCard")
    }
}

/// Puts the floating card over the page, within `area` (on screen): between the top bar and the controls.
struct CallTaskPipHost: UIViewControllerRepresentable {
    let call: CallController
    /// There is work to show and the page shows it; the card floats in and out as this changes.
    let visible: Bool
    let area: CGRect
    let openAll: () -> Void

    func makeUIViewController(context: Context) -> CallTaskPipController {
        let controller = CallTaskPipController(call: call, content: CallTaskPip(call: call, width: width, openAll: openAll))
        controller.pip.hosting.rootView = content(controller.pip)
        return controller
    }
    func updateUIViewController(_ controller: CallTaskPipController, context: Context) {
        controller.pip.update(content: content(controller.pip), area: area, visible: visible)
    }
    static func dismantleUIViewController(_ controller: CallTaskPipController, coordinator: ()) { controller.pip.tearDown() }
    /// As wide as a picture in picture, inside narrow areas too.
    private var width: CGFloat { min(CallTaskPipView.width, max(120, area.width - 32)) }
    private func content(_ pip: CallTaskPipView) -> CallTaskPip {
        CallTaskPip(call: call, width: width, openAll: openAll, sized: { [weak pip] in pip?.resize(to: $0) },
                    added: { [weak pip] in pip?.pulse() })
    }
}

/// Owns the floating card's view and makes its SwiftUI content a proper child.
final class CallTaskPipController: UIViewController {
    let pip: CallTaskPipView

    init(call: CallController, content: CallTaskPip) {
        pip = CallTaskPipView(call: call, content: content)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() { view = pip }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(pip.hosting)
        pip.hosting.didMove(toParent: self)
    }
}

/// Moves the card the way picture in picture moves: it follows the finger in any direction; let go, it springs to the
/// nearest corner, or stashes against a side at that height, carrying the finger's speed. A stashed card leaves a
/// strip on the screen's edge with its content blurred and a chevron back; a tap or a pull inward brings it back.
/// Every move is a UIKit spring on the render server and the blur a visual effect, so they cost the main thread
/// nothing per frame.
final class CallTaskPipView: UIView, UIGestureRecognizerDelegate {
    static let width: CGFloat = 232
    static let radius: CGFloat = 20
    /// How much of a stashed card stays on the screen.
    static let strip: CGFloat = 24
    enum Corner: CaseIterable { case topLeading, topTrailing, bottomLeading, bottomTrailing }

    private let call: CallController
    let hosting: UIHostingController<CallTaskPip>
    /// Moves and casts the shadow.
    let card = UIView()
    /// Clips the content and its blur to the card's continuous corners.
    private let clip = UIView()
    private let blur = UIVisualEffectView(effect: nil)
    private let chevron = UIImageView()
    private let dot = UIView()
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    private static let blurEffect = UIBlurEffect(style: .systemThinMaterial)

    /// Where the card rests: a corner, or stashed on `edge` with its middle at `stashMidY`.
    private(set) var corner: Corner = .bottomTrailing
    private(set) var edge: CallController.CallEdge?
    private var stashMidY: CGFloat = 0
    private var area: CGRect = .zero
    private var grab: CGPoint = .zero
    private(set) var dragging = false
    private var mover: UIViewPropertyAnimator?
    private var laidOutSize: CGSize = .zero
    /// The card is on screen, or on its way in.
    private(set) var visible = false
    /// What the card showed as it began to leave, so it does not change as it fades.
    private var leavingSnapshot: UIView?
    /// The card's way in or out, so the other takes over from wherever it is.
    private var fade: UIViewPropertyAnimator?
    /// Blurs the card into a strip or clears it. It runs on its own, so a move retargeted mid-way (a rotation, a new
    /// size) never restarts it; turned around mid-way, it reverses from where it is.
    private var look: UIViewPropertyAnimator?
    private var lookStashed = false

    init(call: CallController, content: CallTaskPip) {
        self.call = call
        hosting = UIHostingController(rootView: content)
        super.init(frame: .zero)
        backgroundColor = .clear
        hosting.view.backgroundColor = .clear
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.16
        card.layer.shadowRadius = 16
        card.layer.shadowOffset = CGSize(width: 0, height: 6)
        clip.layer.cornerRadius = Self.radius
        clip.layer.cornerCurve = .continuous
        clip.clipsToBounds = true
        clip.addSubview(hosting.view)
        blur.isUserInteractionEnabled = false
        clip.addSubview(blur)
        card.addSubview(clip)
        chevron.contentMode = .center
        chevron.tintColor = .secondaryLabel
        chevron.alpha = 0
        card.addSubview(chevron)
        dot.layer.cornerRadius = 3.5
        dot.alpha = 0
        card.addSubview(dot)
        addSubview(card)
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        card.addGestureRecognizer(pan)
        tap.isEnabled = false
        card.addGestureRecognizer(tap)
        card.alpha = 0
        card.isUserInteractionEnabled = false
        hosting.view.frame = CGRect(x: 0, y: 0, width: Self.width, height: 1000)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func update(content: CallTaskPip, area globalArea: CGRect, visible show: Bool) {
        // Leaving, the card keeps what it said, so it does not change as it fades.
        guard show || visible else { return }
        if !show { disappear(); return }
        hosting.rootView = content
        let newArea = window == nil ? globalArea : convert(globalArea, from: nil)
        let reshaped = newArea != area
        area = newArea
        if card.bounds.size == .zero {
            hosting.view.layoutIfNeeded()
            let size = hosting.sizeThatFits(in: CGSize(width: content.width, height: .greatestFiniteMagnitude))
            applySize(size)
        }
        let running = call.visibleDelegations.contains(where: \.status.isActive)
        dot.backgroundColor = call.hasStopError ? UIColor(CommaTheme.attention) : running ? UIColor(CommaTheme.brandSolid) : .clear
        refreshAccessibility()
        // Stashed or brought back from elsewhere (VoiceOver, the work ending): go there with the same spring.
        if !visible {
            appear()
        } else if !dragging, call.workCardEdge != edge {
            move(to: call.workCardEdge, corner: corner, midY: card.center.y, velocity: .zero)
        } else if reshaped {
            settleInPlace()
        }
    }

    /// The content laid out at a new size: the card takes it, and settles for it where it rests.
    func resize(to size: CGSize) {
        guard size.width > 0, size.height > 0, card.bounds.size != size else { return }
        applySize(size)
        settleInPlace()
    }

    private func applySize(_ size: CGSize) {
        card.bounds = CGRect(origin: .zero, size: size)
        clip.frame = card.bounds
        hosting.view.frame = clip.bounds
        blur.frame = clip.bounds
        card.layer.shadowPath = UIBezierPath(roundedRect: card.bounds, cornerRadius: Self.radius).cgPath
        leavingSnapshot?.frame = clip.frame
        layoutMarks()
    }

    /// A task joined: the card swells a little and springs back, so the new one does not slip in unseen. A stashed
    /// card's strip pulses its mark instead, so the strip stays on its edge.
    func pulse() {
        guard visible, !dragging, !UIAccessibility.isReduceMotionEnabled else { return }
        let target = edge == nil ? card.layer : dot.layer
        let spring = CASpringAnimation(keyPath: "transform.scale")
        spring.fromValue = edge == nil ? 1.06 : 1.8
        spring.toValue = 1
        spring.mass = 1
        spring.stiffness = 320
        spring.damping = 11
        spring.initialVelocity = 0
        spring.duration = spring.settlingDuration
        target.add(spring, forKey: "taskAdded")
    }

    /// Floats up into its corner, from a little smaller and lower.
    private func appear() {
        visible = true
        releaseSnapshot()
        hosting.view.isHidden = false
        mover?.stopAnimation(true); mover = nil
        edge = call.workCardEdge
        look?.stopAnimation(true); look = nil
        lookStashed = edge != nil
        blur.effect = edge != nil ? Self.blurEffect : nil
        chevron.alpha = edge != nil ? 1 : 0
        dot.alpha = chevron.alpha
        tap.isEnabled = edge != nil
        hosting.view.isUserInteractionEnabled = edge == nil
        layoutMarks()
        card.isUserInteractionEnabled = true
        let reduce = UIAccessibility.isReduceMotionEnabled
        if let leaving = fade {
            // Coming back while it left: on from where it is.
            leaving.stopAnimation(true)
        } else {
            card.center = rest(edge: edge, corner: corner, midY: stashMidY)
            card.alpha = 0
            card.transform = reduce ? .identity : CGAffineTransform(translationX: 0, y: 10).scaledBy(x: 0.86, y: 0.86)
        }
        let animator = reduce ? UIViewPropertyAnimator(duration: 0.2, curve: .easeOut)
            : UIViewPropertyAnimator(duration: 0.36, timingParameters: UISpringTimingParameters(dampingRatio: 0.92))
        let home = rest(edge: edge, corner: corner, midY: stashMidY)
        animator.addAnimations { self.card.alpha = 1; self.card.transform = .identity; self.card.center = home }
        animator.addCompletion { [weak self, weak animator] _ in if let self, self.fade === animator { self.fade = nil } }
        fade = animator
        animator.startAnimation()
        syncStrip()
        refreshAccessibility()
    }

    /// Fades away where it is, a little smaller; a stashed card slides on off its side as it fades. It stops taking
    /// touches, and leaves no strip for the edge swipe to avoid, from the start.
    private func disappear() {
        visible = false
        dragging = false
        card.isUserInteractionEnabled = false
        call.workCardStrip = nil
        if leavingSnapshot == nil, let snapshot = clip.snapshotView(afterScreenUpdates: false) {
            snapshot.frame = clip.frame
            card.insertSubview(snapshot, aboveSubview: clip)
            leavingSnapshot = snapshot
            hosting.view.isHidden = true
        }
        // Leaving while it came in: from where the entrance has got to.
        fade?.stopAnimation(true); fade = nil
        let shown = shownFrame
        mover?.stopAnimation(true); mover = nil
        card.layer.removeAllAnimations()
        card.center = CGPoint(x: shown.midX, y: shown.midY)
        let reduce = UIAccessibility.isReduceMotionEnabled
        let slide: CGFloat = edge == .trailing ? Self.strip + 8 : edge == .leading ? -(Self.strip + 8) : 0
        let animator = UIViewPropertyAnimator(duration: reduce ? 0.2 : 0.24, curve: .easeOut) {
            self.card.alpha = 0
            if !reduce {
                self.card.transform = slide == 0 ? CGAffineTransform(scaleX: 0.88, y: 0.88) : CGAffineTransform(translationX: slide, y: 0)
            }
        }
        animator.addCompletion { [weak self, weak animator] _ in
            guard let self, self.fade === animator, !self.visible else { return }
            self.fade = nil
            self.card.transform = .identity
            self.releaseSnapshot()
        }
        fade = animator
        animator.startAnimation()
    }

    private func setLook(stashed: Bool, duration: TimeInterval) {
        guard stashed != lookStashed else { return }
        lookStashed = stashed
        if let look, look.state == .active {
            look.isReversed.toggle()
            return
        }
        let animator = UIViewPropertyAnimator(duration: UIAccessibility.isReduceMotionEnabled ? 0.22 : duration, curve: .easeOut) {
            self.blur.effect = stashed ? Self.blurEffect : nil
            self.chevron.alpha = stashed ? 1 : 0
            self.dot.alpha = stashed ? 1 : 0
        }
        animator.addCompletion { [weak self, weak animator] _ in if let self, self.look === animator { self.look = nil } }
        look = animator
        animator.startAnimation()
    }

    private func releaseSnapshot() {
        leavingSnapshot?.removeFromSuperview(); leavingSnapshot = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        settleInPlace()
    }

    /// After a rotation or a new size, mid-spring included, the card goes to its rest for the new geometry.
    private func settleInPlace() {
        guard visible, area != .zero, !dragging else { return }
        if mover != nil {
            move(to: edge, corner: corner, midY: stashMidY, velocity: .zero)
        } else {
            card.center = rest(edge: edge, corner: corner, midY: stashMidY)
            layoutMarks()
            syncStrip()
        }
    }

    /// The strip a stashed card leaves on the screen, as the page's edge swipe must leave it alone; nil otherwise.
    private func syncStrip() {
        guard visible, edge != nil, let window else { call.workCardStrip = nil; return }
        let visible = convert(card.frame, to: nil).intersection(window.bounds)
        call.workCardStrip = visible.isNull || visible.isEmpty ? nil : visible
    }

    /// The page is going: no spring keeps running and no strip is left for the edge swipe to avoid.
    func tearDown() {
        mover?.stopAnimation(true)
        mover = nil
        call.workCardStrip = nil
        if !visible { fade?.stopAnimation(true); fade = nil; releaseSnapshot() }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { tearDown() }
    }

    /// Where the card's middle rests at a corner of the area, or stashed against a side with a strip on the screen.
    func rest(edge: CallController.CallEdge?, corner: Corner, midY: CGFloat) -> CGPoint {
        let half = CGSize(width: card.bounds.width / 2, height: card.bounds.height / 2)
        let top = area.minY + half.height, bottom = max(top, area.maxY - half.height)
        if let edge {
            let x = edge == .trailing ? bounds.width - Self.strip + half.width : Self.strip - half.width
            return CGPoint(x: x, y: min(max(midY, top), bottom))
        }
        let leading = corner == .topLeading || corner == .bottomLeading
        let upper = corner == .topLeading || corner == .topTrailing
        return CGPoint(x: leading ? area.minX + half.width : area.maxX - half.width, y: upper ? top : bottom)
    }

    private func layoutMarks() {
        let trailing = edge != .leading
        let x = trailing ? Self.strip / 2 : card.bounds.width - Self.strip / 2
        chevron.image = UIImage(systemName: trailing ? "chevron.compact.left" : "chevron.compact.right",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .bold))
        chevron.bounds = CGRect(x: 0, y: 0, width: Self.strip, height: 32)
        chevron.center = CGPoint(x: x, y: card.bounds.midY)
        dot.bounds = CGRect(x: 0, y: 0, width: 7, height: 7)
        dot.center = CGPoint(x: x, y: 16)
    }

    // MARK: Touch

    /// Only the card takes touches; the page around it keeps its own.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard visible, shownFrame.contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began: beginDrag()
        case .changed: drag(by: pan.translation(in: self))
        case .ended: endDrag(velocity: pan.velocity(in: self))
        case .cancelled, .failed: cancelDrag()
        default: break
        }
    }

    /// Where the card is on screen: mid-spring, where the spring has carried it so far.
    private var shownFrame: CGRect {
        guard card.layer.animationKeys()?.isEmpty == false, let shown = card.layer.presentation() else { return card.frame }
        return shown.frame
    }

    /// Catches the card where it is on screen, mid-spring included.
    func beginDrag() {
        let shown = shownFrame
        mover?.stopAnimation(true)
        mover = nil
        card.layer.removeAllAnimations()
        card.center = CGPoint(x: shown.midX, y: shown.midY)
        dragging = true
        grab = card.center
        // A stashed card clears as soon as it is taken, as picture in picture does when pulled out.
        setLook(stashed: false, duration: 0.2)
    }

    /// One to one within the screen; past a side or the area it gives less and less.
    func drag(by travel: CGPoint) {
        let half = CGSize(width: card.bounds.width / 2, height: card.bounds.height / 2)
        let low = CGPoint(x: Self.strip - half.width, y: area.minY + half.height)
        let high = CGPoint(x: bounds.width - Self.strip + half.width, y: max(area.minY + half.height, area.maxY - half.height))
        func give(_ over: CGFloat) -> CGFloat { 60 * (1 - exp(-over / 60)) }
        func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { v > hi ? hi + give(v - hi) : v < lo ? lo - give(lo - v) : v }
        card.center = CGPoint(x: clamp(grab.x + travel.x, low.x, high.x), y: clamp(grab.y + travel.y, low.y, high.y))
    }

    /// Let go: where the throw would carry the card decides, as a scroll view projects a fling.
    func endDrag(velocity: CGPoint) {
        dragging = false
        let projection = 0.998 / (1 - 0.998) / 1000
        let projected = CGPoint(x: card.center.x + velocity.x * projection, y: card.center.y + velocity.y * projection)
        let quarter = card.bounds.width / 4
        let target: CallController.CallEdge?
        if projected.x > bounds.width - quarter { target = .trailing }
        else if projected.x < quarter { target = .leading }
        else { target = nil }
        if target == nil {
            let upper = projected.y < area.midY
            let leading = projected.x < bounds.midX
            corner = upper ? (leading ? .topLeading : .topTrailing) : (leading ? .bottomLeading : .bottomTrailing)
        }
        move(to: target, corner: corner, midY: projected.y, velocity: velocity)
        if target != call.workCardEdge {
            if let target { call.tuckWorkCard(to: target) } else { call.untuckWorkCard() }
        }
    }

    /// The system took the drag away: back to where the card rested.
    func cancelDrag() {
        dragging = false
        move(to: edge, corner: corner, midY: stashMidY, velocity: .zero)
    }

    @objc private func tapped() {
        guard let side = edge else { return }
        let upper = card.center.y < area.midY
        corner = side == .trailing ? (upper ? .topTrailing : .bottomTrailing) : (upper ? .topLeading : .bottomLeading)
        move(to: nil, corner: corner, midY: 0, velocity: .zero)
        call.untuckWorkCard()
    }

    /// Springs the card to its rest from wherever it is, keeping `velocity` (points per second).
    func move(to edge: CallController.CallEdge?, corner: Corner, midY: CGFloat, velocity: CGPoint) {
        self.edge = edge
        self.corner = corner
        let target = rest(edge: edge, corner: corner, midY: midY)
        stashMidY = target.y
        let from = CGPoint(x: shownFrame.midX, y: shownFrame.midY)
        let stashed = edge != nil
        tap.isEnabled = stashed
        hosting.view.isUserInteractionEnabled = !stashed
        layoutMarks()
        mover?.stopAnimation(true)
        let dx = target.x - from.x, dy = target.y - from.y
        let initial = CGVector(dx: abs(dx) > 1 ? max(-12, min(12, velocity.x / dx)) : 0,
                               dy: abs(dy) > 1 ? max(-12, min(12, velocity.y / dy)) : 0)
        let animator = UIAccessibility.isReduceMotionEnabled
            ? UIViewPropertyAnimator(duration: 0.22, curve: .easeInOut)
            : UIViewPropertyAnimator(duration: 0.45, timingParameters: UISpringTimingParameters(dampingRatio: 1, initialVelocity: initial))
        animator.isInterruptible = true
        animator.addAnimations { self.card.center = target }
        setLook(stashed: stashed, duration: 0.35)
        animator.addCompletion { [weak self, weak animator] _ in
            guard let self, let animator, self.mover === animator else { return }
            self.mover = nil
            self.settleInPlace()
        }
        mover = animator
        animator.startAnimation()
        syncStrip()
        refreshAccessibility()
    }

    // MARK: Accessibility

    private func refreshAccessibility() {
        let stashed = edge != nil
        card.isAccessibilityElement = stashed
        card.accessibilityLabel = stashed ? String(localized: "Show tasks") : nil
        let running = call.visibleDelegations.filter(\.status.isActive).count
        card.accessibilityValue = stashed
            ? (call.hasStopError ? String(localized: "Couldn’t stop this task.") : String(localized: "\(running) running")) : nil
        card.accessibilityTraits = stashed ? .button : []
        hosting.view.accessibilityElementsHidden = stashed
        accessibilityCustomActionsForCard(stashed: stashed)
    }

    private func accessibilityCustomActionsForCard(stashed: Bool) {
        hosting.view.accessibilityCustomActions = stashed ? nil : [
            UIAccessibilityCustomAction(name: String(localized: "Tuck away")) { [weak self] _ in
                guard let self else { return false }
                self.move(to: .trailing, corner: self.corner, midY: self.card.center.y, velocity: .zero)
                self.call.tuckWorkCard(to: .trailing)
                return true
            },
        ]
    }
}
