import os
import SwiftUI
import XCTest
import CommaCore
@testable import Comma

/// Generated UI in the transcript: drawn by the bundled runtime in the test app, as in a chat.
@MainActor final class DynamicUIPicturesTests: XCTestCase {
    private func ui(_ id: String) throws -> PhoneDynamicUI {
        try XCTUnwrap(PhoneDynamicUI(["contentId": id, "conversationId": "router", "messageId": "m-" + id, "attachmentIndex": 0,
                                      "version": 4, "summary": "Three steps"] as NSDictionary))
    }
    private nonisolated static func view(rows: Int) -> [String: Any] {
        ["type": "surface", "title": "Steps", "children": (0..<rows).map { ["type": "text", "text": "Step \($0 + 1)"] }]
    }
    private func pixels(_ picture: DynamicUIPictures.Picture) throws -> [UInt8] {
        let image = try XCTUnwrap(picture.image.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels
    }
    private func ink(_ picture: DynamicUIPictures.Picture) throws -> Int {
        let pixels = try pixels(picture)
        return stride(from: 0, to: pixels.count, by: 4).reduce(0) { $0 + (pixels[$1 + 3] > 200 && pixels[$1] < 120 ? 1 : 0) }
    }

    func testAViewIsDrawnAtItsOwnHeightAndKept() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { topic in
            ["status": "ready", "ui": ["version": 4, "summary": "Three steps", "state": [:], "view": Self.view(rows: topic["message"] as? String == "m-tall" ? 12 : 3)]]
        }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace)), pictures = DynamicUIPictures()
        let short = try ui("short"), tall = try ui("tall")
        let key = pictures.key(state: "short", width: 361, dark: false)
        async let first = pictures.draw(short, key: key, scope: scope)
        async let second = pictures.draw(tall, key: pictures.key(state: "tall", width: 361, dark: false), scope: scope)
        let drawn = await (first, second)
        let a = try XCTUnwrap(drawn.0), b = try XCTUnwrap(drawn.1)
        XCTAssertEqual(a.size.width, 361)
        XCTAssertGreaterThan(b.size.height, a.size.height + 100)
        XCTAssertFalse(b.cut)
        XCTAssertGreaterThan(try ink(a), 200, "The card's words are in the picture")
        XCTAssertGreaterThan(try ink(b), try ink(a))
        XCTAssertEqual(try pixels(a)[3], 0, "Outside its rounded corner the card is clear: nothing of the window is in it")
        XCTAssertTrue(pictures.kept(key) === a)
    }

    func testARowGrowsFromItsSummaryToTheDrawnCard() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": ["version": 4, "summary": "s", "state": [:], "view": Self.view(rows: 12)]] }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let card = DynamicUITranscriptCard(ui: try ui("row"), store: h.store, workspace: try XCTUnwrap(h.store.workspace), width: 361, open: nil)
        let host = UIHostingController(rootView: card), window = UIWindow(windowScene: try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func height() -> CGFloat { host.sizeThatFits(in: CGSize(width: 361, height: 2000)).height }
        let summary = height(), deadline = ContinuousClock.now + .seconds(10)
        while height() < summary + 150, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(height(), summary + 150)
    }

    func testAWidgetWithItsOwnScriptHasNoPictureAndRunsNothing() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": ["version": 1, "html": "<p>Timer</p>", "script": "comma.save({ran:true})", "data": [:]]] }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace)), pictures = DynamicUIPictures()
        let picture = await pictures.draw(try ui("script"), key: pictures.key(state: "script", width: 361, dark: false), scope: scope)
        XCTAssertNil(picture)
        XCTAssertTrue(h.core.calls("dynamicUiState.save").isEmpty)
    }

    func testAViewWithoutATypeRunsNoProgram() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": ["version": 4, "summary": "s", "view": [String: Any](), "html": "<p>Timer</p>", "script": "run()"]] }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        h.core.serve("dynamicUiState") { _ in reads.withLock { $0 += 1 }; return ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace)), pictures = DynamicUIPictures()
        let picture = await pictures.draw(try ui("untyped"), key: pictures.key(state: "untyped", width: 361, dark: false), scope: scope)
        XCTAssertNil(picture)
        XCTAssertEqual(reads.withLock { $0 }, 0, "It is refused before anything is read to start it")
    }

    func testACardThatCannotBeDrawnAgainGivesItsRoomBack() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": ["version": 4, "summary": "s", "state": [:], "view": Self.view(rows: 6)]] }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace)), pictures = DynamicUIPictures()
        let card = try ui("gone"), key = pictures.key(state: "gone", width: 361, dark: false)
        let first = await pictures.draw(card, key: key, scope: scope)
        XCTAssertNotNil(first)
        pictures.place(key)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertNil(pictures.kept(key))
        XCTAssertNotNil(pictures.size(key), "Its row keeps the height while it is drawn again")
        h.core.serve("dynamicUi") { _ in ["status": "failed", "reason": "offline"] }
        let second = await pictures.draw(card, key: key, scope: scope)
        XCTAssertNil(second)
        XCTAssertNil(pictures.size(key))
        XCTAssertFalse(pictures.isPlaced(key))
        let attempt = pictures.attempt
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertGreaterThan(pictures.attempt, attempt, "Rows ask again once the app is back in front")
    }

    func testASaveInTheSheetDrawsTheCardAgainWithTheNewState() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in
            ["status": "ready", "ui": ["version": 4, "summary": "s", "state": ["open": false],
                                       "view": ["type": "surface", "title": "Plan", "children": [
                                           ["type": "stack", "when": "open", "children": (0..<8).map { ["type": "text", "text": "Detail \($0)"] }],
                                       ]]]]
        }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace)), pictures = DynamicUIPictures()
        let ui = try ui("plan"), before = pictures.key(state: "plan", width: 361, dark: false)
        let first = await pictures.draw(ui, key: before, scope: scope), closed = try XCTUnwrap(first)
        h.core.serve("dynamicUiState") { _ in ["state": #"{"open":true}"#, "cards": NSNull()] }
        pictures.changed("plan")
        let after = pictures.key(state: "plan", width: 361, dark: false)
        XCTAssertNotEqual(before, after)
        let second = await pictures.draw(ui, key: after, scope: scope), opened = try XCTUnwrap(second)
        XCTAssertGreaterThan(opened.size.height, closed.size.height + 80)
    }
}
