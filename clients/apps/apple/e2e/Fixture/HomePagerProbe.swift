import Foundation
import Observation

/// Records `HomeTaskPager` touch, arrival, and task-open events during `CommaGestureTests` (`--home-pager-probe`).
@MainActor @Observable final class HomePagerProbe {
    static let shared = HomePagerProbe()
    static let turnHomeToDoneNotification = Notification.Name("surf.comma.fixture.turnHomeToDone")

    private(set) var moving = false
    private(set) var arrivals = 0
    private(set) var opens: [String] = []
    private(set) var events: [String] = []

    func recordMoving(_ moving: Bool) {
        self.moving = moving
    }

    func recordTouchDown(moving: Bool, arrivals: Int) {
        self.moving = moving
        self.arrivals = arrivals
        events.append("td(m=\(moving ? 1 : 0),a=\(arrivals))")
    }

    func recordTouchUp(moving: Bool, arrivals: Int) {
        self.moving = moving
        self.arrivals = arrivals
        events.append("tu(m=\(moving ? 1 : 0),a=\(arrivals))")
    }

    func recordArrival(moving: Bool, held: Bool, arrivals: Int) {
        self.moving = moving
        self.arrivals = arrivals
        events.append("arr(m=\(moving ? 1 : 0),h=\(held ? 1 : 0),a=\(arrivals))")
    }

    func recordOpen(source: String, taskID: String, moving: Bool, arrivals: Int) {
        self.moving = moving
        self.arrivals = arrivals
        opens.append("\(source):\(taskID)")
        events.append("open(\(source),\(taskID),m=\(moving ? 1 : 0),a=\(arrivals))")
    }

    var summary: String {
        let opensPart = opens.isEmpty ? "none" : opens.joined(separator: ",")
        let eventsPart = events.isEmpty ? "none" : events.joined(separator: ";")
        return "moving=\(moving ? 1 : 0)|arrivals=\(arrivals)|opens=\(opensPart)|events=\(eventsPart)"
    }
}
