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
        #expect(Set(window.keys) == ["windowId", "title", "frame", "documentPath", "pageOrigin", "fullscreen"])
        #expect(window["pageOrigin"] as? String == "https://mail.google.com")
        #expect(window["windowId"] is NSNull)
        let element = try #require(object["element"] as? [String: Any])
        #expect(element["value"] as? String == "send it")
        #expect(element["markedTextLength"] is NSNull)
        #expect((element["frame"] as? [String: Double]) == ["x": 1, "y": 2, "width": 3, "height": 4])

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
