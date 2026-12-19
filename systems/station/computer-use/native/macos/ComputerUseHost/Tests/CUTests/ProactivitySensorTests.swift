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

        // Unconfigured, browser, built-in blocked, self-app, user-blocked, private/excluded windows never activate.
        #expect(!allow(policy: ProactivityComposerPolicy()))
        #expect(!allow(bundleId: "com.google.Chrome"))
        #expect(!allow(bundleId: "com.1password.1password"))
        #expect(!allow(bundleId: "surf.comma.desktop"))
        var blockedCtx = chat
        blockedCtx.blockedBundleIds = ["com.tencent.xinWeChat"]
        #expect(!allow(blockedCtx, bundleId: "com.tencent.xinWeChat"))
        #expect(!allow(title: "Private Window"))
        #expect(!allow(title: "2026 payroll sheet"))

        // Fullscreen allowlisted chat and contracted Electron writing apps (when allowAllApps=true) may activate,
        // while non-allowlisted, browser, and blocked fullscreen apps never activate.
        var fullscreenChat = chat
        fullscreenChat.windowFullscreen = true
        #expect(allow(fullscreenChat, bundleId: "com.tinyspeck.slackmacgap"))
        #expect(allow(fullscreenChat, bundleId: "notion.id"))
        #expect(allow(fullscreenChat, bundleId: "md.obsidian"))
        #expect(!allow(fullscreenChat, policy: composerPolicy, bundleId: "notion.id"))
        #expect(!allow(fullscreenChat, policy: composerPolicy, bundleId: "md.obsidian"))
        #expect(!allow(fullscreenChat, bundleId: "com.apple.QuickTimePlayerX"))
        #expect(!allow(fullscreenChat, bundleId: "com.google.Chrome"))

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
            #expect(editableRes.element?.selectedText == "Compare option A vs option B")
            #expect(editableRes.element?.selectionBounds == selRect)

            var docReader = FakeElement(roles: webArea, values: values, webAreaEditable: .value(false))
            let docRes = sample(
                &docReader, ProactivitySampleContext(bundleId: "com.apple.Safari"),
                policy: docPolicy, title: "Q3 Spec", origin: origin
            )
            #expect(docRes.veto == nil, "\(origin) doc")
            #expect(docRes.element?.editable == false)
            #expect(docRes.element?.value == nil)
            #expect(docRes.element?.selectedText == "Compare option A vs option B")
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
        #expect(feishuDocRes.element?.selectedText == "Compare option A vs option B")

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
}
