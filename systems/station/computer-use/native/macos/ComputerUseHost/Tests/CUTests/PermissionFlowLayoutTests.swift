import AppKit
import CUShared
import SwiftUI
import XCTest
@testable import CommaComputerUseDaemon

final class PermissionFlowLayoutTests: XCTestCase {
    @MainActor
    func testSettingsFocusAndFeedbackDoNotChangePanelHeight() {
        let appURL = URL(fileURLWithPath: "/Users/example/Applications/Comma Computer Use/surf.comma.desktop.computer-use/Comma Computer Use.app")
        let controller = PermissionGuideController(targetAppURL: appURL, localeIdentifier: "en", variant: .addToList)
        controller.guidanceSteps = [(pane: .accessibility, granted: true), (pane: .screenRecording, granted: false)]

        for width in stride(from: 340.0, through: 560.0, by: 20.0) {
            func height(settingsFocused: Bool, feedback: PermissionGuideFeedback?) -> CGFloat {
                controller.isSettingsFrontmost = settingsFocused
                controller.actionFeedback = feedback
                let host = NSHostingView(rootView:
                    PermissionGuidePanelView(controller: controller).frame(width: width)
                )
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }

            let inactive = height(settingsFocused: false, feedback: nil)
            let active = height(settingsFocused: true, feedback: nil)
            let copied = height(settingsFocused: true, feedback: .copiedAndRevealed)
            XCTAssertGreaterThan(inactive, 0)
            XCTAssertEqual(active, inactive, accuracy: 0.5, "Focus changed panel height at width \(width)")
            XCTAssertEqual(copied, inactive, accuracy: 0.5, "Feedback changed panel height at width \(width)")
        }
    }

    @MainActor
    func testRevealAndCopyCopiesTargetAppPathAndRevealsBundle() {
        let appURL = URL(fileURLWithPath: "/Users/example/Applications/Comma Computer Use/surf.comma.desktop.computer-use/Comma Computer Use.app")
        let controller = PermissionGuideController(targetAppURL: appURL, localeIdentifier: "en", variant: .addToList)
        var copiedPaths: [String] = []
        var revealedURLs: [URL] = []
        controller.copyPathToPasteboard = { copiedPaths.append($0) }
        controller.revealAppInFinder = { revealedURLs.append($0) }

        controller.revealAndCopyTargetApp()

        XCTAssertEqual(copiedPaths, [appURL.path])
        XCTAssertEqual(revealedURLs, [appURL])
        XCTAssertEqual(controller.actionFeedback, .copiedAndRevealed)
        controller.closePanel()
    }

    func testLocalizedCopyUsesDisplayName() {
        let en = PermissionGuideCopy.make(appDisplayName: "Comma Dev Computer Use", localeIdentifier: "en")
        XCTAssertEqual(en.title, "Click + below the list of apps")
        XCTAssertEqual(en.subtitle, "Then choose Comma Dev Computer Use")
        XCTAssertEqual(en.addAction, "Add Comma Dev Computer Use")

        let zh = PermissionGuideCopy.make(appDisplayName: "Comma Computer Use", localeIdentifier: "zh-Hans")
        XCTAssertEqual(zh.title, "点击应用列表下方的 +")
        XCTAssertEqual(zh.subtitle, "然后选择 Comma Computer Use")
        XCTAssertEqual(zh.addAction, "添加 Comma Computer Use")
    }

    @MainActor
    func testPanelOpensAndReopensCleanly() {
        let appURL = URL(fileURLWithPath: "/Users/example/Applications/Comma Computer Use/surf.comma.desktop.computer-use/Comma Computer Use.app")
        let controller = PermissionGuideController(targetAppURL: appURL, localeIdentifier: "en", variant: .addToList)
        for _ in 0..<2 {
            controller.showPanel()
            controller.closePanel()
        }
    }
}
