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

    // A window running off its screen: the rows stay 12pt inside the screen's visible part.
    let off = CGRect(x: 1200, y: -300, width: 500, height: 500)
    let clamped = try ProposalPlacementSolver.place(stackSize: size, window: off, screens: screens).get()
    #expect(clamped.minY == 12)
    #expect(clamped.maxX == CGFloat(1500))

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

// MARK: - Wave 2a: selection anchoring, the preview's lines, and the new actions

private let screen = [
    (frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 949)),
]

@Test func standsJustBelowTheSelectionNeverOverIt() throws {
    let size = CGSize(width: 320, height: 160)
    let window = CGRect(x: 200, y: 100, width: 900, height: 700)
    // AppKit terms: the selection's bottom edge is at y 500.
    let selection = CGRect(x: 300, y: 500, width: 240, height: 36)
    let placed = try ProposalPlacementSolver.place(stackSize: size, window: window, selection: selection, screens: screen).get()
    #expect(placed == CGRect(x: 300, y: 500 - 8 - 160, width: 320, height: 160))
    #expect(!placed.intersects(selection))

    // No room below: just above it, still never over it.
    let low = CGRect(x: 300, y: 120, width: 240, height: 36)
    let above = try ProposalPlacementSolver.place(stackSize: size, window: window, selection: low, screens: screen).get()
    #expect(above.minY == low.maxY + 8)
    #expect(!above.intersects(low))

    // Its left edge on the selection's, kept 12pt inside the screen.
    let right = CGRect(x: 1400, y: 500, width: 80, height: 20)
    let clamped = try ProposalPlacementSolver.place(stackSize: size, window: window, selection: right, screens: screen).get()
    #expect(clamped.maxX == 1500)

    // A selection with no size: the window's corner, as without one.
    let empty = CGRect(x: 300, y: 500, width: 0, height: 0)
    let corner = try ProposalPlacementSolver.place(stackSize: size, window: window, selection: empty, screens: screen).get()
    #expect(corner == CGRect(x: 1100 - 16 - 320, y: 116, width: 320, height: 160))
}

@Test func readsTheSelectionTheFormatAndTheSiteAndOlderLinesStillRead() throws {
    let rich = item.replacingOccurrences(
        of: #""sourceKind":"slack""#, with: #""sourceKind":"slack","deliverableFormat":"comparison","siteHost":"docs.example.com""#
    )
    let line = #"{"type":"showProposals","items":[\#(rich)],"anchorRect":{"x":0,"y":0,"width":800,"height":600},"selectionRect":{"x":10,"y":20,"width":30,"height":40},"targetWindowNumber":1,"appearance":"light","locale":"zh-CN"}"#
    guard case let .proposals(.show(content)) = try decode(line) else {
        Issue.record("not a show")
        return
    }
    #expect(content.selectionRect == AnchorRect(x: 10, y: 20, width: 30, height: 40))
    #expect(content.locale == "zh-CN")
    #expect(content.items[0].format == .comparison)
    #expect(content.items[0].siteHost == "docs.example.com")

    // The Electron bridge's name for the selection, and a selection with no size.
    let electron = #"{"type":"showProposals","items":[\#(item)],"anchorRect":{"x":0,"y":0,"width":1,"height":1},"selectionBounds":{"x":1,"y":2,"width":3,"height":4}}"#
    guard case let .proposals(.show(bridged)) = try decode(electron) else { return }
    #expect(bridged.selectionRect == AnchorRect(x: 1, y: 2, width: 3, height: 4))
    let flat = #"{"type":"showProposals","items":[],"anchorRect":{"x":0,"y":0,"width":1,"height":1},"selectionRect":{"x":1,"y":2,"width":0,"height":4}}"#
    guard case let .proposals(.show(none)) = try decode(flat) else { return }
    #expect(none.selectionRect == nil)

    // A line without any of the new fields reads as before; a format the host does not know falls
    // back to the artifact kind (an R row's draft sheet is a PRD), never mislabels a comparison.
    guard case let .proposals(.show(old)) = try decode(#"{"type":"showProposals","items":[\#(item)],"anchorRect":{"x":0,"y":0,"width":1,"height":1}}"#) else { return }
    #expect(old.selectionRect == nil && old.locale.isEmpty)
    #expect(old.items[0].format == .prd)
    #expect(DeliverableFormat.of("summary", artifactKind: nil, lane: .result) == .summary)
    #expect(DeliverableFormat.of("reply_draft", artifactKind: nil, lane: .result) == .replyDraft)
    #expect(DeliverableFormat.of("future_kind", artifactKind: "demo", lane: .result) == .prototype)
    #expect(DeliverableFormat.of(nil, artifactKind: nil, lane: .task) == nil)
}

@Test func readsThePreviewsLinesAndPatchesOnlyWhatTheyName() throws {
    let show = #"{"type":"showProposalPreview","itemId":"r1","mailKey":"mail:q4","draftId":"draft_1","draftRev":2,"title":"Vendors","deliverableFormat":"comparison","bodyMarkdown":"| A | B |","streaming":true,"verified":false}"#
    guard case let .proposals(.showPreview(preview)) = try decode(show) else {
        Issue.record("not a preview")
        return
    }
    #expect(preview.format == .comparison)
    #expect(preview.streaming && !preview.verified && !preview.actionsUnlocked)

    let update = #"{"type":"updateProposalPreview","itemId":"r1","appendMarkdown":"\n| 1 | 2 |","streaming":false,"verified":true,"redactedCount":3}"#
    guard case let .proposals(.updatePreview(patch)) = try decode(update) else {
        Issue.record("not an update")
        return
    }
    let next = preview.updated(by: patch)
    #expect(next.bodyMarkdown == "| A | B |\n| 1 | 2 |")
    // `redactedCount` is no longer read: an older Main's line still decodes.
    #expect(next.verified)
    #expect(next.title == "Vendors")
    #expect(next.actionsUnlocked)
    // Checked but still coming, or whole but not checked: the actions wait.
    #expect(!next.updated(by: ProposalPreviewPatch(itemId: "r1", streaming: true)).actionsUnlocked)
    #expect(!next.updated(by: ProposalPreviewPatch(itemId: "r1", verified: false)).actionsUnlocked)
    #expect(try decode(#"{"type":"collapseProposalPreview"}"#) == .proposals(.collapsePreview))
}

@Test func sendsThePreviewsAndTheMenusActionsInMainsShape() throws {
    func object(_ action: ProposalAction) throws -> NSDictionary {
        let line = try #require(ProposalEvent.action(action).line)
        return try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? NSDictionary)
    }
    let row = ProposalItem(
        id: "r1", mailKey: "mail:q4", lane: .result, title: "Draft", primaryActionLabel: "Preview",
        draftId: "draft_1", draftRev: 2, siteHost: "docs.example.com"
    )
    #expect(try object(.of(.pause30m, row)) == [
        "type": "proposalAction", "action": "pause_30m", "itemId": "r1", "mailKey": "mail:q4", "draftId": "draft_1",
        "draftRev": 2,
    ])
    #expect(try object(.of(.muteSite, row))["siteHost"] as? String == "docs.example.com")
    let preview = ProposalExpandedPreview(itemId: "r1", mailKey: "mail:q4", draftId: "draft_1", draftRev: 3, title: "Draft")
    #expect(try object(.of(.steer, preview, instruction: "  Shorter  ")) == [
        "type": "proposalAction", "action": "steer", "itemId": "r1", "mailKey": "mail:q4", "draftId": "draft_1",
        "draftRev": 3, "instruction": "Shorter",
    ])
    for kind in [ProposalActionKind.popOut, .copyDraft, .insertBack, .createTask, .collapse] {
        #expect(try object(.of(kind, preview))["action"] as? String == kind.rawValue)
    }
    // Blank words are no refinement; long ones are cut to 500 characters.
    #expect(ProposalAction.of(.steer, preview, instruction: "   ").instruction == nil)
    #expect(ProposalAction.of(.steer, preview, instruction: String(repeating: "a", count: 900)).instruction == nil)
}

@Test func aSelectionOffTheScreenNeverPutsTheSurfaceOffIt() throws {
    let size = CGSize(width: 320, height: 160)
    let window = CGRect(x: 200, y: 100, width: 900, height: 700)
    let visible = CGRect(x: 0, y: 0, width: 1512, height: 949).insetBy(dx: 12, dy: 12)
    // Far above the screen: below it would still be above the screen's top; above it, further off.
    for selection in [
        CGRect(x: 300, y: 2_000, width: 100, height: 20),
        CGRect(x: 300, y: -900, width: 100, height: 20),
        CGRect(x: 300, y: 940, width: 100, height: 200),
    ] {
        let placed = try ProposalPlacementSolver.place(stackSize: size, window: window, selection: selection, screens: screen).get()
        #expect(visible.contains(placed), "\(selection) → \(placed)")
    }
    // Neither side fits: the window's corner.
    let tall = CGRect(x: 300, y: 100, width: 100, height: 800)
    let corner = try ProposalPlacementSolver.place(stackSize: size, window: window, selection: tall, screens: screen).get()
    #expect(corner == CGRect(x: 1100 - 16 - 320, y: 116, width: 320, height: 160))
}

@Test func theLockHoldsWhileARefinementIsOnItsWay() {
    let preview = ProposalExpandedPreview(itemId: "r1", title: "x", verified: true)
    #expect(preview.actionsUnlocked)
    #expect(!preview.updated(by: ProposalPreviewPatch(itemId: "r1", steerBusy: true)).actionsUnlocked)
    #expect(!preview.canInsertBack)
}

@Test func aSelectionOverSeveralLinesKeepsEveryLineClear() throws {
    let size = CGSize(width: 320, height: 160)
    let window = CGRect(x: 100, y: 100, width: 1000, height: 800)
    // AppKit terms: two lines, 22pt each, the selection their union (y 560…604).
    let first = CGRect(x: 260, y: 582, width: 384, height: 22)
    let second = CGRect(x: 118, y: 560, width: 396, height: 22)
    let selection = first.union(second)
    let placed = try ProposalPlacementSolver.place(stackSize: size, window: window, selection: selection, screens: screen).get()
    #expect(placed.maxY == selection.minY - 8)
    #expect(placed.minX == selection.minX)
    #expect(!placed.intersects(first) && !placed.intersects(second))
}

@Test func aPreviewTooTallForEitherSideStaysByTheSelectionOnScreen() throws {
    let window = CGRect(x: 100, y: 100, width: 1000, height: 800)
    let selection = CGRect(x: 300, y: 400, width: 200, height: 44)
    let tall = CGSize(width: 420, height: 500)
    let near = try ProposalPlacementSolver.place(
        stackSize: tall, window: window, selection: selection, stayNearSelection: true, screens: screen
    ).get()
    #expect(near.minX == 300)
    #expect(near.minY == 12)
    // Without it, the window's corner.
    let corner = try ProposalPlacementSolver.place(stackSize: tall, window: window, selection: selection, screens: screen).get()
    #expect(abs(corner.maxX - 1084) < 0.001)
}


@Test func aRefinementIsTakenUpTo500UTF8BytesAndNeverCut() {
    // The server takes 500 UTF-8 bytes: 166 Chinese characters (498) go whole, 167 (501) are refused, never cut.
    func words(_ s: String, _ n: Int) -> String { String(repeating: s, count: n) }
    #expect(ProposalAction(action: .steer, instruction: words("a", 500)).instruction == words("a", 500))
    #expect(ProposalAction(action: .steer, instruction: words("a", 501)).instruction == nil)
    #expect(ProposalAction(action: .steer, instruction: words("改", 166)).instruction == words("改", 166))
    #expect(ProposalAction(action: .steer, instruction: words("改", 167)).instruction == nil)
    // A family emoji is one character of 25 bytes: 20 are 500 bytes, 21 too many.
    #expect(ProposalAction(action: .steer, instruction: words("👨‍👩‍👧‍👦", 20)).instruction == words("👨‍👩‍👧‍👦", 20))
    #expect(ProposalAction(action: .steer, instruction: words("👨‍👩‍👧‍👦", 21)).instruction == nil)
    // Surrounding spaces are not counted.
    #expect(ProposalAction.instructionFits("  " + words("改", 166) + "\n"))
}

@Test func aRowThatMayGrowNeverStandsOffTheScreenByASelectionFarFromIt() throws {
    // The screen's room is 12…937; a 34pt row that may grow to 260; a selection far above the screen (y 2000).
    let size = CGSize(width: 320, height: 34)
    let window = CGRect(x: 200, y: 100, width: 900, height: 700)
    let visible = CGRect(x: 0, y: 0, width: 1512, height: 949).insetBy(dx: 12, dy: 12)
    for selection in [
        CGRect(x: 300, y: 2_000, width: 100, height: 20),
        CGRect(x: 300, y: -900, width: 100, height: 20),
    ] {
        let placed = try ProposalPlacementSolver.place(
            stackSize: size, window: window, selection: selection, requiredHeight: 260, screens: screen
        ).get()
        #expect(placed.minY != 2_000 - 8 - 34)
        #expect(visible.contains(placed), "\(selection) → \(placed)")
    }
}
