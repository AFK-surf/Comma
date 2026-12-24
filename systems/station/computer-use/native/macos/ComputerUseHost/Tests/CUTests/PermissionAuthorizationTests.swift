import Darwin
@testable import CUBackground
import CUStream
import XCTest
import CUShared
@testable import CommaComputerUseDaemon

final class PermissionAuthorizationTests: XCTestCase {
    @MainActor
    func testScreenLockPrecedesWindowLookupAndCachedActions() {
        ScreenAccess.$isScreenLocked.withValue({ true }) { () -> Void in
            @MainActor func expectLocked(_ operation: () throws -> Void) {
                XCTAssertThrowsError(try operation()) { error in
                    guard case .screenLocked? = error as? ComputerUseError else {
                        return XCTFail("expected screenLocked, got \(error)")
                    }
                }
            }
            expectLocked { _ = try ComputerUseCore.captureSnapshot(appIdentifier: "Missing App") }
            expectLocked { _ = try ComputerUseCore.resolveLiveSnapshot(snapshotID: "missing") }
            expectLocked { _ = try ComputerUseCore.resolveActionElement(snapshotID: "missing", elementIndex: 1) }
        }
    }

    func testLockedDisplaySendsAnErrorBeforeStartingCapture() throws {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return XCTFail("socketpair failed") }
        defer {
            close(pair[0])
            close(pair[1])
        }
        ScreenAccess.$isScreenLocked.withValue({ true }) {
            ScreenStreamConnection(socket: pair[0]).run(options: ["target": "display"]) {
                XCTFail("locking must not restart the daemon")
            }
        }
        shutdown(pair[0], SHUT_WR)
        let (kind, payload) = try XCTUnwrap(ScreenChannel(fd: pair[1]).message())
        XCTAssertEqual(kind, 1)
        let info = try JSONDecoder().decode([String: String].self, from: payload)
        XCTAssertEqual(info["code"], "locked")
        XCTAssertTrue(info["error"]?.contains("screenLocked") == true)
    }

    func testAvailableOrAuthorizedCaptureDoesNotReportMissingPermission() throws {
        let url = URL(fileURLWithPath: "/capture.jpg")
        let image = try BackgroundWindowCapture.captureWindowScreenshot(
            windowID: 1, capture: { _ in (url, .zero) },
            preflight: {
                XCTFail("successful capture must skip the permission check")
                return false
            }
        )
        XCTAssertEqual(image?.url, url)
        let unavailable = try BackgroundWindowCapture.captureWindowScreenshot(
            windowID: 1, capture: { _ in nil }, preflight: { true }
        )
        XCTAssertNil(unavailable)
    }

    func testMixedDisplayScaleUsesLargestQuartzIntersection() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let upper = CGRect(x: 0, y: 900, width: 1920, height: 1080)
        let lower = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        func scale(_ x: CGFloat, _ y: CGFloat, beside other: CGRect) -> CGFloat? {
            BackgroundWindowCapture.scaleFactor(
                for: CGRect(x: x, y: y, width: 400, height: 300), screens: [(main, 2), (other, 1)]
            )
        }
        XCTAssertEqual(scale(40, -250, beside: upper), 1)
        XCTAssertEqual(scale(40, 820, beside: lower), 1)
        XCTAssertEqual(scale(1300, 90, beside: right), 1)
        XCTAssertEqual(scale(1100, 90, beside: right), 2)
    }

    func testInstallsOutsideContainingAppAndUpdatesWithoutChangingIdentity() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("Comma.app/Contents/Resources/Comma Computer Use.app")
        let directory = root.appendingPathComponent("Application Support/Computer Use")
        let codeFiles = ["Contents/MacOS/CommaComputerUseDaemon", "Contents/Info.plist",
                         "Contents/_CodeSignature/CodeResources"]
        for path in codeFiles {
            let file = source.appendingPathComponent(path)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("original".utf8).write(to: file)
        }
        XCTAssertTrue(StandaloneApplication.isNested(source))
        let installed = try StandaloneApplication.install(source: source, directory: directory)
        XCTAssertFalse(StandaloneApplication.isNested(installed))
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent(codeFiles[0])), Data("original".utf8))
        let before = try files.attributesOfItem(atPath: installed.path)[.modificationDate] as? Date
        XCTAssertEqual(try StandaloneApplication.install(source: source, directory: directory), installed)
        XCTAssertEqual(try files.attributesOfItem(atPath: installed.path)[.modificationDate] as? Date, before)

        let unrelated = directory.appendingPathComponent("user-data")
        try Data("retained".utf8).write(to: unrelated)
        try Data("updated".utf8).write(to: source.appendingPathComponent(codeFiles[0]))
        XCTAssertEqual(try StandaloneApplication.install(source: source, directory: directory), installed)
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent(codeFiles[0])), Data("updated".utf8))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("retained".utf8))

        try files.removeItem(at: source)
        XCTAssertThrowsError(try StandaloneApplication.install(source: source, directory: directory))
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent(codeFiles[0])), Data("updated".utf8))
    }

    @MainActor
    func testAdvancesOnlyAfterTheRequestedPermissionIsGranted() {
        var accessibility = false
        var screenshots = false
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility ? accessibility : screenshots }, freshProbe: nil
        )
        var snapshots: [[Bool]] = []
        model.onRowsChanged = { snapshots.append($0.map(\.granted)) }
        var opened: [PermissionPane] = []
        model.onAuthorize = { opened.append($0) }
        model.refresh()
        XCTAssertTrue(opened.isEmpty)
        model.beginAuthorization(.accessibility)
        model.refresh()
        XCTAssertEqual(opened, [.accessibility])
        accessibility = true
        model.refresh()
        model.refresh()
        XCTAssertEqual(opened, [.accessibility, .screenRecording])
        screenshots = true
        model.refresh()
        XCTAssertTrue(model.allGranted)
        XCTAssertEqual(snapshots, [[true, false], [true, true]])
        XCTAssertEqual(opened, [.accessibility, .screenRecording])
        model.stopPolling()
    }

    @MainActor
    func testClosingStopsAutomaticProgression() {
        var granted = false
        let model = PermissionAuthViewModel(permissionProbe: { $0 == .accessibility && granted }, freshProbe: nil)
        var opened: [PermissionPane] = []
        model.onAuthorize = { opened.append($0) }
        model.beginAuthorization(.accessibility)
        model.stopPolling()
        granted = true
        model.refresh()
        XCTAssertEqual(opened, [.accessibility])
        model.stopPolling()
    }
}
