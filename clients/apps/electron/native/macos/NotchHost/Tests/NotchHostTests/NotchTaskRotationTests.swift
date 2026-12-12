import AppKit
import SwiftUI
import Testing
@testable import NotchHost

@Test func rotatesThroughEveryTaskAndWraps() {
    var rotation = CommaNotchTaskRotation()
    rotation.update(taskIDs: ["a", "b", "c"])
    #expect(rotation.currentTaskID == "a")
    rotation.advance()
    #expect(rotation.currentTaskID == "b")
    rotation.advance()
    #expect(rotation.currentTaskID == "c")
    rotation.advance()
    #expect(rotation.currentTaskID == "a")
}

@Test func projectionUpdatesPreserveTheVisibleTask() {
    var rotation = CommaNotchTaskRotation()
    rotation.update(taskIDs: ["a", "b"])
    rotation.advance()
    rotation.update(taskIDs: ["new", "b", "a"])
    #expect(rotation.currentTaskID == "b")
    rotation.advance()
    #expect(rotation.currentTaskID == "a")
    rotation.advance()
    #expect(rotation.currentTaskID == "new")
}

@Test func notifiedUpdateShowsTheNewestTask() {
    var rotation = CommaNotchTaskRotation()
    rotation.update(taskIDs: ["a", "b"])
    rotation.advance()
    rotation.update(taskIDs: ["new", "a", "b"], showsNewest: true)
    #expect(rotation.currentTaskID == "new")
    rotation.advance()
    #expect(rotation.currentTaskID == "a")
}

@Test func completedTaskIsReplacedByARemainingTask() {
    var rotation = CommaNotchTaskRotation()
    rotation.update(taskIDs: ["a", "b", "c"])
    rotation.advance()
    rotation.update(taskIDs: ["c", "a"])
    #expect(rotation.currentTaskID == "c")
    rotation.advance()
    #expect(rotation.currentTaskID == "a")
}

@Test func singleAndEmptyProjectionsDoNotRotate() {
    var rotation = CommaNotchTaskRotation()
    rotation.advance()
    #expect(rotation.currentTaskID == nil)
    rotation.update(taskIDs: ["a"])
    rotation.advance()
    #expect(rotation.currentTaskID == "a")
    rotation.update(taskIDs: [])
    rotation.advance()
    #expect(rotation.currentTaskID == nil)
    rotation.update(taskIDs: ["b", "c"])
    #expect(rotation.currentTaskID == "b")
}

@Test func stepHighlightAppliesOnlyToInProgressTasksWithProgress() {
    func task(
        status: CommaNotchScenePayloadTaskStatus,
        subtitle: String,
        progressText: String? = nil
    ) -> CommaNotchScenePayloadTask {
        CommaNotchScenePayloadTask(
            conversationId: "cnv_1",
            groupId: "grp_1",
            id: "t1",
            progressText: progressText,
            status: status,
            subtitle: subtitle,
            title: "Audit release",
            updatedAt: 1,
            workspaceId: "ws_1"
        )
    }

    #expect(
        CommaNotchTaskStepText.segments(
            for: task(status: .inProgress, subtitle: "Read SKILL.md", progressText: "Read SKILL.md")
        ) == .init(prefix: "", highlightedProgress: "Read SKILL.md", suffix: "")
    )
    #expect(
        CommaNotchTaskStepText.segments(
            for: task(status: .inProgress, subtitle: "Acme · Syncing notes", progressText: "Syncing notes")
        ) == .init(prefix: "Acme · ", highlightedProgress: "Syncing notes", suffix: "")
    )
    #expect(
        CommaNotchTaskStepText.segments(
            for: task(status: .inProgress, subtitle: "Syncing notes [Acme]", progressText: "Syncing notes")
        ) == .init(prefix: "", highlightedProgress: "Syncing notes", suffix: " [Acme]")
    )
    #expect(!CommaNotchTaskStepText.shouldHighlight(for: task(status: .inProgress, subtitle: "Sending...")))
    #expect(!CommaNotchTaskStepText.shouldHighlight(for: task(status: .inProgress, subtitle: "", progressText: "Read SKILL.md")))
    #expect(!CommaNotchTaskStepText.shouldHighlight(for: task(status: .inProgress, subtitle: "Acme")))
    #expect(!CommaNotchTaskStepText.shouldHighlight(for: task(status: .inProgress, subtitle: "Acme", progressText: "Unmatched")))
    #expect(!CommaNotchTaskStepText.shouldHighlight(for: task(status: .sent, subtitle: "Done", progressText: "Done")))
    #expect(!CommaNotchTaskStepText.shouldHighlight(for: task(status: .failed, subtitle: "Timed out", progressText: "Timed out")))
}

@Test func longWorkspacePrefixTruncatesToLeaveRoomForProgressStep() {
    let widths = NotchSubtitleSplitLayout.allocateWidths(
        roles: [.prefix, .progress],
        idealWidths: [300, 250],
        availableWidth: 380
    )
    #expect(widths[0] <= 145)
    #expect(widths[1] >= 235)

    let shortWidths = NotchSubtitleSplitLayout.allocateWidths(
        roles: [.prefix, .progress],
        idealWidths: [44, 180],
        availableWidth: 380
    )
    #expect(shortWidths == [44, 180])
}

@MainActor
@Test func singleLineAndTwoLineCardsShareBackgroundHeight() throws {
    func renderedBackgroundHeight(subtitle: String, progressText: String?) throws -> Int {
        let task = CommaNotchScenePayloadTask(
            conversationId: "cnv_1",
            groupId: "grp_1",
            id: "t1",
            progressText: progressText,
            status: .inProgress,
            subtitle: subtitle,
            title: "检查线上监控告警",
            updatedAt: 1,
            workspaceId: "ws_1"
        )
        let view = ZStack {
            Color.black
            CommaNotchTaskCardView(
                task: task,
                openChatLabel: "打开对话",
                dismissTaskLabel: "隐藏",
                onOpen: {},
                onDismiss: {}
            )
            .frame(width: 568)
        }
        .frame(width: 568, height: 64)
        .environment(\.colorScheme, .dark)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let data = try #require(image.dataProvider?.data)
        let ptr = CFDataGetBytePtr(data)!
        let bytesPerRow = image.bytesPerRow
        let probeX = image.width / 2
        var minY = image.height
        var maxY = -1
        for y in 0..<image.height {
            let offset = y * bytesPerRow + probeX * 4
            let r = ptr[offset]
            let g = ptr[offset + 1]
            let b = ptr[offset + 2]
            if r >= 20 || g >= 20 || b >= 20 {
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        return maxY >= minY ? (maxY - minY + 1) : 0
    }

    let singleLineHeight = try renderedBackgroundHeight(subtitle: "", progressText: nil)
    let twoLineHeight = try renderedBackgroundHeight(subtitle: "正在核对工单", progressText: "正在核对工单")
    #expect(singleLineHeight >= 48)
    #expect(twoLineHeight >= 48)
    #expect(singleLineHeight == twoLineHeight)
}
