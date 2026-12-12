import CoreGraphics
import CUShared
import Foundation
import Testing

/// A focused element as an app would answer the sensor's three reads, recording which reads were asked for.
private struct FakeElement: ProactivityElementReader {
    var focused: ProactivityAXRead<Void> = .value(())
    var roles: ProactivityAXRead<ProactivityRoleRead> = .value(.init(role: "AXTextArea", subrole: nil))
    var values: ProactivityAXRead<ProactivityValueRead> = .value(
        .init(value: "send the PDF", frame: CGRect(x: 10, y: 20, width: 300, height: 40), markedTextLength: 0)
    )
    var webAreaEditable: ProactivityAXRead<Bool> = .value(true)
    var asked: [String] = []

    mutating func readFocusedElement() -> ProactivityAXRead<Void> {
        asked.append("focused")
        return focused
    }

    mutating func readRoles() -> ProactivityAXRead<ProactivityRoleRead> {
        asked.append("roles")
        return roles
    }

    mutating func readValues() -> ProactivityAXRead<ProactivityValueRead> {
        asked.append("values")
        return values
    }

    mutating func readWebAreaEditable() -> ProactivityAXRead<Bool> {
        asked.append("webAreaEditable")
        return webAreaEditable
    }

    mutating func readWebAreaValues() -> ProactivityAXRead<ProactivityValueRead> {
        asked.append("webAreaValues")
        return values
    }
}

private let chat = ProactivitySampleContext(bundleId: "com.tinyspeck.slackmacgap")
private let composerPolicy = ProactivityComposerPolicy(
    configured: true,
    allowedBundleIds: ["com.tinyspeck.slackmacgap"],
    browserBundleIds: ["com.google.Chrome"],
    allowedBrowserOriginHosts: ["mail.google.com", "linear.app"],
    blockedWindowPatterns: ["payroll", "secret.example"]
)

/// A sample of a Slack draft, the allowlisted composer.
private func sample(
    _ element: inout FakeElement,
    _ context: ProactivitySampleContext = chat,
    policy: ProactivityComposerPolicy = composerPolicy,
    title: String? = "general",
    origin: String? = nil
) -> ProactivitySampleResult {
    ProactivitySafeReadOrder.sample(
        context: context, policy: policy, windowTitle: title, pageOrigin: origin, reader: &element
    )
}

/// A mail body as paragraphs (their blockquote levels); a marker is a position, paragraph `i` starts at `i * size`.
/// A paragraph in `blank` is a blank line: only its line break, one character long (its offsets say so).
private struct FakeMailText: ProactivityQuotedText {
    var levels: [Int]
    var failLevelAt: Int?
    var failText = false
    var blank: Set<Int> = []
    var calls = 0
    /// Each paragraph's length in positions.
    var size = 10
    /// The ranges the text was asked for, as (start, end).
    var asked: [(Int, Int)] = []
    /// The read's time ends during the text read.
    var spendDuringText = false
    /// The read's time is spent once this many calls were made.
    var spendAfter: Int?

    var textRead = false
    /// Where the text is, or nil when that read fails.
    var bounds: CGRect? = CGRect(x: 24, y: 344, width: 146, height: 14)
    /// The read's time ends during the bounds read (the last call returned past it).
    var spendDuringBounds = false
    var boundsRead = false

    var spent: Bool {
        (spendDuringText && textRead) || (spendDuringBounds && boundsRead) || (spendAfter.map { calls >= $0 } ?? false)
    }

    mutating func textBounds() -> CGRect? {
        calls += 3
        boundsRead = true
        return bounds
    }

    func length(of paragraph: Int) -> Int { blank.contains(paragraph) ? 1 : size }

    mutating func offset(of marker: Int) -> Int? {
        calls += 1
        return (0..<(marker / size)).reduce(0) { $0 + length(of: $1) } + marker % size
    }

    mutating func marker(atOffset offset: Int) -> Int? {
        calls += 1
        var left = offset
        for paragraph in levels.indices {
            if left < length(of: paragraph) { return paragraph * size + left }
            left -= length(of: paragraph)
        }
        return nil
    }

    mutating func quoteLevel(at marker: Int) -> Int? {
        calls += 2
        if marker / size == failLevelAt { return nil }
        return levels[marker / size]
    }

    mutating func previousParagraphStart(_ marker: Int) -> Int? {
        calls += 2
        return marker % size != 0 ? marker - marker % size : max(0, marker - size)
    }

    func same(_ a: Int, _ b: Int) -> Bool { a == b }

    mutating func text(from start: Int, to end: Int) -> String? {
        calls += 2
        asked.append((start, end))
        textRead = true
        return failText ? nil : "\(start)-\(end)"
    }
}

/// The paste's last step on an in-memory clipboard: what it found focused, what it did, and what the clipboard holds.
private struct FakePasteTarget: ProactivityPasteTarget {
    var windowId: Int? = 42
    var elementHash: Int? = 7001
    /// The clipboard: what it holds and its change count (the paste wrote the file at 11).
    var clipboard = "file"
    var count = 11
    /// The person copies while the focus is read.
    var copiesDuringFocusRead = false
    var posted = 0
    var restored = 0

    mutating func liveTarget() -> (windowId: Int?, elementHash: Int?) {
        if copiesDuringFocusRead {
            clipboard = "their copy"
            count += 1
        }
        return (windowId, elementHash)
    }

    mutating func clipboardChangeCount() -> Int { count }

    mutating func postCommandV() { posted += 1 }

    mutating func restoreClipboard() {
        clipboard = "saved"
        count += 1
        restored += 1
    }
}

@Suite struct ProactivitySensorTests {
    @Test func aPasswordFieldEndsTheSampleBeforeItsValueIsRead() {
        for roles in [
            ProactivityRoleRead(role: "AXSecureTextField", subrole: nil),
            ProactivityRoleRead(role: "AXTextField", subrole: "AXSecureTextField"),
        ] {
            var element = FakeElement(roles: .value(roles))
            let result = sample(&element)
            #expect(result.veto == .secureField)
            #expect(element.asked == ["focused", "roles"])
            #expect(result.element?.value == nil)
            #expect(result.axCalls == 2)
        }
    }

    @Test func aRoleThatCannotBeReadIsUnknownPrivacyAndItsValueIsNeverRead() {
        for roles: ProactivityAXRead<ProactivityRoleRead> in [
            .missing, .denied, .failed, .value(.init(role: nil, subrole: nil)),
        ] {
            var element = FakeElement(roles: roles)
            let result = sample(&element)
            #expect(result.veto == .unknownPrivacy)
            #expect(!element.asked.contains("values"))
        }
        // Secure keyboard input held anywhere: no element read at all.
        var element = FakeElement()
        var context = chat
        context.secureEventInput = true
        let result = sample(&element, context)
        #expect(result.veto == .unknownPrivacy)
        #expect(element.asked.isEmpty)
    }

    @Test func aTextFieldIsReadInThreeCalls() {
        var element = FakeElement()
        let result = sample(&element)
        #expect(result.veto == nil)
        #expect(element.asked == ["focused", "roles", "values"])
        #expect(result.axCalls == 3)
        #expect(result.element?.value == "send the PDF")
        #expect(result.element?.editable == true)
    }

    @Test func blockedAppsLockedScreensSharingAndFullScreenCostNoAccessibilityCall() {
        var builtIn = chat
        builtIn.bundleId = "com.1password.1password"
        var configured = chat
        configured.blockedBundleIds = ["com.tinyspeck.slackmacgap"]
        var locked = chat
        locked.screenLocked = true
        var sharing = chat
        sharing.screenSharing = true
        var fullscreen = chat
        fullscreen.windowFullscreen = true
        for (context, veto) in [
            (builtIn, ProactivitySensorVeto.blockedApp), (configured, .blockedApp), (locked, .screenLocked),
            (sharing, .screenSharing), (fullscreen, .fullscreen),
        ] {
            var element = FakeElement()
            let result = sample(&element, context)
            #expect(result.veto == veto)
            #expect(element.asked.isEmpty)
            #expect(result.element == nil)
        }
    }

    @Test func composingWithAnInputMethodVetoesAndSendsNoText() {
        var element = FakeElement(values: .value(.init(value: "ni hao", frame: nil, markedTextLength: 2)))
        let result = sample(&element)
        #expect(result.veto == .imeComposing)
        #expect(result.element?.value == nil)
        #expect(result.element?.markedTextLength == 2)
    }

    /// A focus notification is judged at once on the focused element's identity: another field is a move Main hears
    /// of before that field is read; Mail's body on a new paragraph is none.
    /// While the clipboard was being saved, the person moved to another field of the same app: no ⌘V reaches it.
    @Test func thePasteReadsTheFocusAgainRightBeforeCommandV() {
        var same = FakePasteTarget()
        #expect(ProactivityPaste.post(to: &same, windowId: 42, elementHash: 7001, writtenChangeCount: 11) == .posted)
        #expect(same.posted == 1 && same.restored == 0)
        for moved in [
            FakePasteTarget(elementHash: 7002),
            FakePasteTarget(windowId: 43),
            FakePasteTarget(elementHash: nil),
            FakePasteTarget(windowId: nil),
        ] {
            var target = moved
            #expect(ProactivityPaste.post(to: &target, windowId: 42, elementHash: 7001, writtenChangeCount: 11)
                == .focusMoved)
            #expect(target.posted == 0 && target.restored == 1 && target.clipboard == "saved")
        }
    }

    /// The person copies something while the paste reads the focus: it is never pasted for them and never
    /// overwritten, whether the focus stayed or moved.
    @Test func aCopyMadeDuringThePasteIsNeitherPastedNorOverwritten() {
        for focus in [FakePasteTarget(), FakePasteTarget(elementHash: 7002)] {
            var target = focus
            target.copiesDuringFocusRead = true
            #expect(ProactivityPaste.post(to: &target, windowId: 42, elementHash: 7001, writtenChangeCount: 11)
                == .clipboardMoved)
            #expect(target.posted == 0 && target.restored == 0 && target.clipboard == "their copy")
        }
    }

    /// The clipboard goes back after a confirmed paste only while it still holds the paste's file.
    @Test func theSavedClipboardGoesBackOnlyOverThePastesOwnFile() {
        var pasted = FakePasteTarget()
        #expect(ProactivityPaste.post(to: &pasted, windowId: 42, elementHash: 7001, writtenChangeCount: 11) == .posted)
        #expect(ProactivityPaste.restoreIfStillOurs(&pasted, writtenChangeCount: 11))
        #expect(pasted.clipboard == "saved")
        var copiedSince = FakePasteTarget(clipboard: "their copy", count: 12)
        #expect(!ProactivityPaste.restoreIfStillOurs(&copiedSince, writtenChangeCount: 11))
        #expect(copiedSince.clipboard == "their copy" && copiedSince.restored == 0)
    }

    @Test func aFocusNotificationTellsAMoveAtOnceAndNoneForTheSameElement() throws {
        var epoch = ProactivityFocusEpoch()
        epoch.settle(focused: AnyHashable("body"))
        let sameBody = epoch.observeNotification(focused: AnyHashable("body"))
        #expect(!sameBody)
        let subject = epoch.observeNotification(focused: AnyHashable("subject"))
        #expect(subject)
        #expect(epoch.value == 1)
        // A read that finds nothing focused is a move too.
        let nothing = epoch.observeNotification(focused: nil)
        #expect(nothing)
        // The sample that follows reads the same element: no second move.
        epoch.settle(focused: nil)
        #expect(epoch.value == 2)
        let line = try #require(
            JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focusMoved(focusChangeEpoch: 2)))
                as? [String: Any]
        )
        #expect(line["type"] as? String == "focus_moved")
        #expect(line["focusChangeEpoch"] as? Int == 2)
    }

    @Test func aFocusNotificationForTheFocusedElementIsNoMove() {
        var epoch = ProactivityFocusEpoch()
        epoch.settle(focused: AnyHashable("body"))
        // Mail's body posts a focus notification on each new paragraph: the same element, no move.
        epoch.noteFocusNotification()
        epoch.settle(focused: AnyHashable("body"))
        #expect(epoch.value == 0)
        // Another field, a read that found nothing, and another app are moves.
        epoch.noteFocusNotification()
        epoch.settle(focused: AnyHashable("subject"))
        #expect(epoch.value == 1)
        epoch.noteFocusNotification()
        epoch.settle(focused: nil)
        #expect(epoch.value == 2)
        epoch.moveNow()
        #expect(epoch.value == 3)
        // Without a notification, a sample never moves it.
        epoch.settle(focused: AnyHashable("body"))
        #expect(epoch.value == 3)
    }

    @Test func aWindowIdComesOnlyFromOneExactPidAndBoundsMatch() {
        let frame = CGRect(x: 100, y: 80, width: 800, height: 600)
        let window = ProactivityCGWindow(windowId: 42, ownerPid: 7, bounds: frame)
        #expect(ProactivityWindowMatcher.match(pid: 7, axFrame: frame, candidates: [
            window,
            ProactivityCGWindow(windowId: 43, ownerPid: 8, bounds: frame),
            ProactivityCGWindow(windowId: 44, ownerPid: 7, bounds: frame, layer: 25),
        ]) == 42)
        // Two windows of the app on the same frame: neither is picked.
        #expect(ProactivityWindowMatcher.match(pid: 7, axFrame: frame, candidates: [
            window, ProactivityCGWindow(windowId: 45, ownerPid: 7, bounds: frame),
        ]) == nil)
        // A window a few points off is not the nearest match: no match.
        #expect(ProactivityWindowMatcher.match(
            pid: 7, axFrame: frame.offsetBy(dx: 4, dy: 0), candidates: [window]
        ) == nil)
    }

    @Test func aFocusIsWrittenWithTheMainSchemasFieldsAndNulls() throws {
        let focus = ProactivityFocus(
            seq: 3,
            app: .init(bundleId: "com.tinyspeck.slackmacgap", name: "Slack", pid: 7),
            window: .init(
                windowId: nil, title: "Inbox - Gmail", frame: nil, documentPath: "/Users/a/q3.pdf",
                pageOrigin: "https://mail.google.com", fullscreen: false
            ),
            element: .init(role: "AXTextArea", subrole: nil, editable: true, value: "send it",
                           frame: CGRect(x: 1, y: 2, width: 3, height: 4), markedTextLength: nil),
            cjkInputSource: true,
            focusChangeEpoch: 5,
            elementHash: 77,
            veto: nil
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focus(focus))) as? [String: Any]
        )
        #expect(Set(object.keys) == [
            "type", "seq", "app", "window", "element", "cjkInputSource", "focusChangeEpoch", "elementHash", "veto",
        ])
        #expect(object["focusChangeEpoch"] as? Int == 5)
        #expect(object["elementHash"] as? Int == 77)
        #expect(object["veto"] is NSNull)
        let window = try #require(object["window"] as? [String: Any])
        #expect(Set(window.keys) == [
            "windowId", "title", "frame", "documentPath", "pageOrigin", "anchorUrl", "fullscreen",
        ])
        #expect(window["pageOrigin"] as? String == "https://mail.google.com")
        #expect(window["windowId"] is NSNull)
        let element = try #require(object["element"] as? [String: Any])
        #expect(element["value"] as? String == "send it")
        #expect(element["markedTextLength"] is NSNull)
        #expect((element["frame"] as? [String: Double]) == ["x": 1, "y": 2, "width": 3, "height": 4])
        #expect(element["textBounds"] is NSNull)

        // A vetoed focus never carries text, even if a value slipped into the sample.
        var vetoed = focus
        vetoed.veto = .secureField
        let vetoedObject = try #require(
            JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focus(vetoed))) as? [String: Any]
        )
        #expect((vetoedObject["element"] as? [String: Any])?["value"] is NSNull)
        // …nor the document or page it is on.
        let vetoedWindow = try #require(vetoedObject["window"] as? [String: Any])
        #expect(vetoedWindow["documentPath"] is NSNull)
        #expect(vetoedWindow["pageOrigin"] is NSNull)
        #expect(vetoedObject["veto"] as? String == "secure_field")
    }

    @Test func anyAppsLocalDocumentCrossesOnlyANoComposerVeto() throws {
        let focus = ProactivityFocus(
            seq: 1, app: ProactivityAppInfo(bundleId: "com.apple.Preview", name: "Preview", pid: 7),
            window: ProactivityWindowInfo(
                windowId: 3, title: "q3.pdf", frame: nil, documentPath: "/Users/a/q3.pdf", fullscreen: false
            ),
            element: nil, cjkInputSource: false, focusChangeEpoch: 1, elementHash: nil, veto: .notAllowlisted
        )
        let window = { (focus: ProactivityFocus) throws -> [String: Any] in
            let object = try #require(
                JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focus(focus))) as? [String: Any]
            )
            return try #require(object["window"] as? [String: Any])
        }
        // Preview, Keynote or an editor is no composer, and its document still names the file.
        #expect(try window(focus)["documentPath"] as? String == "/Users/a/q3.pdf")
        // A privacy veto keeps it on the sensor's side.
        var secure = focus
        secure.veto = .secureField
        #expect(try window(secure)["documentPath"] is NSNull)
    }

    @Test func twoIssuesOfOneSiteAreTwoAnchorsAndOtherSitesNone() {
        let first = ProactivityAnchorURL.normalize("https://github.com/acme/api/issues/12#issuecomment-9")
        let second = ProactivityAnchorURL.normalize("https://github.com/acme/api/issues/13")
        #expect(first == "https://github.com/acme/api/issues/12")
        #expect(second == "https://github.com/acme/api/issues/13")
        #expect(first != second)
        // Their origin is one: only the anchor URL tells them apart.
        #expect(ProactivityPageOrigin.normalize(first!) == ProactivityPageOrigin.normalize(second!))
        #expect(ProactivityAnchorURL.normalize("https://acme.slack.com/archives/C0123456/p1700000000123456?thread_ts=1700000000.123456")
            == "https://acme.slack.com/archives/C0123456/p1700000000123456?thread_ts=1700000000.123456")
        for other in [
            "https://calendar.google.com/calendar/u/0/", "https://example.com/acme/api/issues/12",
            "http://github.com/acme/api/issues/12", "https://user:pw@github.com/acme/api/issues/12",
            "https://github.com:8443/acme/api/issues/12", "https://a.b.slack.com/archives/C0123456/p1",
            "https://github.com.evil.example/acme/api/issues/12",
        ] {
            #expect(ProactivityAnchorURL.normalize(other) == nil, "\(other)")
        }
    }

    @Test func onlyGmailKeepsTheFragmentOfABrowserAnchor() {
        #expect(ProactivityAnchorURL.normalize("HTTPS://MAIL.GOOGLE.COM/mail/u/0/#all/abc12345")
            == "https://mail.google.com/mail/u/0/#all/abc12345")
        for route in ["inbox", "all", "label/Project%20A"] {
            let url = "https://mail.google.com/mail/u/0/#\(route)/abc12345"
            let document = ProactivityWindowDocument.read(url, isBrowser: true)
            #expect(document.anchorUrl == url)
            #expect(document.pageOrigin == "https://mail.google.com")
        }
        for url in [
            "https://outlook.office.com/mail/inbox/id/abc12345",
            "https://outlook.office365.com/mail/id/abc12345",
            "https://outlook.live.com/mail/0/id/abc12345",
            "https://a.feishu.cn/messenger/chat/oc_123",
            "https://team-2.larksuite.com/messenger/thread/omt_123",
            "https://applink.feishu.cn/client/message/open?id=om_123",
            "https://\(String(repeating: "a", count: 63)).larksuite.com/messenger/om_123",
            "https://team.slack.com/archives/C0123456/p1700000000123456",
        ] {
            #expect(ProactivityAnchorURL.normalize(url + "#private") == url)
        }
    }

    @Test func browserAnchorsRejectInvalidHostsAndAuthorities() {
        for host in [
            "feishu.cn", "larksuite.com", ".feishu.cn", "a.b.feishu.cn", "a.b.larksuite.com",
            "-team.feishu.cn", "team-.larksuite.com", "a_b.feishu.cn", "例.larksuite.com",
            "%61.feishu.cn", "ａ.feishu.cn", "-team.slack.com", "team-.slack.com",
            "\(String(repeating: "a", count: 64)).feishu.cn", "team.larkoffice.com",
            "team.feishu.cn.example.com", "mail.google.com.example.com", "a.outlook.live.com",
            "mail.google.com:443", "team.feishu.cn:8443", "user@outlook.live.com", "user:pw@mail.google.com",
        ] {
            #expect(ProactivityAnchorURL.normalize("https://\(host)/") == nil, "\(host)")
        }
        #expect(ProactivityAnchorURL.normalize("http://mail.google.com/mail/u/0/#all/abc12345") == nil)
    }

    @Test func browserAnchorByteLimitIncludesTheFragmentBeforeRemoval() {
        let prefix = "https://outlook.live.com/mail/id/abc12345#"
        let limit = prefix + String(repeating: "x", count: 2048 - prefix.utf8.count)
        #expect(ProactivityAnchorURL.normalize(limit) == "https://outlook.live.com/mail/id/abc12345")
        #expect(ProactivityAnchorURL.normalize(limit + "x") == nil)
        #expect(ProactivityAnchorURL.normalize(String(limit.dropLast()) + "é") == nil)
        let gmail = "https://mail.google.com/mail/u/0/#label/" + String(repeating: "é", count: 400) + "/abc12345"
        #expect(ProactivityAnchorURL.normalize(gmail) == nil)
    }

    @Test func aFocusNamesItsAnchorOnlyWithoutAPrivacyVeto() throws {
        let page = ProactivityFocus(
            seq: 1,
            app: .init(bundleId: "com.google.Chrome", name: "Chrome", pid: 7),
            window: .init(
                windowId: 4, title: "Issue 12", frame: nil, documentPath: nil, pageOrigin: "https://github.com",
                anchorUrl: "https://github.com/acme/api/issues/12", fullscreen: false
            ),
            element: nil, cjkInputSource: false, focusChangeEpoch: 1, elementHash: nil,
            // Reading a page, not a draft box: no value is read, and the anchor is still named.
            veto: .notAllowlisted
        )
        func anchor(_ focus: ProactivityFocus) throws -> Any? {
            let object = try #require(
                JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focus(focus))) as? [String: Any]
            )
            return (object["window"] as? [String: Any])?["anchorUrl"]
        }
        #expect(try anchor(page) as? String == "https://github.com/acme/api/issues/12")
        var gmail = page
        let thread = "https://mail.google.com/mail/u/0/#inbox/abc12345"
        gmail.window?.anchorUrl = thread
        #expect(try anchor(gmail) as? String == thread)
        for veto: ProactivitySensorVeto in [
            .unknownPrivacy, .blockedWindow, .secureField, .fullscreen, .screenLocked, .screenSharing, .axDenied,
        ] {
            for var vetoed in [page, gmail] {
                vetoed.veto = veto
                #expect(try anchor(vetoed) is NSNull, "\(veto)")
            }
        }
        var elsewhere = page
        elsewhere.window?.anchorUrl = "https://example.com/acme/api/issues/12"
        #expect(try anchor(elsewhere) is NSNull)
    }

    @Test func aTrackedWindowSaysItsFrameOnlyWhenItChanges() throws {
        var tracker = ProactivityWindowGeometryTracker()
        let frame = CGRect(x: 100, y: 80, width: 900, height: 700)
        #expect(tracker.read(frame) == nil)
        tracker.track(42)
        #expect(tracker.read(frame) == .windowGeometry(windowId: 42, frame: frame))
        #expect(tracker.read(frame) == nil)
        // Dragged: each new frame, as it happens.
        let dragged = frame.offsetBy(dx: 12, dy: 3)
        #expect(tracker.read(dragged) == .windowGeometry(windowId: 42, frame: dragged))
        // Resized.
        let resized = CGRect(x: 112, y: 83, width: 1000, height: 720)
        #expect(tracker.read(resized) == .windowGeometry(windowId: 42, frame: resized))
        // Off screen: said once.
        #expect(tracker.read(nil) == .windowGeometry(windowId: 42, frame: nil))
        #expect(tracker.read(nil) == nil)
        tracker.track(nil)
        #expect(tracker.read(resized) == nil)
        let line = try #require(
            JSONSerialization.jsonObject(
                with: ProactivitySensorWire.encode(.windowGeometry(windowId: 42, frame: resized))
            ) as? [String: Any]
        )
        #expect(line["type"] as? String == "window_geometry")
        #expect(line["windowId"] as? Int == 42)
        #expect((line["frame"] as? [String: Double]) == ["x": 112, "y": 83, "width": 1000, "height": 720])
        #expect(ProactivitySensorWire.decode(Data(#"{"type":"track_window","windowId":42}"#.utf8)) == .trackWindow(windowId: 42))
        #expect(ProactivitySensorWire.decode(Data(#"{"type":"track_window","windowId":0}"#.utf8)) == nil)
        #expect(ProactivitySensorWire.decode(Data(#"{"type":"untrack_window"}"#.utf8)) == .untrackWindow)
    }

    /// Main's own configure line (`configureMessage` in proactivity-service.ts asserts it equals this file): with it, a
    /// GitHub issue page in Safari or Chrome names its anchor, and a text area on that page is never read.
    @Test func mainsConfigureNamesAnchorsInBrowsersAndReadsNoValueThere() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<9 { root.deleteLastPathComponent() }
        let line = try Data(contentsOf: root.appendingPathComponent(
            "clients/apps/electron/src/main/proactivity/test/fixtures/sensor-configure.json"
        ))
        guard case let .configure(_, allowed, browsers, hosts, patterns, webAreas)? = ProactivitySensorWire.decode(line)
        else {
            Issue.record("Main's configure line did not decode")
            return
        }
        let policy = ProactivityComposerPolicy(
            configured: true, allowedBundleIds: Set(allowed), browserBundleIds: Set(browsers),
            allowedBrowserOriginHosts: hosts, blockedWindowPatterns: patterns,
            webAreaComposerBundleIds: Set(webAreas)
        )
        // Apple Mail's body is read as a composer; a browser's web area under the same configure never is.
        let webArea = ProactivityAXRead<ProactivityRoleRead>.value(.init(role: "AXWebArea", subrole: nil))
        var mail = FakeElement(roles: webArea)
        #expect(ProactivitySafeReadOrder.sample(
            context: ProactivitySampleContext(bundleId: "com.apple.mail"), policy: policy, windowTitle: "New Message",
            pageOrigin: nil, reader: &mail
        ).veto == nil)
        #expect(mail.asked.contains("webAreaValues"))
        // A message being read (its web area cannot be edited) is never read, nor one whose editability is unknown.
        for editable in [ProactivityAXRead<Bool>.value(false), .failed, .denied, .missing] {
            var reading = FakeElement(roles: webArea, webAreaEditable: editable)
            let read = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: "com.apple.mail"), policy: policy, windowTitle: "Q4 Review",
                pageOrigin: nil, reader: &reading
            )
            #expect(!reading.asked.contains("webAreaValues") && !reading.asked.contains("values"))
            #expect(read.element?.value == nil)
            #expect(read.element?.editable != true)
        }
        for browser in ["com.apple.Safari", "com.google.Chrome"] {
            var page = FakeElement(roles: webArea)
            _ = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: browser), policy: policy, windowTitle: "Issue #7",
                pageOrigin: "https://github.com", reader: &page
            )
            #expect(page.asked.isEmpty, "\(browser)")
        }
        let issue = "https://github.com/acme/api/issues/7"
        for browser in ["com.apple.Safari", "com.google.Chrome"] {
            let document = ProactivityWindowDocument.read(issue, isBrowser: policy.isBrowser(browser))
            #expect(document.anchorUrl == issue, "\(browser)")
            #expect(document.pageOrigin == "https://github.com")
            // The page's comment box: vetoed before anything of it is read.
            var element = FakeElement()
            let result = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: browser), policy: policy, windowTitle: "Issue #7",
                pageOrigin: document.pageOrigin, reader: &element
            )
            #expect(result.veto == .notAllowlisted)
            #expect(element.asked.isEmpty)
            let focus = ProactivityFocus(
                seq: 1, app: .init(bundleId: browser, name: "Browser", pid: 7),
                window: .init(
                    windowId: 4, title: "Issue #7", frame: nil, documentPath: nil, pageOrigin: document.pageOrigin,
                    anchorUrl: document.anchorUrl, fullscreen: false
                ),
                element: result.element, cjkInputSource: false, focusChangeEpoch: 1, elementHash: nil, veto: result.veto
            )
            let object = try #require(
                JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focus(focus))) as? [String: Any]
            )
            #expect((object["window"] as? [String: Any])?["anchorUrl"] as? String == issue)
            #expect(((object["element"] as? [String: Any])?["value"] ?? NSNull()) is NSNull)
        }
        // Outside the browsers nothing of a page is kept.
        #expect(ProactivityWindowDocument.read(issue, isBrowser: false).anchorUrl == nil)
    }

    @Test func mainsCommandsAreReadAndUnknownLinesIgnored() {
        let paste = #"{"type":"paste_file","requestId":"r1","path":"/Users/a/Downloads/q3.pdf","expectedPid":7,"expectedWindowId":42,"expectedElementHash":77,"expectedFocusChangeEpoch":3,"expectedChangeCount":9}"#
        #expect(ProactivitySensorWire.decode(Data(paste.utf8)) == .pasteFile(
            requestId: "r1", path: "/Users/a/Downloads/q3.pdf", expectedPid: 7, expectedWindowId: 42,
            expectedElementHash: 77, expectedFocusChangeEpoch: 3, expectedChangeCount: 9
        ))
        // Without the element identity a paste is not a paste.
        let unbound = #"{"type":"paste_file","requestId":"r1","path":"/a","expectedPid":7,"expectedWindowId":42,"expectedChangeCount":9}"#
        #expect(ProactivitySensorWire.decode(Data(unbound.utf8)) == nil)
        // A restore is its own command about a snapshot; a discard names only the snapshot.
        #expect(ProactivitySensorWire.decode(Data(#"{"type":"restore_clipboard","requestId":"r2","snapshotId":"s1"}"#.utf8))
            == .restoreClipboard(requestId: "r2", snapshotId: "s1"))
        #expect(ProactivitySensorWire.decode(Data(#"{"type":"discard_clipboard","snapshotId":"s1"}"#.utf8))
            == .discardClipboard(snapshotId: "s1"))
        #expect(ProactivitySensorWire.decode(Data(#"{"type":"shutdown"}"#.utf8)) == .shutdown)
        #expect(ProactivitySensorWire.decode(Data(
            #"{"type":"configure","blockedBundleIds":["a.b"],"allowedBundleIds":["c.d"],"browserBundleIds":["e.f"],"allowedBrowserOriginHosts":["Mail.Google.com"],"blockedWindowPatterns":["Payroll"]}"#
                .utf8
        )) == .configure(
            blockedBundleIds: ["a.b"], allowedBundleIds: ["c.d"], browserBundleIds: ["e.f"],
            allowedBrowserOriginHosts: ["mail.google.com"], blockedWindowPatterns: ["payroll"]
        ))
        #expect(ProactivitySensorWire.decode(Data(#"{"type":"press_return"}"#.utf8)) == nil)
        #expect(ProactivitySensorWire.decode(Data("not json".utf8)) == nil)

        let result = String(decoding: ProactivitySensorWire.encode(
            .pasteResult(
                requestId: "r1", posted: true, reason: nil, snapshotId: "s1", writtenChangeCount: 10
            )
        ), as: UTF8.self)
        #expect(result == #"{"reason":null,"requestId":"r1","snapshotId":"s1","status":"posted","type":"paste_result","writtenChangeCount":10}"#)
    }

    @Test func linesSplitAcrossReadsAreJoinedAndOverlongLinesDropped() {
        var buffer = ProactivityLineBuffer(maxLine: 8)
        #expect(buffer.append(Data("{\"a\"".utf8)).isEmpty)
        #expect(buffer.append(Data(":1}\n".utf8)) == [.line(Data("{\"a\":1}".utf8))])
        // An overlong line is reported in its place, so the reader resets the policy before what follows.
        #expect(buffer.append(Data("0123456789abc\nok\n".utf8)) == [.overlong, .line(Data("ok".utf8))])
    }

    @Test func noValueIsReadOutsideTheConfiguredComposers() {
        // Before Main configured the sensor, and in an app that is no composer: no Accessibility call at all.
        for (context, current) in [
            (chat, ProactivityComposerPolicy()),
            (ProactivitySampleContext(bundleId: "com.apple.finder"), composerPolicy),
        ] {
            var element = FakeElement()
            let result = sample(&element, context, policy: current)
            #expect(result.veto == .notAllowlisted)
            #expect(element.asked.isEmpty)
        }
        // A private window: privacy cannot be judged.
        var privateWindow = FakeElement()
        #expect(sample(&privateWindow, title: "New Incognito Tab").veto == .unknownPrivacy)
        #expect(privateWindow.asked.isEmpty)
        // A search field in an allowlisted app: its role is read, its value never.
        var search = FakeElement(roles: .value(.init(role: "AXTextField", subrole: "AXSearchField")))
        #expect(sample(&search).veto == .notAllowlisted)
        #expect(!search.asked.contains("values"))
    }

    @Test func aBrowserIsReadOnlyInAMultilineComposerOnAnAllowedOrigin() {
        let chrome = ProactivitySampleContext(bundleId: "com.google.Chrome")
        // No origin is no evidence, whatever the title says: not one element read.
        var noOrigin = FakeElement()
        #expect(sample(&noOrigin, chrome, title: "Inbox - Gmail", origin: nil).veto == .notAllowlisted)
        #expect(noOrigin.asked.isEmpty)
        var unknownPage = FakeElement()
        #expect(sample(&unknownPage, chrome, title: "Inbox - Gmail", origin: "https://docs.google.com").veto
            == .notAllowlisted)
        #expect(unknownPage.asked.isEmpty)
        var urlBar = FakeElement(roles: .value(.init(role: "AXTextField", subrole: nil)))
        #expect(sample(&urlBar, chrome, title: "Inbox", origin: "https://mail.google.com").veto == .notAllowlisted)
        #expect(!urlBar.asked.contains("values"))
        var composer = FakeElement()
        let read = sample(&composer, chrome, title: "Inbox", origin: "https://mail.google.com")
        #expect(read.veto == nil)
        #expect(read.element?.value == "send the PDF")
    }

    @Test func anExcludedWindowOrSiteIsNeverRead() {
        // By title in an allowlisted app.
        var byTitle = FakeElement()
        #expect(sample(&byTitle, title: "Payroll – Finance").veto == .blockedWindow)
        #expect(byTitle.asked.isEmpty)
        // By the page's origin (and its subdomains), even when the title does not name it.
        let chrome = ProactivitySampleContext(bundleId: "com.google.Chrome")
        let blocked = ProactivityComposerPolicy(
            configured: true, browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["secret.example"], blockedWindowPatterns: ["secret.example"]
        )
        var byOrigin = FakeElement()
        #expect(sample(&byOrigin, chrome, policy: blocked, title: "Inbox", origin: "https://mail.secret.example").veto
            == .blockedWindow)
        #expect(byOrigin.asked.isEmpty)
    }

    @Test func aWindowWhoseTitleOrFullScreenFailedToReadIsNeverRead() {
        var context = chat
        context.windowMetadataTrusted = false
        var element = FakeElement()
        #expect(sample(&element, context).veto == .unknownPrivacy)
        #expect(element.asked.isEmpty)
    }

    @Test func pr1ReadsNoBrowserAtAll() {
        // Main configures no browser: even an allowed origin's text area is never read.
        let nativeOnly = ProactivityComposerPolicy(configured: true, allowedBundleIds: ["com.tinyspeck.slackmacgap"])
        var editor = FakeElement()
        let chrome = ProactivitySampleContext(bundleId: "com.google.Chrome")
        #expect(sample(&editor, chrome, policy: nativeOnly, title: "Pull request", origin: "https://github.com").veto
            == .notAllowlisted)
        #expect(editor.asked.isEmpty)
    }

    /// Apple Mail's message body is an `AXWebArea` (measured on a real Mac): it is read, through the bounded
    /// text-marker read, only in a mail app Main named for it; a browser's or another app's web area is never read.
    @Test func aWebAreaIsReadOnlyAsTheComposerOfANamedMailApp() {
        let mailPolicy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: ["com.apple.mail", "com.tinyspeck.slackmacgap"],
            browserBundleIds: ["com.apple.Safari"],
            allowedBrowserOriginHosts: ["mail.google.com"],
            webAreaComposerBundleIds: ["com.apple.mail", "com.apple.Safari"]
        )
        let webArea = ProactivityAXRead<ProactivityRoleRead>.value(.init(role: "AXWebArea", subrole: nil))

        // Where the body's text is comes along (bounds only), so the card can keep clear of it.
        let text = CGRect(x: 24, y: 344, width: 146, height: 14)
        var mail = FakeElement(roles: webArea, values: .value(.init(
            value: "send the PDF", frame: CGRect(x: 10, y: 330, width: 640, height: 384), markedTextLength: 0,
            textBounds: text
        )))
        let read = sample(&mail, ProactivitySampleContext(bundleId: "com.apple.mail"), policy: mailPolicy, title: "New Message")
        #expect(read.veto == nil)
        #expect(read.element?.textBounds == text)
        #expect(mail.asked == ["focused", "roles", "webAreaEditable", "webAreaValues"])
        #expect(read.axCalls == 4)
        #expect(read.element?.editable == true)
        #expect(read.element?.value == "send the PDF")

        // A message being read is a web area that cannot be edited (measured in Apple Mail): never read, and nor is
        // one whose editability could not be read.
        var reading = FakeElement(roles: webArea, webAreaEditable: .value(false))
        let received = sample(&reading, ProactivitySampleContext(bundleId: "com.apple.mail"), policy: mailPolicy, title: "Q4")
        #expect(received.element?.editable == false)
        #expect(received.veto == nil)
        #expect(!reading.asked.contains("webAreaValues"))
        var unknown = FakeElement(roles: webArea, webAreaEditable: .failed)
        #expect(sample(&unknown, ProactivitySampleContext(bundleId: "com.apple.mail"), policy: mailPolicy).veto
            == .unknownPrivacy)
        #expect(!unknown.asked.contains("webAreaValues"))

        // A browser page is never a composer web area, even when Main names the browser and the origin is allowed.
        var safari = FakeElement(roles: webArea)
        let page = sample(
            &safari, ProactivitySampleContext(bundleId: "com.apple.Safari"), policy: mailPolicy,
            title: "Inbox", origin: "https://mail.google.com"
        )
        #expect(page.veto == .notAllowlisted)
        #expect(!safari.asked.contains("values") && !safari.asked.contains("webAreaValues"))
        #expect(page.element?.value == nil)

        // Another allowlisted app's web area is no composer: its value is never asked for.
        var slack = FakeElement(roles: webArea)
        let other = sample(&slack, chat, policy: mailPolicy)
        #expect(other.element?.editable == false)
        #expect(!slack.asked.contains("values") && !slack.asked.contains("webAreaValues"))

        // Main names the web area apps in `configure`; an older Main that does not names none.
        #expect(ProactivitySensorWire.decode(Data(
            #"{"type":"configure","blockedBundleIds":[],"allowedBundleIds":["com.apple.mail"],"browserBundleIds":[],"allowedBrowserOriginHosts":[],"blockedWindowPatterns":[]}"#
                .utf8
        )) == .configure(
            blockedBundleIds: [], allowedBundleIds: ["com.apple.mail"], browserBundleIds: [],
            allowedBrowserOriginHosts: [], blockedWindowPatterns: [], webAreaComposerBundleIds: []
        ))
        #expect(ProactivitySensorWire.decode(Data(
            #"{"type":"configure","blockedBundleIds":[],"allowedBundleIds":["com.apple.mail"],"browserBundleIds":[],"allowedBrowserOriginHosts":[],"blockedWindowPatterns":[],"webAreaComposerBundleIds":["com.apple.mail"]}"#
                .utf8
        )) == .configure(
            blockedBundleIds: [], allowedBundleIds: ["com.apple.mail"], browserBundleIds: [],
            allowedBrowserOriginHosts: [], blockedWindowPatterns: [], webAreaComposerBundleIds: ["com.apple.mail"]
        ))
    }

    /// A reply or forward quotes someone else's message (a blockquote, measured in Apple Mail): none of it is read.
    @Test func aMailBodyReadsOnlyThePersonsOwnTextBeforeTheCaret() {
        // The caret inside the quoted original: nothing is read, not even the text.
        var inQuote = FakeMailText(levels: [0, 1, 1])
        #expect(ProactivityMailText.beforeCaret(15, in: &inQuote) == .quoted)
        // Mail's default: the reply above the quote, the caret in it: read from the top.
        var above = FakeMailText(levels: [0, 0, 1, 1])
        #expect(ProactivityMailText.beforeCaret(15, in: &above) == .text("0-15"))
        // The reply written below the quote: only the person's paragraphs after it.
        var below = FakeMailText(levels: [1, 1, 0, 0])
        #expect(ProactivityMailText.beforeCaret(35, in: &below) == .text("20-35"))
        // A long draft: at most `maxParagraphs` paragraphs back, within the call bound.
        var long = FakeMailText(levels: Array(repeating: 0, count: 20))
        #expect(ProactivityMailText.beforeCaret(195, in: &long) == .text("120-195"))
        #expect(long.calls <= ProactivityMailText.maxCalls)
        // Blank lines (Return pressed a few times) do not count toward the 8: the text above them is still read.
        var spaced = FakeMailText(levels: Array(repeating: 0, count: 20), blank: Set(11...18))
        #expect(ProactivityMailText.beforeCaret(195, in: &spaced) == .text("40-195"))
        // Blank lines all the way: the walk stops at `maxSteps`, within the call bound.
        var empty = FakeMailText(levels: Array(repeating: 0, count: 60), blank: Set(0..<59))
        #expect(ProactivityMailText.beforeCaret(595, in: &empty) == .text("280-595"))
        #expect(empty.calls <= ProactivityMailText.maxCalls)
        // Any read that fails reads nothing.
        var levelFails = FakeMailText(levels: [0, 0, 0], failLevelAt: 0)
        #expect(ProactivityMailText.beforeCaret(25, in: &levelFails) == .failed)
        var textFails = FakeMailText(levels: [0, 0], failText: true)
        #expect(ProactivityMailText.beforeCaret(15, in: &textFails) == .failed)
        // A slow app: once the read's time is spent nothing more is asked, and nothing is read.
        // One long paragraph (60,000 units before the caret): the read asks for no more than `maxValueChars`.
        var long60k = FakeMailText(levels: [0], size: 100_000)
        #expect(ProactivityMailText.beforeCaret(60_000, in: &long60k) == .text("58000-60000"))
        #expect(long60k.asked.map { $0.1 - $0.0 } == [ProactivitySensor.maxValueChars])
        // A text read that ended past the budget is not used.
        var late = FakeMailText(levels: [0, 0], spendDuringText: true)
        #expect(ProactivityMailText.beforeCaret(15, in: &late) == .timedOut)
        var slow = FakeMailText(levels: Array(repeating: 0, count: 20), spendAfter: 6)
        #expect(ProactivityMailText.beforeCaret(195, in: &slow) == .timedOut)
        // The caret's level and offset (3), a paragraph's start and level (4 more, 7 ≥ 6): then nothing more.
        #expect(slow.calls == 7)
    }

    /// The Mail path's whole read, text and where it is: past the budget at its very end, nothing of it is used.
    @Test func aMailReadThatEndsPastItsTimeGivesNothingAndBoundsThatFailKeepTheText() {
        var inTime = FakeMailText(levels: [0, 0])
        #expect(ProactivityMailText.read(15, in: &inTime) == .text("0-15", bounds: inTime.bounds))
        // The text was read in time, the bounds' last call returned past it: the whole read is dropped.
        var lateBounds = FakeMailText(levels: [0, 0], spendDuringBounds: true)
        #expect(ProactivityMailText.read(15, in: &lateBounds) == .timedOut)
        // Bounds that cannot be read (not the time) only cost the card its place clear of the text.
        var noBounds = FakeMailText(levels: [0, 0], bounds: nil)
        #expect(ProactivityMailText.read(15, in: &noBounds) == .text("0-15", bounds: nil))
        // In a quote nothing of the text is read; where the text is still is.
        var quoted = FakeMailText(levels: [0, 1])
        #expect(ProactivityMailText.read(15, in: &quoted) == .quoted(bounds: quoted.bounds))
    }

    /// An input method's marked text in a mail web area: a length read, or unknown when its range is there but its
    /// length is not (then nothing is read).
    @Test func aMailBodysMarkedTextUnknownIsNeverTakenAsNone() {
        #expect(ProactivityMailText.markedText(rangePresent: false, length: nil) == .none)
        #expect(ProactivityMailText.markedText(rangePresent: true, length: 3) == .length(3))
        #expect(ProactivityMailText.markedText(rangePresent: true, length: 0) == .length(0))
        #expect(ProactivityMailText.markedText(rangePresent: true, length: nil) == .unknown)
        #expect(ProactivityMailText.markedText(rangePresent: true, length: "3") == .unknown)
        #expect(ProactivityMailText.markedText(rangePresent: true, length: -1) == .unknown)
    }

    @Test func anExclusionListOverItsLimitIsRefusedNotCut() {
        let tooMany = (0...ProactivityComposerPolicy.maxPatterns).map { "\"p\($0)\"" }.joined(separator: ",")
        let line = #"{"type":"configure","blockedBundleIds":[],"allowedBundleIds":["c.d"],"browserBundleIds":[],"allowedBrowserOriginHosts":[],"blockedWindowPatterns":["#
            + tooMany + "]}"
        #expect(ProactivitySensorWire.decode(Data(line.utf8)) == .configureRejected)
    }

    @Test func aLongValueIsCutInUtf16UnitsWithoutSplittingAPair() {
        let emoji = String(repeating: "😀", count: 1_100)
        let cut = ProactivitySafeReadOrder.truncated(emoji)
        #expect(cut.utf16.count == ProactivitySensor.maxValueChars)
        #expect(cut == String(repeating: "😀", count: ProactivitySensor.maxValueChars / 2))
        let odd = "a" + emoji
        #expect(ProactivitySafeReadOrder.truncated(odd).utf16.count == ProactivitySensor.maxValueChars - 1)
    }

    @Test func aSecretOnTheClipboardIsSeenFromItsTypesAlone() {
        #expect(ProactivityClipboardSnapshot.holdsSensitive([["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]]))
        #expect(!ProactivityClipboardSnapshot.holdsSensitive([["public.utf8-plain-text"], ["public.png"]]))
    }

    @Test func aValueReadThatFailedNeverYieldsAValue() {
        for values: ProactivityAXRead<ProactivityValueRead> in [.failed, .denied, .missing] {
            var element = FakeElement(values: values)
            let result = sample(&element)
            #expect(result.veto == .unknownPrivacy)
            #expect(result.element?.value == nil)
        }
        // An attribute the element does not have is fine; any other per-attribute error fails the batch.
        #expect(ProactivityAXBatch.trustworthy([.value, .absent, .absent]))
        #expect(!ProactivityAXBatch.trustworthy([.value, .error, .absent]))
    }

    @Test func aPageOriginKeepsOnlySchemeAndHost() {
        #expect(ProactivityPageOrigin.normalize("https://ada:pw@Mail.Google.com/mail/u/0/?q=x#inbox")
            == "https://mail.google.com")
        #expect(ProactivityPageOrigin.normalize("http://localhost:3000/a?b") == "http://localhost:3000")
        #expect(ProactivityPageOrigin.normalize("file:///Users/a/q3.pdf") == nil)
        #expect(ProactivityPageOrigin.normalize("javascript:alert(1)") == nil)
        #expect(ProactivityPageOrigin.normalize("not a url") == nil)
    }

    @Test func aClipboardHoldingASecretOrTooLargeIsNeverReplaced() {
        let text = [(type: "public.utf8-plain-text", data: Data("hi".utf8))]
        let secret = [
            (type: "public.utf8-plain-text", data: Data("hunter2".utf8)),
            (type: "org.nspasteboard.ConcealedType", data: Data()),
        ]
        let manager = [(type: "com.example.Password-Manager", data: Data("x".utf8))]
        // A clipboard holding a secret is never replaced (restoring without the secret would lose it).
        #expect(ProactivityClipboardSnapshot.filter([text, secret]) == nil)
        #expect(ProactivityClipboardSnapshot.filter([text, manager]) == nil)
        let kept = ProactivityClipboardSnapshot.filter([text])
        #expect(kept?.count == 1)
        #expect(kept?.first?.first?.data == Data("hi".utf8))
        let big = [(type: "public.data", data: Data(count: 9))]
        #expect(ProactivityClipboardSnapshot.filter([big], maxBytes: 8) == nil)
    }

    @Test func sharingIsSeenFromWindowOwnersAlone() {
        #expect(ProactivityScreenSharing.isSharing(ownerNames: ["Finder", "ScreenSharingAgent"]))
        #expect(!ProactivityScreenSharing.isSharing(ownerNames: ["Finder", "Slack"]))
        // A screenshot's floating thumbnail is not a shared screen.
        #expect(!ProactivityScreenSharing.isSharing(ownerNames: ["Finder", "screencaptureui"]))
        #expect(ProactivityScreenSharing.isSharing(ownerNames: ["Finder"], session: ["CGSSessionScreenIsShared": true]))
    }

    @Test func computerUseIsActiveWhenTheDaemonOfThisAppHasAWindow() {
        let own = "surf.comma.salix-connect.computer-use"
        let daemonUp: [(pid: Int32, bundleId: String?)] = [(10, "com.apple.finder"), (22, own)]
        #expect(ProactivityComputerUse.isActive(windowOwners: daemonUp, ownPid: 11, ownBundleId: own))
        // The sensor's own windows (it shows none) and other apps do not count.
        let sensorOnly: [(pid: Int32, bundleId: String?)] = [(11, own), (10, "com.apple.finder")]
        #expect(!ProactivityComputerUse.isActive(windowOwners: sensorOnly, ownPid: 11, ownBundleId: own))
        let line = String(decoding: ProactivitySensorWire.encode(.environment(
            locked: false, sessionActive: true, screenSharing: false, accessibilityGranted: true,
            computerUseActive: true
        )), as: UTF8.self)
        #expect(line.contains("\"computerUseActive\":true"))
    }
}
