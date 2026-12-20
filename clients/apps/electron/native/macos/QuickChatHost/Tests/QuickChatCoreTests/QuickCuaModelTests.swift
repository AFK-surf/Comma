import Testing
@testable import QuickChatCore

struct QuickCuaModelTests {
    @Test func followUpRecovery() {
        for busy in [true, false] {
            var queue = SkydiveDrafts()
            let pair = QuickCuaStatus(steps: [], running: 1, drafts: ["A", "B"], draftSession: 1, draftNonce: 2)
            _ = queue.receive(pair)
            if busy {
                #expect(queue.next(empty: false, composing: false) == nil)
                #expect(queue.next(empty: true, composing: true) == nil)
            }
            #expect(queue.next(empty: true, composing: false) == "A")
            _ = queue.receive(pair)
            #expect(queue.next(empty: true, composing: false) == "B")
            #expect(queue.next(empty: true, composing: false) == nil)
            queue = SkydiveDrafts()
            _ = queue.receive(pair)
            let changed = queue.receive(QuickCuaStatus(steps: [], running: 1, draftSession: 2))
            #expect(changed)
            #expect(queue.next(empty: true, composing: false) == nil)
        }
    }

    private func working(_ running: Int) -> QuickCuaStatus {
        QuickCuaStatus(steps: [QuickCuaStep(text: "Opening Calendar", state: .working, taskId: "t1")], running: running)
    }

    /// Words finish, then go: the run starts only when they go.
    private func ask(_ model: inout QuickCuaModel, _ id: String) {
        model.finish(id)
        _ = model.take(id)
        model.send(id)
    }

    @Test func stoppingHidesTheStatusLabelAndKeepsTheReply() {
        var model = QuickCuaModel()
        model.compose()
        model.receive(QuickCuaStatus(steps: [], running: 1, speech: "One\nTwo", statusLabel: "Working"))
        #expect(model.speech == "One\nTwo")
        #expect(model.statusLabel == "Working")
        _ = model.stop(stopped: "Stopped")
        #expect(model.statusLabel == nil)
        #expect(model.speech == "One\nTwo")
        model.receive(QuickCuaStatus(steps: [], running: 0, statusLabel: "Done"))
        #expect(model.statusLabel == "Done")
        #expect(model.speech == nil)
    }

    @Test func stopDropsWordsStillFinishingAndEndsALocalRunAtOnce() {
        var model = QuickCuaModel()
        model.compose()
        model.finish("r1")
        #expect(model.running)
        // Nothing reached Main yet: it ends here, and Main is told since it may have an earlier request.
        let r1 = model.stop(stopped: "Stopped")
        #expect(r1)
        let r2 = model.take("r1")
        #expect(!r2)
        #expect(model.steps == [QuickCuaStep(text: "Stopped", state: .stopped)])
        #expect(model.finished)
    }

    @Test func aRequestHandedToMainIsStoppedThereBeforeItsStatusCountsIt() {
        var model = QuickCuaModel()
        model.compose()
        ask(&model, "r1")
        // Main answered, but its status does not count the request yet.
        let answered1 = model.answer("r1", ok: true, message: "")
        #expect(answered1)
        #expect(model.atMain)
        let r1 = model.stop(stopped: "Stopped")
        #expect(r1)
        #expect(model.stopping)
        // Main reads the stop after the request: a status from before it counts what it stops, and is not taken;
        // the one that counts nothing ends the stop.
        #expect(!model.running)
        model.receive(working(1))
        #expect(model.stopping)
        #expect(!model.atMain)
        model.receive(QuickCuaStatus(steps: [QuickCuaStep(text: "Done", state: .done)], running: 0))
        #expect(!model.stopping)
        #expect(model.finished)
    }

    @Test func anAnsweredRequestCountsUntilTheNextStatus() {
        var model = QuickCuaModel()
        ask(&model, "r1")
        _ = model.answer("r1", ok: true, message: "")
        #expect(model.running)
        model.receive(working(1))
        #expect(model.sent.isEmpty)
        model.receive(QuickCuaStatus(steps: [QuickCuaStep(text: "Added", state: .done)], running: 0))
        #expect(model.finished)
    }

    @Test func stopAsksMainOnceAndWaitsForItsStatus() {
        var model = QuickCuaModel()
        ask(&model, "r1")
        _ = model.answer("r1", ok: true, message: "")
        model.receive(working(1))
        let r4 = model.stop(stopped: "Stopped")
        #expect(r4)
        #expect(model.stopping)
        let r5 = model.stop(stopped: "Stopped")
        #expect(!r5)
        model.receive(QuickCuaStatus(steps: [QuickCuaStep(text: "Stopped", state: .stopped)], running: 0))
        #expect(!model.stopping)
        #expect(model.finished)
    }

    @Test func aRequestStillFinishingKeepsTheRunGoingAfterAnotherEnds() {
        var model = QuickCuaModel()
        ask(&model, "a")
        model.finish("b")
        _ = model.answer("a", ok: true, message: "")
        // A is done while B's words still finish: not over.
        model.receive(QuickCuaStatus(steps: [QuickCuaStep(text: "Added", state: .done)], running: 0))
        #expect(model.running)
        #expect(!model.finished)
        // B goes after A's run ended: a run of its own, which ends on Main refusing it.
        _ = model.take("b")
        model.send("b")
        let answered2 = model.answer("b", ok: false, message: "Comma didn’t take that.")
        #expect(answered2)
        #expect(model.finished)
        #expect(model.steps.map(\.text) == ["Comma didn’t take that."])
        let answered3 = model.answer("other", ok: true, message: "")
        #expect(!answered3)
    }

    @Test func wordsThatSettleEmptyLeaveAFinishedRunAsItWas() {
        var model = QuickCuaModel()
        ask(&model, "a")
        _ = model.answer("a", ok: true, message: "")
        model.receive(QuickCuaStatus(steps: [QuickCuaStep(text: "Added", state: .done)], running: 0))
        model.finish("cough")
        #expect(!model.finished)
        _ = model.take("cough")
        #expect(model.finished)
        #expect(model.steps.map(\.text) == ["Added"])
        // A request that goes starts a new run.
        model.finish("b")
        _ = model.take("b")
        model.send("b")
        #expect(model.steps.isEmpty)
        #expect(model.running)
    }

    @Test func closingTellsMainOnceForEachOpening() {
        var model = QuickCuaModel()
        let r6 = model.close()
        #expect(!r6)
        // Opened and closed with nothing asked: Main hangs up the call it dialled ahead.
        model.compose()
        let r7 = model.close()
        #expect(r7)
        model.compose()
        ask(&model, "a")
        let r8 = model.close()
        #expect(r8)
        #expect(model.phase == .idle)
        let r9 = model.close()
        #expect(!r9)
    }

    @Test func theCapsuleShowsTheRunsTaskTitleOnlyWhileItRuns() {
        var model = QuickCuaModel()
        model.compose()
        ask(&model, "r1")
        #expect(model.taskTitle == nil)
        let titled = { (running: Int, title: String?) in
            QuickCuaStatus(
                steps: [QuickCuaStep(text: "Opening Mail", state: .working)], running: running, taskTitle: title
            )
        }
        model.receive(titled(1, "Reply to Lin"))
        #expect(model.taskTitle == "Reply to Lin")
        // A second request's Task: the newest Main names.
        model.receive(titled(2, "Book a table"))
        #expect(model.taskTitle == "Book a table")
        // Stopping: the capsule is the run's no longer, a status from before the stop not bringing it back.
        _ = model.stop(stopped: "Stopped")
        #expect(model.taskTitle == nil)
        model.receive(titled(1, "Book a table"))
        #expect(model.taskTitle == nil)
        model.receive(titled(0, nil))
        ask(&model, "r2")
        model.receive(titled(1, "Reply to Lin"))
        #expect(model.taskTitle == "Reply to Lin")
        // Everything over: listening again, whatever the status still names.
        model.receive(titled(0, "Reply to Lin"))
        #expect(model.taskTitle == nil)
        model.receive(titled(1, "Reply to Lin"))
        model.compose()
        #expect(model.taskTitle == nil)
        model.receive(titled(1, "Reply to Lin"))
        _ = model.close()
        #expect(model.taskTitle == nil)
    }

    @Test func aRunThePersonStoppedEndsWithoutTheOverlayGoingUntilTheNextRequest() {
        var model = QuickCuaModel()
        model.compose()
        ask(&model, "r1")
        _ = model.answer("r1", ok: true, message: "")
        model.receive(working(1))
        let asked = model.stop(stopped: "Stopped")
        #expect(asked)
        #expect(model.stopped)
        model.receive(QuickCuaStatus(steps: [QuickCuaStep(text: "Done", state: .done)], running: 0))
        #expect(model.finished)
        #expect(model.stopped)
        // The next request starts a run of its own, which ends as runs do.
        ask(&model, "r2")
        #expect(!model.stopped)
        #expect(model.steps.isEmpty)
    }
}
