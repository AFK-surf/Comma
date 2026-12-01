import Foundation
import Testing
@testable import QuickChatCore

struct QuickChatTargetsTests {
    private let own = QuickChatTarget(id: "own", label: "Personal")
    private let team = QuickChatTarget(id: "team", label: "Acme")

    @Test func mainsWorkspacesArriveAsACommand() throws {
        let line = #"{"type":"workspaces","items":[{"id":"own","label":"Personal"},{"id":"team","label":"Acme"}],"target":null}"#
        let command = try JSONDecoder().decode(HostCommand.self, from: Data(line.utf8))
        #expect(command == .workspaces([own, team], target: nil))
    }

    @Test func tabChoosesTheNextForThisQuickChatOnly() {
        var targets = QuickChatTargets()
        targets.update([own, team], target: "own")
        #expect(targets.isShown)
        #expect(targets.label == "Personal")
        targets.next()
        #expect(targets.selected == "team")
        targets.next()
        #expect(targets.selected == "own")
        targets.next()
        // The next Quick Chat starts at the one the app works in.
        targets.reset()
        #expect(targets.selected == "own")
    }

    @Test func oneWorkspaceShowsNothingAndAGoneChoiceFallsBack() {
        var targets = QuickChatTargets()
        targets.update([own], target: "own")
        #expect(!targets.isShown)
        #expect(targets.label == nil)
        targets.update([own, team], target: "own")
        targets.next()
        // The chosen team workspace went away: nothing chosen falls to another on its own but Main's target.
        targets.update([own], target: nil)
        #expect(targets.selected == nil)
    }

    @Test func aGoneWorkspaceBlocksSendingUntilAnotherIsChosen() throws {
        let line = #"{"type":"workspaces","items":[{"id":"own","label":"Personal"}],"target":null,"lost":{"label":"Acme · Unavailable","message":"Choose another"}}"#
        guard case let .workspaces(items, target, lost) = try JSONDecoder().decode(HostCommand.self, from: Data(line.utf8))
        else { Issue.record(); return }
        var targets = QuickChatTargets()
        targets.update(items, target: target, lost: lost)
        targets.reset()
        // The words stay: Return sends nothing anywhere while the gone workspace is the target.
        #expect(targets.blocksSend)
        #expect(targets.label == "Acme · Unavailable")
        // Only the person's explicit choice unblocks it.
        targets.next()
        #expect(!targets.blocksSend)
        #expect(targets.selected == "own")
        targets.reset()
        #expect(targets.blocksSend)
    }

    @Test func aSendCarriesItsWorkspace() throws {
        let event = HostEvent.submit(requestId: "r", text: "hi", draft: "", audio: nil, workspace: "team")
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        #expect(wire["workspace"] as? String == "team")
    }
}
