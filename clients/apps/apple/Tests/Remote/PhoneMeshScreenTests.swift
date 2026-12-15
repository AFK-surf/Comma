import Foundation
import XCTest
import SwiftUI
import UIKit
@testable import Comma

/// A view over the mesh as the core's progress gives it (core screen-views.ts): what the station is told back, and
/// when the page must go another way.
@MainActor final class PhoneMeshScreenTests: XCTestCase {
    /// The call's page and its minimized bubble show one stream: its one picture layer is with whichever shows it, in
    /// whatever order the two update, and a view that leaves or turns to another computer gives up only its own.
    func testOnePictureMovesToTheViewThatShowsIt() async throws {
        let model = PhoneMeshScreenModel(core: FakeCore(), workspace: "w1", device: "dev", target: "display", control: false)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = UIHostingController(rootView: ScreenSlot(model: model, shows: true))
        let bubble = UIHostingController(rootView: ScreenSlot(model: model, shows: false))
        for (host, frame) in [(page, CGRect(x: 0, y: 0, width: 402, height: 300)), (bubble, CGRect(x: 190, y: 400, width: 200, height: 125))] {
            host.safeAreaRegions = []
            host.view.frame = frame
            root.view.addSubview(host.view)
        }
        func render(_ hosts: [UIHostingController<ScreenSlot>]) { for host in hosts { host.view.setNeedsLayout(); host.view.layoutIfNeeded() } }
        func holder(_ layer: CALayer = model.sink.layer) -> UIView? { layer.superlayer?.delegate as? UIView }
        render([page, bubble])
        XCTAssertTrue(holder()?.isDescendant(of: page.view) == true)
        XCTAssertEqual(model.sink.layer.frame.size, CGSize(width: 402, height: 300))

        // Minimized, the bubble updating first or last: the bubble takes it at its own size; the page leaves it alone.
        for order in [[page, bubble], [bubble, page]] {
            page.rootView = ScreenSlot(model: model, shows: true)
            bubble.rootView = ScreenSlot(model: model, shows: false)
            render(order)
            XCTAssertTrue(holder()?.isDescendant(of: page.view) == true)
            page.rootView = ScreenSlot(model: model, shows: false)
            bubble.rootView = ScreenSlot(model: model, shows: true)
            render(order)
            XCTAssertTrue(holder()?.isDescendant(of: bubble.view) == true)
            XCTAssertEqual(model.sink.layer.frame.size, CGSize(width: 200, height: 125))
        }
        page.view.frame.size.height = 320
        render([page, bubble])
        XCTAssertEqual(model.sink.layer.frame.size, CGSize(width: 200, height: 125), "The page's layout leaves the bubble's picture alone")

        // The page's subtree leaving does not take the bubble's picture; the bubble's leaving takes it out of the bubble.
        page.rootView = ScreenSlot(model: model, shows: false, present: false)
        render([page, bubble])
        XCTAssertTrue(holder()?.isDescendant(of: bubble.view) == true)
        bubble.rootView = ScreenSlot(model: model, shows: true, present: false)
        render([page, bubble])
        XCTAssertNil(model.sink.layer.superlayer, "No view that left keeps the picture")
        page.rootView = ScreenSlot(model: model, shows: true)
        render([page, bubble])
        XCTAssertTrue(holder()?.isDescendant(of: page.view) == true)

        // Another computer in the same view: the old picture goes, the new one shows.
        let other = PhoneMeshScreenModel(core: FakeCore(), workspace: "w1", device: "dev2", target: "display", control: false)
        page.rootView = ScreenSlot(model: other, shows: true)
        render([page, bubble])
        XCTAssertNil(model.sink.layer.superlayer)
        XCTAssertTrue(holder(other.sink.layer)?.isDescendant(of: page.view) == true)
    }

    func testFramesAreAcknowledgedAndAnAgentsLeaseLeavesTheDeviceToIt() async throws {
        let core = FakeCore()
        let (events, feed) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream = events
        core.onStream("devices.openScreenView") { _, progress in
            for await event in stream { progress(event) }
            return nil
        }
        let model = PhoneMeshScreenModel(core: core, workspace: "w1", device: "dev", target: "simulator:A", instance: "i1", control: true)
        model.start()
        let opened = await core.first("devices.openScreenView")
        XCTAssertEqual(opened["target"] as? String, "simulator:A")
        XCTAssertEqual(opened["instance"] as? String, "i1")
        XCTAssertEqual(opened["codecs"] as? [String], ["h265", "h264"])

        feed.yield(["type": "open", "view": 3])
        feed.yield(["type": "state", "state": ["switches": true, "control": true]])
        // A frame with no config before it cannot be drawn: it is acknowledged all the same, and a key frame asked for.
        feed.yield(["type": "video", "key": true, "ts": 42, "data": ["$bytes": "AAAAAWU="]])
        let ack = await core.first("devices.sendToScreenView") { $0["ack"] != nil }
        XCTAssertEqual(ack["view"] as? Int, 3)
        XCTAssertEqual((ack["ack"] as? NSNumber)?.int64Value, 42)
        _ = await core.first("devices.sendToScreenView") { $0["keyframe"] as? Bool == true }
        XCTAssertEqual(model.phase, .live)

        model.touch("down", at: CGPoint(x: 0.25, y: 1.5))
        let touched = await core.first("devices.sendToScreenView") { $0["input"] != nil }
        let input = try XCTUnwrap(touched["input"] as? [String: Any])
        XCTAssertEqual(input["t"] as? String, "pointer")
        XCTAssertEqual(input["kind"] as? String, "down")
        XCTAssertEqual(input["y"] as? Double, 1)

        // An agent's lease: the view goes to Watch, on the open view, so the agent's input reaches the device.
        feed.yield(["type": "state", "state": ["agent": true, "agentPointer": ["x": 0.5, "y": 0.5, "down": true]]])
        _ = await core.first("devices.sendToScreenView") { $0["control"] as? Bool == false }
        await until { model.agent && model.agentPointer == CGPoint(x: 0.5, y: 0.5) }
        feed.finish()
        model.stop()
    }

    func testPicturesComeStraightFromTheCoreToTheDecoderAndAreAcknowledged() async throws {
        let core = FakeCore()
        core.sinks = true
        let (events, feed) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream = events
        core.onStream("devices.openScreenView") { _, progress in
            for await event in stream { progress(event) }
            return nil
        }
        let model = PhoneMeshScreenModel(core: core, workspace: "w1", device: "dev", target: "display", control: false)
        model.start()
        let opened = await core.first("devices.openScreenView")
        let sink = try XCTUnwrap(opened["sink"] as? Int)
        feed.yield(["type": "open", "view": 5])
        await until { model.view == 5 }
        core.screenFrame(sink: sink, kind: 4, ts: 77, bytes: [0, 0, 0, 1, 0x65])
        let ack = await core.first("devices.sendToScreenView") { $0["ack"] != nil }
        XCTAssertEqual(ack["view"] as? Int, 5)
        XCTAssertEqual((ack["ack"] as? NSNumber)?.int64Value, 77)
        feed.finish()
        model.stop()
    }

    func testAMeshThatDoesNotReachTheComputerLeavesTheWayToAnother() async {
        let core = FakeCore()
        core.on("devices.openScreenView") { _ in throw CoreError(code: "unreachable", message: "The mesh did not reach that computer.") }
        let model = PhoneMeshScreenModel(core: core, workspace: "w1", device: "dev", target: "display", control: false)
        model.start()
        await until { model.phase == .unavailable }
    }

    func testARefusalIsSaidAsItIs() async {
        let core = FakeCore()
        core.on("devices.openScreenView") { _ in throw CoreError(code: "forbidden", message: "this computer does not allow its screen to be viewed") }
        let model = PhoneMeshScreenModel(core: core, workspace: "w1", device: "dev", target: "display", control: false)
        model.start()
        await until { model.phase == .failed("this computer does not allow its screen to be viewed") }
    }

    func testNativeFrameAckDoesNotWaitForMainActorAndStopsAfterClose() async throws {
        let core = FakeCore()
        core.sinks = true
        let ackArrived = DispatchSemaphore(value: 0)
        let ackLock = NSLock()
        nonisolated(unsafe) var acked: [(view: Int?, ts: Int64?, onMain: Bool)] = []
        core.on("devices.sendToScreenView") { params in
            if let ts = (params["ack"] as? NSNumber)?.int64Value {
                ackLock.withLock { acked.append((params["view"] as? Int, ts, Thread.isMainThread)) }
                ackArrived.signal()
            }
            return nil
        }
        let (events, feed) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream = events
        core.onStream("devices.openScreenView") { _, progress in
            for await event in stream { progress(event) }
            return nil
        }
        let model = PhoneMeshScreenModel(core: core, workspace: "w1", device: "dev", target: "display", control: false)
        model.start()
        let opened = await core.first("devices.openScreenView")
        let sink = try XCTUnwrap(opened["sink"] as? Int)
        feed.yield(["type": "open", "view": 7])
        await until { model.view == 7 }

        // Block the main thread synchronously while pushing a native frame: ACK must arrive off MainActor.
        core.screenFrame(sink: sink, kind: 4, ts: 88, bytes: [0, 0, 0, 1, 0x65])
        XCTAssertEqual(ackArrived.wait(timeout: .now() + .seconds(3)), .success)
        let firstAck = ackLock.withLock { acked.first }
        XCTAssertEqual(firstAck?.view, 7)
        XCTAssertEqual(firstAck?.ts, 88)
        XCTAssertEqual(firstAck?.onMain, false)

        // Once MainActor resumes, first frame switches phase to .live and failed decode requests a keyframe.
        await until { model.phase == .live }
        _ = await core.first("devices.sendToScreenView") { $0["keyframe"] as? Bool == true }

        // After stop(), no further ACK is sent for the old view.
        model.stop()
        core.screenFrame(sink: sink, kind: 4, ts: 99, bytes: [0, 0, 0, 1, 0x65])
        model.sink.queue.sync {}
        let afterStop = ackLock.withLock { acked.map(\.ts) }
        XCTAssertEqual(afterStop, [88])
        feed.finish()
    }

    func testRemoteCursorParsesClampsAndClears() async {
        let core = FakeCore()
        let (events, feed) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream = events
        core.onStream("devices.openScreenView") { _, progress in
            for await event in stream { progress(event) }
            return nil
        }
        let model = PhoneMeshScreenModel(core: core, workspace: "w1", device: "dev", target: "display", control: false)
        model.start()
        _ = await core.first("devices.openScreenView")
        feed.yield(["type": "open", "view": 9])
        feed.yield(["type": "state", "state": ["cursor": ["x": 1.4, "y": -0.2]]])
        await until { model.remoteCursor == RemoteCursor(point: CGPoint(x: 1, y: 0), shape: "default") }

        feed.yield(["type": "state", "state": ["cursor": ["x": 0.25, "y": 0.75, "shape": "text"]]])
        await until { model.remoteCursor == RemoteCursor(point: CGPoint(x: 0.25, y: 0.75), shape: "text") }

        // Non-finite cursor coordinates are ignored without corrupting the current cursor.
        feed.yield(["type": "state", "state": ["cursor": ["x": Double.nan, "y": 0.5, "shape": "pointer"]]])
        feed.yield(["type": "state", "state": ["cursor": ["x": 0.5, "y": Double.infinity, "shape": "pointer"]]])
        // Unrelated state updates preserve the current cursor.
        feed.yield(["type": "state", "state": ["switches": true]])
        feed.yield(["type": "state", "state": ["orientation": 90]])
        await until { model.orientation == 90 }
        XCTAssertEqual(model.remoteCursor, RemoteCursor(point: CGPoint(x: 0.25, y: 0.75), shape: "text"))

        // Explicit null clears cursor.
        feed.yield(["type": "state", "state": ["cursor": NSNull()]])
        await until { model.remoteCursor == nil }

        // stop() also clears cursor.
        feed.yield(["type": "state", "state": ["cursor": ["x": 0.5, "y": 0.5, "shape": "pointer"]]])
        await until { model.remoteCursor?.shape == "pointer" }
        model.stop()
        XCTAssertNil(model.remoteCursor)
        feed.finish()
    }

    func testOpenScreenViewForwardsOptionalAppsAndClampedBounds() async {
        let core = FakeCore()
        let (events1, feed1) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream1 = events1
        core.onStream("devices.openScreenView") { _, progress in
            for await event in stream1 { progress(event) }
            return nil
        }
        let appModel = PhoneMeshScreenModel(
            core: core, workspace: "w1", device: "dev", target: "app", control: true,
            apps: ["com.apple.Safari", "com.apple.Notes"], maxWidth: 32, maxHeight: 9999
        )
        appModel.start()
        let openedApp = await core.first("devices.openScreenView")
        XCTAssertEqual(openedApp["apps"] as? [String], ["com.apple.Safari", "com.apple.Notes"])
        XCTAssertEqual(openedApp["maxWidth"] as? Int, 64)
        XCTAssertEqual(openedApp["maxHeight"] as? Int, 8192)
        feed1.finish()
        appModel.stop()

        let core2 = FakeCore()
        let (events2, feed2) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream2 = events2
        core2.onStream("devices.openScreenView") { _, progress in
            for await event in stream2 { progress(event) }
            return nil
        }
        let displayModel = PhoneMeshScreenModel(
            core: core2, workspace: "w1", device: "dev", target: "display", control: false,
            apps: ["com.apple.Safari"], maxWidth: 0, maxHeight: 800
        )
        displayModel.start()
        let openedDisplay = await core2.first("devices.openScreenView")
        XCTAssertNil(openedDisplay["apps"])
        XCTAssertNil(openedDisplay["maxWidth"])
        XCTAssertEqual(openedDisplay["maxHeight"] as? Int, 800)
        feed2.finish()
        displayModel.stop()
    }

    func testEarlyNativeFramesBeforeOpenFlushCoalescedAckAndRespectStopBeforeOpen() async throws {
        let core = FakeCore()
        core.sinks = true
        let ackLock = NSLock()
        nonisolated(unsafe) var acked: [(view: Int?, ts: Int64?, onMain: Bool)] = []
        let ackArrived = DispatchSemaphore(value: 0)
        core.on("devices.sendToScreenView") { params in
            if let ts = (params["ack"] as? NSNumber)?.int64Value {
                ackLock.withLock { acked.append((params["view"] as? Int, ts, Thread.isMainThread)) }
                ackArrived.signal()
            }
            return nil
        }
        let (events, feed) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream = events
        core.onStream("devices.openScreenView") { _, progress in
            for await event in stream { progress(event) }
            return nil
        }
        let model = PhoneMeshScreenModel(core: core, workspace: "w1", device: "dev", target: "display", control: false)
        model.start()
        let opened = await core.first("devices.openScreenView")
        let sink = try XCTUnwrap(opened["sink"] as? Int)

        // Deliver 2 native frames before "open" arrives and drain sink.queue.
        core.screenFrame(sink: sink, kind: 4, ts: 41, bytes: [0, 0, 0, 1, 0x65])
        core.screenFrame(sink: sink, kind: 3, ts: 42, bytes: [0, 0, 0, 1, 0x41])
        model.sink.queue.sync {}
        XCTAssertTrue(ackLock.withLock { acked.isEmpty })

        // Now yield "open" with no 3rd frame: coalesced ACK 42 must flush off MainActor, then .live + keyframe.
        feed.yield(["type": "open", "view": 7])
        XCTAssertEqual(ackArrived.wait(timeout: .now() + .seconds(3)), .success)
        let first = ackLock.withLock { acked.first }
        XCTAssertEqual(first?.view, 7)
        XCTAssertEqual(first?.ts, 42)
        XCTAssertEqual(first?.onMain, false)
        await until { model.phase == .live }
        let kf = await core.first("devices.sendToScreenView") { $0["keyframe"] as? Bool == true }
        XCTAssertEqual(kf["view"] as? Int, 7)
        feed.finish()
        model.stop()

        // If stop() runs before "open", yielding "open" later must not flush any ACK.
        let core2 = FakeCore()
        core2.sinks = true
        let (events2, feed2) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream2 = events2
        core2.onStream("devices.openScreenView") { _, progress in
            for await event in stream2 { progress(event) }
            return nil
        }
        let model2 = PhoneMeshScreenModel(core: core2, workspace: "w1", device: "dev", target: "display", control: false)
        model2.start()
        let opened2 = await core2.first("devices.openScreenView")
        let sink2 = try XCTUnwrap(opened2["sink"] as? Int)
        core2.screenFrame(sink: sink2, kind: 4, ts: 50, bytes: [0, 0, 0, 1, 0x65])
        model2.sink.queue.sync {}
        model2.stop()
        feed2.yield(["type": "open", "view": 8])
        feed2.finish()
        await Task.yield()
        XCTAssertTrue(core2.calls("devices.sendToScreenView").filter { $0["ack"] != nil }.isEmpty)
    }

    func testInFlightAckCancellationPreventsSubsequentFrameAckAfterStop() async throws {
        let core = FakeCore()
        core.sinks = true
        let gateLock = NSLock()
        nonisolated(unsafe) var firstAckEntered: CheckedContinuation<Void, Never>?
        nonisolated(unsafe) var releaseFirstAck: CheckedContinuation<Void, Never>?
        nonisolated(unsafe) var acks: [Int64] = []
        nonisolated(unsafe) var firstAckDone: CheckedContinuation<Void, Never>?
        core.onAsync("devices.sendToScreenView") { params in
            guard let ts = (params["ack"] as? NSNumber)?.int64Value else { return nil }
            let isFirst = gateLock.withLock { () -> Bool in
                acks.append(ts)
                return acks.count == 1
            }
            if isFirst {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let notify = gateLock.withLock { () -> CheckedContinuation<Void, Never>? in
                        releaseFirstAck = cont
                        defer { firstAckEntered = nil }
                        return firstAckEntered
                    }
                    notify?.resume()
                }
                gateLock.withLock { () -> CheckedContinuation<Void, Never>? in
                    defer { firstAckDone = nil }; return firstAckDone
                }?.resume()
            }
            return nil
        }
        let (events, feed) = AsyncStream<[String: Any]>.makeStream()
        nonisolated(unsafe) let stream = events
        core.onStream("devices.openScreenView") { _, progress in
            for await event in stream { progress(event) }
            return nil
        }
        let model = PhoneMeshScreenModel(core: core, workspace: "w1", device: "dev", target: "display", control: false)
        model.start()
        let opened = await core.first("devices.openScreenView")
        let sink = try XCTUnwrap(opened["sink"] as? Int)
        feed.yield(["type": "open", "view": 11])
        await until { model.view == 11 }

        // Start 1st ACK and wait until it is blocked in flight.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            gateLock.withLock { firstAckEntered = cont }
            core.screenFrame(sink: sink, kind: 4, ts: 10, bytes: [0, 0, 0, 1, 0x65])
        }

        // Queue 2nd frame while 1st ACK is in flight, then stop().
        core.screenFrame(sink: sink, kind: 3, ts: 20, bytes: [0, 0, 0, 1, 0x41])
        model.sink.queue.sync {}
        model.stop()

        // Release 1st ACK and wait for its call to return; 2nd ACK must never be sent.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let release = gateLock.withLock { () -> CheckedContinuation<Void, Never>? in
                firstAckDone = cont
                defer { releaseFirstAck = nil }
                return releaseFirstAck
            }
            release?.resume()
        }
        await Task.yield()
        XCTAssertEqual(gateLock.withLock { acks }, [10])
        feed.finish()
    }
}

/// A screen view that can leave the hierarchy, as the call's stage and bubble do.
private struct ScreenSlot: View {
    let model: PhoneMeshScreenModel
    let shows: Bool
    var present = true

    var body: some View {
        if present { PhoneMeshScreenView(model: model, shows: shows) } else { Color.clear }
    }
}
