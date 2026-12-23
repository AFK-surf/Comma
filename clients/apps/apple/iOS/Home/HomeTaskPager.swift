import SwiftUI
import UIKit
import Observation
import CommaCore

/// Home's task rows as a strip of pages, one per status in the switcher's order, turned by the status switcher.
/// While the finger scrubs along the switcher the strip goes with it for a small share of each page and gives less
/// and less past either end; each status the switcher chooses on the way springs the rest, with its pill and its tick.
/// Letting go springs the chosen status's page into place at the finger's speed, and a tap turns to its status on
/// the same spring. The strip's place has two parts: `base`, which the finger moves without animation, and `slack`,
/// which only springs move. A spring still running when the finger takes hold carries on in its own part, so the
/// strip neither jumps nor trails the finger.
/// While the strip moves it is drawn by `HomeTaskPages` over the list's own rows, which wait unseen. The status it
/// shows is `pending` until the strip comes to rest (`arrivals`); only then does the list take it, so the list's
/// work of changing its rows never holds up the strip, and the strip makes way once the list has drawn them.
@MainActor @Observable
final class HomeTaskPager {
    /// The strip's place is `base + slack`, in pages: 0 shows the first status's page, 1 the second's.
    private(set) var base: CGFloat = 0
    private(set) var slack: CGFloat = 0
    /// Whether the strip is on screen, over the list's rows.
    private(set) var moving = false
    /// The status the strip shows or is turning to, which the switcher and the title show too.
    private(set) var pending: TaskBucket?
    /// The status whose page is currently opaque on the strip; on a tap it starts on the old status for one update
    /// so the strip mounts showing the old rows without a blank frame before sliding to `pending`.
    private(set) var displayed: TaskBucket?
    /// Advances when a tap has put the strip on the old page, for the view to turn it an update later.
    private(set) var turns = 0
    /// Advances when the strip comes to rest on `pending`'s page, for the view to hand that status to the list.
    private(set) var arrivals = 0
    /// The top of the rows in global coordinates while `moving` is true, kept in step with any scroll-to-top so the
    /// strip stays locked under `HomeTaskHeader`. Never written while `moving` is false.
    private(set) var liveRowsTop: CGFloat = 0
    /// The top of the rows in global coordinates, last measured from `HomeTaskHeader` while it was on screen.
    @ObservationIgnored var rowsTop: CGFloat = 0
    /// The resting global `maxY` of `HomeTaskHeader` (`rowsTop + scrollOffset` while on screen), so `liveRowsTop`
    /// stays accurate even if `HomeTaskHeader` was scrolled off screen and recycled by `List`.
    @ObservationIgnored var rowsTopAtRest: CGFloat?
    /// How far `List` is currently scrolled past its top (`contentOffset.y + contentInsets.top`). Not observed.
    @ObservationIgnored var scrollOffset: CGFloat = 0
    /// The heights of the list's rows above the Tasks (the greeting, the platform cards, the section title), which
    /// do not change as the list scrolls.
    @ObservationIgnored var rowsAbove: [CGFloat] = [0, 0, 0]
    /// The height the list shows content in: inside its insets and above the switcher.
    @ObservationIgnored var visibleHeight: CGFloat = 0
    /// The room between the section title and the switcher while the list rests at its top, where an empty or failed
    /// list centres what it says. A row is never shorter than the list's 44pt minimum.
    var emptyHeight: CGFloat { max(0, visibleHeight - rowsAbove.reduce(0) { $0 + ($1 > 0 ? max($1, 44) : 0) }) }
    private(set) var tracking = false
    /// The finger's part of the strip lately, for its speed as the finger lets go.
    @ObservationIgnored private var trail: [(time: CFTimeInterval, place: CGFloat)] = []
    /// Advances with each settle, so only the latest one hands its status over and puts the list's rows back.
    @ObservationIgnored private var settles = 0
    /// Touches currently down on an interactive overlay row; while non-empty, `rest()` defers dismissing the strip
    /// so a press that crosses `arrivals` still completes on the same `Button` without dropping the tap.
    @ObservationIgnored private var activeOverlayTouches: Set<ObjectIdentifier> = []
    /// The `settles` token whose `rest()` was deferred while `activeOverlayTouches` was non-empty.
    @ObservationIgnored private var deferredRestSettle: Int?

    var isHoldingOverlayTouch: Bool { !activeOverlayTouches.isEmpty }

    func beginOverlayTouch(_ id: ObjectIdentifier) {
        activeOverlayTouches.insert(id)
        #if GESTURE_FIXTURE
        HomePagerProbe.shared.recordTouchDown(moving: moving, arrivals: arrivals)
        #endif
    }

    func endOverlayTouch(_ id: ObjectIdentifier) {
        activeOverlayTouches.remove(id)
        #if GESTURE_FIXTURE
        HomePagerProbe.shared.recordTouchUp(moving: moving, arrivals: arrivals)
        #endif
        flushDeferredRestIfIdle()
    }

    func clearOverlayTouches(_ ids: Set<ObjectIdentifier>? = nil) {
        if let ids {
            activeOverlayTouches.subtract(ids)
        } else {
            activeOverlayTouches.removeAll()
        }
        flushDeferredRestIfIdle()
    }

    private func flushDeferredRestIfIdle() {
        guard activeOverlayTouches.isEmpty, let deferred = deferredRestSettle else { return }
        deferredRestSettle = nil
        guard settles == deferred, !tracking, moving else { return }
        rest()
    }

    static let order = TaskBucket.homeStatuses
    /// The share of a page the finger turns itself as it goes from one status to the next; a page following the
    /// finger all the way swings several times as far as the finger moves.
    private static let follow: CGFloat = 0.15

    /// Records `HomeTaskHeader`'s global bottom edge while it is visible in the list.
    func updateRowsTop(_ maxY: CGFloat) {
        rowsTop = maxY
        rowsTopAtRest = maxY + scrollOffset
        if moving, abs(liveRowsTop - maxY) > 0.25 {
            instantly { liveRowsTop = maxY }
        }
    }

    /// Records the list's current scroll offset (`contentOffset.y + contentInsets.top`). Only publishes `liveRowsTop`
    /// while the strip is on screen, so normal scrolling causes no extra redraws.
    func updateScrollOffset(_ offset: CGFloat) {
        let clamped = max(0, offset)
        scrollOffset = clamped
        guard moving, let rest = rowsTopAtRest else { return }
        let live = rest - clamped
        if abs(liveRowsTop - live) > 0.25 {
            instantly { liveRowsTop = live }
        }
    }

    private var currentRowsTop: CGFloat {
        rowsTopAtRest.map { $0 - scrollOffset } ?? rowsTop
    }

    /// The finger at `position` along the switcher, in statuses, where `shown`'s page is when it takes hold.
    func track(_ position: CGFloat, from shown: TaskBucket?) {
        if !tracking {
            tracking = true
            trail = []
            settles += 1
            deferredRestSettle = nil
            if pending == nil { pending = shown }
            if !moving, let page = Self.page(of: shown) {
                let top = currentRowsTop
                instantly { base = page; slack = 0; displayed = pending; liveRowsTop = top; moving = true }
                #if GESTURE_FIXTURE
                HomePagerProbe.shared.recordMoving(true)
                #endif
            }
        }
        let chosen = Self.page(of: pending) ?? position.rounded()
        // `slack` already holds where its springs are taking it, so the strip comes to rest where the finger says.
        instantly { base = Self.resisting(chosen + Self.follow * (position - chosen)) - slack }
        let now = CACurrentMediaTime()
        trail = trail.filter { now - $0.time < 0.1 } + [(now, base)]
    }

    /// A status chosen mid-scrub: the strip springs the share of the page the finger does not turn. False when no
    /// scrub is under way.
    func scrub(to bucket: TaskBucket) -> Bool {
        guard tracking else { return false }
        if let from = Self.page(of: pending), let to = Self.page(of: bucket) {
            withAnimation(CommaMotion.settle) { slack += (1 - Self.follow) * (to - from) }
        }
        pending = bucket
        displayed = bucket
        return true
    }

    /// The finger let go: the strip settles on the page of the status the switcher shows chosen.
    func release() {
        guard tracking else { return }
        tracking = false
        settle(to: Self.page(of: pending) ?? (base + slack).rounded(), speed: fingerSpeed)
    }

    /// A tap from `old` to `new`: the strip shows the old page until the view, an update later, has it `turn()`
    /// to the new one. False when there is no page to turn from, and the list should take `new` at once.
    @discardableResult func turn(from old: TaskBucket?, to new: TaskBucket) -> Bool {
        guard !tracking, let from = Self.page(of: old), Self.page(of: new) != nil else { return false }
        if !moving {
            let top = currentRowsTop
            instantly { base = from; slack = 0; displayed = old; liveRowsTop = top; moving = true }
            #if GESTURE_FIXTURE
            HomePagerProbe.shared.recordMoving(true)
            #endif
        }
        pending = new
        turns += 1
        return true
    }

    /// Turns the strip to the page of the status a tap chose.
    func turn() {
        guard let page = Self.page(of: pending) else { return }
        withAnimation(CommaMotion.settle) { displayed = pending }
        settle(to: page, speed: 0)
    }

    /// Commits the pending status immediately when a row on the settling strip is tapped: cancels the in-flight
    /// spring completion so `arrivals` never fires twice, snaps the strip to `pending` while keeping `moving == true`
    /// synchronously so `HomeView` suppresses its list crossfade during `query.select`, and dismisses the strip on
    /// the next turn via `rest()`.
    func commit() {
        guard moving else { return }
        settles += 1
        tracking = false
        activeOverlayTouches.removeAll()
        deferredRestSettle = nil
        if let page = Self.page(of: pending) {
            instantly { base = page; slack = 0 }
        }
        rest()
    }

    /// The list has taken `pending`: the strip, at rest over it, makes way on the next turn after the list has
    /// swapped its rows without animation, without holding up taps. If a finger is already down on an overlay row,
    /// dismissal waits until that touch ends so the button still receives `touchesEnded`.
    func rest() {
        let settle = settles
        if !activeOverlayTouches.isEmpty {
            deferredRestSettle = settle
            return
        }
        deferredRestSettle = nil
        Task { [weak self] in
            guard let self, self.settles == settle, !self.tracking else { return }
            guard self.activeOverlayTouches.isEmpty else {
                self.deferredRestSettle = settle
                return
            }
            self.instantly { self.moving = false; self.pending = nil; self.displayed = nil }
            #if GESTURE_FIXTURE
            HomePagerProbe.shared.recordMoving(false)
            #endif
        }
    }

    /// Springs the strip to `page`, starting at `speed` pages per second, and once it logically rests hands its status over.
    private func settle(to page: CGFloat, speed: CGFloat) {
        let base = base
        let remaining = page - base - slack
        settles += 1
        deferredRestSettle = nil
        let settle = settles
        let spring = CommaMotion.settle(velocity: abs(remaining) > 0.001 ? Double(speed / remaining) : 0)
        withAnimation(spring, completionCriteria: .logicallyComplete) { slack = page - base } completion: { [weak self] in
            guard let self, self.settles == settle, !self.tracking else { return }
            self.instantly { self.base = page; self.slack = 0 }
            self.arrivals += 1
            #if GESTURE_FIXTURE
            HomePagerProbe.shared.recordArrival(moving: self.moving, held: self.isHoldingOverlayTouch, arrivals: self.arrivals)
            #endif
        }
    }

    /// The finger's own part of the strip over the last tenth of a second, in pages per second; none once the finger
    /// has rested before letting go.
    private var fingerSpeed: CGFloat {
        let now = CACurrentMediaTime()
        guard let last = trail.last, let first = trail.first, now - last.time < 0.05,
              last.time - first.time > 0.008 else { return 0 }
        return (last.place - first.place) / CGFloat(last.time - first.time)
    }

    private static func page(of bucket: TaskBucket?) -> CGFloat? {
        bucket.flatMap { order.firstIndex(of: $0) }.map { CGFloat($0) }
    }

    /// Past the first or last page the strip gives less the farther it is pulled, as a scroll view does past its
    /// end, and never as much as a quarter page: the finger reaches the switcher's end half a status past the last.
    private static func resisting(_ place: CGFloat) -> CGFloat {
        let last = CGFloat(order.count - 1)
        func give(_ over: CGFloat) -> CGFloat { over * 0.25 * 0.55 / (0.25 + 0.55 * over) }
        if place < 0 { return -give(-place) }
        if place > last { return last + give(place - last) }
        return place
    }

    private func instantly(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }
}

/// The moving strip: each status's rows drawn where the list draws its own, side by side in the switcher's order,
/// the chosen status's alone visible. While settling after a tap, the target page's rows accept taps directly so
/// opening a task never waits for the spring tail; the list's rows take over once the strip rests.
struct HomeTaskPages: View {
    let store: CommaStore
    let query: HomeTaskQuery
    let pager: HomeTaskPager
    /// The list's `emptyHeight`, so a page with nothing to show centres it as the list does.
    let emptyHeight: CGFloat
    var openTask: (TaskBucket, TaskSummary) -> Void = { _, _ in }

    static func isPageInteractive(
        moving: Bool,
        tracking: Bool,
        rowsY: CGFloat,
        bucket: TaskBucket,
        pending: TaskBucket?,
        displayed: TaskBucket?
    ) -> Bool {
        moving && !tracking && rowsY >= -0.5 && bucket == pending && displayed == bucket
    }

    var body: some View {
        GeometryReader { proxy in
            if pager.moving {
                // Toward the trailing edge: right to left, the layout mirrors these offsets and the pages run leftward.
                let step = proxy.size.width
                let rowsY = pager.liveRowsTop - proxy.frame(in: .global).minY
                let clipTop = max(0, rowsY)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(HomeTaskPager.order.enumerated()), id: \.element) { index, bucket in
                        let interactive = Self.isPageInteractive(
                            moving: pager.moving,
                            tracking: pager.tracking,
                            rowsY: rowsY,
                            bucket: bucket,
                            pending: pager.pending,
                            displayed: pager.displayed
                        )
                        HomeTaskPage(
                            store: store,
                            query: query,
                            pager: pager,
                            bucket: bucket,
                            emptyHeight: emptyHeight,
                            interactive: interactive,
                            openTask: { openTask(bucket, $0) }
                        )
                            .frame(width: step, alignment: .top)
                            // Only the chosen status's rows show: a finger resting off its middle never shows the
                            // next status's rows beside them, and the page left behind fades as it slides away.
                            .opacity(bucket == (pager.displayed ?? pager.pending) ? 1 : 0)
                            .animation(CommaMotion.settle, value: pager.displayed)
                            .offset(x: CGFloat(index) * step)
                    }
                }
                .offset(y: rowsY)
                // The finger's part, then the springs'.
                .offset(x: -pager.base * step)
                .offset(x: -pager.slack * step)
                .frame(width: step, height: proxy.size.height, alignment: .topLeading)
                // Never draw over `HomeTaskHeader`, `PlatformCarousel`, the navigation bar or the status bar while a
                // scrolled list glides back to the top; leave the bottom open under the translucent switcher and bar.
                .mask(alignment: .top) {
                    Rectangle().padding(.top, clipTop).ignoresSafeArea(edges: .bottom)
                }
                .onDisappear { pager.clearOverlayTouches() }
            }
        }
        .allowsHitTesting(pager.moving && !pager.tracking)
        .accessibilityHidden(true)
    }
}

/// One status's rows on the strip. Its own view, so the strip moving does not read the rows again.
private struct HomeTaskPage: View {
    let store: CommaStore
    let query: HomeTaskQuery
    let pager: HomeTaskPager
    let bucket: TaskBucket
    let emptyHeight: CGFloat
    let interactive: Bool
    let openTask: (TaskSummary) -> Void

    /// Enough rows to fill the screen below the section title.
    private static let rowLimit = 16

    var body: some View {
        let rows = query.rows(for: bucket, tasks: store.tasks, pinned: store.pinnedTaskIDs, order: store.taskBoardOrder)
        let filling = store.hasMoreTasks && (
            bucket == query.selectedBucket
                ? (store.loadingMore || query.needsMore(visible: rows.count, hasMore: true))
                : true
        )
        VStack(spacing: 0) {
            if !store.tasksLoaded {
                TaskSkeletonRows(padded: true)
                    .allowsHitTesting(false)
            } else if store.taskListFailed, store.tasks.isEmpty {
                TaskListFailedState(store: store, minHeight: emptyHeight)
                    .allowsHitTesting(false)
            } else if rows.isEmpty, !filling {
                let reason: HomeTaskEmptyState.Reason = store.tasks.isEmpty
                    ? .noTasks
                    : (query.appliedCount > 0 ? .filtered : .status(bucket))
                HomeTaskEmptyState(reason: reason, messageComma: {}, clearFilters: {},
                                   lookFurther: store.hasMoreTasks ? {} : nil, minHeight: emptyHeight)
                    .allowsHitTesting(false)
            } else {
                ForEach(rows.prefix(Self.rowLimit)) { task in
                    TaskListRow(task: task, pinned: store.pinnedTaskIDs.contains(task.id)) {
                        if interactive { openTask(task) }
                    }
                    .padding(ListRowInset.task.edges)
                    .allowsHitTesting(interactive)
                    .gesture(OverlayTouchHold(enabled: interactive, pager: pager))
                }
                if store.hasMoreTasks, rows.count < Self.rowLimit, filling || !rows.isEmpty {
                    Group {
                        if filling {
                            ProgressView()
                        } else {
                            Button("Load more") {}
                                .buttonStyle(CommaButtonStyle(hierarchy: .secondary, compact: true))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
                }
            }
        }
    }
}


/// Passive recognizer that tracks active touches on an interactive overlay row so `HomeTaskPager.rest()` never
/// unmounts the button tree while a finger is down across `arrivals`.
private final class OverlayTouchWatcher: UIGestureRecognizer {
    weak var pager: HomeTaskPager?
    private var owned: Set<ObjectIdentifier> = []

    init(pager: HomeTaskPager) {
        self.pager = pager
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if owned.insert(id).inserted {
                pager?.beginOverlayTouch(id)
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if owned.remove(id) != nil {
                pager?.endOverlayTouch(id)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if owned.remove(id) != nil {
                pager?.endOverlayTouch(id)
            }
        }
    }

    override func reset() {
        releaseAll()
        super.reset()
    }

    func releaseAll() {
        guard !owned.isEmpty else { return }
        let ids = owned
        owned.removeAll()
        pager?.clearOverlayTouches(ids)
    }
}

/// Attaches `OverlayTouchWatcher` simultaneously alongside `TaskListRow`'s `Button` without blocking taps.
private struct OverlayTouchHold: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let pager: HomeTaskPager

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> OverlayTouchWatcher {
        let watcher = OverlayTouchWatcher(pager: pager)
        watcher.delegate = context.coordinator
        watcher.isEnabled = enabled
        return watcher
    }

    func updateUIGestureRecognizer(_ watcher: OverlayTouchWatcher, context: Context) {
        watcher.pager = pager
        watcher.isEnabled = enabled
        if !enabled { watcher.releaseAll() }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool { true }
    }
}
