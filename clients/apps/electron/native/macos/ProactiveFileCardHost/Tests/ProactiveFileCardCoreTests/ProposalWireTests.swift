import CoreGraphics
import Foundation
import ProactiveFileCardCore
import Testing

// Main's lines for the proposal rows (file-card-host-bridge.ts), the action lines that go
// back, and where the rows go on screen.

private func decode(_ json: String) throws -> HostCommand {
    try JSONDecoder().decode(HostCommand.self, from: Data(json.utf8))
}

private let item = #"{"id":"r1","mailKey":"mail:q4","lane":"R","title":"Q4 Review PRD draft","subtitle":"Ready","primaryActionLabel":"Preview","dismissLabel":"Dismiss","draftId":"draft_1","draftRev":2,"intentEpoch":"e1","sourceKind":"slack"}"#

@Test func readsMainsRowsUndoAndWindow() throws {
    let task = #"{"id":"t1","mailKey":"mail:m","lane":"T","title":"Track Q4 margin gap","subtitle":"From #finance","primaryActionLabel":"Create Task","dismissLabel":"Dismiss","intentEpoch":"e1","sourceKind":"slack","state":"applying"}"#
    let line = #"{"type":"showProposals","items":[\#(item),\#(task)],"undoBanner":{"draftId":"draft_0","draftRev":1,"rowGeneration":4,"label":"Draft discarded","undoLabel":"Undo","remainingMs":7000},"anchorRect":{"x":10,"y":20,"width":800,"height":600},"targetWindowNumber":42,"appearance":"dark"}"#
    guard case let .proposals(.show(content)) = try decode(line) else {
        Issue.record("not a show")
        return
    }
    #expect(content.items.map(\.id) == ["r1", "t1"])
    #expect(content.items[0].lane == .result)
    #expect(content.items[0].draftRev == 2)
    #expect(content.items[1].state == .applying)
    #expect(content.undo == ProposalUndo(
        draftId: "draft_0", draftRev: 1, rowGeneration: 4, label: "Draft discarded", undoLabel: "Undo", remainingMs: 7_000
    ))
    #expect(content.anchorRect == AnchorRect(x: 10, y: 20, width: 800, height: 600))
    #expect(content.targetWindowNumber == 42)
    #expect(content.appearance == .dark)
}

@Test func keepsAtMostThreeRowsAndDrawsAStateItDoesNotKnowAsNone() throws {
    let unknown = item.replacingOccurrences(of: #""sourceKind":"slack""#, with: #""sourceKind":"slack","state":"queued""#)
    let line = #"{"type":"showProposals","items":[\#(unknown),\#(item),\#(item),\#(item)],"anchorRect":{"x":0,"y":0,"width":1,"height":1},"targetWindowNumber":0,"appearance":"system"}"#
    guard case let .proposals(.show(content)) = try decode(line) else {
        Issue.record("not a show")
        return
    }
    #expect(content.items.count == 3)
    #expect(content.items[0].state == nil)
}

@Test func tellsTheRowsLinesFromTheFileCardsLines() throws {
    #expect(try decode(#"{"type":"hideProposals"}"#) == .proposals(.hide(immediate: false)))
    #expect(try decode(#"{"type":"hideProposals","immediate":true}"#) == .proposals(.hide(immediate: true)))
    #expect(
        try decode(#"{"type":"repositionProposals","anchorRect":{"x":1,"y":2,"width":3,"height":4},"targetWindowNumber":7}"#)
            == .proposals(.reposition(anchorRect: AnchorRect(x: 1, y: 2, width: 3, height: 4), targetWindowNumber: 7))
    )
    #expect(try decode(#"{"type":"hide","cardId":"c1"}"#) == .card(.hide(cardId: "c1", immediate: false)))
    #expect(try decode(#"{"type":"quit"}"#) == .card(.quit))
}

@Test func sendsActionsInMainsStrictShape() throws {
    func object(_ action: ProposalAction) throws -> NSDictionary {
        let line = try #require(ProposalEvent.action(action).line)
        return try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? NSDictionary)
    }
    let result = ProposalItem(
        id: "r1", mailKey: "mail:q4", lane: .result, title: "Draft", primaryActionLabel: "Preview",
        draftId: "draft_1", draftRev: 2
    )
    let task = ProposalItem(id: "t1", mailKey: "mail:m", lane: .task, title: "Task", primaryActionLabel: "Create Task")
    #expect(try object(.primary(result)) == [
        "type": "proposalAction", "action": "preview", "itemId": "r1", "mailKey": "mail:q4", "draftId": "draft_1",
        "draftRev": 2,
    ])
    #expect(try object(.primary(task)) == ["type": "proposalAction", "action": "apply", "itemId": "t1", "mailKey": "mail:m"])
    #expect(try object(.dismiss(task)) == ["type": "proposalAction", "action": "dismiss", "itemId": "t1", "mailKey": "mail:m"])
    let undo = ProposalUndo(draftId: "draft_0", draftRev: 1, rowGeneration: 0, label: "", undoLabel: "", remainingMs: 1)
    #expect(try object(.undo(undo)) == [
        "type": "proposalAction", "action": "undo_discard", "draftId": "draft_0", "draftRev": 1, "rowGeneration": 0,
    ])
    // What Main's schema refuses is left out: empty identifiers, revisions below 1.
    let bare = ProposalItem(id: "x", mailKey: "", lane: .result, title: "", primaryActionLabel: "", draftId: "", draftRev: 0)
    #expect(try object(.dismiss(bare)) == ["type": "proposalAction", "action": "dismiss", "itemId": "x"])
}

@Test func placesTheRowsInsideTheWindowsCornerOnItsScreen() throws {
    let screens = [
        (frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 949)),
        (frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080), visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055)),
    ]
    let size = CGSize(width: 296, height: 148)
    let window = CGRect(x: 200, y: 100, width: 900, height: 700)
    let placed = try ProposalPlacementSolver.place(stackSize: size, window: window, screens: screens).get()
    #expect(placed == CGRect(x: 1100 - 16 - 296, y: 100 + 16, width: 296, height: 148))

    // A window running off its screen: the rows stay on the screen's visible part.
    let off = CGRect(x: 1200, y: -300, width: 500, height: 500)
    let clamped = try ProposalPlacementSolver.place(stackSize: size, window: off, screens: screens).get()
    #expect(clamped.minY == 8)
    #expect(clamped.maxX == CGFloat(1504))

    // On the screen holding most of the window.
    let second = try ProposalPlacementSolver.place(
        stackSize: size, window: CGRect(x: 1600, y: 100, width: 900, height: 700), screens: screens
    ).get()
    #expect(second.maxX == CGFloat(2484))

    #expect(throws: CardSkipReason.noScreen) {
        try ProposalPlacementSolver.place(stackSize: size, window: .zero, screens: screens).get()
    }
}

@Test func readsEachRowsTimeAndTellsWhenOneRanOut() throws {
    let created = #"{"id":"t1","mailKey":"mail:m","lane":"T","title":"Track Q4 margin gap","subtitle":"Task created","primaryActionLabel":"Open","dismissLabel":"Dismiss","intentEpoch":"e1","sourceKind":"slack","state":"created","autoDismissMs":4000}"#
    let untimed = item.replacingOccurrences(of: #""sourceKind":"slack""#, with: #""sourceKind":"slack","autoDismissMs":0"#)
    let line = #"{"type":"showProposals","items":[\#(created),\#(untimed)],"anchorRect":{"x":0,"y":0,"width":1,"height":1},"targetWindowNumber":0,"appearance":"system"}"#
    guard case let .proposals(.show(content)) = try decode(line) else {
        Issue.record("not a show")
        return
    }
    #expect(content.items[0].state == .created)
    #expect(content.items[0].autoDismissMs == 4_000)
    // No time, or none worth keeping: the row stays until Main takes it away.
    #expect(content.items[1].autoDismissMs == nil)
    #expect(ProposalAction.primary(content.items[0]).action == .openTask)
    #expect(
        ProposalEvent.closed(itemId: "t1", mailKey: "mail:m", reason: .timeout).line
            == #"{"itemId":"t1","mailKey":"mail:m","reason":"timeout","type":"proposalClosed"}"#
    )
    #expect(
        ProposalEvent.closed(itemId: "t1", mailKey: "", reason: .timeout).line
            == #"{"itemId":"t1","reason":"timeout","type":"proposalClosed"}"#
    )
    // Held by the pointer: each timed row with the time it will have when the pointer lets go.
    #expect(
        ProposalEvent.held([
            ProposalHeldTime(itemId: "t1", mailKey: "mail:m", remainingMs: 21_000),
            ProposalHeldTime(itemId: "r1", mailKey: "", remainingMs: 0),
        ]).line
            == #"{"items":[{"itemId":"t1","mailKey":"mail:m","remainingMs":21000},{"itemId":"r1","remainingMs":0}],"type":"proposalsHeld"}"#
    )
}

@Test func decodesOptionalArtifactKindForResultRows() throws {
    let prd = item.replacingOccurrences(of: #""sourceKind":"slack""#, with: #""sourceKind":"slack","artifactKind":"prd""#)
    let image = item.replacingOccurrences(of: #""id":"r1""#, with: #""id":"r2""#)
        .replacingOccurrences(of: #""sourceKind":"slack""#, with: #""sourceKind":"slack","artifactKind":"image""#)
    let demo = item.replacingOccurrences(of: #""id":"r1""#, with: #""id":"r3""#)
        .replacingOccurrences(of: #""sourceKind":"slack""#, with: #""sourceKind":"slack","artifactKind":"demo""#)
    let line = #"{"type":"showProposals","items":[\#(prd),\#(image),\#(demo)],"anchorRect":{"x":0,"y":0,"width":1,"height":1},"targetWindowNumber":0,"appearance":"system"}"#
    guard case let .proposals(.show(content)) = try decode(line) else {
        Issue.record("not a show")
        return
    }
    #expect(content.items.map(\.artifactKind) == ["prd", "image", "demo"])

    let legacyLine = #"{"type":"showProposals","items":[\#(item)],"anchorRect":{"x":0,"y":0,"width":1,"height":1},"targetWindowNumber":0,"appearance":"system"}"#
    guard case let .proposals(.show(legacy)) = try decode(legacyLine) else {
        Issue.record("not a show")
        return
    }
    #expect(legacy.items.first?.artifactKind == nil)
}

private func loadSharedWireCases() throws -> [[String: Any]] {
    let thisFile = URL(fileURLWithPath: #filePath)
    // .../clients/apps/electron/native/macos/ProactiveFileCardHost/Tests/ProactiveFileCardCoreTests/ProposalWireTests.swift
    // Walk up 8 levels to .../clients/, then shared/proactivity-wire-cases.json
    let clientsDir = thisFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let fixtureURL = clientsDir.appendingPathComponent("shared/proactivity-wire-cases.json")
    let data = try Data(contentsOf: fixtureURL)
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require(root["cases"] as? [[String: Any]])
}

@Test func replaysSharedWireCasesBridgePayloads() throws {
    let cases = try loadSharedWireCases()
    #expect(cases.count == 9)

    var sawNonPrdFormats = Set<String>()
    var sawArtifactKinds = Set<String>()

    for wireCase in cases {
        let cid = try #require(wireCase["id"] as? String)
        let bridgeObj = try #require(wireCase["bridge_payload"] as? [String: Any])
        let bridgeData = try JSONSerialization.data(withJSONObject: bridgeObj)
        let cmd = try JSONDecoder().decode(HostCommand.self, from: bridgeData)
        guard case let .proposals(.show(content)) = cmd else {
            Issue.record("bridge_payload did not decode to showProposals for \(cid)")
            continue
        }
        #expect(content.items.count == 1)
        let decodedItem = try #require(content.items.first)
        #expect(decodedItem.lane == .result)
        #expect(decodedItem.intentOnly == true)
        #expect(decodedItem.draftRev == nil)

        // When draftRev is absent (on-demand intent), primary action omits draftRev.
        let primaryAction = ProposalAction.primary(decodedItem)
        #expect(primaryAction.action == .preview)
        #expect(primaryAction.draftRev == nil)

        if let ak = decodedItem.artifactKind {
            sawArtifactKinds.insert(ak)
        }
        if let fmt = decodedItem.deliverableFormat, fmt != "prd" {
            sawNonPrdFormats.insert(fmt)
        }
    }

    #expect(sawArtifactKinds == Set(["prd", "image", "demo"]))
    #expect(sawNonPrdFormats == Set(["comparison", "summary", "reply_draft"]))
}
