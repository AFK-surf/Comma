import ApplicationServices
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
        var fullscreen = ProactivitySampleContext(bundleId: "com.apple.QuickTimePlayerX")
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

    /// Main's own configure line (`configureMessage` in proactivity-service.ts asserts it equals this file): with it,
    /// non-blocked apps and multiline browser `AXTextArea` composers are read, while browser `AXWebArea`/single-line
    /// fields and blocked/own apps are never read.
    @Test func mainsConfigureAllowsNonBlockedAppsAndBrowserTextAreas() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<9 { root.deleteLastPathComponent() }
        let line = try Data(contentsOf: root.appendingPathComponent(
            "clients/apps/electron/src/main/proactivity/test/fixtures/sensor-configure.json"
        ))
        guard case let .configure(_, allowed, browsers, hosts, patterns, webAreas, allowAllApps)? = ProactivitySensorWire.decode(line)
        else {
            Issue.record("Main's configure line did not decode")
            return
        }
        #expect(allowAllApps == true)
        let policy = ProactivityComposerPolicy(
            configured: true, allowedBundleIds: Set(allowed), browserBundleIds: Set(browsers),
            allowedBrowserOriginHosts: hosts, blockedWindowPatterns: patterns,
            webAreaComposerBundleIds: Set(webAreas), allowAllApps: allowAllApps
        )
        // Apple Mail's and Apple Notes' bodies are read as web area composers; a browser's web area never is.
        let webArea = ProactivityAXRead<ProactivityRoleRead>.value(.init(role: "AXWebArea", subrole: nil))
        for bundleId in ["com.apple.mail", "com.apple.Notes"] {
            var editor = FakeElement(roles: webArea)
            #expect(ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: bundleId), policy: policy, windowTitle: "New Message",
                pageOrigin: nil, reader: &editor
            ).veto == nil)
            #expect(editor.asked.contains("webAreaValues"))
        }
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
            let pageRead = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: browser), policy: policy, windowTitle: "Issue #7",
                pageOrigin: "https://github.com", reader: &page
            )
            #expect(pageRead.veto == .notAllowlisted)
            #expect(!page.asked.contains("values") && !page.asked.contains("webAreaValues"))
        }
        let issue = "https://github.com/acme/api/issues/7"
        for browser in ["com.apple.Safari", "com.google.Chrome"] {
            let document = ProactivityWindowDocument.read(issue, isBrowser: policy.isBrowser(browser))
            #expect(document.anchorUrl == issue, "\(browser)")
            #expect(document.pageOrigin == "https://github.com")
            // A multiline comment box in a browser is read; a single-line input is vetoed before reading its value.
            var textArea = FakeElement()
            let areaResult = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: browser), policy: policy, windowTitle: "Issue #7",
                pageOrigin: document.pageOrigin, reader: &textArea
            )
            #expect(areaResult.veto == nil)
            #expect(areaResult.element?.value == "send the PDF")

            var singleLine = FakeElement(roles: .value(.init(role: "AXTextField", subrole: nil)))
            let lineResult = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: browser), policy: policy, windowTitle: "Issue #7",
                pageOrigin: document.pageOrigin, reader: &singleLine
            )
            #expect(lineResult.veto == .notAllowlisted)
            #expect(!singleLine.asked.contains("values"))
            let focus = ProactivityFocus(
                seq: 1, app: .init(bundleId: browser, name: "Browser", pid: 7),
                window: .init(
                    windowId: 4, title: "Issue #7", frame: nil, documentPath: nil, pageOrigin: document.pageOrigin,
                    anchorUrl: document.anchorUrl, fullscreen: false
                ),
                element: lineResult.element, cjkInputSource: false, focusChangeEpoch: 1, elementHash: nil, veto: lineResult.veto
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
        var urlBar = FakeElement(roles: .value(.init(role: "AXComboBox", subrole: nil)))
        #expect(sample(&urlBar, chrome, title: "Inbox", origin: "https://mail.google.com").veto == .notAllowlisted)
        #expect(!urlBar.asked.contains("values"))
        var searchBar = FakeElement(roles: .value(.init(role: "AXTextField", subrole: "AXSearchField")))
        #expect(sample(&searchBar, chrome, title: "Inbox", origin: "https://mail.google.com").veto == .notAllowlisted)
        #expect(!searchBar.asked.contains("values"))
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

        // A non-allowlisted browser page is never a composer web area, even when Main names the browser.
        var safariBlocked = FakeElement(roles: webArea)
        let blockedPage = sample(
            &safariBlocked, ProactivitySampleContext(bundleId: "com.apple.Safari"), policy: mailPolicy,
            title: "Bank", origin: "https://bank.example.com"
        )
        #expect(blockedPage.veto == .notAllowlisted)
        #expect(!safariBlocked.asked.contains("values") && !safariBlocked.asked.contains("webAreaValues"))
        #expect(blockedPage.element?.value == nil)

        // An allowlisted browser origin may read its web area.
        var safariAllowed = FakeElement(roles: webArea)
        let allowedPage = sample(
            &safariAllowed, ProactivitySampleContext(bundleId: "com.apple.Safari"), policy: mailPolicy,
            title: "Inbox", origin: "https://mail.google.com"
        )
        #expect(allowedPage.veto == nil)
        #expect(safariAllowed.asked.contains("webAreaValues"))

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

    @Test func allowAllAppsModeAllowsGeneralAppsAndBrowserTextAreasWhileKeepingAllSafetyBlocks() {
        let blacklistPolicy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: [],
            browserBundleIds: ["com.google.Chrome", "com.apple.Safari"],
            allowedBrowserOriginHosts: [],
            blockedWindowPatterns: ["payroll", "secret.example"],
            webAreaComposerBundleIds: ["com.apple.mail", "com.apple.Notes"],
            allowAllApps: true
        )

        // General apps (Apple Notes, Obsidian) and browser multiline AXTextArea are allowed.
        for (bundleId, origin) in [
            ("com.apple.Notes", nil as String?),
            ("md.obsidian", nil),
            ("com.google.Chrome", "https://docs.google.com"),
        ] {
            var element = FakeElement()
            let read = sample(
                &element, ProactivitySampleContext(bundleId: bundleId), policy: blacklistPolicy,
                title: "Q4 Notes", origin: origin
            )
            #expect(read.veto == nil, "\(bundleId)")
            #expect(read.element?.value == "send the PDF", "\(bundleId)")
        }

        // Built-in blocked apps, Comma's own surf.comma.* apps, and user-blocked apps cost 0 AX calls.
        for blockedId in [
            "com.1password.1password", "com.apple.Passwords", "com.apple.Settings",
            "surf.comma.desktop", "surf.comma.app",
        ] {
            var element = FakeElement()
            let read = sample(&element, ProactivitySampleContext(bundleId: blockedId), policy: blacklistPolicy)
            #expect(read.veto == .blockedApp, "\(blockedId)")
            #expect(read.axCalls == 0, "\(blockedId)")
            #expect(element.asked.isEmpty, "\(blockedId)")
            #expect(blacklistPolicy.preElementVeto(bundleId: blockedId, windowTitle: "Main", pageOrigin: nil) == .blockedApp)
        }
        var userBlocked = FakeElement()
        let userBlockedRead = sample(
            &userBlocked,
            ProactivitySampleContext(bundleId: "md.obsidian", blockedBundleIds: ["md.obsidian"]),
            policy: blacklistPolicy
        )
        #expect(userBlockedRead.veto == .blockedApp)
        #expect(userBlocked.asked.isEmpty)

        // Private windows (including Japanese Chrome) and user-excluded windows/sites cost 0 AX calls.
        for privateTitle in ["Incognito", "シークレット ウィンドウ"] {
            var priv = FakeElement()
            #expect(sample(&priv, ProactivitySampleContext(bundleId: "com.google.Chrome"), policy: blacklistPolicy, title: privateTitle).veto == .unknownPrivacy)
            #expect(priv.asked.isEmpty)
        }
        var excludedWin = FakeElement()
        #expect(sample(&excludedWin, ProactivitySampleContext(bundleId: "md.obsidian"), policy: blacklistPolicy, title: "Payroll 2026").veto == .blockedWindow)
        #expect(excludedWin.asked.isEmpty)
        var excludedOrigin = FakeElement()
        #expect(sample(&excludedOrigin, ProactivitySampleContext(bundleId: "com.google.Chrome"), policy: blacklistPolicy, title: "Docs", origin: "https://sub.secret.example").veto == .blockedWindow)
        #expect(excludedOrigin.asked.isEmpty)

        // Password fields, search fields, and browser single-line AXTextField never have their value read.
        var pw = FakeElement(roles: .value(.init(role: "AXSecureTextField", subrole: nil)))
        #expect(sample(&pw, ProactivitySampleContext(bundleId: "md.obsidian"), policy: blacklistPolicy).veto == .secureField)
        #expect(!pw.asked.contains("values"))
        var search = FakeElement(roles: .value(.init(role: "AXTextField", subrole: "AXSearchField")))
        #expect(sample(&search, ProactivitySampleContext(bundleId: "md.obsidian"), policy: blacklistPolicy).veto == .notAllowlisted)
        #expect(!search.asked.contains("values"))
        var browserSingle = FakeElement(roles: .value(.init(role: "AXTextField", subrole: nil)))
        #expect(sample(&browserSingle, ProactivitySampleContext(bundleId: "com.google.Chrome"), policy: blacklistPolicy, origin: "https://github.com").veto == .notAllowlisted)
        #expect(!browserSingle.asked.contains("values"))

        // Wire compatibility: missing allowAllApps defaults to false (legacy allowlist mode); true enables blacklist mode.
        #expect(ProactivitySensorWire.decode(Data(
            #"{"type":"configure","blockedBundleIds":[],"allowedBundleIds":["com.tinyspeck.slackmacgap"],"browserBundleIds":[],"allowedBrowserOriginHosts":[],"blockedWindowPatterns":[]}"#
                .utf8
        )) == .configure(
            blockedBundleIds: [], allowedBundleIds: ["com.tinyspeck.slackmacgap"], browserBundleIds: [],
            allowedBrowserOriginHosts: [], blockedWindowPatterns: [], webAreaComposerBundleIds: [], allowAllApps: false
        ))
        #expect(ProactivitySensorWire.decode(Data(
            #"{"type":"configure","blockedBundleIds":[],"allowedBundleIds":[],"browserBundleIds":["com.google.Chrome"],"allowedBrowserOriginHosts":[],"blockedWindowPatterns":[],"webAreaComposerBundleIds":["com.apple.Notes"],"allowAllApps":true}"#
                .utf8
        )) == .configure(
            blockedBundleIds: [], allowedBundleIds: [], browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: [], blockedWindowPatterns: [], webAreaComposerBundleIds: ["com.apple.Notes"], allowAllApps: true
        ))
        // Default allowAllApps == false still rejects unlisted apps like Notes/Obsidian.
        var legacyNotes = FakeElement()
        #expect(sample(&legacyNotes, ProactivitySampleContext(bundleId: "com.apple.Notes"), policy: composerPolicy).veto == .notAllowlisted)
        #expect(legacyNotes.asked.isEmpty)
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
        #expect(!ProactivityClipboardSnapshot.holdsSensitive([[ProactivityClipboardSnapshot.internalRestoreType, "public.utf8-plain-text"]]))
    }

    @Test func anInternalClipboardRestoreMarkerSyncsCountOnlyWhileOwnWritesIgnoreAndNormalClipboardsInspect() {
        #expect(ProactivityClipboardSnapshot.pollAction(changeCount: 7, ownWrites: [7], types: ["public.png"]) == .ignore)
        #expect(ProactivityClipboardSnapshot.pollAction(changeCount: 7, ownWrites: [7], types: [ProactivityClipboardSnapshot.internalRestoreType]) == .ignore)
        #expect(ProactivityClipboardSnapshot.pollAction(changeCount: 8, ownWrites: [7], types: [ProactivityClipboardSnapshot.internalRestoreType, "public.png"]) == .syncCountOnly)
        #expect(ProactivityClipboardSnapshot.pollAction(changeCount: 8, ownWrites: [7], types: [ProactivityClipboardSnapshot.internalRestoreType, "public.file-url"]) == .syncCountOnly)
        #expect(ProactivityClipboardSnapshot.pollAction(changeCount: 8, ownWrites: [7], types: ["public.png", "public.file-url"]) == .inspect)
        #expect(ProactivityClipboardSnapshot.pollAction(changeCount: 8, ownWrites: [], types: ["public.utf8-plain-text"]) == .inspect)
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
        // Retina screenshots (~10 MiB) pass the default 32 MiB snapshot cap; > 32 MiB is still refused.
        let retina = [(type: "public.tiff", data: Data(count: 10 * 1024 * 1024))]
        #expect(ProactivityClipboardSnapshot.filter([retina])?.count == 1)
        let oversized = [(type: "public.tiff", data: Data(count: 32 * 1024 * 1024 + 1))]
        #expect(ProactivityClipboardSnapshot.filter([oversized]) == nil)
        let secretRetina = [
            (type: "public.tiff", data: Data(count: 10 * 1024 * 1024)),
            (type: "org.nspasteboard.TransientType", data: Data()),
        ]
        #expect(ProactivityClipboardSnapshot.filter([secretRetina]) == nil)
    }

    @Test func windowCachePolicySkipsIncompleteWindowsAndExpiresAfterOneSecond() {
        let complete = ProactivityWindowInfo(
            windowId: 42, title: "Slack", frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            documentPath: nil, fullscreen: false
        )
        let noWindowId = ProactivityWindowInfo(
            windowId: nil, title: "Slack", frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            documentPath: nil, fullscreen: false
        )
        let noFrame = ProactivityWindowInfo(
            windowId: 42, title: "Slack", frame: nil, documentPath: nil, fullscreen: false
        )
        #expect(ProactivityWindowCachePolicy.shouldCache(complete))
        #expect(!ProactivityWindowCachePolicy.shouldCache(noWindowId))
        #expect(!ProactivityWindowCachePolicy.shouldCache(noFrame))

        let t0: UInt64 = 10_000_000_000
        #expect(ProactivityWindowCachePolicy.shouldReuse(
            cachedPid: 100, requestPid: 100, cachedAtUptimeNs: t0, nowUptimeNs: t0 + 999_999_999
        ))
        #expect(!ProactivityWindowCachePolicy.shouldReuse(
            cachedPid: 100, requestPid: 100, cachedAtUptimeNs: t0, nowUptimeNs: t0 + 1_000_000_000
        ))
        #expect(!ProactivityWindowCachePolicy.shouldReuse(
            cachedPid: 100, requestPid: 101, cachedAtUptimeNs: t0, nowUptimeNs: t0 + 100_000_000
        ))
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

    @Test func clipboardScreenshotPrivacyGatesAndPrivateStorage() throws {
        func ok(
            bundle: String? = "com.apple.Terminal", title: String? = "zsh",
            policy: ProactivityComposerPolicy = composerPolicy, secure: Bool = false
        ) -> Bool {
            ProactivityClipboardScreenshot.canCapture(
                bundleId: bundle, windowTitle: title, policy: policy, blockedBundleIds: [],
                locked: false, sessionActive: true, screenSharing: false, secureEventInput: secure
            )
        }
        #expect(ok())
        #expect(!ok(bundle: "surf.comma.desktop"))
        #expect(!ok(bundle: "com.apple.Passwords"))
        #expect(!ok(policy: ProactivityComposerPolicy()))
        #expect(!ok(secure: true))
        #expect(!ok(title: "Chrome - シークレット"))
        #expect(!ok(title: "payroll 2026"))

        let clipLine = try #require(JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(
            .clipboardScreenshot(
                path: "/var/folders/x/clip-1.png", changeCount: 7,
                bundleId: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh"
            )
        )) as? [String: Any])
        #expect(clipLine["type"] as? String == "clipboard_screenshot")
        #expect(clipLine["bundleId"] as? String == "com.apple.Terminal")

        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("clip-test-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let symDir = base.appendingPathComponent("sym-dir").path
        try fm.createSymbolicLink(atPath: symDir, withDestinationPath: "/tmp")
        #expect(ProactivityClipboardScreenshot.writePrivatePNG(Data([1, 2, 3]), toDir: symDir, fileName: "a.png") == nil)

        let realDir = base.appendingPathComponent("real-dir").path
        let saved = try #require(ProactivityClipboardScreenshot.writePrivatePNG(Data([1, 2, 3]), toDir: realDir, fileName: "a.png"))
        let dirMode = (try fm.attributesOfItem(atPath: realDir)[.posixPermissions] as? NSNumber)?.intValue
        let fileMode = (try fm.attributesOfItem(atPath: saved)[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)

        var shots = [(url: URL(fileURLWithPath: saved), createdAt: Date(timeIntervalSince1970: 1000))]
        ProactivityClipboardScreenshot.evictExpired(&shots, now: Date(timeIntervalSince1970: 1000 + 31 * 60))
        #expect(shots.isEmpty)
        #expect(!fm.fileExists(atPath: saved))
    }

    @Test func clipboardImageCaptureHandlesEphemeralAndRealFileURLs() {
        // Pure image clipboard without file URLs captures; non-image clipboard never captures.
        #expect(ProactivityClipboardScreenshot.shouldCaptureClipboardImage(filePaths: [], hasImageType: true))
        #expect(!ProactivityClipboardScreenshot.shouldCaptureClipboardImage(filePaths: [], hasImageType: false))

        // Screenshot tools writing ephemeral temp/cache/container-temp image file URLs alongside PNG/TIFF still capture.
        let ephemeralImages = [
            "/var/folders/ab/cd/T/clip.png",
            "/private/var/folders/ab/cd/T/clip.png",
            "/tmp/shot.png",
            "/private/tmp/shot.png",
            "/Users/alice/Library/Caches/com.cleanshot/shot.png",
            "/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/Temp/shot.png",
            "/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/tmp/shot.tiff",
            "/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/Library/Caches/shot.webp",
        ]
        for path in ephemeralImages {
            #expect(ProactivityClipboardScreenshot.isEphemeralPath(path), "\(path)")
            #expect(ProactivityClipboardScreenshot.shouldCaptureClipboardImage(filePaths: [path], hasImageType: true), "\(path)")
            #expect(!ProactivityClipboardScreenshot.shouldCaptureClipboardImage(filePaths: [path], hasImageType: false), "\(path)")
        }

        // Non-image files in temp dirs (e.g. Finder copying /tmp/report.pdf with a TIFF icon) never trigger screenshot capture.
        #expect(ProactivityClipboardScreenshot.isEphemeralPath("/tmp/report.pdf"))
        #expect(!ProactivityClipboardScreenshot.shouldCaptureClipboardImage(filePaths: ["/tmp/report.pdf"], hasImageType: true))

        // Real user files inside sandboxed app containers (e.g. Mail Downloads) are not ephemeral and never duplicate-capture.
        let mailAttachment = "/Users/alice/Library/Containers/com.apple.mail/Data/Library/Mail Downloads/report.pdf"
        #expect(!ProactivityClipboardScreenshot.isEphemeralPath(mailAttachment))
        #expect(!ProactivityClipboardScreenshot.shouldCaptureClipboardImage(filePaths: [mailAttachment], hasImageType: true))

        // User-visible file URLs (e.g. Finder copy of Desktop image) skip duplicate capture, even when mixed with temp paths.
        let realPath = "/Users/alice/Desktop/real.png"
        #expect(!ProactivityClipboardScreenshot.isEphemeralPath(realPath))
        #expect(!ProactivityClipboardScreenshot.shouldCaptureClipboardImage(filePaths: [realPath], hasImageType: true))
        #expect(!ProactivityClipboardScreenshot.shouldCaptureClipboardImage(
            filePaths: ["/var/folders/ab/cd/T/clip.png", realPath], hasImageType: true
        ))
    }

    @Test func axBatchAllowsNotImplementedAsAbsentAndFailsClosedOnFatalErrors() {
        // Optional-attribute absences (attributeUnsupported -25205, notImplemented -25208, noValue -25212) stay trustworthy.
        for code: Int32 in [-25205, -25208, -25212] {
            let status = ProactivityAXBatch.attribute(forAXError: code)
            #expect(status == .absent, "expected absent for \(code)")
            #expect(ProactivityAXBatch.trustworthy([.value, status]))
        }
        // Fatal errors (failure -25200, invalidUIElement -25202, cannotComplete -25204, apiDisabled -25211) fail closed.
        for code: Int32 in [-25200, -25202, -25204, -25211] {
            let status = ProactivityAXBatch.attribute(forAXError: code)
            #expect(status == .error, "expected error for \(code)")
            #expect(!ProactivityAXBatch.trustworthy([.value, status]))
        }
    }

    @Test func axActivationPolicyEnforcesPrivacyBrowserAndFallbackGates() {
        var allAppsPolicy = composerPolicy
        allAppsPolicy.allowAllApps = true
        allAppsPolicy.allowedBundleIds.insert("com.tencent.xinWeChat")
        func allow(
            _ context: ProactivitySampleContext = chat,
            policy: ProactivityComposerPolicy = allAppsPolicy,
            bundleId: String? = "com.tencent.xinWeChat",
            title: String? = "General",
            origin: String? = nil
        ) -> Bool {
            ProactivityAXActivationPolicy.shouldActivate(
                context: context, policy: policy, bundleId: bundleId, windowTitle: title, pageOrigin: origin
            )
        }
        // Allowlisted communication/mail/issue apps and contracted Electron writing apps (when allowAllApps=true) may activate.
        #expect(allow(bundleId: "com.tinyspeck.slackmacgap"))
        #expect(allow(bundleId: "com.tencent.xinWeChat"))
        for writing in ["notion.id", "md.obsidian"] {
            #expect(allow(bundleId: writing), "\(writing)")
            #expect(!allow(policy: composerPolicy, bundleId: writing), "\(writing) requires allowAllApps")
        }
        for excluded in [
            "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.apple.dt.Xcode",
            "com.apple.finder", "com.apple.Notes",
        ] {
            #expect(!allow(bundleId: excluded), "\(excluded)")
        }

        // Unconfigured, built-in blocked, self-app, user-blocked, private/excluded windows never activate.
        // Non-private, non-blocked browsers activate Phase A (`AXManualAccessibility` only, never Phase B).
        #expect(!allow(policy: ProactivityComposerPolicy()))
        #expect(allow(bundleId: "com.google.Chrome"))
        #expect(!allow(bundleId: "com.google.Chrome", title: "New Incognito Tab"))
        #expect(!allow(bundleId: "com.google.Chrome", origin: "https://mail.secret.example"))
        #expect(!allow(bundleId: "com.1password.1password"))
        #expect(!allow(bundleId: "surf.comma.desktop"))
        var blockedCtx = chat
        blockedCtx.blockedBundleIds = ["com.tencent.xinWeChat"]
        #expect(!allow(blockedCtx, bundleId: "com.tencent.xinWeChat"))
        #expect(!allow(title: "Private Window"))
        #expect(!allow(title: "2026 payroll sheet"))

        // Fullscreen allowlisted chat, contracted Electron writing apps (when allowAllApps=true), and non-private
        // browsers (prior to URL resolution) may activate Phase A, while non-allowlisted and blocked fullscreen apps never activate.
        var fullscreenChat = chat
        fullscreenChat.windowFullscreen = true
        #expect(allow(fullscreenChat, bundleId: "com.tinyspeck.slackmacgap"))
        #expect(allow(fullscreenChat, bundleId: "notion.id"))
        #expect(allow(fullscreenChat, bundleId: "md.obsidian"))
        #expect(!allow(fullscreenChat, policy: composerPolicy, bundleId: "notion.id"))
        #expect(!allow(fullscreenChat, policy: composerPolicy, bundleId: "md.obsidian"))
        #expect(!allow(fullscreenChat, bundleId: "com.apple.QuickTimePlayerX"))
        #expect(allow(fullscreenChat, bundleId: "com.google.Chrome"))
        #expect(!allow(fullscreenChat, bundleId: "com.google.Chrome", title: "Incognito"))

        // Untrusted window metadata, locked/inactive/shared screen, untrusted AX, and secure input never activate even for allowlisted apps.
        for mutate: (inout ProactivitySampleContext) -> Void in [
            { $0.windowMetadataTrusted = false },
            { $0.screenLocked = true },
            { $0.sessionActive = false },
            { $0.screenSharing = true },
            { $0.accessibilityTrusted = false },
            { $0.secureEventInput = true },
        ] {
            var ctx = chat
            mutate(&ctx)
            #expect(!allow(ctx))
        }

        // Phase B fallback triggers only for known Qt chat apps (WeChat) on missing focus or non-editable focus without a privacy veto.
        let noFocus = ProactivitySampleResult(element: nil, veto: .noFocus, axCalls: 1)
        let nonEditable = ProactivitySampleResult(
            element: ProactivityElementSample(role: "AXGroup", editable: false), veto: nil, axCalls: 2
        )
        #expect(ProactivityAXActivationPolicy.needsEnhancedUIFallback(for: noFocus, bundleId: "com.tencent.xinWeChat"))
        #expect(ProactivityAXActivationPolicy.needsEnhancedUIFallback(for: nonEditable, bundleId: "com.tencent.xinWeChat"))
        for nonQt in [
            "com.tinyspeck.slackmacgap", "com.apple.mail", "com.apple.Notes",
            "com.microsoft.VSCode", "notion.id", "md.obsidian",
        ] {
            #expect(!ProactivityAXActivationPolicy.needsEnhancedUIFallback(for: noFocus, bundleId: nonQt), "\(nonQt)")
        }
        #expect(!ProactivityAXActivationPolicy.needsEnhancedUIFallback(
            for: ProactivitySampleResult(element: ProactivityElementSample(role: "AXTextArea", editable: true), veto: nil, axCalls: 3),
            bundleId: "com.tencent.xinWeChat"
        ))
        for veto: ProactivitySensorVeto in [.secureField, .unknownPrivacy, .notAllowlisted, .blockedWindow, .axTimeout] {
            #expect(!ProactivityAXActivationPolicy.needsEnhancedUIFallback(
                for: ProactivitySampleResult(element: nil, veto: veto, axCalls: 1),
                bundleId: "com.tencent.xinWeChat"
            ))
        }
    }

    @Test func fullscreenPolicyAllowsOnlyConfiguredNonBlockedChatAndWritingComposers() {
        var policy = composerPolicy
        policy.allowAllApps = true
        policy.webAreaComposerBundleIds.insert("com.apple.Notes")

        // Allowlisted chat/composer and local writing apps (Notes/Notion/Obsidian) pass fullscreen in both policy and sample.
        for bundleId in ["com.tinyspeck.slackmacgap", "com.apple.Notes", "notion.id", "md.obsidian"] {
            #expect(policy.allowsFullscreen(bundleId), "\(bundleId)")
            var fullscreenCtx = ProactivitySampleContext(bundleId: bundleId, windowFullscreen: true)
            fullscreenCtx.windowMetadataTrusted = true
            var el = FakeElement()
            let res = sample(&el, fullscreenCtx, policy: policy)
            #expect(res.veto == nil, "\(bundleId)")
            #expect(res.element?.value == "send the PDF", "\(bundleId)")
        }
        // Electron writing apps and non-allowlisted web-area composers require allowAllApps=true for fullscreen.
        #expect(!composerPolicy.allowsFullscreen("notion.id"))
        #expect(!composerPolicy.allowsFullscreen("md.obsidian"))
        var restrictedNotesPolicy = composerPolicy
        restrictedNotesPolicy.allowAllApps = false
        restrictedNotesPolicy.webAreaComposerBundleIds.insert("com.apple.Notes")
        #expect(!restrictedNotesPolicy.allowsFullscreen("com.apple.Notes"))
        restrictedNotesPolicy.allowAllApps = true
        #expect(restrictedNotesPolicy.allowsFullscreen("com.apple.Notes"))
        var fullscreenChat = chat
        fullscreenChat.windowFullscreen = true

        // Unconfigured policy, video players, unknown apps, browsers, password managers and user-blocked apps stay vetoed.
        #expect(!ProactivityComposerPolicy(allowedBundleIds: ["com.tinyspeck.slackmacgap"]).allowsFullscreen("com.tinyspeck.slackmacgap"))
        for bundleId in [
            "com.apple.QuickTimePlayerX", "com.example.UnknownApp", "com.google.Chrome",
            "com.1password.1password", "surf.comma.desktop",
        ] {
            #expect(!policy.allowsFullscreen(bundleId), "\(bundleId)")
            let ctx = ProactivitySampleContext(bundleId: bundleId, windowFullscreen: true)
            var el = FakeElement()
            let res = sample(&el, ctx, policy: policy)
            let expected: ProactivitySensorVeto = ProactivitySensor.isBuiltInBlocked(bundleId) ? .blockedApp : .fullscreen
            #expect(res.veto == expected, "\(bundleId)")
            #expect(el.asked.isEmpty, "\(bundleId)")
        }
        var userBlocked = fullscreenChat
        userBlocked.blockedBundleIds = ["com.tinyspeck.slackmacgap"]
        var blockedEl = FakeElement()
        #expect(sample(&blockedEl, userBlocked, policy: policy).veto == .blockedApp)
        #expect(blockedEl.asked.isEmpty)
        // Legacy contextVeto without policy still vetoes fullscreen.
        #expect(ProactivitySafeReadOrder.contextVeto(fullscreenChat) == .fullscreen)
    }

    @Test func focusedInputFallbackPollingCoversAllVetoBranches() {
        // Active composer or IME composition keeps polling so CJK commits are never missed.
        for veto: ProactivitySensorVeto? in [nil, .imeComposing] {
            #expect(ProactivityAXActivationPolicy.shouldPollFocusedInput(veto: veto, editable: true, axEnabled: false))
            #expect(ProactivityAXActivationPolicy.shouldPollFocusedInput(veto: veto, editable: false, axEnabled: true))
            #expect(!ProactivityAXActivationPolicy.shouldPollFocusedInput(veto: veto, editable: false, axEnabled: false))
        }
        // `.noFocus` polls only right after AX activation while focus settles.
        #expect(ProactivityAXActivationPolicy.shouldPollFocusedInput(veto: .noFocus, editable: false, axEnabled: true))
        #expect(!ProactivityAXActivationPolicy.shouldPollFocusedInput(veto: .noFocus, editable: true, axEnabled: false))
        // All privacy, policy, and AX error vetoes never poll.
        for veto: ProactivitySensorVeto in [
            .secureField, .unknownPrivacy, .blockedApp, .fullscreen, .screenLocked, .screenSharing,
            .axTimeout, .axDenied, .notAllowlisted, .blockedWindow,
        ] {
            #expect(!ProactivityAXActivationPolicy.shouldPollFocusedInput(veto: veto, editable: true, axEnabled: true), "\(veto)")
        }
    }

    @Test func readPrivatePNGEnforcesDirectoryNoFollowAndSizeLimit() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("clip-read-\(UUID().uuidString)")
        let clipDir = base.appendingPathComponent("clips")
        let outside = base.appendingPathComponent("outside.png")
        try fm.createDirectory(at: clipDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outside)

        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let saved = try #require(ProactivityClipboardScreenshot.writePrivatePNG(payload, toDir: clipDir.path, fileName: "shot.png"))
        #expect(ProactivityClipboardScreenshot.readPrivatePNG(atPath: saved, inDir: clipDir.path) == payload)
        #expect(ProactivityClipboardScreenshot.readPrivatePNG(atPath: saved, inDir: clipDir.path, maxBytes: 4) == nil)
        #expect(ProactivityClipboardScreenshot.readPrivatePNG(atPath: outside.path, inDir: clipDir.path) == nil)
        #expect(ProactivityClipboardScreenshot.readPrivatePNG(atPath: clipDir.path + "/../outside.png", inDir: clipDir.path) == nil)

        let symFile = clipDir.appendingPathComponent("link.png").path
        try fm.createSymbolicLink(atPath: symFile, withDestinationPath: outside.path)
        #expect(ProactivityClipboardScreenshot.readPrivatePNG(atPath: symFile, inDir: clipDir.path) == nil)

        let symDir = base.appendingPathComponent("sym-clips").path
        try fm.createSymbolicLink(atPath: symDir, withDestinationPath: clipDir.path)
        #expect(ProactivityClipboardScreenshot.readPrivatePNG(atPath: saved, inDir: symDir) == nil)

        let nonPng = try #require(ProactivityClipboardScreenshot.writePrivatePNG(Data([1, 2, 3, 4, 5, 6, 7, 8]), toDir: clipDir.path, fileName: "bad.png"))
        #expect(ProactivityClipboardScreenshot.readPrivatePNG(atPath: nonPng, inDir: clipDir.path) == nil)

        let pasteJson = try #require(JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(
            .pasteResult(requestId: "p1", posted: false, reason: .writeFailed, snapshotId: nil, writtenChangeCount: nil, changeCount: 8)
        )) as? [String: Any])
        #expect(pasteJson["changeCount"] as? Int == 8)
        let restoreJson = try #require(JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(
            .restoreResult(requestId: "r1", restored: true, changeCount: 9)
        )) as? [String: Any])
        #expect(restoreJson["changeCount"] as? Int == 9)

        // Pasteboard payload includes both fileURL and PNG bytes for private clipshots, fileOnly for readable files outside,
        // and nil for invalid/deleted clipshots or missing files (so copyFile never clears the existing clipboard).
        #expect(ProactivityClipboardScreenshot.pasteboardPayload(atPath: saved, inDir: clipDir.path) == .fileAndPNG(
            url: URL(fileURLWithPath: saved), png: payload
        ))
        #expect(ProactivityClipboardScreenshot.pasteboardPayload(atPath: outside.path, inDir: clipDir.path) == .fileOnly(
            url: URL(fileURLWithPath: outside.path)
        ))
        #expect(ProactivityClipboardScreenshot.pasteboardPayload(atPath: nonPng, inDir: clipDir.path) == nil)
        let missingOutside = outside.deletingLastPathComponent().appendingPathComponent("missing.pdf").path
        #expect(ProactivityClipboardScreenshot.pasteboardPayload(atPath: missingOutside, inDir: clipDir.path) == nil)
        try FileManager.default.removeItem(atPath: saved)
        #expect(ProactivityClipboardScreenshot.pasteboardPayload(atPath: saved, inDir: clipDir.path) == nil)
    }

    @Test func windowFallbackAndAXAttemptBitPoliciesHandleAbsentAndTransientErrors() {
        // Fallback to kAXMainWindowAttribute only when kAXFocusedWindowAttribute is absent.
        for absent: Int32 in [-25205, -25208, -25212] {
            #expect(ProactivityWindowFallback.shouldFallbackToMainWindow(focusedError: absent), "\(absent)")
        }
        for noFallback: Int32 in [0, -25200, -25202, -25204, -25211] {
            #expect(!ProactivityWindowFallback.shouldFallbackToMainWindow(focusedError: noFallback), "\(noFallback)")
        }

        // Only transient kAXErrorCannotComplete (-25204) clears the attempt bit (preserving other bits like Phase-B bit 2);
        // permanent errors retain the bit without marking a transient clear.
        let transientRead = ProactivityAXActivationPolicy.nextAttemptFlags(current: 1, fallback: false, readError: -25204, setError: nil)
        #expect(transientRead.flags == 0 && transientRead.clearedTransient)
        let transientSet = ProactivityAXActivationPolicy.nextAttemptFlags(current: 3, fallback: false, readError: 0, setError: -25204)
        #expect(transientSet.flags == 2 && transientSet.clearedTransient)
        let transientFallbackSet = ProactivityAXActivationPolicy.nextAttemptFlags(current: 6, fallback: true, readError: -25212, setError: -25204)
        #expect(transientFallbackSet.flags == 2 && transientFallbackSet.clearedTransient)
        for permanent: Int32 in [-25205, -25208, -25201, -25200, -25202] {
            let r = ProactivityAXActivationPolicy.nextAttemptFlags(current: 1, fallback: false, readError: permanent, setError: nil)
            #expect(r.flags == 1 && !r.clearedTransient, "read \(permanent)")
            let s = ProactivityAXActivationPolicy.nextAttemptFlags(current: 1, fallback: false, readError: 0, setError: permanent)
            #expect(s.flags == 1 && !s.clearedTransient, "set \(permanent)")
            let fb = ProactivityAXActivationPolicy.nextAttemptFlags(current: 6, fallback: true, readError: -25212, setError: permanent)
            #expect(fb.flags == 6 && !fb.clearedTransient, "fallback set \(permanent)")
        }
    }

    @Test func allowlistedBrowserDocHostsReadWebAreaSelectionAndVetoNonAllowlistedOrPrivate() throws {
        let docPolicy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: [],
            browserBundleIds: ["com.google.Chrome", "com.apple.Safari"],
            allowedBrowserOriginHosts: ["notion.so", "docs.google.com", "drive.google.com", "feishu.cn", "larksuite.com"],
            blockedWindowPatterns: [],
            webAreaComposerBundleIds: ["com.apple.mail"],
            allowAllApps: true
        )
        let webArea = ProactivityAXRead<ProactivityRoleRead>.value(.init(role: "AXWebArea", subrole: nil))
        let selRect = CGRect(x: 120, y: 240, width: 280, height: 32)
        let values = ProactivityAXRead<ProactivityValueRead>.value(.init(
            value: "Draft PRD for Q3",
            frame: CGRect(x: 40, y: 120, width: 900, height: 600),
            markedTextLength: 0,
            selectedText: "Compare\u{0000}\toption A\nvs option B",
            selectionBounds: selRect
        ))

        // Allowlisted doc hosts (notion.so, docs.google.com) allow AXWebArea (both editable and document-class)
        // and carry C0-cleaned selectedText + selectionBounds.
        for origin in ["https://www.notion.so", "https://docs.google.com"] {
            var editableReader = FakeElement(roles: webArea, values: values, webAreaEditable: .value(true))
            let editableRes = sample(
                &editableReader, ProactivitySampleContext(bundleId: "com.google.Chrome"),
                policy: docPolicy, title: "Q3 Spec", origin: origin
            )
            #expect(editableRes.veto == nil, "\(origin)")
            #expect(editableRes.element?.editable == true)
            #expect(editableRes.element?.selectedText == "Compare\toption A\nvs option B")
            #expect(editableRes.element?.selectionBounds == selRect)

            var docReader = FakeElement(roles: webArea, values: values, webAreaEditable: .value(false))
            let docRes = sample(
                &docReader, ProactivitySampleContext(bundleId: "com.apple.Safari"),
                policy: docPolicy, title: "Q3 Spec", origin: origin
            )
            #expect(docRes.veto == nil, "\(origin) doc")
            #expect(docRes.element?.editable == false)
            #expect(docRes.element?.value == nil)
            #expect(docRes.element?.selectedText == "Compare\toption A\nvs option B")
            #expect(docRes.element?.selectionBounds == selRect)
        }

        // Non-HTTPS or userinfo browser origins (http://notion.so, https://user@notion.so) must be rejected.
        for badOrigin in ["http://notion.so", "http://docs.google.com", "https://user@notion.so", "javascript://notion.so"] {
            var badReader = FakeElement(roles: webArea, values: values)
            let badRes = sample(
                &badReader, ProactivitySampleContext(bundleId: "com.google.Chrome"),
                policy: docPolicy, title: "Q3 Spec", origin: badOrigin
            )
            #expect(badRes.veto == .notAllowlisted, "\(badOrigin)")
            #expect(!badReader.asked.contains("webAreaValues") && !badReader.asked.contains("values"))
        }

        // Feishu / Lark suite hosts require a document path prefix (/docx/, /docs/, /wiki/, etc.);
        // web IM (/messenger) and mail (/mail) or bare origin are strictly vetoed.
        var feishuDocReader = FakeElement(roles: webArea, values: values, webAreaEditable: .value(true))
        let feishuDocRes = ProactivitySafeReadOrder.sample(
            context: ProactivitySampleContext(bundleId: "com.google.Chrome"),
            policy: docPolicy,
            windowTitle: "Q3 Spec",
            pageOrigin: "https://acme.feishu.cn",
            anchorUrl: "https://acme.feishu.cn/docx/abc123",
            reader: &feishuDocReader
        )
        #expect(feishuDocRes.veto == nil)
        #expect(feishuDocRes.element?.selectedText == "Compare\toption A\nvs option B")

        for disallowedSuiteUrl in [
            nil,
            "https://acme.feishu.cn/messenger/chat/oc_123",
            "https://acme.feishu.cn/mail/",
            "https://acme.larksuite.com/messenger/",
            "https://acme.larksuite.com/client/chat/open?openChatId=oc_123",
        ] as [String?] {
            var suiteReader = FakeElement(roles: webArea, values: values)
            let suiteRes = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: "com.google.Chrome"),
                policy: docPolicy,
                windowTitle: "Feishu",
                pageOrigin: disallowedSuiteUrl?.contains("larksuite") == true ? "https://acme.larksuite.com" : "https://acme.feishu.cn",
                anchorUrl: disallowedSuiteUrl,
                reader: &suiteReader
            )
            #expect(suiteRes.veto == .notAllowlisted, "\(String(describing: disallowedSuiteUrl))")
            #expect(!suiteReader.asked.contains("webAreaValues") && !suiteReader.asked.contains("values"))
        }

        // Non-allowlisted browser origin (bank.example.com) is vetoed before reading values.
        var bankReader = FakeElement(roles: webArea, values: values)
        let bankRes = sample(
            &bankReader, ProactivitySampleContext(bundleId: "com.google.Chrome"),
            policy: docPolicy, title: "Checking Account", origin: "https://bank.example.com"
        )
        #expect(bankRes.veto == .notAllowlisted)
        #expect(!bankReader.asked.contains("webAreaValues") && !bankReader.asked.contains("values"))
        #expect(bankRes.element?.selectedText == nil)
        #expect(bankRes.element?.selectionBounds == nil)

        // Private/incognito window is still vetoed with .unknownPrivacy even on an allowlisted doc host.
        var privateReader = FakeElement(roles: webArea, values: values)
        let privateRes = sample(
            &privateReader, ProactivitySampleContext(bundleId: "com.google.Chrome"),
            policy: docPolicy, title: "Q3 Spec - Incognito", origin: "https://notion.so"
        )
        #expect(privateRes.veto == .unknownPrivacy)
        #expect(privateReader.asked.isEmpty)

        // Wire JSON emits selectedText and selectionBounds when present and non-vetoed,
        // and omits them when empty/absent (backward compatible with old JSON) or vetoed.
        let withSelection = ProactivityFocus(
            seq: 1,
            app: ProactivityAppInfo(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 42),
            window: ProactivityWindowInfo(windowId: 10, title: "Q3 Spec", frame: CGRect(x: 0, y: 0, width: 1200, height: 800), documentPath: nil, pageOrigin: "https://docs.google.com", anchorUrl: nil, fullscreen: false),
            element: ProactivityElementSample(
                role: "AXWebArea", subrole: nil, editable: true, value: "body",
                frame: CGRect(x: 40, y: 120, width: 900, height: 600), markedTextLength: 0,
                selectedText: "Option A\u{0007} vs Option B", selectionBounds: selRect
            ),
            cjkInputSource: false, focusChangeEpoch: 1, elementHash: 99, veto: nil
        )
        let withJson = try #require(JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focus(withSelection))) as? [String: Any])
        let withElem = try #require(withJson["element"] as? [String: Any])
        #expect(withElem["selectedText"] as? String == "Option A vs Option B")
        #expect((withElem["selectionBounds"] as? [String: Double]) == ["x": 120, "y": 240, "width": 280, "height": 32])

        // Empty/absent selection omits both keys (backward compatible).
        let withoutSelection = ProactivityFocus(
            seq: 2,
            app: ProactivityAppInfo(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 42),
            window: nil,
            element: ProactivityElementSample(
                role: "AXTextArea", subrole: nil, editable: true, value: "hello",
                frame: CGRect(x: 0, y: 0, width: 400, height: 100), markedTextLength: 0,
                selectedText: " \u{0000}\n\t ", selectionBounds: nil
            ),
            cjkInputSource: false, focusChangeEpoch: 1, elementHash: 99, veto: nil
        )
        let withoutJson = try #require(JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focus(withoutSelection))) as? [String: Any])
        let withoutElem = try #require(withoutJson["element"] as? [String: Any])
        #expect(withoutElem["selectedText"] == nil)
        #expect(withoutElem["selectionBounds"] == nil)

        // Vetoed focus never emits selectedText or selectionBounds.
        var vetoedFocus = withSelection
        vetoedFocus.veto = .secureField
        let vetoedJson = try #require(JSONSerialization.jsonObject(with: ProactivitySensorWire.encode(.focus(vetoedFocus))) as? [String: Any])
        let vetoedElem = try #require(vetoedJson["element"] as? [String: Any])
        #expect(vetoedElem["selectedText"] == nil)
        #expect(vetoedElem["selectionBounds"] == nil)
    }

    // MARK: - R1-S1..S5 Adversarial Regression Tests

    @Test func r1s1ChromiumAXActivationBreaksDeadlockAndBlocksPrivateOrExcludedBrowsers() {
        let policy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: ["com.tinyspeck.slackmacgap"],
            browserBundleIds: ["com.google.Chrome", "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser"],
            allowedBrowserOriginHosts: ["notion.so", "docs.google.com", "feishu.cn"],
            blockedWindowPatterns: ["payroll", "bank.example"],
            allowAllApps: false
        )
        for browser in ["com.google.Chrome", "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser"] {
            let ctx = ProactivitySampleContext(bundleId: browser)
            // URL not known yet (pageOrigin == nil): Phase A must activate to break the Chromium AX deadlock.
            #expect(ProactivityAXActivationPolicy.preActivationVeto(
                context: ctx, policy: policy, bundleId: browser, windowTitle: "Q4 Planning"
            ) == nil, "\(browser)")
            #expect(ProactivityAXActivationPolicy.shouldActivate(
                context: ctx, policy: policy, bundleId: browser, windowTitle: "Q4 Planning", pageOrigin: nil
            ), "\(browser)")
            // Fullscreen browser before URL resolution also activates Phase A so URL can be checked.
            let fullCtx = ProactivitySampleContext(bundleId: browser, windowFullscreen: true)
            #expect(ProactivityAXActivationPolicy.shouldActivate(
                context: fullCtx, policy: policy, bundleId: browser, windowTitle: "Q4 Planning", pageOrigin: nil
            ), "\(browser) fullscreen")
            // Browsers must NEVER trigger Phase B AXEnhancedUserInterface.
            let noFocus = ProactivitySampleResult(element: nil, veto: .noFocus, axCalls: 1)
            #expect(!ProactivityAXActivationPolicy.needsEnhancedUIFallback(for: noFocus, bundleId: browser), "\(browser)")
            // Private/incognito (title or chrome flag) and excluded windows/origins must NOT activate.
            #expect(!ProactivityAXActivationPolicy.shouldActivate(
                context: ctx, policy: policy, bundleId: browser, windowTitle: "Q4 Planning", isPrivateWindow: true
            ), "\(browser) chrome private")
            #expect(!ProactivityAXActivationPolicy.shouldActivate(
                context: ctx, policy: policy, bundleId: browser, windowTitle: "New Incognito Window"
            ), "\(browser) title private")
            #expect(!ProactivityAXActivationPolicy.shouldActivate(
                context: ctx, policy: policy, bundleId: browser, windowTitle: "2026 Payroll"
            ), "\(browser) blocked title")
            #expect(!ProactivityAXActivationPolicy.shouldActivate(
                context: ctx, policy: policy, bundleId: browser, windowTitle: "Dashboard", pageOrigin: "https://bank.example"
            ), "\(browser) blocked origin")
        }

        // Focused input polling is allowed for verified allowlisted browser origins and blocked for non-allowlisted ones.
        #expect(ProactivityAXActivationPolicy.shouldPollFocusedInput(
            veto: nil, editable: true, axEnabled: true, isBrowser: true, isAllowedBrowserOrigin: true
        ))
        #expect(!ProactivityAXActivationPolicy.shouldPollFocusedInput(
            veto: nil, editable: true, axEnabled: true, isBrowser: true, isAllowedBrowserOrigin: false
        ))

        // P2-2: AXManualAccessibility getter unsupported/noValue/notImplemented still attempts setter.
        for absent: Int32 in [-25205, -25208, -25212] {
            #expect(ProactivityAXActivationPolicy.manualAccessibilityAction(
                readError: absent, currentValue: nil
            ) == .attemptEnable, "\(absent)")
        }
        #expect(ProactivityAXActivationPolicy.manualAccessibilityAction(readError: 0, currentValue: true) == .alreadyEnabled)
        #expect(ProactivityAXActivationPolicy.manualAccessibilityAction(readError: 0, currentValue: false) == .attemptEnable)
        #expect(ProactivityAXActivationPolicy.manualAccessibilityAction(readError: -25204, currentValue: nil) == .retryLater)
    }

    @Test func r1s1NonASCIIBrowserURLsAndBoundedWebAreaURLResolution() {
        // Non-ASCII Feishu / Notion / Google Docs URLs preserve pageOrigin and percent-encoded anchorUrl.
        let feishu = ProactivityWindowDocument.read("https://acme.feishu.cn/docx/设计评审文档?tab=概览", isBrowser: true)
        #expect(feishu.pageOrigin == "https://acme.feishu.cn")
        #expect(feishu.anchorUrl == "https://acme.feishu.cn/docx/%E8%AE%BE%E8%AE%A1%E8%AF%84%E5%AE%A1%E6%96%87%E6%A1%A3?tab=%E6%A6%82%E8%A7%88")

        let docPolicy = ProactivityComposerPolicy(
            configured: true,
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["feishu.cn", "notion.so", "docs.google.com"]
        )
        #expect(docPolicy.isAllowedBrowserOrigin(feishu.pageOrigin, anchorUrl: feishu.anchorUrl))

        let notion = ProactivityWindowDocument.read("https://www.notion.so/工作区/产品规划-1234", isBrowser: true)
        #expect(notion.pageOrigin == "https://www.notion.so")
        #expect(notion.anchorUrl == "https://www.notion.so/%E5%B7%A5%E4%BD%9C%E5%8C%BA/%E4%BA%A7%E5%93%81%E8%A7%84%E5%88%92-1234")

        // P2-1: Reject control characters BEFORE trim, userinfo on BOTH ASCII and non-ASCII URLs,
        // non-https non-ASCII, non-ASCII hosts, and overlong non-ASCII URLs.
        for rejected in [
            "https://notion.so\n",
            "https://notion.so\r\n",
            "https://notion.so/\u{0000}doc",
            "https://user:pass@docs.google.com/document/d/1/edit",
            "https://user:pass@acme.feishu.cn/docx/设计文档",
            "https://user@www.notion.so/工作区/规划",
            "http://acme.feishu.cn/docx/设计文档",
            "https://acme.feishu.cn/docx/设计\u{0007}文档",
            "https://例.feishu.cn/docx/设计文档",
            "https://acme.feishu.cn/docx/" + String(repeating: "文", count: 300),
        ] {
            let read = ProactivityWindowDocument.read(rejected, isBrowser: true)
            #expect(read.pageOrigin == nil, "\(rejected)")
            #expect(read.anchorUrl == nil, "\(rejected)")
        }

        // P2-1: Punycode lookalike domain is never allowlisted end-to-end.
        let puny = ProactivityWindowDocument.read("https://xn--ntion-yta.so/page", isBrowser: true)
        #expect(puny.pageOrigin != "https://notion.so")
        #expect(puny.anchorUrl == nil)
        #expect(!docPolicy.isAllowedBrowserOrigin(puny.pageOrigin, anchorUrl: puny.anchorUrl))
        var punyReader = FakeElement(roles: .value(.init(role: "AXStaticText", subrole: nil)))
        let punyRes = ProactivitySafeReadOrder.sample(
            context: ProactivitySampleContext(bundleId: "com.google.Chrome"),
            policy: docPolicy, windowTitle: "Page", pageOrigin: puny.pageOrigin, anchorUrl: puny.anchorUrl,
            reader: &punyReader
        )
        #expect(punyRes.veto == .notAllowlisted)
        #expect(punyReader.asked.isEmpty)

        // Bounded AXWebArea URL resolution: strict focus binding + ownerWindow check in BFS.
        final class Node {
            let role: String?
            let url: String?
            weak var parent: Node?
            weak var owner: Node?
            var children: [Node]
            init(role: String?, url: String? = nil, owner: Node? = nil, children: [Node] = []) {
                self.role = role
                self.url = url
                self.owner = owner
                self.children = children
                for c in children { c.parent = self }
            }
        }
        let leaf = Node(role: "AXStaticText")
        let webArea = Node(role: "AXWebArea", url: "https://docs.google.com/document/d/abc", children: [Node(role: "AXGroup", children: [leaf])])
        let win = Node(role: "AXWindow", children: [Node(role: "AXToolbar"), Node(role: "AXGroup", children: [webArea])])
        webArea.owner = win

        // 1) Bound focus walk finds enclosing AXWebArea URL when ownerWindow matches window.
        let fromAncestor = ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
            focused: leaf, window: win, role: { $0.role }, parent: { $0.parent }, url: { $0.url },
            ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
        )
        #expect(fromAncestor == "https://docs.google.com/document/d/abc")

        // 2) Bound focus negative cases (ALL fail-closed nil, zero fallback to windowDocument or BFS):
        //    Keep strong references and extend lifetimes so ARC never releases `weak var parent` mid-test!
        //    a) enclosing AXWebArea missing URL
        let blindLeaf = Node(role: "AXStaticText")
        let blindWebArea = Node(role: "AXWebArea", url: nil, owner: win, children: [blindLeaf])
        let splitWin = Node(role: "AXWindow", children: [webArea, blindWebArea])
        var blindUrlChecked: [Node] = []
        let blindRes = withExtendedLifetime((splitWin, blindWebArea)) {
            ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                focused: blindLeaf, window: win, role: { $0.role }, parent: { $0.parent },
                url: { blindUrlChecked.append($0); return $0.url },
                ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
            )
        }
        #expect(blindRes == nil)
        #expect(blindUrlChecked.contains(where: { $0 === blindWebArea }))

        //    b) ancestor role == nil (stops at nilRoleParent, never touches nilRoleWeb)
        let nilRoleLeaf = Node(role: "AXStaticText")
        let nilRoleParent = Node(role: nil, children: [nilRoleLeaf])
        let nilRoleWeb = Node(role: "AXWebArea", url: "https://docs.google.com/document/d/abc", owner: win, children: [nilRoleParent])
        var nilRoleVisited: [Node] = []
        let nilRoleRes = withExtendedLifetime((nilRoleWeb, nilRoleParent)) {
            ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                focused: nilRoleLeaf, window: win,
                role: { nilRoleVisited.append($0); return $0.role },
                parent: { $0.parent }, url: { $0.url },
                ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
            )
        }
        #expect(nilRoleRes == nil)
        #expect(nilRoleVisited.contains(where: { $0 === nilRoleParent }))
        #expect(!nilRoleVisited.contains(where: { $0 === nilRoleWeb }))

        //    c) parent chain terminates before reaching AXWebArea
        let orphanLeaf = Node(role: "AXStaticText")
        let orphanGroup = Node(role: "AXGroup", children: [orphanLeaf])
        var orphanVisited: [Node] = []
        let orphanRes = withExtendedLifetime(orphanGroup) {
            ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                focused: orphanLeaf, window: win,
                role: { orphanVisited.append($0); return $0.role },
                parent: { $0.parent }, url: { $0.url },
                ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
            )
        }
        #expect(orphanRes == nil)
        #expect(orphanVisited.contains(where: { $0 === orphanGroup }))

        //    d) ancestor depth exceeds urlAncestorMaxDepth (12)
        let deepLeaf = Node(role: "AXStaticText")
        var cur = deepLeaf
        for _ in 0..<(ProactivityBrowserPrivacy.urlAncestorMaxDepth + 2) {
            let p = Node(role: "AXGroup", children: [cur])
            cur = p
        }
        let deepWeb = Node(role: "AXWebArea", url: "https://docs.google.com/document/d/too-deep", owner: win, children: [cur])
        var deepSteps = 0
        var deepUrlAsked = 0
        let deepRes = withExtendedLifetime(deepWeb) {
            ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                focused: deepLeaf, window: win,
                role: { deepSteps += 1; return $0.role },
                parent: { $0.parent },
                url: { deepUrlAsked += 1; return $0.url },
                ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
            )
        }
        #expect(deepRes == nil)
        #expect(deepSteps == ProactivityBrowserPrivacy.urlAncestorMaxDepth + 1)
        #expect(deepUrlAsked == 0)

        //    e) target AXWebArea has ownerWindow == nil
        let unownedLeaf = Node(role: "AXStaticText")
        let unownedWebArea = Node(role: "AXWebArea", url: "https://docs.google.com/document/d/unowned", owner: nil, children: [unownedLeaf])
        var unownedOwnerChecked: [Node] = []
        var unownedUrlAsked = 0
        let unownedRes = withExtendedLifetime(unownedWebArea) {
            ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                focused: unownedLeaf, window: win, role: { $0.role }, parent: { $0.parent },
                url: { unownedUrlAsked += 1; return $0.url },
                ownerWindow: { unownedOwnerChecked.append($0); return $0.owner },
                sameWindow: { $0 === $1 }
            )
        }
        #expect(unownedRes == nil)
        #expect(unownedOwnerChecked.contains(where: { $0 === unownedWebArea }))
        #expect(unownedUrlAsked == 0)
        // Re-binding the exact same node to `win` immediately succeeds (proves failure was owner check, not broken chain).
        unownedWebArea.owner = win
        let unownedAfterBind = withExtendedLifetime(unownedWebArea) {
            ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                focused: unownedLeaf, window: win, role: { $0.role }, parent: { $0.parent }, url: { $0.url },
                ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
            )
        }
        #expect(unownedAfterBind == "https://docs.google.com/document/d/unowned")

        //    f) target AXWebArea belongs to a different window (sameWindow == false)
        let otherWin = Node(role: "AXWindow")
        let foreignLeaf = Node(role: "AXStaticText")
        let foreignWebArea = Node(role: "AXWebArea", url: "https://docs.google.com/document/d/foreign", owner: otherWin, children: [foreignLeaf])
        var foreignOwnerChecked: [Node] = []
        var foreignUrlAsked = 0
        let foreignRes = withExtendedLifetime((otherWin, foreignWebArea)) {
            ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                focused: foreignLeaf, window: win, role: { $0.role }, parent: { $0.parent },
                url: { foreignUrlAsked += 1; return $0.url },
                ownerWindow: { foreignOwnerChecked.append($0); return $0.owner },
                sameWindow: { $0 === $1 }
            )
        }
        #expect(foreignRes == nil)
        #expect(foreignOwnerChecked.contains(where: { $0 === foreignWebArea }))
        #expect(foreignUrlAsked == 0)
        // Re-binding the exact same node to `win` immediately succeeds.
        foreignWebArea.owner = win
        let foreignAfterBind = withExtendedLifetime((otherWin, foreignWebArea)) {
            ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                focused: foreignLeaf, window: win, role: { $0.role }, parent: { $0.parent }, url: { $0.url },
                ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
            )
        }
        #expect(foreignAfterBind == "https://docs.google.com/document/d/foreign")

        // 3) Window metadata BFS skips BOTH foreign-window AND ownerWindow == nil AXWebArea nodes!
        let foreignWeb = Node(role: "AXWebArea", url: "https://www.notion.so/foreign", owner: otherWin)
        let unownedWeb = Node(role: "AXWebArea", url: "https://www.notion.so/unowned", owner: nil)
        let mixedWin = Node(role: "AXWindow", children: [foreignWeb, unownedWeb, webArea])
        webArea.owner = mixedWin
        let fromBfs = ProactivityBrowserPrivacy.resolveWindowMetadataURL(
            window: mixedWin, role: { $0.role }, url: { $0.url },
            children: { $0.children }, ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
        )
        #expect(fromBfs == "https://docs.google.com/document/d/abc")

        // BFS with ONLY unowned AXWebArea returns nil (never trusts owner == nil).
        let onlyUnownedWin = Node(role: "AXWindow", children: [unownedWeb])
        #expect(ProactivityBrowserPrivacy.resolveWindowMetadataURL(
            window: onlyUnownedWin, role: { $0.role }, url: { $0.url },
            children: { $0.children }, ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
        ) == nil)

        // 4) Expired time budget stops immediately and returns nil.
        let expired = ProactivityBrowserPrivacy.resolveWindowMetadataURL(
            window: win, role: { $0.role }, url: { $0.url }, children: { $0.children },
            ownerWindow: { $0.owner }, sameWindow: { $0 === $1 },
            isExpired: { true }
        )
        #expect(expired == nil)

        // 5) Deeper than urlBfsMaxDepth (6) is bounded and not traversed.
        let deepLeafWeb = Node(role: "AXWebArea", url: "https://docs.google.com/document/d/too-deep")
        var deep: Node = deepLeafWeb
        for _ in 0..<8 { deep = Node(role: "AXGroup", children: [deep]) }
        deepLeafWeb.owner = deep
        let tooDeep = ProactivityBrowserPrivacy.resolveWindowMetadataURL(
            window: deep, role: { $0.role }, url: { $0.url }, children: { $0.children },
            ownerWindow: { $0.owner }, sameWindow: { $0 === $1 }
        )
        #expect(tooDeep == nil)
    }

    @Test func r1s1BoundedIncognitoChromeDetectionSkipsWebAreaContent() {
        final class ChromeNode {
            let role: String
            let labels: [String]
            let failInspect: Bool
            let failChildren: Bool
            var children: [ChromeNode]
            init(
                role: String, labels: [String] = [], failInspect: Bool = false,
                failChildren: Bool = false, children: [ChromeNode] = []
            ) {
                self.role = role
                self.labels = labels
                self.failInspect = failInspect
                self.failChildren = failChildren
                self.children = children
            }
        }
        func check(
            _ root: ChromeNode,
            maxVisited: Int = ProactivityBrowserPrivacy.privateChromeMaxVisited,
            isExpired: () -> Bool = { false }
        ) -> ProactivityPrivacyCheckResult {
            ProactivityBrowserPrivacy.detectPrivateChrome(
                root: root,
                inspect: { $0.failInspect ? nil : ProactivityBrowserChromeNode(role: $0.role, labels: $0.labels) },
                children: { $0.failChildren ? nil : $0.children },
                maxVisited: maxVisited,
                isExpired: isExpired
            )
        }

        // macOS Chrome incognito window whose AXTitle omits "Incognito", but top toolbar has an Incognito button.
        let incognitoWin = ChromeNode(role: "AXWindow", children: [
            ChromeNode(role: "AXToolbar", children: [
                ChromeNode(role: "AXButton", labels: ["Back"]),
                ChromeNode(role: "AXButton", labels: ["Incognito"]),
            ]),
            ChromeNode(role: "AXWebArea", children: []),
        ])
        #expect(check(incognitoWin) == .privateWindow)

        // Chinese localized "无痕" button is detected too.
        let zhWin = ChromeNode(role: "AXWindow", children: [
            ChromeNode(role: "AXToolbar", children: [ChromeNode(role: "AXButton", labels: ["无痕模式"])]),
        ])
        #expect(check(zhWin) == .privateWindow)

        // Normal window whose web page (inside AXWebArea) contains a button labeled "Incognito" must NOT false-positive.
        let normalWin = ChromeNode(role: "AXWindow", children: [
            ChromeNode(role: "AXToolbar", children: [ChromeNode(role: "AXButton", labels: ["Profile"])]),
            ChromeNode(role: "AXWebArea", children: [ChromeNode(role: "AXButton", labels: ["Open Incognito Help"])]),
        ])
        #expect(check(normalWin) == .normal)

        // Normal Chrome window with background/foreground tabs titled "隐私政策 - 飞书" or "How Incognito Works",
        // or a toolbar button with bare "隐私" (e.g. "隐私与安全"), or a menu bar item must NOT false-positive.
        let tabBarWin = ChromeNode(role: "AXWindow", children: [
            ChromeNode(role: "AXTabGroup", children: [
                ChromeNode(role: "AXRadioButton", labels: ["隐私政策 - 飞书"]),
                ChromeNode(role: "AXRadioButton", labels: ["How Incognito Works"]),
                ChromeNode(role: "AXTab", labels: ["Private Browsing Guide"]),
            ]),
            ChromeNode(role: "AXMenuBar", children: [
                ChromeNode(role: "AXMenu", labels: ["New Incognito Window"]),
            ]),
            ChromeNode(role: "AXToolbar", children: [
                ChromeNode(role: "AXButton", labels: ["隐私与安全"]),
            ]),
        ])
        #expect(check(tabBarWin) == .normal)

        // P0-3: Timeout, AX read errors, and truncated/incomplete scans MUST return .indeterminate (fail-closed!).
        #expect(check(normalWin, isExpired: { true }) == .indeterminate)
        let errNodeWin = ChromeNode(role: "AXWindow", children: [ChromeNode(role: "AXToolbar", failInspect: true)])
        #expect(check(errNodeWin) == .indeterminate)
        let errKidsWin = ChromeNode(role: "AXWindow", children: [ChromeNode(role: "AXToolbar", failChildren: true)])
        #expect(check(errKidsWin) == .indeterminate)
        #expect(check(normalWin, maxVisited: 2) == .indeterminate)

        // P0-3: Sample and clipboard screenshot fail closed on private, nil window, untrusted metadata, and changeCount drift.
        let docPolicy = ProactivityComposerPolicy(
            configured: true,
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["notion.so"],
            allowAllApps: true
        )
        var reader = FakeElement()
        let privCtx = ProactivitySampleContext(bundleId: "com.google.Chrome", isPrivateWindow: true)
        let res = ProactivitySafeReadOrder.sample(
            context: privCtx, policy: docPolicy, windowTitle: "Notion", pageOrigin: "https://notion.so", reader: &reader
        )
        #expect(res.veto == .unknownPrivacy)
        #expect(reader.asked.isEmpty)

        let trustedWin = ProactivityWindowInfo(
            windowId: 1, title: "Notion", frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            documentPath: nil, pageOrigin: "https://notion.so", fullscreen: false, metadataTrusted: true
        )
        let untrustedWin = ProactivityWindowInfo(
            windowId: 1, title: "Notion", frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            documentPath: nil, pageOrigin: "https://notion.so", fullscreen: false, metadataTrusted: false
        )
        let privWin = ProactivityWindowInfo(
            windowId: 1, title: "Notion", frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            documentPath: nil, pageOrigin: "https://notion.so", fullscreen: false, metadataTrusted: true, isPrivateWindow: true
        )
        #expect(ProactivityClipboardScreenshot.canCaptureWindow(
            trustedWin, bundleId: "com.google.Chrome", policy: docPolicy, blockedBundleIds: [],
            locked: false, sessionActive: true, screenSharing: false, secureEventInput: false
        ))
        #expect(!ProactivityClipboardScreenshot.canCaptureWindow(
            nil, bundleId: "com.google.Chrome", policy: docPolicy, blockedBundleIds: [],
            locked: false, sessionActive: true, screenSharing: false, secureEventInput: false
        ))
        #expect(!ProactivityClipboardScreenshot.canCaptureWindow(
            untrustedWin, bundleId: "com.google.Chrome", policy: docPolicy, blockedBundleIds: [],
            locked: false, sessionActive: true, screenSharing: false, secureEventInput: false
        ))
        #expect(!ProactivityClipboardScreenshot.canCaptureWindow(
            privWin, bundleId: "com.google.Chrome", policy: docPolicy, blockedBundleIds: [],
            locked: false, sessionActive: true, screenSharing: false, secureEventInput: false
        ))
        #expect(ProactivityClipboardScreenshot.changeCountStable(before: 7, after: 7))
        #expect(!ProactivityClipboardScreenshot.changeCountStable(before: 7, after: 8))
    }

    @Test func r1s2ChromiumWebAreaAbsentEditableDoesNotVetoUnknownPrivacyAndUnlocksDocRoles() {
        let docPolicy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: ["com.apple.mail"],
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["notion.so", "docs.google.com", "feishu.cn"],
            webAreaComposerBundleIds: ["com.apple.mail"],
            allowAllApps: true
        )
        let webArea = ProactivityAXRead<ProactivityRoleRead>.value(.init(role: "AXWebArea", subrole: nil))
        let values = ProactivityAXRead<ProactivityValueRead>.value(.init(
            value: "Q3 architecture notes",
            frame: CGRect(x: 20, y: 80, width: 900, height: 600),
            markedTextLength: 0,
            selectedText: "architecture notes",
            selectionBounds: CGRect(x: 40, y: 120, width: 200, height: 24)
        ))

        // Chromium AXWebArea where AXValue settable is unsupported/noValue (.missing) must NOT veto .unknownPrivacy.
        // Without recent keyDown (pure reading/scrolling), `value` MUST be nil while explicit `selectedText` stays.
        var chromiumReadOnly = FakeElement(roles: webArea, values: values, webAreaEditable: .missing)
        let chromiumReadOnlyRes = ProactivitySafeReadOrder.sample(
            context: ProactivitySampleContext(bundleId: "com.google.Chrome", recentKeyDown: false),
            policy: docPolicy, windowTitle: "Spec", pageOrigin: "https://www.notion.so", reader: &chromiumReadOnly
        )
        #expect(chromiumReadOnlyRes.veto == nil)
        #expect(chromiumReadOnlyRes.element?.value == nil)
        #expect(chromiumReadOnlyRes.element?.selectedText == "architecture notes")

        // With recent keyDown (active typing within 5s), `value` is emitted alongside `selectedText`.
        var chromiumWeb = FakeElement(roles: webArea, values: values, webAreaEditable: .missing)
        let chromiumRes = ProactivitySafeReadOrder.sample(
            context: ProactivitySampleContext(bundleId: "com.google.Chrome", recentKeyDown: true),
            policy: docPolicy, windowTitle: "Spec", pageOrigin: "https://www.notion.so", reader: &chromiumWeb
        )
        #expect(chromiumRes.veto == nil)
        #expect(chromiumRes.element?.value == "Q3 architecture notes")
        #expect(chromiumRes.element?.selectedText == "architecture notes")

        // Real IPC/permission errors (.denied / .failed) on Chromium AXWebArea still fail-closed to .unknownPrivacy.
        for err in [ProactivityAXRead<Bool>.denied, .failed] {
            var bad = FakeElement(roles: webArea, values: values, webAreaEditable: err)
            let badRes = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: "com.google.Chrome"),
                policy: docPolicy, windowTitle: "Spec", pageOrigin: "https://www.notion.so", reader: &bad
            )
            #expect(badRes.veto == .unknownPrivacy)
            #expect(!bad.asked.contains("webAreaValues"))
        }

        // Apple Mail non-browser AXWebArea with .missing still fails closed to .unknownPrivacy.
        var mailMissing = FakeElement(roles: webArea, values: values, webAreaEditable: .missing)
        let mailRes = ProactivitySafeReadOrder.sample(
            context: ProactivitySampleContext(bundleId: "com.apple.mail"),
            policy: docPolicy, windowTitle: "Draft", pageOrigin: nil, reader: &mailMissing
        )
        #expect(mailRes.veto == .unknownPrivacy)
        #expect(!mailMissing.asked.contains("webAreaValues"))

        // Allowlisted browser document origin unlocks non-secure, non-search document content roles.
        for role in ["AXGroup", "AXStaticText", "AXTextField", "AXCell", "AXRow", "AXTable", "AXHeading", "AXList"] {
            var r = FakeElement(roles: .value(.init(role: role, subrole: nil)), values: values)
            let res = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: "com.google.Chrome"),
                policy: docPolicy, windowTitle: "Q3 Doc",
                pageOrigin: "https://acme.feishu.cn", anchorUrl: "https://acme.feishu.cn/docx/abc123",
                reader: &r
            )
            #expect(res.veto == nil, "\(role)")
            #expect(res.element?.value == "Q3 architecture notes", "\(role)")
            #expect(res.element?.selectedText == "architecture notes", "\(role)")
        }

        // AXSecureTextField, AXSearchField, and AXComboBox stay strictly vetoed even on allowlisted doc origins.
        var secure = FakeElement(roles: .value(.init(role: "AXSecureTextField", subrole: nil)), values: values)
        #expect(ProactivitySafeReadOrder.sample(
            context: ProactivitySampleContext(bundleId: "com.google.Chrome"),
            policy: docPolicy, windowTitle: "Q3 Doc", pageOrigin: "https://www.notion.so", reader: &secure
        ).veto == .secureField)
        #expect(!secure.asked.contains("values"))

        for blockedRole in [
            ProactivityRoleRead(role: "AXTextField", subrole: "AXSearchField"),
            ProactivityRoleRead(role: "AXComboBox", subrole: nil),
        ] {
            var r = FakeElement(roles: .value(blockedRole), values: values)
            #expect(ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: "com.google.Chrome"),
                policy: docPolicy, windowTitle: "Q3 Doc", pageOrigin: "https://www.notion.so", reader: &r
            ).veto == .notAllowlisted)
            #expect(!r.asked.contains("values"))
        }
    }

    @Test func r1s2BoundedAXTableFormatsMarkdownAndEnforcesRowColByteAndSecureBounds() {
        final class TNode {
            let id: String
            let role: String?
            let subrole: String?
            let text: String?
            weak var parent: TNode?
            var children: [TNode]
            init(id: String = "", role: String?, subrole: String? = nil, text: String? = nil, children: [TNode] = []) {
                self.id = id
                self.role = role
                self.subrole = subrole
                self.text = text
                self.children = children
                for c in children { c.parent = self }
            }
        }
        func read(
            _ node: TNode,
            maxTotalNodes: Int = ProactivityTableReader.maxTotalNodes,
            isExpired: () -> Bool = { false }
        ) -> String? {
            ProactivityTableReader.readMarkdownTable(
                from: node,
                readRole: { ProactivityRoleRead(role: $0.role, subrole: $0.subrole) },
                readText: { $0.text },
                parent: { $0.parent },
                rows: { $0.children.filter { $0.role == "AXRow" } },
                children: { $0.children },
                maxTotalNodes: maxTotalNodes,
                isExpired: isExpired
            )
        }

        // P0-2 Recording test: two-phase read makes ZERO readText and ZERO children calls on blocked/unknown subtrees!
        let focusText = TNode(id: "ok-text", role: "AXStaticText", text: "A|B")
        let focusCell = TNode(id: "ok-cell", role: "AXCell", children: [focusText])
        let blockedSecure = TNode(id: "sec", role: "AXSecureTextField", text: "hunter2", children: [TNode(id: "sec-child", role: "AXStaticText", text: "hidden1")])
        let blockedSearch = TNode(id: "search", role: "AXSearchField", text: "query", children: [TNode(id: "search-child", role: "AXStaticText", text: "hidden2")])
        let blockedCombo = TNode(id: "combo", role: "AXComboBox", text: "combo", children: [TNode(id: "combo-child", role: "AXStaticText", text: "hidden3")])
        let blockedPwSub = TNode(id: "pw-sub", role: "AXTextField", subrole: "AXPasswordField", text: "secret4")
        let blockedUnknown = TNode(id: "unknown", role: "AXWebPlugin", text: "plugin", children: [TNode(id: "unknown-child", role: "AXStaticText", text: "hidden5")])
        let mixedCell = TNode(id: "mixed-cell", role: "AXCell", children: [
            blockedSecure, blockedSearch, blockedCombo, blockedPwSub, blockedUnknown,
            TNode(id: "pub", role: "AXStaticText", text: "public"),
        ])
        let table = TNode(id: "tbl", role: "AXTable", children: [
            TNode(id: "r0", role: "AXRow", children: [
                TNode(id: "h0", role: "AXCell", text: "Name"),
                TNode(id: "h1", role: "AXCell", text: "Value"),
            ]),
            TNode(id: "r1", role: "AXRow", children: [focusCell, mixedCell]),
        ])
        var textReadIds: [String] = []
        var childrenReadIds: [String] = []
        let md = ProactivityTableReader.readMarkdownTable(
            from: focusCell,
            readRole: { ProactivityRoleRead(role: $0.role, subrole: $0.subrole) },
            readText: { node in
                textReadIds.append(node.id)
                return node.text
            },
            parent: { $0.parent },
            rows: { $0.children.filter { $0.role == "AXRow" } },
            children: { node in
                childrenReadIds.append(node.id)
                return node.children
            }
        )
        #expect(md == "| Name | Value |\n| --- | --- |\n| A\\|B | public |")
        let forbiddenIds: Set<String> = [
            "sec", "sec-child", "search", "search-child", "combo", "combo-child", "pw-sub", "unknown", "unknown-child",
        ]
        #expect(Set(textReadIds).isDisjoint(with: forbiddenIds))
        #expect(Set(childrenReadIds).isDisjoint(with: forbiddenIds))

        // Focusing AXStaticText inside AXCell triggers hasTableAncestor(maxDepth: 2) and extracts the full table.
        #expect(ProactivityTableReader.hasTableAncestor(
            from: focusText, maxDepth: 2, role: { $0.role }, parent: { $0.parent }
        ))
        #expect(read(focusText) == "| Name | Value |\n| --- | --- |\n| A\\|B | public |")
        let standaloneText = TNode(role: "AXStaticText", text: "not in a table")
        #expect(!ProactivityTableReader.hasTableAncestor(
            from: standaloneText, maxDepth: 2, role: { $0.role }, parent: { $0.parent }
        ))

        // P1-3 Recording test: expired clock triggers ZERO subsequent AX calls in both hasTableAncestor and readMarkdownTable.
        var postExpiryCalls = 0
        #expect(!ProactivityTableReader.hasTableAncestor(
            from: focusText, maxDepth: 2,
            role: { _ in postExpiryCalls += 1; return "AXStaticText" },
            parent: { _ in postExpiryCalls += 1; return nil },
            isExpired: { true }
        ))
        #expect(ProactivityTableReader.readMarkdownTable(
            from: focusCell,
            readRole: { _ in postExpiryCalls += 1; return ProactivityRoleRead(role: "AXCell", subrole: nil) },
            readText: { _ in postExpiryCalls += 1; return "x" },
            parent: { _ in postExpiryCalls += 1; return nil },
            rows: { _ in postExpiryCalls += 1; return [] },
            children: { _ in postExpiryCalls += 1; return [] },
            isExpired: { true }
        ) == nil)
        #expect(postExpiryCalls == 0)
        _ = table

        // P1-2: Fail-closed IME markedRange decoding.
        #expect(ProactivitySafeReadOrder.decodeMarkedRange(present: false, decodedLength: nil) == .none)
        #expect(ProactivitySafeReadOrder.decodeMarkedRange(present: true, decodedLength: 0) == .length(0))
        #expect(ProactivitySafeReadOrder.decodeMarkedRange(present: true, decodedLength: 3) == .length(3))
        #expect(ProactivitySafeReadOrder.decodeMarkedRange(present: true, decodedLength: nil) == .unknown)
        #expect(ProactivitySafeReadOrder.decodeMarkedRange(present: true, decodedLength: -1) == .unknown)

        // Enforce 12 rows x 8 cols cap (use generous maxTotalNodes to isolate row/col caps).
        let manyRows = (0..<20).map { r in
            TNode(role: "AXRow", children: (0..<12).map { c in
                TNode(role: "AXCell", text: "r\(r)c\(c)")
            })
        }
        let bigTable = TNode(role: "AXTable", children: manyRows)
        let capped = read(bigTable, maxTotalNodes: 512) ?? ""
        let lines = capped.split(separator: "\n")
        // 1 header + 1 separator + 11 data rows = 13 lines (12 table rows total).
        #expect(lines.count == 13)
        #expect(capped.contains("r0c7"))
        #expect(!capped.contains("r0c8"))
        #expect(capped.contains("r11c0"))
        #expect(!capped.contains("r12c0"))

        // Enforce global maxTotalNodes hard cap so single-threaded work queue is never blocked.
        var roleReads = 0
        let hardCapped = ProactivityTableReader.readMarkdownTable(
            from: bigTable,
            readRole: { n in
                roleReads += 1
                return ProactivityRoleRead(role: n.role, subrole: n.subrole)
            },
            readText: { $0.text },
            parent: { $0.parent },
            rows: { $0.children.filter { $0.role == "AXRow" } },
            children: { $0.children },
            maxTotalNodes: 20
        )
        #expect(roleReads <= 20)
        #expect(hardCapped != nil)

        // Enforce 2,000 UTF-8 byte cap with multi-byte CJK characters.
        let heavyRows = (0..<12).map { r in
            TNode(role: "AXRow", children: (0..<8).map { _ in
                TNode(role: "AXCell", text: String(repeating: "测", count: 30) + "\(r)")
            })
        }
        let heavyTable = TNode(role: "AXTable", children: heavyRows)
        let bounded = read(heavyTable, maxTotalNodes: 512) ?? ""
        #expect(!bounded.isEmpty)
        #expect(bounded.utf8.count <= ProactivityTableReader.maxUTF8Bytes)
    }

    @Test func r1s3TitleChangedNotificationInvalidatesWindowCacheAgainstCrossTabTOCTOU() {
        // AXTitleChanged must invalidate windowCache immediately even inside the 1s TTL window.
        #expect(ProactivityWindowCachePolicy.shouldInvalidate(forNotification: "AXTitleChanged"))
        #expect(ProactivityWindowCachePolicy.shouldInvalidate(forNotification: "AXFocusedWindowChanged"))
        #expect(ProactivityWindowCachePolicy.shouldInvalidate(forNotification: "AXMainWindowChanged"))
        #expect(!ProactivityWindowCachePolicy.shouldInvalidate(forNotification: "AXValueChanged"))

        // P0-1: Browsers NEVER reuse windowCache (whether resolved, unresolved, or private);
        // native non-browser apps still cache complete windows.
        let frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let coldBrowser = ProactivityWindowInfo(
            windowId: 10, title: "Notion", frame: frame, documentPath: nil, pageOrigin: nil, fullscreen: false
        )
        #expect(!ProactivityWindowCachePolicy.shouldCache(coldBrowser, isBrowser: true))
        #expect(ProactivityWindowCachePolicy.shouldCache(coldBrowser, isBrowser: false))

        let resolvedBrowser = ProactivityWindowInfo(
            windowId: 10, title: "Notion", frame: frame, documentPath: nil,
            pageOrigin: "https://www.notion.so", fullscreen: false
        )
        #expect(!ProactivityWindowCachePolicy.shouldCache(resolvedBrowser, isBrowser: true))

        let privateBrowser = ProactivityWindowInfo(
            windowId: 11, title: "New Tab", frame: frame, documentPath: nil,
            pageOrigin: nil, fullscreen: false, isPrivateWindow: true
        )
        #expect(!ProactivityWindowCachePolicy.shouldCache(privateBrowser, isBrowser: true))
    }

    @Test func r1s4FullscreenBrowserUnlockedOnlyForAllowlistedDocumentOrigins() {
        let policy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: ["com.tinyspeck.slackmacgap"],
            browserBundleIds: ["com.google.Chrome", "company.thebrowser.Browser"],
            allowedBrowserOriginHosts: ["notion.so", "docs.google.com", "drive.google.com", "feishu.cn"],
            allowAllApps: true
        )
        let fullChrome = ProactivitySampleContext(bundleId: "com.google.Chrome", windowFullscreen: true)

        // Allowlisted document editing routes pass fullscreen (including Slides /edit, Docs, Sheets, Notion, Feishu docx).
        for (origin, anchor) in [
            ("https://www.notion.so", "https://www.notion.so/page-1"),
            ("https://docs.google.com", "https://docs.google.com/document/d/1/edit"),
            ("https://docs.google.com", "https://docs.google.com/spreadsheets/d/1/edit"),
            ("https://docs.google.com", "https://docs.google.com/presentation/d/1/edit"),
            ("https://acme.feishu.cn", "https://acme.feishu.cn/docx/abc123"),
        ] {
            #expect(policy.allowsFullscreen("com.google.Chrome", pageOrigin: origin, anchorUrl: anchor), "\(origin) \(anchor)")
            var reader = FakeElement()
            let res = ProactivitySafeReadOrder.sample(
                context: fullChrome, policy: policy, windowTitle: "Doc",
                pageOrigin: origin, anchorUrl: anchor, reader: &reader
            )
            #expect(res.veto == nil, "\(origin) \(anchor)")
            #expect(res.element?.value == "send the PDF", "\(origin) \(anchor)")
        }

        // P1-1 + R1-B alignment: Google Slides /present, /preview, /pub & /embed, Drive media previews,
        // Feishu /minutes/ playback & IM, mismatched anchor host, video sites, and missing origin stay strictly vetoed.
        for (origin, anchor) in [
            ("https://docs.google.com", "https://docs.google.com/presentation/d/1/present" as String?),
            ("https://docs.google.com", "https://docs.google.com/presentation/d/1/preview"),
            ("https://docs.google.com", "https://docs.google.com/presentation/d/1/pub"),
            ("https://docs.google.com", "https://docs.google.com/presentation/d/1/embed"),
            ("https://docs.google.com", nil),
            ("https://drive.google.com", "https://drive.google.com/file/d/1/view"),
            ("https://www.youtube.com", nil),
            ("https://www.netflix.com", nil),
            ("https://example.com", nil),
            ("https://acme.feishu.cn", "https://acme.feishu.cn/messenger/chat/oc_1"),
            ("https://acme.feishu.cn", "https://acme.feishu.cn/minutes/obcn123"),
            ("https://acme.feishu.cn", "https://other.feishu.cn/docx/abc123"),
            ("https://www.notion.so", "https://evil.example.com/page-1"),
            (nil, nil),
        ] {
            #expect(!policy.allowsFullscreen("com.google.Chrome", pageOrigin: origin, anchorUrl: anchor), "\(String(describing: origin)) \(String(describing: anchor))")
            var reader = FakeElement()
            let res = ProactivitySafeReadOrder.sample(
                context: fullChrome, policy: policy, windowTitle: "Video",
                pageOrigin: origin, anchorUrl: anchor, reader: &reader
            )
            #expect(res.veto == .fullscreen, "\(String(describing: origin)) \(String(describing: anchor))")
            #expect(reader.asked.isEmpty)
        }

        // Non-fullscreen Feishu /minutes/ remains allowed by isAllowedBrowserOrigin, only excluded in fullscreen.
        #expect(policy.isAllowedBrowserOrigin("https://acme.feishu.cn", anchorUrl: "https://acme.feishu.cn/minutes/obcn123"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://acme.feishu.cn", anchorUrl: "https://acme.feishu.cn/minutes/obcn123"))

        // Fullscreen incognito on an allowlisted host still vetoes with .unknownPrivacy.
        var fullPriv = fullChrome
        fullPriv.isPrivateWindow = true
        var privReader = FakeElement()
        #expect(ProactivitySafeReadOrder.sample(
            context: fullPriv, policy: policy, windowTitle: "Doc",
            pageOrigin: "https://www.notion.so", reader: &privReader
        ).veto == .unknownPrivacy)
        #expect(privReader.asked.isEmpty)
    }

    @Test func r1AlignmentCleanedSelectedTextPreservesNewlineTabAndWireStaysSingleLine() throws {
        // Preserves \t and \n, normalizes \r\n and standalone \r to \n, strips other C0/DEL control chars.
        #expect(
            ProactivitySafeReadOrder.cleanedSelectedText("  Col1\tCol2\r\nRow1\rRow2\u{0000}\u{0007}\u{007F}\nRow3  ")
                == "Col1\tCol2\nRow1\nRow2\nRow3"
        )
        #expect(ProactivitySafeReadOrder.cleanedSelectedText("\r\n\t \u{0000}") == nil)

        // Wire JSON encoding must serialize to a single NDJSON line with no bare 0x0A / 0x0D bytes inside the payload.
        let focus = ProactivityFocus(
            seq: 1,
            app: ProactivityAppInfo(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 42),
            window: ProactivityWindowInfo(
                windowId: 7, title: "Spec", frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                documentPath: nil, pageOrigin: "https://www.notion.so", fullscreen: false
            ),
            element: ProactivityElementSample(
                role: "AXWebArea", subrole: nil, editable: true, value: "line1\nline2",
                selectedText: "Col1\tCol2\r\nRow1\nRow2"
            ),
            cjkInputSource: false,
            veto: nil
        )
        let encoded = ProactivitySensorWire.encode(.focus(focus))
        // Wire JSON payload must be a single line with zero bare LF/CR bytes (escaped as \n in JSON strings).
        #expect(!encoded.isEmpty)
        #expect(!encoded.contains(0x0A))
        #expect(!encoded.contains(0x0D))
        let rawObj = try JSONSerialization.jsonObject(with: encoded)
        let json = try #require(rawObj as? [String: Any])
        let elem = try #require(json["element"] as? [String: Any])
        #expect(elem["selectedText"] as? String == "Col1\tCol2\nRow1\nRow2")
    }

    @Test func r1BookmarkBarAndExtensionsDoNotDeadlockPrivateChromeScan() {
        // Realistic Chrome window: toolbar with 25 bookmarks + 20 extensions (45 buttons, <= 64 maxChildren, <= 128 maxVisited)
        // plus an AXScrollArea/AXList/AXOutline sidebar containing hundreds of items (skipped roles).
        struct ChromeNode {
            let role: String
            let label: String
            let children: [ChromeNode]
        }
        let bookmarkButtons = (0..<25).map { ChromeNode(role: "AXButton", label: "Bookmark \($0)", children: []) }
        let extensionButtons = (0..<20).map { ChromeNode(role: "AXButton", label: "Extension \($0)", children: []) }
        let hugeListItems = (0..<200).map { ChromeNode(role: "AXStaticText", label: "Item \($0)", children: []) }
        let root = ChromeNode(role: "AXWindow", label: "Q3 Spec - Google Chrome", children: [
            ChromeNode(role: "AXToolbar", label: "Toolbar", children: bookmarkButtons + extensionButtons),
            ChromeNode(role: "AXScrollArea", label: "Sidebar", children: hugeListItems),
            ChromeNode(role: "AXList", label: "Bookmarks List", children: hugeListItems),
            ChromeNode(role: "AXOutline", label: "Tree", children: hugeListItems),
        ])
        let result = ProactivityBrowserPrivacy.detectPrivateChrome(
            root: root,
            inspect: { ProactivityBrowserChromeNode(role: $0.role, labels: [$0.label]) },
            children: { $0.children }
        )
        #expect(result == .normal)
    }

    @Test func r1ArchitectureExclusionEvidenceAndTwoWayIsolation() {
        let policy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: [],
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["docs.google.com", "notion.so"],
            blockedWindowPatterns: ["bank.example.com"],
            allowAllApps: true
        )
        let ctx = ProactivitySampleContext(bundleId: "com.google.Chrome")

        // Forward (deny-only preservation): window AXDocument is bank.example.com (excluded),
        // focused AXWebArea URL is unreadable -> pageOrigin == nil, exclusionOrigins == ["https://bank.example.com"].
        // Even with allowAllApps == true, ALL gates MUST deny!
        let bankExclusion = ["https://bank.example.com"]
        #expect(policy.excludes(windowTitle: "Dashboard", pageOrigin: nil, extraExclusionOrigins: bankExclusion))
        #expect(policy.preElementVeto(
            bundleId: "com.google.Chrome", windowTitle: "Dashboard", pageOrigin: nil,
            extraExclusionOrigins: bankExclusion
        ) == .blockedWindow)
        #expect(!ProactivityAXActivationPolicy.shouldActivate(
            context: ctx, policy: policy, bundleId: "com.google.Chrome",
            windowTitle: "Dashboard", pageOrigin: nil, extraExclusionOrigins: bankExclusion
        ))
        var bankReader = FakeElement(roles: .value(.init(role: "AXTextArea", subrole: nil)))
        let bankSample = ProactivitySafeReadOrder.sample(
            context: ctx, policy: policy, windowTitle: "Dashboard", pageOrigin: nil,
            extraExclusionOrigins: bankExclusion, reader: &bankReader
        )
        #expect(bankSample.veto == .blockedWindow)
        #expect(bankReader.asked.isEmpty)
        let bankWin = ProactivityWindowInfo(
            windowId: 1, title: "Dashboard", frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            documentPath: nil, pageOrigin: nil, fullscreen: false, metadataTrusted: true,
            isPrivateWindow: false, exclusionOrigins: bankExclusion
        )
        #expect(!ProactivityClipboardScreenshot.canCaptureWindow(
            bankWin, bundleId: "com.google.Chrome", policy: policy, blockedBundleIds: [],
            locked: false, sessionActive: true, screenSharing: false, secureEventInput: false
        ))

        // Reverse (deny evidence NEVER authorizes reads): window AXDocument is docs.google.com,
        // focused AXWebArea URL is unreadable -> pageOrigin == nil, exclusionOrigins == ["https://docs.google.com"].
        // Must NOT unlock document roles, selection, or fullscreen!
        let docsExclusion = ["https://docs.google.com"]
        #expect(!policy.allowsSelectionRead(bundleId: "com.google.Chrome", pageOrigin: nil, anchorUrl: nil))
        #expect(!policy.allowsFullscreen("com.google.Chrome", pageOrigin: nil, anchorUrl: nil))
        var docRoleReader = FakeElement(
            roles: .value(.init(role: "AXStaticText", subrole: nil)),
            values: .value(.init(
                value: "secret", frame: nil, markedTextLength: 0, selectedText: "secret selection"
            ))
        )
        let docRoleSample = ProactivitySafeReadOrder.sample(
            context: ctx, policy: policy, windowTitle: "Q3 Doc", pageOrigin: nil,
            extraExclusionOrigins: docsExclusion, reader: &docRoleReader
        )
        #expect(docRoleSample.veto == .notAllowlisted)
        #expect(!docRoleReader.asked.contains("values"))
    }

    @Test func r1ArchitectureUnifiedSensitiveControlsZeroReadsInFocusAndTable() {
        let policy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: [],
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["docs.google.com"],
            allowAllApps: true
        )
        let ctx = ProactivitySampleContext(bundleId: "com.google.Chrome")
        let sensitiveControls: [(role: String, subrole: String?, expectedDirectVeto: ProactivitySensorVeto)] = [
            ("AXSecureTextField", nil, .secureField),
            ("AXTextField", "AXPasswordField", .secureField),
            ("AXTextField", "AXSecureTextField", .secureField),
            ("AXSearchField", nil, .notAllowlisted),
            ("AXTextField", "AXSearchField", .notAllowlisted),
            ("AXComboBox", nil, .notAllowlisted),
        ]

        // 1) Direct-focus path on an allowlisted document page: ZERO value/selection reads for every sensitive control.
        for item in sensitiveControls {
            var reader = FakeElement(
                roles: .value(.init(role: item.role, subrole: item.subrole)),
                values: .value(.init(
                    value: "top-secret-password", frame: nil, markedTextLength: 0, selectedText: "top-secret"
                ))
            )
            let res = ProactivitySafeReadOrder.sample(
                context: ctx, policy: policy, windowTitle: "Spec",
                pageOrigin: "https://docs.google.com",
                anchorUrl: "https://docs.google.com/document/d/1/edit",
                reader: &reader
            )
            #expect(res.veto == item.expectedDirectVeto, "\(item.role) \(String(describing: item.subrole))")
            #expect(!reader.asked.contains("values") && !reader.asked.contains("webAreaValues"))
            #expect(res.element?.value == nil)
            #expect(res.element?.selectedText == nil)
        }

        // 2) Table traversal path: ZERO readText calls for every sensitive control and its children.
        final class TNode {
            let id: String
            let role: String
            let subrole: String?
            let text: String?
            weak var parent: TNode?
            var children: [TNode]
            init(id: String, role: String, subrole: String? = nil, text: String? = nil, children: [TNode] = []) {
                self.id = id
                self.role = role
                self.subrole = subrole
                self.text = text
                self.children = children
                for c in children { c.parent = self }
            }
        }
        let safeCell = TNode(id: "safeCell", role: "AXCell", children: [
            TNode(id: "safeText", role: "AXStaticText", text: "Public"),
        ])
        let sensitiveNodes: [TNode] = sensitiveControls.enumerated().map { idx, item in
            let child = TNode(id: "secretChild-\(idx)", role: "AXStaticText", text: "NEVER-READ-\(idx)")
            return TNode(id: "sens-\(idx)", role: item.role, subrole: item.subrole, text: "SECRET-\(idx)", children: [child])
        }
        let sensCells = sensitiveNodes.enumerated().map { idx, node in
            TNode(id: "sensCell-\(idx)", role: "AXCell", children: [node])
        }
        let row = TNode(id: "row0", role: "AXRow", children: [safeCell] + sensCells)
        let table = TNode(id: "table", role: "AXTable", children: [row])

        var textReadIds: [String] = []
        var childrenReadIds: [String] = []
        let md = ProactivityTableReader.readMarkdownTable(
            from: safeCell,
            readRole: { ProactivityRoleRead(role: $0.role, subrole: $0.subrole) },
            readText: { node in
                textReadIds.append(node.id)
                return node.text
            },
            parent: { $0.parent },
            rows: { $0 === table ? [row] : [] },
            children: { node in
                childrenReadIds.append(node.id)
                return node.children
            }
        )
        #expect(md != nil)
        #expect(md?.contains("Public") == true)
        #expect(md?.contains("SECRET") == false)
        #expect(md?.contains("NEVER-READ") == false)
        for idx in sensitiveControls.indices {
            #expect(!textReadIds.contains("sens-\(idx)"))
            #expect(!textReadIds.contains("secretChild-\(idx)"))
            #expect(!childrenReadIds.contains("sens-\(idx)"))
        }
    }

    @Test func r1BatchDecodeHandlesCFNullAXErrorAndCorruptedMarkedRange() throws {
        // 1) Real kCFNull -> (.absent, nil) -> decodeMarkedRange(present: false) -> .none (never blocks input!).
        let nullDecoded = ProactivityAXBatch.decodeBatchValue(kCFNull as Any)
        #expect(nullDecoded.status == .absent)
        #expect(nullDecoded.value == nil)
        #expect(ProactivitySafeReadOrder.decodeMarkedRange(present: nullDecoded.value != nil, decodedLength: nil) == .none)

        // 2) Real AXValue(.axError, kAXErrorAttributeUnsupported) -> (.absent, nil).
        var unsupported = AXError.attributeUnsupported
        let unsupportedVal = try #require(AXValueCreate(.axError, &unsupported))
        let unsupportedDecoded = ProactivityAXBatch.decodeBatchValue(unsupportedVal)
        #expect(unsupportedDecoded.status == .absent)
        #expect(unsupportedDecoded.value == nil)

        // 3) Real AXValue(.axError, kAXErrorFailure) -> (.error, nil) -> trustworthy == false.
        var failure = AXError.failure
        let failureVal = try #require(AXValueCreate(.axError, &failure))
        let failureDecoded = ProactivityAXBatch.decodeBatchValue(failureVal)
        #expect(failureDecoded.status == .error)
        #expect(failureDecoded.value == nil)
        #expect(!ProactivityAXBatch.trustworthy([.value, failureDecoded.status]))

        // 4) Non-null corrupted AXMarkedTextRange (e.g. CGPoint AXValue instead of CFRange) -> (.value, non-nil)
        //    -> decodeMarkedRange(present: true, decodedLength: nil) -> .unknown (strict fail-closed).
        var pt = CGPoint(x: 1, y: 2)
        let bogusRange = try #require(AXValueCreate(.cgPoint, &pt))
        let bogusDecoded = ProactivityAXBatch.decodeBatchValue(bogusRange)
        #expect(bogusDecoded.status == .value)
        #expect(bogusDecoded.value != nil)
        #expect(ProactivitySafeReadOrder.decodeMarkedRange(present: bogusDecoded.value != nil, decodedLength: nil) == .unknown)
    }

    @Test func r1ExplicitFullscreenBrowserAllowlistRejectsSubNotionAndOtherHosts() {
        let policy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: [],
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["notion.so", "docs.google.com", "drive.google.com", "feishu.cn", "linear.app"],
            allowAllApps: true
        )
        // Explicit positive cases
        #expect(policy.isAllowedFullscreenBrowserOrigin("https://notion.so", anchorUrl: "https://notion.so/page"))
        #expect(policy.isAllowedFullscreenBrowserOrigin("https://www.notion.so", anchorUrl: "https://www.notion.so/page"))
        #expect(policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/document/d/1/edit"))
        #expect(policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/spreadsheets/d/1/edit"))
        #expect(policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/presentation/d/1/edit"))
        #expect(policy.isAllowedFullscreenBrowserOrigin("https://acme.feishu.cn", anchorUrl: "https://acme.feishu.cn/docx/123"))

        // Explicit negative cases (NO default `return true` fallback!)
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://sub.notion.so", anchorUrl: "https://sub.notion.so/page"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://linear.app", anchorUrl: "https://linear.app/team/issue/1"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://drive.google.com", anchorUrl: "https://drive.google.com/file/d/1/view"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/presentation/d/1/present"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/presentation/d/1/htmlpresent"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/presentation/d/1/preview"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/presentation/d/1/pub"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/presentation/d/1/embed"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/document/d/e/2PACX/pub"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/document/d/1/preview"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/spreadsheets/d/1/htmlview"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: "https://docs.google.com/spreadsheets/d/1/pubhtml"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://acme.feishu.cn", anchorUrl: "https://acme.feishu.cn/minutes/123"))
        #expect(!policy.isAllowedFullscreenBrowserOrigin("https://www.notion.so", anchorUrl: "https://notion.so/page"))
    }

    @Test func r1DetectPrivateChromeMidExecutionTimeoutAndMissingRoleReturnIndeterminate() {
        struct SimpleNode {
            let role: String?
            let children: [SimpleNode]
        }
        let child = SimpleNode(role: "AXButton", children: [])
        let root = SimpleNode(role: "AXWindow", children: [child])

        // 1) Timeout triggered inside `inspect` callback -> .indeterminate
        var expired = false
        let resAfterInspect = ProactivityBrowserPrivacy.detectPrivateChrome(
            root: root,
            inspect: { node in
                expired = true
                return ProactivityBrowserChromeNode(role: node.role, labels: [])
            },
            children: { $0.children },
            isExpired: { expired }
        )
        #expect(resAfterInspect == .indeterminate)

        // 2) Timeout triggered inside `children` callback -> .indeterminate
        expired = false
        let resAfterChildren = ProactivityBrowserPrivacy.detectPrivateChrome(
            root: root,
            inspect: { ProactivityBrowserChromeNode(role: $0.role, labels: []) },
            children: { node in
                expired = true
                return node.children
            },
            isExpired: { expired }
        )
        #expect(resAfterChildren == .indeterminate)

        // 3) Missing (nil) or empty role -> .indeterminate
        let nilRoleRoot = SimpleNode(role: "AXWindow", children: [SimpleNode(role: nil, children: [])])
        #expect(ProactivityBrowserPrivacy.detectPrivateChrome(
            root: nilRoleRoot,
            inspect: { ProactivityBrowserChromeNode(role: $0.role, labels: []) },
            children: { $0.children }
        ) == .indeterminate)

        let emptyRoleRoot = SimpleNode(role: "AXWindow", children: [SimpleNode(role: "", children: [])])
        #expect(ProactivityBrowserPrivacy.detectPrivateChrome(
            root: emptyRoleRoot,
            inspect: { ProactivityBrowserChromeNode(role: $0.role, labels: []) },
            children: { $0.children }
        ) == .indeterminate)
    }

    @Test func r1s5AllowAllAppsBlocksSelectionAndNonTextAreaOnNonAllowlistedBrowserOrigins() {
        let policy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: [],
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["docs.google.com", "feishu.cn"],
            blockedWindowPatterns: [],
            allowAllApps: true
        )
        let chrome = ProactivitySampleContext(bundleId: "com.google.Chrome")
        let selRect = CGRect(x: 10, y: 20, width: 120, height: 18)
        let withSel = ProactivityAXRead<ProactivityValueRead>.value(.init(
            value: "attach quarterly report",
            frame: CGRect(x: 0, y: 0, width: 400, height: 80),
            markedTextLength: 0,
            selectedText: "account balance $99,999",
            selectionBounds: selRect
        ))

        // Non-allowlisted browser origin (bank.example.com, Feishu IM):
        // AXTextArea keeps text for Lane F file matching, but selectedText & selectionBounds MUST be nil.
        for (origin, anchor) in [
            ("https://bank.example.com", nil as String?),
            ("https://acme.feishu.cn", "https://acme.feishu.cn/messenger/chat/oc_1"),
        ] {
            #expect(!policy.allowsSelectionRead(bundleId: "com.google.Chrome", pageOrigin: origin, anchorUrl: anchor))
            var area = FakeElement(roles: .value(.init(role: "AXTextArea", subrole: nil)), values: withSel)
            let areaRes = ProactivitySafeReadOrder.sample(
                context: chrome, policy: policy, windowTitle: "Account",
                pageOrigin: origin, anchorUrl: anchor, reader: &area
            )
            #expect(areaRes.veto == nil, "\(origin)")
            #expect(areaRes.element?.value == "attach quarterly report", "\(origin)")
            #expect(areaRes.element?.selectedText == nil, "\(origin)")
            #expect(areaRes.element?.selectionBounds == nil, "\(origin)")

            // Non-AXTextArea roles are strictly vetoed on non-allowlisted browser origins.
            for role in ["AXStaticText", "AXGroup", "AXWebArea", "AXTextField", "AXTable", "AXCell"] {
                var r = FakeElement(roles: .value(.init(role: role, subrole: nil)), values: withSel)
                let res = ProactivitySafeReadOrder.sample(
                    context: chrome, policy: policy, windowTitle: "Account",
                    pageOrigin: origin, anchorUrl: anchor, reader: &r
                )
                #expect(res.veto == .notAllowlisted, "\(origin) \(role)")
                #expect(!r.asked.contains("values") && !r.asked.contains("webAreaValues"), "\(origin) \(role)")
            }
        }

        // Allowlisted document origin retains selection read.
        #expect(policy.allowsSelectionRead(bundleId: "com.google.Chrome", pageOrigin: "https://docs.google.com"))
        var docArea = FakeElement(roles: .value(.init(role: "AXTextArea", subrole: nil)), values: withSel)
        let docRes = ProactivitySafeReadOrder.sample(
            context: chrome, policy: policy, windowTitle: "Doc",
            pageOrigin: "https://docs.google.com", reader: &docArea
        )
        #expect(docRes.veto == nil)
        #expect(docRes.element?.selectedText == "account balance $99,999")
        #expect(docRes.element?.selectionBounds == selRect)
    }

    @Test func r2s1LargeTextAreaSkipsFullAXValueHardErrorsFailClosedAndTablePhase2StaysBounded() {
        // 1) Large AXTextArea (5_000_000 chars): ZERO full AXValue reads, bounded range text returned.
        var fullValueCalls = 0
        var rangeCalls: [CFRange] = []
        var lastWin = ProactivityBoundedText.LastRangeWindow()
        let largeRead = ProactivityBoundedText.readValue(
            characterCount: { .value(5_000_000) },
            selectedRangeLocation: { .value(3_000_000) },
            readFullValue: {
                fullValueCalls += 1
                return .value("SHOULD NEVER BE READ")
            },
            readRange: { range in
                rangeCalls.append(range)
                return .value(String(repeating: "x", count: range.length))
            },
            lastWindow: &lastWin,
            elementKey: AnyHashable("term-1")
        )
        #expect(fullValueCalls == 0)
        #expect(rangeCalls.count == 1)
        #expect(rangeCalls[0].location == 2_999_400)
        #expect(rangeCalls[0].length == 600)
        if case let .value(text) = largeRead {
            #expect(text?.count == 600)
        } else {
            Issue.record("Expected bounded .value result for large text area")
        }

        // 2) Hard errors (.timedOut / .denied / .failed) on characterCount, selectedRangeLocation, or readRange
        //    MUST NEVER fall back to readFullValue and MUST propagate the hard error (never downgrade to .value(nil)
        //    and never leak selectedText).
        for hardErr in [ProactivityAXRead<Int>.timedOut, .denied, .failed] {
            var fullCalls = 0
            var w = ProactivityBoundedText.LastRangeWindow()
            let countErr = ProactivityBoundedText.readValue(
                characterCount: { hardErr },
                selectedRangeLocation: { .value(100) },
                readFullValue: { fullCalls += 1; return .value("LEAK") },
                readRange: { _ in .value("LEAK") },
                lastWindow: &w
            )
            #expect(fullCalls == 0)
            switch (hardErr, countErr) {
            case (.timedOut, .timedOut), (.denied, .denied), (.failed, .failed): break
            default: Issue.record("Expected hard error propagation from characterCount")
            }

            let caretErr = ProactivityBoundedText.readValue(
                characterCount: { .value(5_000) },
                selectedRangeLocation: { hardErr },
                readFullValue: { fullCalls += 1; return .value("LEAK") },
                readRange: { _ in .value("LEAK") },
                lastWindow: &w
            )
            #expect(fullCalls == 0)
            switch (hardErr, caretErr) {
            case (.timedOut, .timedOut), (.denied, .denied), (.failed, .failed): break
            default: Issue.record("Expected hard error propagation from selectedRangeLocation")
            }
        }
        for rangeErr in [ProactivityAXRead<String?>.timedOut, .denied, .failed] {
            var fullCalls = 0
            var w = ProactivityBoundedText.LastRangeWindow()
            let res = ProactivityBoundedText.readValue(
                characterCount: { .value(5_000) },
                selectedRangeLocation: { .value(3_000) },
                readFullValue: { fullCalls += 1; return .value("LEAK") },
                readRange: { _ in rangeErr },
                lastWindow: &w
            )
            #expect(fullCalls == 0)
            switch (rangeErr, res) {
            case (.timedOut, .timedOut), (.denied, .denied), (.failed, .failed): break
            default: Issue.record("Expected hard error propagation from readRange")
            }
        }

        // End-to-end sample check: when readValues returns .timedOut / .failed, sample vetoes and drops selectedText.
        let docPolicy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: ["com.tinyspeck.slackmacgap"],
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["docs.google.com"],
            allowAllApps: true
        )
        for (err, expectedVeto) in [
            (ProactivityAXRead<ProactivityValueRead>.timedOut, ProactivitySensorVeto.axTimeout),
            (.failed, .unknownPrivacy),
            (.denied, .unknownPrivacy),
        ] {
            var failingReader = FakeElement(
                roles: .value(.init(role: "AXTextArea", subrole: nil, editable: true)),
                values: err
            )
            let res = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: "com.google.Chrome"),
                policy: docPolicy, windowTitle: "Doc",
                pageOrigin: "https://docs.google.com", anchorUrl: "https://docs.google.com/document/d/1/edit",
                reader: &failingReader
            )
            #expect(res.veto == expectedVeto)
            #expect(res.element?.value == nil)
            #expect(res.element?.selectedText == nil)
        }

        // 3) Table Phase 2 bounded text read via production `ProactivityBoundedText.readTableCellText`:
        //    BOTH AXCell (5,000 chars) AND child AXTextArea (5,000 chars) make ZERO full AXValue reads!
        final class LargeTableNode {
            let role: String
            let subrole: String?
            let charCount: Int
            let text: String
            let title: String?
            weak var parent: LargeTableNode?
            var children: [LargeTableNode]
            init(
                role: String, subrole: String? = nil, text: String = "", charCount: Int? = nil,
                title: String? = nil, children: [LargeTableNode] = []
            ) {
                self.role = role
                self.subrole = subrole
                self.text = text
                self.charCount = charCount ?? text.count
                self.title = title
                self.children = children
                for c in children { c.parent = self }
            }
        }
        let bigCellText = String(repeating: "c", count: 5_000)
        let bigChildText = String(repeating: "a", count: 5_000)
        let bigChildArea = LargeTableNode(role: "AXTextArea", text: bigChildText, charCount: 5_000)
        let bigCell = LargeTableNode(role: "AXCell", text: bigCellText, charCount: 5_000, children: [bigChildArea])
        let row = LargeTableNode(role: "AXRow", children: [bigCell])
        let table = LargeTableNode(role: "AXTable", children: [row])
        var tableFullValueCalls = 0
        var tableRangeCalls = 0
        withExtendedLifetime(table) {
            let md = ProactivityTableReader.readMarkdownTable(
                from: bigCell,
                readRole: { ProactivityRoleRead(role: $0.role, subrole: $0.subrole) },
                readText: { node in
                    ProactivityBoundedText.readTableCellText(
                        characterCount: { .value(node.charCount) },
                        selectedRangeLocation: { .missing },
                        readFullValue: {
                            tableFullValueCalls += 1
                            return .value(node.text)
                        },
                        readRange: { range in
                            tableRangeCalls += 1
                            return .value(String(node.text.prefix(range.length)))
                        },
                        readTitle: { node.title }
                    )
                },
                parent: { $0.parent },
                rows: { $0 === table ? [row] : [] },
                children: { $0.children }
            )
            #expect(tableFullValueCalls == 0)
            #expect(tableRangeCalls >= 2)
            #expect(md != nil)
            #expect((md?.utf8.count ?? 0) <= ProactivityTableReader.maxUTF8Bytes)
        }

        // Table Phase 2 hard error MUST fail closed (nil) and NOT fall back to AXTitle.
        var titleCallsOnHardError = 0
        #expect(ProactivityBoundedText.readTableCellText(
            characterCount: { .timedOut },
            selectedRangeLocation: { .missing },
            readFullValue: { .value("LEAK") },
            readRange: { _ in .value("LEAK") },
            readTitle: { titleCallsOnHardError += 1; return "FALLBACK_TITLE" }
        ) == nil)
        #expect(titleCallsOnHardError == 0)

        // 4) Direct production `ProactivityRoleRead.resolve` tests:
        //    - AXTextArea with nil axEditable probes settable; false -> editable == false.
        var probeCalls = 0
        let resolvedReadOnly = ProactivityRoleRead.resolve(
            role: "AXTextArea", subrole: nil, axEditable: nil,
            probeValueSettable: { probeCalls += 1; return .value(false) }
        )
        #expect(probeCalls == 1)
        if case let .value(r) = resolvedReadOnly {
            #expect(r.editable == false)
        } else {
            Issue.record("Expected .value with editable == false")
        }

        //    - Explicit axEditable (true/false) or secure/search controls make ZERO settable probes!
        probeCalls = 0
        _ = ProactivityRoleRead.resolve(role: "AXTextArea", subrole: nil, axEditable: true) { probeCalls += 1; return .value(true) }
        _ = ProactivityRoleRead.resolve(role: "AXTextArea", subrole: nil, axEditable: false) { probeCalls += 1; return .value(true) }
        _ = ProactivityRoleRead.resolve(role: "AXSecureTextField", subrole: nil, axEditable: nil) { probeCalls += 1; return .value(true) }
        _ = ProactivityRoleRead.resolve(role: "AXTextField", subrole: "AXPasswordField", axEditable: nil) { probeCalls += 1; return .value(true) }
        _ = ProactivityRoleRead.resolve(role: "AXSearchField", subrole: nil, axEditable: nil) { probeCalls += 1; return .value(true) }
        _ = ProactivityRoleRead.resolve(role: "AXTextField", subrole: "AXSearchField", axEditable: nil) { probeCalls += 1; return .value(true) }
        #expect(probeCalls == 0)

        //    - Hard errors from probeValueSettable propagate verbatim; .missing leaves editable == nil.
        for err in [ProactivityAXRead<Bool>.timedOut, .denied, .failed] {
            let res = ProactivityRoleRead.resolve(role: "AXTextArea", subrole: nil, axEditable: nil) { err }
            switch (err, res) {
            case (.timedOut, .timedOut), (.denied, .denied), (.failed, .failed): break
            default: Issue.record("Expected hard error propagation from probeValueSettable")
            }
        }
        if case let .value(r) = ProactivityRoleRead.resolve(role: "AXTextArea", subrole: nil, axEditable: nil, probeValueSettable: { .missing }) {
            #expect(r.editable == nil)
        } else {
            Issue.record("Expected .value with editable == nil on .missing settable")
        }

        // 4) Read-only AXTextArea (editable: false) in non-browser app: editable == false, ZERO value read.
        let terminalCtx = ProactivitySampleContext(bundleId: "com.apple.Terminal")
        var readOnlyArea = FakeElement(
            roles: .value(.init(role: "AXTextArea", subrole: nil, editable: false)),
            values: .value(.init(value: "5MB scrollback", frame: nil, markedTextLength: 0))
        )
        let readOnlyRes = ProactivitySafeReadOrder.sample(
            context: terminalCtx, policy: docPolicy, windowTitle: "zsh", reader: &readOnlyArea
        )
        #expect(readOnlyRes.veto == nil)
        #expect(readOnlyRes.element?.editable == false)
        #expect(readOnlyRes.element?.value == nil)
        #expect(!readOnlyArea.asked.contains("values"))

        // 5) Writable AXTextArea (editable: true or nil/unknown) continues to read normally (Notes/TextEdit/Slack).
        for editableFlag: Bool? in [true, nil] {
            var writableArea = FakeElement(
                roles: .value(.init(role: "AXTextArea", subrole: nil, editable: editableFlag)),
                values: .value(.init(value: "draft message", frame: nil, markedTextLength: 0))
            )
            let res = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: "com.apple.TextEdit"),
                policy: docPolicy, windowTitle: "Untitled", reader: &writableArea
            )
            #expect(res.veto == nil)
            #expect(res.element?.editable == true)
            #expect(res.element?.value == "draft message")
            #expect(writableArea.asked.contains("values"))
        }

        // 6) Secure/password controls remain strictly vetoed with zero value read regardless of editable flag.
        for secRole in [
            ProactivityRoleRead(role: "AXSecureTextField", subrole: nil, editable: true),
            ProactivityRoleRead(role: "AXTextField", subrole: "AXPasswordField", editable: true),
        ] {
            var sec = FakeElement(roles: .value(secRole))
            let res = ProactivitySafeReadOrder.sample(
                context: ProactivitySampleContext(bundleId: "com.apple.TextEdit"),
                policy: docPolicy, windowTitle: "Login", reader: &sec
            )
            #expect(res.veto == .secureField)
            #expect(!sec.asked.contains("values"))
        }
    }

    @Test func r2s2CaretAnchoredChunkedWindowHandlesCJKUTF8BudgetAndSuppressesRightArrowDrift() {
        // 1) 5000-char Chinese document: typing 17 CJK chars at caret 3000 -> 3017.
        //    Window stays anchored at start=2400: [2400..3000] (600 chars = 1800B) -> [2400..3017] (617 chars = 1851B <= 2000B).
        let baseDoc = String(repeating: "汉", count: 5_000)
        let typedSuffix = "今天下午三点开会同步季度评审方案啊" // 17 Chinese chars
        #expect(typedSuffix.count == 17)
        let updatedDoc = String(baseDoc.prefix(3_000)) + typedSuffix + String(baseDoc.dropFirst(3_000))

        var lastWin = ProactivityBoundedText.LastRangeWindow()
        let key = AnyHashable("cjk-doc")
        func slice(_ doc: String, _ r: CFRange) -> String {
            let s = doc.index(doc.startIndex, offsetBy: r.location)
            let e = doc.index(s, offsetBy: r.length)
            return String(doc[s..<e])
        }

        let f1 = ProactivityBoundedText.readValue(
            characterCount: { .value(baseDoc.count) },
            selectedRangeLocation: { .value(3_000) },
            readFullValue: { Issue.record("must not read full value"); return .value(nil) },
            readRange: { .value(slice(baseDoc, $0)) },
            lastWindow: &lastWin,
            elementKey: key
        )
        let f2 = ProactivityBoundedText.readValue(
            characterCount: { .value(updatedDoc.count) },
            selectedRangeLocation: { .value(3_017) },
            readFullValue: { Issue.record("must not read full value"); return .value(nil) },
            readRange: { .value(slice(updatedDoc, $0)) },
            lastWindow: &lastWin,
            elementKey: key
        )
        guard case let .value(t1?) = f1, case let .value(t2?) = f2 else {
            Issue.record("Expected both CJK frames to return bounded strings")
            return
        }
        #expect(t1.count == 600 && t1.utf8.count == 1_800 && t1.utf8.count <= ProactivityBoundedText.maxWindowUTF8Bytes)
        #expect(t2.count == 617 && t2.utf8.count == 1_851 && t2.utf8.count <= ProactivityBoundedText.maxWindowUTF8Bytes)
        #expect(t2 == t1 + typedSuffix)

        // 2) Pure Right Arrow (caret 3017 -> 3018 with totalCharacters unchanged):
        //    MUST re-read exact same [2400..3017] window (0 bytes changed -> never false-triggers typing!).
        let arrowRange = ProactivityBoundedText.resolvedRange(
            totalCharacters: updatedDoc.count, caretLocation: 3_018, elementKey: key, lastWindow: &lastWin
        )
        #expect(arrowRange?.location == 2_400 && arrowRange?.length == 617)

        // 3) Cross-chunk jump (caret jumps to 4200, |4200 - 3017| > 200): updates to new [3600..4200] window.
        let jumpRange = ProactivityBoundedText.resolvedRange(
            totalCharacters: updatedDoc.count, caretLocation: 4_200, elementKey: key, lastWindow: &lastWin
        )
        #expect(jumpRange?.location == 3_600 && jumpRange?.length == 600)

        // 4) 4-byte emoji overflow (> 2000 UTF-8 bytes): trims from LEFT on valid scalar boundary, preserving caret end.
        let emojiRun = String(repeating: "🚀", count: 600) + "END"
        let trimmedEmoji = ProactivityBoundedText.trimLeftToUTF8Budget(emojiRun)
        #expect(trimmedEmoji.utf8.count <= ProactivityBoundedText.maxWindowUTF8Bytes)
        #expect(trimmedEmoji.hasSuffix("END"))

        // 5) Missing, zero, negative, and out-of-bounds caret locations.
        let nilCaret = ProactivityBoundedText.boundedRange(totalCharacters: 5_000, caretLocation: nil)
        #expect(nilCaret?.location == 0 && nilCaret?.length == ProactivityBoundedText.maxWindowChars)
        let zeroCaret = ProactivityBoundedText.boundedRange(totalCharacters: 5_000, caretLocation: 0)
        #expect(zeroCaret?.location == 0 && zeroCaret?.length == ProactivityBoundedText.maxWindowChars)
        let negCaret = ProactivityBoundedText.boundedRange(totalCharacters: 5_000, caretLocation: -42)
        #expect(negCaret?.location == 0 && negCaret?.length == ProactivityBoundedText.maxWindowChars)
        let clampedCaret = ProactivityBoundedText.boundedRange(totalCharacters: 5_000, caretLocation: 9_999)
        #expect(clampedCaret?.location == 4_400 && clampedCaret?.length == 600)

        // 6) Short document (<= 650 chars): always reads full [0..total].
        let shortDoc = ProactivityBoundedText.boundedRange(totalCharacters: 200, caretLocation: 50)
        #expect(shortDoc?.location == 0 && shortDoc?.length == 200)

        // 7) Exact boundary matrix: 650 / 651 / 2000 / 2001 chars when AXStringForRange returns .missing vs hard error!
        #expect(ProactivityBoundedText.maxWindowChars == 650)
        #expect(ProactivityBoundedText.maxFullValueChars == 2_000)

        // 650 chars: reads full AXValue directly (0 range calls, 1 full call).
        do {
            let doc650 = String(repeating: "a", count: 650)
            var rangeCalls = 0
            var fullCalls = 0
            var w = ProactivityBoundedText.LastRangeWindow()
            let res = ProactivityBoundedText.readValue(
                characterCount: { .value(650) },
                selectedRangeLocation: { .value(650) },
                readFullValue: { fullCalls += 1; return .value(doc650) },
                readRange: { _ in rangeCalls += 1; return .missing },
                lastWindow: &w
            )
            #expect(rangeCalls == 0 && fullCalls == 1)
            if case let .value(s) = res { #expect(s == doc650) } else { Issue.record("Expected 650-char value") }
        }

        // 651 and 2000 chars with unsupported AXStringForRange (.missing): tries range once, falls back to 1 readFullValue
        // and slices safely to the exact CFRange (including surrogate pairs and CJK) within 2,000 UTF-8 bytes!
        for count in [651, 2_000] {
            let doc = String(repeating: "汉", count: count - 3) + "🚀" + "X" // note: 🚀 is 2 UTF-16 units -> total UTF-16 = count
            #expect(doc.utf16.count == count)
            var rangeCalls = 0
            var fullCalls = 0
            var w = ProactivityBoundedText.LastRangeWindow()
            let res = ProactivityBoundedText.readValue(
                characterCount: { .value(count) },
                selectedRangeLocation: { .value(count) },
                readFullValue: { fullCalls += 1; return .value(doc) },
                readRange: { _ in rangeCalls += 1; return .missing },
                lastWindow: &w
            )
            #expect(rangeCalls == 1 && fullCalls == 1, "count=\(count)")
            if case let .value(s?) = res {
                #expect(!s.isEmpty && s.utf8.count <= ProactivityBoundedText.maxWindowUTF8Bytes)
                #expect(s.hasSuffix("🚀X"))
            } else {
                Issue.record("Expected fallback sliced value for count=\(count)")
            }

            // Hard error from readRange on 651 / 2000 MUST make 0 full calls and propagate error!
            for err in [ProactivityAXRead<String?>.timedOut, .denied, .failed] {
                var errFullCalls = 0
                var ew = ProactivityBoundedText.LastRangeWindow()
                let errRes = ProactivityBoundedText.readValue(
                    characterCount: { .value(count) },
                    selectedRangeLocation: { .value(count) },
                    readFullValue: { errFullCalls += 1; return .value(doc) },
                    readRange: { _ in err },
                    lastWindow: &ew
                )
                #expect(errFullCalls == 0)
                switch (err, errRes) {
                case (.timedOut, .timedOut), (.denied, .denied), (.failed, .failed): break
                default: Issue.record("Expected hard error propagation for count=\(count)")
                }
            }
        }

        // 2001 chars with unsupported AXStringForRange (.missing): STRICTLY 0 readFullValue calls -> .value(nil).
        do {
            var rangeCalls = 0
            var fullCalls = 0
            var w = ProactivityBoundedText.LastRangeWindow()
            let res = ProactivityBoundedText.readValue(
                characterCount: { .value(2_001) },
                selectedRangeLocation: { .value(2_001) },
                readFullValue: { fullCalls += 1; return .value("NEVER") },
                readRange: { _ in rangeCalls += 1; return .missing },
                lastWindow: &w
            )
            #expect(rangeCalls == 1 && fullCalls == 0)
            if case let .value(s) = res { #expect(s == nil) } else { Issue.record("Expected .value(nil) for 2001 chars .missing") }
        }
    }

    @Test func r2s3PrivateWindowCacheHandlesColdTreeBypassInvalidationAndCFEqualEquivalence() {
        final class WinWrapper {
            let windowKey: Int
            let children: [ChromeNode]
            init(windowKey: Int, children: [ChromeNode] = []) {
                self.windowKey = windowKey
                self.children = children
            }
        }
        struct ChromeNode {
            let role: String
            let label: String
        }

        // 1) Cold tree (0 children before AX activation) MUST NOT cache .normal:
        //    once AX activates and exposes an Incognito button on the same window, next scan catches .privateWindow!
        let coldWin = WinWrapper(windowKey: 1, children: [])
        let hydratedIncognito = WinWrapper(
            windowKey: 1,
            children: [ChromeNode(role: "AXButton", label: "Incognito")]
        )
        let normalWinA = WinWrapper(windowKey: 2, children: [ChromeNode(role: "AXButton", label: "Reload")])
        let normalWinB = WinWrapper(windowKey: 2, children: [ChromeNode(role: "AXButton", label: "Reload")])
        let sameWin: (WinWrapper, WinWrapper) -> Bool = { $0.windowKey == $1.windowKey }

        func runChromeScan(_ w: WinWrapper) -> (result: ProactivityPrivacyCheckResult, inspectedChildren: Int) {
            ProactivityBrowserPrivacy.detectPrivateChromeWithEvidence(
                root: ChromeNode(role: "AXWindow", label: "Chrome"),
                inspect: { ProactivityBrowserChromeNode(role: $0.role, labels: [$0.label]) },
                children: { node in node.role == "AXWindow" ? w.children : [] }
            )
        }

        withExtendedLifetime((coldWin, hydratedIncognito, normalWinA, normalWinB)) {
            var cache = ProactivityPrivateWindowCache<WinWrapper>()
            var scanCount = 0

            let coldRes = cache.check(coldWin, pid: 100, sameWindow: sameWin) {
                scanCount += 1
                return runChromeScan(coldWin)
            }
            #expect(coldRes == .normal)
            #expect(scanCount == 1)
            #expect(cache.count == 0) // Cold tree NEVER cached!

            let afterAXRes = cache.check(hydratedIncognito, pid: 100, sameWindow: sameWin) {
                scanCount += 1
                return runChromeScan(hydratedIncognito)
            }
            #expect(afterAXRes == .privateWindow)
            #expect(scanCount == 2)

            // 2) Distinct wrapper objects with equivalent identity (CFEqual semantics) hit cache across 10 samples.
            for i in 0..<10 {
                let target = (i % 2 == 0) ? normalWinA : normalWinB
                let res = cache.check(target, pid: 100, sameWindow: sameWin) {
                    scanCount += 1
                    return runChromeScan(target)
                }
                #expect(res == .normal)
            }
            #expect(scanCount == 3) // Scanned only once despite alternating wrapper instances!

            // 3) bypassCache: true forces a live scan even when cached.
            let bypassed = cache.check(normalWinA, pid: 100, bypassCache: true, sameWindow: sameWin) {
                scanCount += 1
                return runChromeScan(normalWinA)
            }
            #expect(bypassed == .normal)
            #expect(scanCount == 4)

            // 4) Live scan returning .indeterminate invalidates the prior .normal cache entry!
            let indet = cache.check(normalWinA, pid: 100, bypassCache: true, sameWindow: sameWin) {
                scanCount += 1
                return (.indeterminate, 0)
            }
            #expect(indet == .indeterminate)
            #expect(scanCount == 5)
            // Next non-bypassed sample MUST re-scan because .indeterminate invalidated the old .normal!
            let afterIndet = cache.check(normalWinA, pid: 100, sameWindow: sameWin) {
                scanCount += 1
                return runChromeScan(normalWinA)
            }
            #expect(afterIndet == .normal)
            #expect(scanCount == 6)

            // 5) Monotonic privacy invariant: once a window is confirmed .privateWindow, a forced bypassCache rescan
            //    seeing a cold/empty tree (.normal, 0), ONLY skipped roles (AXWebArea -> inspectedChildren == 0),
            //    or .indeterminate MUST NEVER downgrade it to .normal — both check() and subsequent cached reads stay .privateWindow!
            let webAreaOnlyWin = WinWrapper(windowKey: 1, children: [ChromeNode(role: "AXWebArea", label: "Page")])
            let webAreaScan = runChromeScan(webAreaOnlyWin)
            #expect(webAreaScan.result == .normal && webAreaScan.inspectedChildren == 0)

            let privBypassEmpty = cache.check(coldWin, pid: 100, bypassCache: true, sameWindow: sameWin) {
                scanCount += 1
                return runChromeScan(coldWin) // (.normal, 0)
            }
            #expect(privBypassEmpty == .privateWindow)

            let privBypassWebArea = cache.check(webAreaOnlyWin, pid: 100, bypassCache: true, sameWindow: sameWin) {
                scanCount += 1
                return runChromeScan(webAreaOnlyWin) // (.normal, 0) because AXWebArea is skipped
            }
            #expect(privBypassWebArea == .privateWindow)

            let privBypassIndet = cache.check(coldWin, pid: 100, bypassCache: true, sameWindow: sameWin) {
                scanCount += 1
                return (.indeterminate, 0)
            }
            #expect(privBypassIndet == .privateWindow)

            // Subsequent normal cached sample STILL returns .privateWindow and clipboard capture stays rejected.
            let privCached = cache.check(coldWin, pid: 100, sameWindow: sameWin) {
                scanCount += 1
                return runChromeScan(coldWin)
            }
            #expect(privCached == .privateWindow)
            let privWindowInfo = ProactivityWindowInfo(
                windowId: 9, title: "Chrome", frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                documentPath: nil, pageOrigin: nil, fullscreen: false,
                metadataTrusted: true, isPrivateWindow: privCached == .privateWindow
            )
            let capturePolicy = ProactivityComposerPolicy(
                configured: true, browserBundleIds: ["com.google.Chrome"], allowAllApps: true
            )
            #expect(!ProactivityClipboardScreenshot.canCaptureWindow(
                privWindowInfo, bundleId: "com.google.Chrome", policy: capturePolicy, blockedBundleIds: [],
                locked: false, sessionActive: true, screenSharing: false, secureEventInput: false
            ))

            // 6) Old .normal invalidated by bypassCache cold tree (.normal, 0): next non-empty scan seeing Incognito flips to .privateWindow!
            let normalCold = WinWrapper(windowKey: 2, children: [])
            let normalTurnedPriv = WinWrapper(windowKey: 2, children: [ChromeNode(role: "AXButton", label: "Incognito")])
            let coldInvalidateRes = cache.check(normalCold, pid: 100, bypassCache: true, sameWindow: sameWin) {
                return runChromeScan(normalCold) // (.normal, 0) -> invalidates old .normal!
            }
            #expect(coldInvalidateRes == .normal)
            let flippedPriv = cache.check(normalTurnedPriv, pid: 100, sameWindow: sameWin) {
                return runChromeScan(normalTurnedPriv)
            }
            #expect(flippedPriv == .privateWindow)

            // 7) PID switch clears cache; bounded capacity caps at 16 entries.
            let scansBeforePid = scanCount
            let afterPid = cache.check(normalWinA, pid: 200, sameWindow: sameWin) {
                scanCount += 1
                return runChromeScan(normalWinA)
            }
            #expect(afterPid == .normal)
            #expect(scanCount == scansBeforePid + 1)

            let manyWins = (10..<30).map { WinWrapper(windowKey: $0, children: [ChromeNode(role: "AXButton", label: "Back")]) }
            withExtendedLifetime(manyWins) {
                for w in manyWins {
                    _ = cache.check(w, pid: 200, sameWindow: sameWin) { runChromeScan(w) }
                }
                #expect(cache.count == ProactivityPrivateWindowCache<WinWrapper>.maxEntries)
            }
        }
    }

    @Test func r2s4RawPercentEncodedPathTraversalAndNormalizationChainFailClosed() {
        let policy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: [],
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["feishu.cn", "docs.google.com", "notion.so"],
            blockedWindowPatterns: ["notion.so"],
            allowAllApps: true
        )
        let allowPolicy = ProactivityComposerPolicy(
            configured: true,
            allowedBundleIds: [],
            browserBundleIds: ["com.google.Chrome"],
            allowedBrowserOriginHosts: ["feishu.cn", "docs.google.com", "notion.so"],
            allowAllApps: true
        )

        // 1) Encoded slash (%2F/%2f), encoded dot (%2e/%2E), NUL (%00), standalone `..` segments, and pre%73ent fail closed.
        let blockedFeishu = [
            "https://acme.feishu.cn/docx%2F..",
            "https://acme.feishu.cn/docx%2f..",
            "https://acme.feishu.cn/docs/%2e%2e/x",
            "https://acme.feishu.cn/docs/%2E%2E/messenger",
            "https://acme.feishu.cn/docs/../messenger",
            "https://acme.feishu.cn/docx/..",
            "https://acme.feishu.cn/docx/abc%00def",
        ]
        for url in blockedFeishu {
            #expect(!allowPolicy.isAllowedBrowserOrigin("https://acme.feishu.cn", anchorUrl: url), "\(url)")
            #expect(!allowPolicy.isAllowedFullscreenBrowserOrigin("https://acme.feishu.cn", anchorUrl: url), "\(url)")
        }

        let blockedGoogleFullscreen = [
            "https://docs.google.com/document/d/x/pre%73ent",
            "https://docs.google.com/document/d/x/%2e%2e/present",
            "https://docs.google.com/document/d/x/../present",
            "https://docs.google.com/document/d/x/edit%2F..",
            "https://docs.google.com/document/d/x/edit%00",
        ]
        for url in blockedGoogleFullscreen {
            #expect(!allowPolicy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: url), "\(url)")
        }

        // 2) Full normalization chain (ProactivityWindowDocument.readWithExclusion):
        //    explicit port or overlong URL (>2048B) with forbidden path MUST NOT downgrade to authorized origin + nil anchor,
        //    while still preserving exclusionOrigin for deny-only site exclusion!
        let explicitPortTraversal = "https://www.notion.so:443/page%2F.."
        let parsedPort = ProactivityWindowDocument.readWithExclusion(explicitPortTraversal, isBrowser: true)
        #expect(parsedPort.pageOrigin == nil)
        #expect(parsedPort.anchorUrl == nil)
        #expect(parsedPort.exclusionOrigin == "https://www.notion.so:443")
        #expect(!allowPolicy.isAllowedBrowserOrigin(parsedPort.pageOrigin, anchorUrl: parsedPort.anchorUrl))
        #expect(!allowPolicy.isAllowedFullscreenBrowserOrigin(parsedPort.pageOrigin, anchorUrl: parsedPort.anchorUrl))
        #expect(policy.excludes(windowTitle: "Doc", pageOrigin: nil, extraExclusionOrigins: [parsedPort.exclusionOrigin!]))

        let overlongTraversal = "https://www.notion.so/page/../" + String(repeating: "a", count: 2_100)
        let parsedOverlong = ProactivityWindowDocument.readWithExclusion(overlongTraversal, isBrowser: true)
        #expect(parsedOverlong.pageOrigin == nil)
        #expect(parsedOverlong.anchorUrl == nil)
        #expect(parsedOverlong.exclusionOrigin == "https://www.notion.so")
        #expect(!allowPolicy.isAllowedBrowserOrigin(parsedOverlong.pageOrigin, anchorUrl: parsedOverlong.anchorUrl))
        #expect(!allowPolicy.isAllowedFullscreenBrowserOrigin(parsedOverlong.pageOrigin, anchorUrl: parsedOverlong.anchorUrl))

        // 3) Valid query string containing `%2F` (NOT in path) MUST remain allowed!
        let queryEncodedSlash = "https://docs.google.com/document/d/1/edit?next=a%2Fb"
        let parsedQuery = ProactivityWindowDocument.readWithExclusion(queryEncodedSlash, isBrowser: true)
        #expect(parsedQuery.pageOrigin == "https://docs.google.com")
        #expect(parsedQuery.anchorUrl == queryEncodedSlash)
        #expect(allowPolicy.isAllowedBrowserOrigin(parsedQuery.pageOrigin, anchorUrl: parsedQuery.anchorUrl))
        #expect(allowPolicy.isAllowedFullscreenBrowserOrigin(parsedQuery.pageOrigin, anchorUrl: parsedQuery.anchorUrl))

        let notionQuery = "https://www.notion.so/page-1?redirect=%2Fworkspace"
        let parsedNotion = ProactivityWindowDocument.readWithExclusion(notionQuery, isBrowser: true)
        #expect(parsedNotion.pageOrigin == "https://www.notion.so")
        #expect(allowPolicy.isAllowedBrowserOrigin(parsedNotion.pageOrigin, anchorUrl: parsedNotion.anchorUrl))
        #expect(allowPolicy.isAllowedFullscreenBrowserOrigin(parsedNotion.pageOrigin, anchorUrl: parsedNotion.anchorUrl))

        // 4) Query containing `@` (e.g. `?owner=lin@example.com`) MUST be allowed while authority userinfo `@` stays rejected!
        let feishuEmailQuery = "https://acme.feishu.cn/docx/abc?owner=lin@example.com"
        let docsEmailQuery = "https://docs.google.com/document/d/abc/edit?owner=lin@example.com"
        #expect(allowPolicy.isAllowedBrowserOrigin("https://acme.feishu.cn", anchorUrl: feishuEmailQuery))
        #expect(allowPolicy.isAllowedFullscreenBrowserOrigin("https://acme.feishu.cn", anchorUrl: feishuEmailQuery))
        #expect(allowPolicy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: docsEmailQuery))

        let userinfoFeishu = "https://user@acme.feishu.cn/docx/abc"
        let userinfoDocs = "https://docs.google.com@evil.example/document/d/abc/edit"
        #expect(!allowPolicy.isAllowedBrowserOrigin("https://acme.feishu.cn", anchorUrl: userinfoFeishu))
        #expect(!allowPolicy.isAllowedFullscreenBrowserOrigin("https://acme.feishu.cn", anchorUrl: userinfoFeishu))
        #expect(!allowPolicy.isAllowedFullscreenBrowserOrigin("https://docs.google.com", anchorUrl: userinfoDocs))
    }

    @Test func r2s5RecentKeyDownHandlesSamePidReactivationDeactivationAndNotificationLag() {
        var tracker = ProactivityRecentKeyDown()
        let sec: UInt64 = 1_000_000_000

        // 1) Initial uninitialized state -> false.
        #expect(tracker.evaluate(pid: 100, secondsSinceKeyDown: 0.1, nowUptimeNs: 1 * sec) == false)

        // 2) Activated at t=1s, exact activation instant (0.0s elapsed, 0.0s keyDown) -> true.
        tracker.noteActivated(pid: 100, nowUptimeNs: 1 * sec)
        #expect(tracker.evaluate(pid: 100, secondsSinceKeyDown: 0.0, nowUptimeNs: 1 * sec) == true)

        // 3) Exact 5.0s boundary when app has been active >= 5s -> true; 5.001s -> false.
        #expect(tracker.evaluate(pid: 100, secondsSinceKeyDown: 5.0, nowUptimeNs: 10 * sec) == true)
        #expect(tracker.evaluate(pid: 100, secondsSinceKeyDown: 5.001, nowUptimeNs: 10 * sec) == false)

        // 4) Same-PID deactivate -> typing in sheet/panel -> reactivate SAME PID 100 at t=12s:
        //    secondsSinceKeyDown = 1.0 <= 5.0 at t=12.2s, but lastKeyDownAt (11.2s) < reactivatedAt (12.0s) -> FALSE!
        tracker.noteDeactivated(pid: 100)
        #expect(tracker.evaluate(pid: 100, secondsSinceKeyDown: 0.1, nowUptimeNs: 11 * sec) == false)
        tracker.noteActivated(pid: 100, nowUptimeNs: 12 * sec)
        #expect(tracker.evaluate(pid: 100, secondsSinceKeyDown: 1.0, nowUptimeNs: 12 * sec + 200_000_000) == false)
        // Typing AFTER reactivation -> true.
        #expect(tracker.evaluate(pid: 100, secondsSinceKeyDown: 0.3, nowUptimeNs: 12 * sec + 800_000_000) == true)

        // 5) Notification lag: frontmost PID is 200 in sample, but tracker only confirmed activation for PID 100 -> FALSE!
        #expect(tracker.evaluate(pid: 200, secondsSinceKeyDown: 0.2, nowUptimeNs: 13 * sec) == false)

        // 6) noteObserved preserves existing timestamp for same PID, resets on PID change.
        tracker.noteObserved(pid: 100, nowUptimeNs: 15 * sec)
        #expect(tracker.frontmostActivatedAtNs == 12 * sec)
        tracker.noteObserved(pid: 200, nowUptimeNs: 15 * sec)
        #expect(tracker.frontmostActivatedAtNs == 15 * sec)
        #expect(tracker.evaluate(pid: 200, secondsSinceKeyDown: 1.0, nowUptimeNs: 15 * sec + 200_000_000) == false)
        #expect(tracker.evaluate(pid: 200, secondsSinceKeyDown: 0.1, nowUptimeNs: 15 * sec + 200_000_000) == true)

        // 7) Invalid / clock-skew inputs -> false.
        #expect(tracker.evaluate(pid: 200, secondsSinceKeyDown: -0.1, nowUptimeNs: 20 * sec) == false)
        #expect(tracker.evaluate(pid: 200, secondsSinceKeyDown: .nan, nowUptimeNs: 20 * sec) == false)
        #expect(tracker.evaluate(pid: 200, secondsSinceKeyDown: 0.1, nowUptimeNs: 14 * sec) == false)
    }
}
