import Foundation

/// Quick Control Computer's rules, without AppKit: whether it waits for a
/// first request or shows a run, which steps it shows, what stopping does,
/// and when Main hears that it closed.
///
/// A request is `finishing` from the pause that ends it until its words are
/// settled, then `sent` once handed to Main, until Main answers it and its next
/// status counts it. Stop drops finishing words, so they never go, and asks
/// Main to stop whenever something may be with it. Main hears when the overlay
/// closes, once for each time it opened (`open`).
public struct QuickCuaModel: Sendable {
    public enum Phase: Sendable {
        case idle
        /// Open and listening, nothing asked yet.
        case composing
        /// Something was asked: the overlay shows the run, and listens for more.
        case running
    }

    /// At most this many steps show, newest last.
    public static let shownSteps = 3

    public private(set) var phase = Phase.idle
    public private(set) var status = QuickCuaStatus.none
    /// Requests that failed before the Router took them, as steps.
    public private(set) var failures: [QuickCuaStep] = []
    public private(set) var finishing: Set<String> = []
    /// Handed to Main: true once Main answered it, until a status (which then counts it) arrives.
    public private(set) var sent: [String: Bool] = [:]
    public private(set) var stopping = false
    /// Stop and Esc mark the run as stopped before the controller closes the overlay and turns off the microphone.
    public private(set) var stopped = false
    /// The overlay opened since it last closed: Main dialled ahead for it, and may have a request.
    public private(set) var open = false

    public init() {}

    public var steps: [QuickCuaStep] { Array((status.steps + failures).suffix(Self.shownSteps)) }
    /// Something asked is with Main: its status may not count it yet.
    public var atMain: Bool { status.running > 0 || !sent.isEmpty }
    public var running: Bool { atMain || !finishing.isEmpty }
    /// Everything asked is over: the last step shows for a moment, then the overlay goes.
    public var finished: Bool { !running && steps.last?.isLast == true }
    /// The title of the Task Main's run is in now, which the capsule shows in place of "Listening": none once nothing
    /// runs or while it stops. Main's status alone says it, so an earlier listening's or opening's never shows.
    public var taskTitle: String? { status.running > 0 && !stopping ? status.taskTitle : nil }
    public var speech: String? { status.speech }
    public var statusLabel: String? { !stopping ? status.statusLabel : nil }
    /// Skydive: an action waiting for the person's Continue or Cancel.
    public var actions: [QuickCuaAction] { stopping ? [] : status.actions }
    public var confirm: QuickCuaConfirm? { stopping ? nil : status.confirm }

    /// The shortcut opens it: listening for a request, with nothing of an earlier opening.
    public mutating func compose() {
        self = QuickCuaModel()
        phase = .composing
        open = true
    }

    /// A pause in speech: what was said finishes (`take`), then goes to Main (`send`) or, with no words, does not.
    public mutating func finish(_ requestId: String) {
        finishing.insert(requestId)
    }

    /// The request's words are settled: whether they may still go (not stopped meanwhile).
    public mutating func take(_ requestId: String) -> Bool {
        finishing.remove(requestId) != nil
    }

    /// The words go to Main. A new run starts after a finished one.
    public mutating func send(_ requestId: String) {
        if finished {
            status = .none
            failures = []
        }
        sent[requestId] = false
        stopping = false
        stopped = false
        phase = .running
    }

    /// Main's answer for a request: false when it is not one of these.
    public mutating func answer(_ requestId: String, ok: Bool, message: String) -> Bool {
        guard sent[requestId] != nil else { return false }
        if ok {
            sent[requestId] = true
        } else {
            sent[requestId] = nil
            fail(message: message)
        }
        return true
    }

    /// A request failed before it reached Main's run.
    public mutating func fail(message: String) {
        failures = Array((failures + [QuickCuaStep(text: message, state: .failed)]).suffix(Self.shownSteps))
    }

    /// Main's run. While a stop is on its way, statuses Main told before it still count what it stops: only one that
    /// counts nothing ends the stop.
    public mutating func receive(_ status: QuickCuaStatus) {
        guard !stopping || status.running == 0 else { return }
        self.status = status
        sent = sent.filter { !$0.value }
        stopping = false
    }

    /// The stop button or Esc: whether Main is asked to stop. Words still finishing never go; with nothing at Main,
    /// the run ends at once on `stopped`. Main reads the stop after every request handed to it, so those are its
    /// status's to count from then on.
    public mutating func stop(stopped: String) -> Bool {
        guard running, !stopping else { return false }
        finishing.removeAll()
        self.stopped = true
        guard atMain else {
            failures = Array((failures + [QuickCuaStep(text: stopped, state: .stopped)]).suffix(Self.shownSteps))
            return open
        }
        // What Main ran is the stop's now: neither its count nor its title shows again, even before Main's answer.
        status.running = 0
        status.taskTitle = nil
        status.confirm = nil
        sent = [:]
        stopping = true
        return true
    }

    /// Main names a new listening while the overlay is open: a stop of the earlier one never reaches it, so its
    /// statuses count again.
    public mutating func relisten() {
        stopping = false
    }

    /// The overlay goes: whether Main is told (`cuaDismiss`), once for each time it opened.
    public mutating func close() -> Bool {
        let told = open
        self = QuickCuaModel()
        return told
    }
}

/// The nonce counts failures, including messages evicted from the bounded history.
public struct SkydiveDrafts {
    private var session: Int?
    public var paused = false
    private var seen = 0
    private var pending: [String] = []

    public init() {}

    public mutating func receive(_ status: QuickCuaStatus) -> Bool {
        let changed = session != nil && status.draftSession != session
        if changed { self = Self() }
        session = status.draftSession
        if let end = status.draftNonce, end > seen {
            let batch = status.drafts ?? status.draft.map { [$0] } ?? []
            pending = Array((pending + batch.suffix(end - seen).filter { !$0.isEmpty }).suffix(32))
            paused = false
            seen = end
        }
        return changed
    }

    public mutating func next(empty: Bool, composing: Bool) -> String? {
        guard !paused, empty, !composing, !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }
}
