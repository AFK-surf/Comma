import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// The decisions of the proactivity sensor (`CommaComputerUseDaemon --proactivity-sensor`), apart from the AppKit and
// Accessibility calls that feed them so they can be tested without a desktop. Includes the pure policy governing
// on-demand Accessibility activation for non-blocked desktop apps (restored on blocklist/exit). The runtime is
// `CommaComputerUseDaemon/ProactivitySensorRuntime.swift`; the wire is
// `clients/apps/electron/src/main/proactivity/sensor-protocol.ts`, whose field names this file writes.

public enum ProactivitySensor {
    public static let protocolVersion = 2
    /// `SENSOR_MAX_VALUE_CHARS` of the wire: the longest field text sent.
    public static let maxValueChars = 2_000
    /// Process-wide Accessibility messaging timeout of the sensor (150 ms), never the daemon's 1.5 s.
    public static let axMessagingTimeout: Float = 0.15
    /// Samples of one focus are at least this far apart.
    public static let minSampleIntervalMs = 50
    public static let maxClipboardPaths = 8

    /// Apps whose fields the sensor never reads, whatever the person configured.
    public static let builtInBlockedBundleIds: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.apple.systempreferences",
        "com.apple.Settings",
    ]
    /// Bundle ID prefix for Comma's own apps: the sensor never reads Comma's own windows.
    public static let ownBundleIdPrefix = "surf.comma."

    public static func isBuiltInBlocked(_ bundleId: String) -> Bool {
        builtInBlockedBundleIds.contains(bundleId) || bundleId.hasPrefix(ownBundleIdPrefix)
    }

    /// Pasteboard types (nspasteboard.org) that mark content as secret or short-lived.
    public static let concealedPasteboardTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
    ]

    /// Window titles browsers and apps give private windows: the field's privacy cannot be judged, so no value.
    public static let privateWindowTitleMarkers: [String] = [
        "private browsing", "incognito", "inprivate", "private window", "无痕", "隐私浏览", "隱私瀏覽", "シークレット",
    ]

    /// Roles the sensor treats as text input (never AXComboBox: address bars and autocomplete fields).
    public static let editableRoles: Set<String> = ["AXTextField", "AXTextArea"]
    /// A WebKit editing view (Apple Mail's message body is an `AXWebArea`, measured on a real Mac): text input only in
    /// the apps Main names in `webAreaComposerBundleIds`, or in an allowlisted browser document origin.
    public static let webAreaRole = "AXWebArea"
    /// Document-content roles unlocked in browsers ONLY on verified `isAllowedBrowserOrigin` document pages
    /// (Notion / Feishu Docs / Google Docs). Never includes `AXSecureTextField`, `AXSearchField`, or `AXComboBox`.
    public static let allowedBrowserDocumentRoles: Set<String> = [
        "AXTextArea", "AXWebArea", "AXGroup", "AXStaticText", "AXTextField",
        "AXCell", "AXRow", "AXTable", "AXHeading", "AXList",
    ]
    /// Table roles that may trigger bounded `AXTable` Markdown extraction on allowlisted browser document origins.
    public static let browserTableRoles: Set<String> = ["AXTable", "AXRow", "AXCell"]
    /// Chrome/button label markers identifying a browser private/incognito window when its title omits them.
    /// Excludes bare "隐私"/"隱私" to avoid false positives on normal browser settings/privacy badges.
    public static let privateChromeMarkers: [String] = [
        "incognito", "inprivate", "private browsing", "private window",
        "无痕", "無痕", "隐私浏览", "隐私窗口", "隱私瀏覽", "隱私視窗", "シークレット",
    ]
}

public enum ProactivitySensorVeto: String, Sendable, Equatable {
    case secureField = "secure_field"
    case unknownPrivacy = "unknown_privacy"
    case blockedApp = "blocked_app"
    case fullscreen
    case screenLocked = "screen_locked"
    case screenSharing = "screen_sharing"
    case imeComposing = "ime_composing"
    case noFocus = "no_focus"
    case axTimeout = "ax_timeout"
    case axDenied = "ax_denied"
    /// Not an allowlisted composer (or a browser page without composer evidence, or before Main configured the
    /// sensor): no value is read at all.
    case notAllowlisted = "not_allowlisted"
    case blockedWindow = "blocked_window"
}

// MARK: - Composer allowlist

/// Where the sensor may read a field's value at all, as Main configured it (`configure`). Default-deny: until Main
/// sent its first `configure` the sensor reads no value anywhere.
public struct ProactivityComposerPolicy: Sendable, Equatable {
    /// The person's exclusion limits, the same as Main's (`PROACTIVITY_MAX_BLOCKED_*` in the native bridge).
    public static let maxBundleIds = 256
    public static let maxHosts = 128
    public static let maxPatterns = 128

    public var configured: Bool
    public var allowedBundleIds: Set<String>
    public var browserBundleIds: Set<String>
    /// Lower-case hosts of web mail, chat and issue pages; a subdomain of one counts too.
    public var allowedBrowserOriginHosts: [String]
    /// The person's excluded windows and sites (lower-case), matched against the title and the page origin.
    public var blockedWindowPatterns: [String]
    /// Allowlisted apps whose composer is a WebKit `AXWebArea` (mail and notes apps, from Main's list).
    public var webAreaComposerBundleIds: Set<String>
    /// When true, any non-blocked app (and multiline `AXTextArea` in browsers) may be read.
    public var allowAllApps: Bool

    public init(
        configured: Bool = false,
        allowedBundleIds: Set<String> = [],
        browserBundleIds: Set<String> = [],
        allowedBrowserOriginHosts: [String] = [],
        blockedWindowPatterns: [String] = [],
        webAreaComposerBundleIds: Set<String> = [],
        allowAllApps: Bool = false
    ) {
        self.configured = configured
        self.allowedBundleIds = allowedBundleIds
        self.browserBundleIds = browserBundleIds
        self.allowedBrowserOriginHosts = allowedBrowserOriginHosts
        self.blockedWindowPatterns = blockedWindowPatterns
        self.webAreaComposerBundleIds = webAreaComposerBundleIds
        self.allowAllApps = allowAllApps
    }

    /// Document path prefixes allowed on Feishu / Lark hosts; web IM (`/messenger`) and mail (`/mail`) are never allowed.
    public static let suiteDocPathPrefixes: [String] = [
        "/docx/", "/docs/", "/wiki/", "/sheets/", "/base/", "/minutes/", "/mindnotes/",
    ]

    /// Feishu / Lark document path prefixes allowed in full-screen browser Spaces (excludes `/minutes/` playback pages).
    public static let suiteFullscreenDocPathPrefixes: [String] = [
        "/docx/", "/docs/", "/wiki/", "/sheets/", "/base/", "/mindnotes/",
    ]

    static func isSuiteHost(_ host: String) -> Bool {
        host == "feishu.cn" || host.hasSuffix(".feishu.cn")
            || host == "larksuite.com" || host.hasSuffix(".larksuite.com")
    }

    /// Rejects raw percent-encoded path separators, dot-traversal, or NUL bytes (`%2f`, `%2e`, `%00`,
    /// case-insensitive) in the path component before `URLComponents.path` decodes percent escapes, keeping
    /// Swift 1:1 symmetric with Pion's URL path validation. Also rejects literal `..` path segments.
    /// Does not inspect query or fragment strings (e.g. `?next=a%2Fb` remains valid).
    public static func hasForbiddenEncodedPath(_ components: URLComponents) -> Bool {
        let rawPath = components.percentEncodedPath.lowercased()
        if rawPath.contains("%2f") || rawPath.contains("%2e") || rawPath.contains("%00") {
            return true
        }
        return components.path.split(separator: "/").contains("..")
    }

    static func isAllowedSuiteDocURL(_ anchorUrl: String?, expectedHost: String? = nil) -> Bool {
        guard let anchorUrl, !ProactivityWindowDocument.authorityContainsUserinfo(anchorUrl),
              let components = URLComponents(string: anchorUrl),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased(), isSuiteHost(host),
              !hasForbiddenEncodedPath(components)
        else { return false }
        if let expectedHost, host != expectedHost { return false }
        let path = components.path.lowercased()
        return suiteDocPathPrefixes.contains { path.hasPrefix($0) }
    }

    static func isAllowedSuiteFullscreenURL(_ anchorUrl: String?, expectedHost: String) -> Bool {
        guard let anchorUrl, !ProactivityWindowDocument.authorityContainsUserinfo(anchorUrl),
              let components = URLComponents(string: anchorUrl),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased(), isSuiteHost(host),
              host == expectedHost,
              !hasForbiddenEncodedPath(components)
        else { return false }
        let path = components.path.lowercased()
        return suiteFullscreenDocPathPrefixes.contains { path.hasPrefix($0) }
    }

    /// Whether `pageOrigin` (and `anchorUrl` for Feishu/Lark suite hosts) is a credential-free HTTPS origin belonging
    /// to an allowlisted browser document host.
    public func isAllowedBrowserOrigin(_ pageOrigin: String?, anchorUrl: String? = nil) -> Bool {
        guard let pageOrigin, !ProactivityWindowDocument.authorityContainsUserinfo(pageOrigin),
              let components = URLComponents(string: pageOrigin),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased(), !host.isEmpty,
              !Self.hasForbiddenEncodedPath(components),
              Self.host(host, isIn: allowedBrowserOriginHosts)
        else { return false }
        if let anchorUrl {
            guard !ProactivityWindowDocument.authorityContainsUserinfo(anchorUrl),
                  let anchorComponents = URLComponents(string: anchorUrl),
                  !Self.hasForbiddenEncodedPath(anchorComponents)
            else { return false }
        }
        if Self.isSuiteHost(host) {
            return Self.isAllowedSuiteDocURL(anchorUrl, expectedHost: host)
        }
        return true
    }

    /// The focused `AXWebArea` is readable in a named native web-area composer app, or in a browser whose
    /// `pageOrigin` (and `anchorUrl` for Feishu/Lark) matches `allowedBrowserOriginHosts`.
    public func readsWebArea(
        bundleId: String?, role: String, pageOrigin: String? = nil, anchorUrl: String? = nil
    ) -> Bool {
        guard role == ProactivitySensor.webAreaRole, let bundleId,
              !ProactivitySensor.isBuiltInBlocked(bundleId)
        else { return false }
        if isBrowser(bundleId) {
            return configured && isAllowedBrowserOrigin(pageOrigin, anchorUrl: anchorUrl)
        }
        return (allowAllApps || allowedBundleIds.contains(bundleId)) && webAreaComposerBundleIds.contains(bundleId)
    }

    public func isBrowser(_ bundleId: String?) -> Bool {
        bundleId.map { browserBundleIds.contains($0) } ?? false
    }

    /// Whether `pageOrigin` (and `anchorUrl`) is eligible to stay active in macOS full-screen browser Spaces.
    /// Explicit allowlist (1:1 with Pion `proactivity_veto.pion`):
    /// - `notion.so` / `www.notion.so` (matching `anchorUrl` host if present)
    /// - `docs.google.com` (`/document/`, `/spreadsheets/`, or `/presentation/` without
    ///   `present`/`htmlpresent`/`preview`/`pub`/`pubhtml`/`htmlview`/`embed`)
    /// - Feishu / Lark suite hosts (`/docx/`, `/docs/`, `/wiki/`, `/sheets/`, `/base/`, `/mindnotes/`, excluding `/minutes/`)
    /// Everything else (`drive.google.com`, `sub.notion.so`, other hosts) returns `false`.
    public func isAllowedFullscreenBrowserOrigin(
        _ pageOrigin: String?, anchorUrl: String? = nil
    ) -> Bool {
        guard isAllowedBrowserOrigin(pageOrigin, anchorUrl: anchorUrl),
              let pageOrigin,
              let host = Self.host(of: pageOrigin)
        else { return false }
        if let anchorUrl, Self.host(of: anchorUrl) != host { return false }
        if host == "notion.so" || host == "www.notion.so" {
            return true
        }
        if host == "docs.google.com" {
            return Self.isAllowedGoogleDocsFullscreenURL(anchorUrl)
        }
        if Self.isSuiteHost(host) {
            return Self.isAllowedSuiteFullscreenURL(anchorUrl, expectedHost: host)
        }
        return false
    }

    private static let blockedGoogleDocsFullscreenSegments: Set<String> = [
        "present", "htmlpresent", "preview", "pub", "pubhtml", "htmlview", "embed",
    ]

    static func isAllowedGoogleDocsFullscreenURL(_ anchorUrl: String?) -> Bool {
        guard let anchorUrl, !ProactivityWindowDocument.authorityContainsUserinfo(anchorUrl),
              let components = URLComponents(string: anchorUrl),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              components.host?.lowercased() == "docs.google.com",
              !hasForbiddenEncodedPath(components)
        else { return false }
        let path = components.path.lowercased()
        guard path.hasPrefix("/document/") || path.hasPrefix("/spreadsheets/") || path.hasPrefix("/presentation/")
        else { return false }
        let segments = path.split(separator: "/")
        return !segments.contains(where: { blockedGoogleDocsFullscreenSegments.contains(String($0)) })
    }

    /// Supported chat/mail/issue/writing apps may stay active in macOS full-screen Spaces; browsers are allowed ONLY
    /// when their verified origin and route pass `isAllowedFullscreenBrowserOrigin`. Video players, presentations,
    /// Drive previews, games, non-allowlisted web pages and unknown apps remain strictly vetoed.
    public func allowsFullscreen(
        _ bundleId: String?, pageOrigin: String? = nil, anchorUrl: String? = nil
    ) -> Bool {
        guard configured, let bundleId, !ProactivitySensor.isBuiltInBlocked(bundleId) else {
            return false
        }
        if isBrowser(bundleId) {
            return isAllowedFullscreenBrowserOrigin(pageOrigin, anchorUrl: anchorUrl)
        }
        return allowedBundleIds.contains(bundleId)
            || ((allowAllApps || allowedBundleIds.contains(bundleId)) && webAreaComposerBundleIds.contains(bundleId))
            || (allowAllApps && ProactivityAXActivationPolicy.electronWritingBundleIds.contains(bundleId))
    }

    static func host(of origin: String?) -> String? {
        guard let origin, let components = URLComponents(string: origin), let host = components.host?.lowercased(),
              !host.isEmpty
        else { return nil }
        return host
    }

    static func host(_ host: String, isIn list: [String]) -> Bool {
        list.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    /// The person excluded this window: its title, page origin, or any window-level exclusion origin contains a
    /// pattern, or any origin's host is (a subdomain of) the pattern's host. Main's `windowExcluded` applies the
    /// same rule.
    public func excludes(
        windowTitle: String?, pageOrigin: String?, extraExclusionOrigins: [String] = []
    ) -> Bool {
        let title = (windowTitle ?? "").lowercased()
        var candidateOrigins: [(lower: String, host: String?)] = []
        if let pageOrigin, !pageOrigin.isEmpty {
            let lower = pageOrigin.lowercased()
            candidateOrigins.append((lower, Self.host(of: lower)))
        }
        for extra in extraExclusionOrigins where !extra.isEmpty {
            let lower = extra.lowercased()
            candidateOrigins.append((lower, Self.host(of: lower)))
        }
        return blockedWindowPatterns.contains { raw in
            let pattern = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if pattern.isEmpty { return false }
            if title.contains(pattern) { return true }
            let patternHost = Self.host(of: pattern) ?? String(pattern.split(separator: "/").first ?? "")
            return candidateOrigins.contains { origin in
                if origin.lower.contains(pattern) { return true }
                return origin.host.map { Self.host($0, isIn: [patternHost]) } ?? false
            }
        }
    }

    /// The veto that applies before any element read: a private window, unconfigured, an excluded window or site,
    /// an app that is neither an allowlisted composer nor a browser, or a browser page whose origin is missing or not
    /// an allowed composer site.
    public func preElementVeto(
        bundleId: String?, windowTitle: String?, pageOrigin: String?, anchorUrl: String? = nil,
        extraExclusionOrigins: [String] = []
    ) -> ProactivitySensorVeto? {
        let title = (windowTitle ?? "").lowercased()
        if ProactivitySensor.privateWindowTitleMarkers.contains(where: { title.contains($0) }) {
            return .unknownPrivacy
        }
        guard configured, let bundleId else { return .notAllowlisted }
        if ProactivitySensor.isBuiltInBlocked(bundleId) { return .blockedApp }
        if excludes(windowTitle: windowTitle, pageOrigin: pageOrigin, extraExclusionOrigins: extraExclusionOrigins) {
            return .blockedWindow
        }
        if allowAllApps { return nil }
        if allowedBundleIds.contains(bundleId) { return nil }
        if browserBundleIds.contains(bundleId), isAllowedBrowserOrigin(pageOrigin, anchorUrl: anchorUrl) {
            return nil
        }
        return .notAllowlisted
    }

    /// The veto that applies once the role is known, still before the value: blocked input controls (search fields,
    /// combo boxes), and in a browser any field that is not a multiline `AXTextArea` unless the page is on an
    /// allowlisted document origin (which unlocks non-secure, non-search document content roles).
    public func roleVeto(
        bundleId: String?, role: String, subrole: String?, pageOrigin: String? = nil, anchorUrl: String? = nil
    ) -> ProactivitySensorVeto? {
        if ProactivitySafeReadOrder.isBlockedInputControl(role: role, subrole: subrole) { return .notAllowlisted }
        if isBrowser(bundleId) {
            if configured, isAllowedBrowserOrigin(pageOrigin, anchorUrl: anchorUrl) {
                return ProactivitySensor.allowedBrowserDocumentRoles.contains(role) ? nil : .notAllowlisted
            }
            if role == "AXTextArea" { return nil }
            return .notAllowlisted
        }
        return nil
    }

    /// Whether selection (`AXSelectedText`) may be read for `bundleId` on the given page. Non-allowlisted browser
    /// pages never allow selection reads, even when `allowAllApps` is enabled for Lane F `AXTextArea` matching.
    public func allowsSelectionRead(
        bundleId: String?, pageOrigin: String? = nil, anchorUrl: String? = nil
    ) -> Bool {
        if isBrowser(bundleId) {
            return configured && isAllowedBrowserOrigin(pageOrigin, anchorUrl: anchorUrl)
        }
        return true
    }
}

// MARK: - Safe read order

/// What one Accessibility read returned.
public enum ProactivityAXRead<Value: Sendable>: Sendable {
    case value(Value)
    case missing
    case timedOut
    case denied
    /// The call, or one of its attributes, failed with an error other than "unsupported" or "no value": nothing it
    /// returned may be trusted.
    case failed
}

/// What one attribute of a batched Accessibility read came back as.
public enum ProactivityAXAttribute: Sendable, Equatable {
    case value
    /// `kAXErrorAttributeUnsupported`, `kAXErrorNoValue`, or `kAXErrorNotImplemented`: attribute absent; safe to continue.
    case absent
    /// Any other per-attribute error: fail closed.
    case error
}

public enum ProactivityAXBatch {
    public static func attribute(forAXError code: Int32) -> ProactivityAXAttribute {
        // kAXErrorAttributeUnsupported (-25205), kAXErrorNotImplemented (-25208), kAXErrorNoValue (-25212).
        (code == -25205 || code == -25208 || code == -25212) ? .absent : .error
    }

    /// Decodes one element from `AXUIElementCopyMultipleAttributeValues`:
    /// - `kCFNull` -> `(.absent, nil)` (missing/unsupported attribute)
    /// - `AXValue` of type `.axError` -> `(attribute(forAXError:), nil)`
    /// - anything else -> `(.value, raw)`
    public static func decodeBatchValue(_ raw: Any) -> (status: ProactivityAXAttribute, value: Any?) {
        let cf = raw as CFTypeRef
        if CFGetTypeID(cf) == CFNullGetTypeID() {
            return (.absent, nil)
        }
        if CFGetTypeID(cf) == AXValueGetTypeID(),
           AXValueGetType(cf as! AXValue) == .axError
        {
            var code = AXError.success
            _ = AXValueGetValue(cf as! AXValue, .axError, &code)
            return (attribute(forAXError: code.rawValue), nil)
        }
        return (.value, raw)
    }

    /// A batch counts only when no attribute failed for another reason than being absent.
    public static func trustworthy(_ attributes: [ProactivityAXAttribute]) -> Bool {
        !attributes.contains(.error)
    }
}

public enum ProactivityWindowFallback {
    /// Fall back to `kAXMainWindowAttribute` only when `kAXFocusedWindowAttribute` is absent.
    public static func shouldFallbackToMainWindow(focusedError code: Int32) -> Bool {
        ProactivityAXBatch.attribute(forAXError: code) == .absent
    }
}

/// Pure gating policy for per-PID on-demand AX activation (`AXManualAccessibility` / `AXEnhancedUserInterface`).
public enum ProactivityAXActivationPolicy {
    public static let maxTrackedApps = 64
    /// Known Qt desktop chat apps that may need Phase B `AXEnhancedUserInterface` when `AXManualAccessibility` is unsupported.
    public static let enhancedUIFallbackBundleIds: Set<String> = ["com.tencent.xinWeChat"]
    /// Electron writing apps contracted for local-writing Phase A `AXManualAccessibility` when `allowAllApps` is enabled.
    public static let electronWritingBundleIds: Set<String> = ["notion.id", "md.obsidian"]

    /// URL-independent safety gate evaluated before Phase A `AXManualAccessibility` activation.
    /// Does not veto fullscreen for browsers so that Chromium AX can activate and resolve the tab URL before
    /// `allowsFullscreen(bundleId, pageOrigin:anchorUrl:)` decides.
    public static func preActivationVeto(
        context: ProactivitySampleContext, policy: ProactivityComposerPolicy,
        bundleId: String?, windowTitle: String?, isPrivateWindow: Bool = false,
        extraExclusionOrigins: [String] = []
    ) -> ProactivitySensorVeto? {
        guard policy.configured, let bundleId, !bundleId.isEmpty else { return .notAllowlisted }
        if ProactivitySensor.isBuiltInBlocked(bundleId) || context.blockedBundleIds.contains(bundleId) {
            return .blockedApp
        }
        if context.screenLocked || !context.sessionActive { return .screenLocked }
        if context.screenSharing { return .screenSharing }
        if !context.accessibilityTrusted { return .axDenied }
        if !context.windowMetadataTrusted { return .unknownPrivacy }
        if context.secureEventInput { return .unknownPrivacy }
        let titleLower = (windowTitle ?? "").lowercased()
        if isPrivateWindow || context.isPrivateWindow
            || ProactivitySensor.privateWindowTitleMarkers.contains(where: { titleLower.contains($0) })
        {
            return .unknownPrivacy
        }
        if policy.excludes(windowTitle: windowTitle, pageOrigin: nil, extraExclusionOrigins: extraExclusionOrigins) {
            return .blockedWindow
        }
        return nil
    }

    public static func shouldActivate(
        context: ProactivitySampleContext, policy: ProactivityComposerPolicy,
        bundleId: String?, windowTitle: String?, pageOrigin: String? = nil, isPrivateWindow: Bool = false,
        extraExclusionOrigins: [String] = []
    ) -> Bool {
        guard let bundleId,
              preActivationVeto(
                context: context, policy: policy, bundleId: bundleId,
                windowTitle: windowTitle, isPrivateWindow: isPrivateWindow,
                extraExclusionOrigins: extraExclusionOrigins
              ) == nil
        else { return false }
        if policy.excludes(windowTitle: windowTitle, pageOrigin: pageOrigin, extraExclusionOrigins: extraExclusionOrigins) {
            return false
        }
        if policy.isBrowser(bundleId) {
            // Non-private, non-blocked browsers activate Phase A (`AXManualAccessibility` only, never
            // `AXEnhancedUserInterface`) so Chromium builds its AX tree and exposes `AXWebArea` URLs.
            return true
        }
        guard policy.allowedBundleIds.contains(bundleId)
                || (policy.allowAllApps && electronWritingBundleIds.contains(bundleId)),
              !context.windowFullscreen || policy.allowsFullscreen(bundleId)
        else { return false }
        return true
    }

    public static func needsEnhancedUIFallback(for result: ProactivitySampleResult, bundleId: String) -> Bool {
        enhancedUIFallbackBundleIds.contains(bundleId)
            && (result.veto == .noFocus || (result.veto == nil && result.element?.editable == false))
    }

    public static func shouldPollFocusedInput(
        veto: ProactivitySensorVeto?, editable: Bool, axEnabled: Bool,
        isBrowser: Bool = false, isAllowedBrowserOrigin: Bool = false
    ) -> Bool {
        if isBrowser && !isAllowedBrowserOrigin { return false }
        return switch veto {
        case nil, .imeComposing: editable || axEnabled
        case .noFocus: axEnabled
        case .secureField, .unknownPrivacy, .blockedApp, .fullscreen, .screenLocked, .screenSharing,
             .axTimeout, .axDenied, .notAllowlisted, .blockedWindow:
            false
        }
    }

    public enum ManualAccessibilityProbeAction: Sendable, Equatable {
        case alreadyEnabled
        case attemptEnable
        case retryLater
    }

    /// Decides Phase A `AXManualAccessibility` action from the getter result.
    /// Does not permanently mark unsupported on getter `.attributeUnsupported` (-25205) / `.notImplemented` (-25208) /
    /// `.noValue` (-25212) before trying the setter, because Chromium/Electron apps may accept setting
    /// `AXManualAccessibility = true` even when the getter is unsupported.
    public static func manualAccessibilityAction(
        readError: Int32, currentValue: Bool?
    ) -> ManualAccessibilityProbeAction {
        if readError == 0, currentValue == true { return .alreadyEnabled }
        if readError == -25204 { return .retryLater }
        if readError == 0, currentValue == false { return .attemptEnable }
        if ProactivityAXBatch.attribute(forAXError: readError) == .absent { return .attemptEnable }
        return .retryLater
    }

    /// Pure state transition for per-PID AX activation attempt flags: only transient `kAXErrorCannotComplete` (-25204)
    /// clears `bit` for a cooled-down retry; permanent errors keep `bit` so polling does not hammer AX IPC.
    public static func nextAttemptFlags(
        current: UInt8, fallback: Bool, readError: Int32, setError: Int32? = nil
    ) -> (flags: UInt8, clearedTransient: Bool) {
        let bit: UInt8 = fallback ? 4 : 1
        let cannotComplete: Int32 = -25204
        if readError == cannotComplete || setError == cannotComplete {
            return (current & ~bit, true)
        }
        return (current | bit, false)
    }
}

public struct ProactivityRoleRead: Sendable, Equatable {
    public var role: String?
    public var subrole: String?
    /// Explicit writability (`AXEditable` if present, otherwise `AXUIElementIsAttributeSettable(kAXValueAttribute)`).
    /// `nil` when absent/unsupported (defaults to editable for `ProactivitySensor.editableRoles`).
    public var editable: Bool?
    public init(role: String?, subrole: String?, editable: Bool? = nil) {
        self.role = role
        self.subrole = subrole
        self.editable = editable
    }

    /// Resolves role editability from `AXEditable` and, only when absent on a non-secure/non-blocked editable role,
    /// probes `kAXValueAttribute` settability. Hard errors propagate verbatim; `.missing` keeps `editable == nil`.
    public static func resolve(
        role: String?,
        subrole: String?,
        axEditable: Bool?,
        probeValueSettable: () -> ProactivityAXRead<Bool>
    ) -> ProactivityAXRead<ProactivityRoleRead> {
        var editable = axEditable
        if editable == nil,
           let role,
           ProactivitySensor.editableRoles.contains(role),
           !ProactivitySafeReadOrder.isSecure(role: role, subrole: subrole),
           !ProactivitySafeReadOrder.isBlockedInputControl(role: role, subrole: subrole)
        {
            switch probeValueSettable() {
            case let .value(settable):
                editable = settable
            case .missing:
                break
            case .timedOut:
                return .timedOut
            case .denied:
                return .denied
            case .failed:
                return .failed
            }
        }
        return .value(ProactivityRoleRead(role: role, subrole: subrole, editable: editable))
    }
}

/// Caret-anchored chunked text window and bounded AX value reader.
/// Eliminates MB-level `kAXValueAttribute` IPC copies on large `AXTextArea`s (Terminal/Xcode), keeps CJK windows
/// within Pion's 2,000-byte UTF-8 prefix budget, and suppresses cursor-only (e.g. arrow key) false triggers.
/// Window parameters were intentionally tightened from 1,500/500 to `650` window / `450` lookback / `200` step
/// so 650 BMP CJK characters (1,950 UTF-8 bytes) always fit inside Pion's 2,000-byte prefix without truncation.
public enum ProactivityBoundedText {
    /// Maximum characters read in a single bounded range window (650 BMP CJK chars = 1,950 UTF-8 bytes <= 2,000B).
    public static let maxWindowChars = 650
    public static let caretLookbackChars = 450
    public static let chunkStepChars = 200
    /// Absolute character ceiling for falling back to a single `kAXValueAttribute` read when `AXStringForRange`
    /// is explicitly unsupported (`.missing`). Above this threshold (or on any hard error), `readFullValue` is NEVER called.
    public static let maxFullValueChars = ProactivitySensor.maxValueChars
    /// Hard UTF-8 byte ceiling aligned with Pion's 2,000-byte prefix budget (trimmed from the left so the caret end survives).
    public static let maxWindowUTF8Bytes = 2_000

    /// Single-slot bounded state tracking the last long-document range read for the focused element.
    /// Cleared on focus move, app switch/deactivation, or policy reconfiguration.
    public struct LastRangeWindow: Equatable {
        public var elementKey: AnyHashable?
        public var totalCharacters: Int
        public var start: Int
        public var end: Int

        public init(elementKey: AnyHashable? = nil, totalCharacters: Int = 0, start: Int = 0, end: Int = 0) {
            self.elementKey = elementKey
            self.totalCharacters = totalCharacters
            self.start = start
            self.end = end
        }

        public mutating func clear() {
            elementKey = nil
            totalCharacters = 0
            start = 0
            end = 0
        }
    }

    /// Computes the caret-anchored chunked `CFRange` for `AXStringForRange`:
    /// - When `totalCharacters <= maxChars`: `[0 .. totalCharacters]`
    /// - When `caretLocation` is present and clamps to `> 0`:
    ///   `start = clamped > 450 ? ((clamped - 450) / 200) * 200 : 0`
    ///   `length = min(maxChars, clamped - start, totalCharacters - start)`
    /// - Otherwise (`caretLocation == nil` or `clamped == 0`):
    ///   `start = 0`, `length = min(maxChars, totalCharacters)`
    public static func boundedRange(
        totalCharacters: Int,
        caretLocation: Int?,
        maxChars: Int = maxWindowChars
    ) -> CFRange? {
        guard totalCharacters > 0, maxChars > 0 else { return nil }
        if totalCharacters <= maxChars {
            return CFRange(location: 0, length: totalCharacters)
        }
        if let rawCaret = caretLocation {
            let clamped = min(max(0, rawCaret), totalCharacters)
            if clamped > 0 {
                let start = clamped > caretLookbackChars
                    ? ((clamped - caretLookbackChars) / chunkStepChars) * chunkStepChars
                    : 0
                let length = min(maxChars, clamped - start, totalCharacters - start)
                return length > 0 ? CFRange(location: start, length: length) : nil
            }
        }
        return CFRange(location: 0, length: min(maxChars, totalCharacters))
    }

    /// Resolves the next range to read, suppressing cursor-only drift when `totalCharacters` is unchanged
    /// and the caret moved within `chunkStepChars` of the previous window end on the same focused element.
    public static func resolvedRange(
        totalCharacters: Int,
        caretLocation: Int?,
        elementKey: AnyHashable?,
        lastWindow: inout LastRangeWindow,
        maxChars: Int = maxWindowChars
    ) -> CFRange? {
        guard totalCharacters > 0, maxChars > 0 else { return nil }
        if totalCharacters <= maxChars {
            if let elementKey {
                lastWindow = LastRangeWindow(
                    elementKey: elementKey, totalCharacters: totalCharacters, start: 0, end: totalCharacters
                )
            }
            return CFRange(location: 0, length: totalCharacters)
        }
        let sameElement = elementKey != nil && lastWindow.elementKey == elementKey
        if sameElement,
           totalCharacters == lastWindow.totalCharacters,
           lastWindow.end > lastWindow.start,
           lastWindow.end <= totalCharacters
        {
            if let rawCaret = caretLocation {
                let clamped = min(max(0, rawCaret), totalCharacters)
                if abs(clamped - lastWindow.end) <= chunkStepChars {
                    return CFRange(location: lastWindow.start, length: lastWindow.end - lastWindow.start)
                }
            } else {
                return CFRange(location: lastWindow.start, length: lastWindow.end - lastWindow.start)
            }
        }
        guard let range = boundedRange(
            totalCharacters: totalCharacters, caretLocation: caretLocation, maxChars: maxChars
        ) else { return nil }
        if let elementKey {
            lastWindow = LastRangeWindow(
                elementKey: elementKey,
                totalCharacters: totalCharacters,
                start: range.location,
                end: range.location + range.length
            )
        }
        return range
    }

    /// Trims from the left on valid Unicode scalar boundaries so `utf8.count <= maxBytes`,
    /// preserving the caret's trailing text (important for 4-byte emoji sequences).
    public static func trimLeftToUTF8Budget(_ value: String, maxBytes: Int = maxWindowUTF8Bytes) -> String {
        guard maxBytes > 0 else { return "" }
        if value.utf8.count <= maxBytes { return value }
        var bytes = 0
        var scalars: [Unicode.Scalar] = []
        for scalar in value.unicodeScalars.reversed() {
            let width = scalar.utf8.count
            if bytes + width > maxBytes { break }
            bytes += width
            scalars.append(scalar)
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars.reversed())
        return String(view)
    }

    /// Safely slices `value` by a UTF-16 `CFRange` aligned to valid Unicode scalar boundaries without splitting
    /// surrogate pairs. If `value` shrank below `range.location`, returns the trailing `min(maxChars, utf16.count)`
    /// UTF-16 units safely without crashing.
    public static func sliceUTF16(_ value: String, range: CFRange, maxChars: Int = maxWindowChars) -> String {
        let totalUnits = value.utf16.count
        guard totalUnits > 0, maxChars > 0 else { return "" }
        let startUnit: Int
        let endUnit: Int
        if range.location >= totalUnits {
            endUnit = totalUnits
            startUnit = max(0, totalUnits - maxChars)
        } else {
            startUnit = max(0, range.location)
            endUnit = min(totalUnits, startUnit + max(0, range.length))
        }
        guard endUnit > startUnit else { return "" }
        var units = 0
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            let width = scalar.utf16.count
            let nextUnits = units + width
            if nextUnits > startUnit && units < endUnit {
                scalars.append(scalar)
            }
            units = nextUnits
            if units >= endUnit { break }
        }
        return String(scalars)
    }

    /// Reads text from an AX element:
    /// - `count == 0`: returns `.value(nil)` immediately (0 `readFullValue`, 0 `readRange`).
    /// - `1 <= count <= maxChars (650)`: reads `readFullValue` first, falling back to `readBounded` on `.missing`/empty.
    /// - `maxChars (650) < count <= maxFullChars (2,000)`: reads `readBounded` first; ONLY if `readRange` returns `.missing`
    ///   (unsupported parameterized range, never hard errors) falls back to 1 `readFullValue` sliced safely to the same `CFRange`.
    /// - `count > maxFullChars (2,000)`: strictly 0 calls to `readFullValue` even if `readRange` returns `.missing`.
    /// - Hard errors (`.timedOut`/`.denied`/`.failed`) from any step propagate immediately with 0 fallback.
    public static func readValue(
        characterCount: () -> ProactivityAXRead<Int>,
        selectedRangeLocation: () -> ProactivityAXRead<Int>,
        readFullValue: () -> ProactivityAXRead<String?>,
        readRange: (CFRange) -> ProactivityAXRead<String?>,
        lastWindow: inout LastRangeWindow,
        elementKey: AnyHashable? = nil,
        maxChars: Int = maxWindowChars,
        maxFullChars: Int = maxFullValueChars,
        maxUTF8Bytes: Int = maxWindowUTF8Bytes
    ) -> ProactivityAXRead<String?> {
        let count: Int?
        switch characterCount() {
        case let .value(n): count = n
        case .missing: count = nil
        case .timedOut: return .timedOut
        case .denied: return .denied
        case .failed: return .failed
        }

        func readBounded(total: Int, allowFullFallback: Bool) -> ProactivityAXRead<String?> {
            let caret: Int?
            switch selectedRangeLocation() {
            case let .value(loc): caret = loc
            case .missing: caret = nil
            case .timedOut: return .timedOut
            case .denied: return .denied
            case .failed: return .failed
            }
            guard let range = resolvedRange(
                totalCharacters: total,
                caretLocation: caret,
                elementKey: elementKey,
                lastWindow: &lastWindow,
                maxChars: maxChars
            ) else { return .value(nil) }
            switch readRange(range) {
            case let .value(raw):
                guard let raw, !raw.isEmpty else { return .value(nil) }
                return .value(trimLeftToUTF8Budget(raw, maxBytes: maxUTF8Bytes))
            case .missing:
                guard allowFullFallback else { return .value(nil) }
                switch readFullValue() {
                case .timedOut: return .timedOut
                case .denied: return .denied
                case .failed: return .failed
                case .missing: return .value(nil)
                case let .value(full):
                    guard let full, !full.isEmpty else { return .value(nil) }
                    let sliced = sliceUTF16(full, range: range, maxChars: maxChars)
                    guard !sliced.isEmpty else { return .value(nil) }
                    return .value(trimLeftToUTF8Budget(sliced, maxBytes: maxUTF8Bytes))
                }
            case .timedOut:
                return .timedOut
            case .denied:
                return .denied
            case .failed:
                return .failed
            }
        }

        if let count, count == 0 {
            return .value(nil)
        }
        if let count, count > maxFullChars {
            return readBounded(total: count, allowFullFallback: false)
        }
        if let count, count > maxChars {
            return readBounded(total: count, allowFullFallback: true)
        }
        switch readFullValue() {
        case .timedOut: return .timedOut
        case .denied: return .denied
        case .failed: return .failed
        case .missing:
            if let count, count > 0 {
                return readBounded(total: count, allowFullFallback: false)
            }
            return .value(nil)
        case let .value(full):
            if let full, !full.isEmpty {
                if let count, let elementKey {
                    lastWindow = LastRangeWindow(
                        elementKey: elementKey, totalCharacters: count, start: 0, end: count
                    )
                }
                return .value(count != nil ? trimLeftToUTF8Budget(full, maxBytes: maxUTF8Bytes) : full)
            }
            if let count, count > 0 {
                return readBounded(total: count, allowFullFallback: false)
            }
            return .value(full)
        }
    }

    /// Production Phase 2 table cell text reader: runs `readValue` (never copying oversized `AXValue`, failing closed
    /// on hard errors without falling back to `AXTitle`), and falls back to `readTitle()` only when empty/missing and unexpired.
    public static func readTableCellText(
        characterCount: () -> ProactivityAXRead<Int>,
        selectedRangeLocation: () -> ProactivityAXRead<Int>,
        readFullValue: () -> ProactivityAXRead<String?>,
        readRange: (CFRange) -> ProactivityAXRead<String?>,
        readTitle: () -> String?,
        isExpired: () -> Bool = { false },
        maxChars: Int = maxWindowChars,
        maxFullChars: Int = maxFullValueChars,
        maxUTF8Bytes: Int = maxWindowUTF8Bytes
    ) -> String? {
        guard !isExpired() else { return nil }
        var localWindow = LastRangeWindow()
        let valRead = readValue(
            characterCount: characterCount,
            selectedRangeLocation: selectedRangeLocation,
            readFullValue: readFullValue,
            readRange: readRange,
            lastWindow: &localWindow,
            maxChars: maxChars,
            maxFullChars: maxFullChars,
            maxUTF8Bytes: maxUTF8Bytes
        )
        switch valRead {
        case let .value(val):
            if let val, !val.isEmpty { return val }
        case .timedOut, .denied, .failed:
            return nil
        case .missing:
            break
        }
        guard !isExpired() else { return nil }
        let title = readTitle()
        return title.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Tracks the current frontmost PID's monotonic activation time so `recentKeyDown` only counts keystrokes
/// occurring at or after the active app was confirmed activated — preventing pre-switch or deactivated-panel
/// typing from leaking into read-only documents.
/// Uses only `CGEventSource.secondsSinceLastEventType` + monotonic timestamps; never requests Input Monitoring.
public struct ProactivityRecentKeyDown: Sendable, Equatable {
    public static let maxAgeSeconds: Double = 5.0

    public private(set) var frontmostPid: pid_t?
    public private(set) var frontmostActivatedAtNs: UInt64?

    public init(frontmostPid: pid_t? = nil, frontmostActivatedAtNs: UInt64? = nil) {
        self.frontmostPid = frontmostPid
        self.frontmostActivatedAtNs = frontmostActivatedAtNs
    }

    /// Called on `NSWorkspace.didActivateApplicationNotification`: unconditionally resets activation time even
    /// when `pid` matches the previous `frontmostPid` (closes same-PID deactivate -> panel typing -> reactivate).
    public mutating func noteActivated(pid: pid_t, nowUptimeNs: UInt64) {
        guard pid > 0 else {
            frontmostPid = nil
            frontmostActivatedAtNs = nil
            return
        }
        frontmostPid = pid
        frontmostActivatedAtNs = nowUptimeNs
    }

    /// Called on `NSWorkspace.didDeactivateApplicationNotification`: clears active state when the deactivated PID
    /// matches `frontmostPid` (or unconditionally when `pid == nil`).
    public mutating func noteDeactivated(pid: pid_t? = nil) {
        if pid == nil || pid == frontmostPid {
            frontmostPid = nil
            frontmostActivatedAtNs = nil
        }
    }

    /// Called on startup/observer sync: preserves timestamp when `pid` is already confirmed active; resets on PID change.
    public mutating func noteObserved(pid: pid_t, nowUptimeNs: UInt64) {
        guard pid > 0 else {
            frontmostPid = nil
            frontmostActivatedAtNs = nil
            return
        }
        if frontmostPid != pid {
            frontmostPid = pid
            frontmostActivatedAtNs = nowUptimeNs
        }
    }

    public static func isRecent(
        secondsSinceKeyDown: Double,
        nowUptimeNs: UInt64,
        frontmostActivatedAtNs: UInt64,
        maxAgeSeconds: Double = maxAgeSeconds
    ) -> Bool {
        guard secondsSinceKeyDown.isFinite,
              secondsSinceKeyDown >= 0,
              secondsSinceKeyDown <= maxAgeSeconds,
              nowUptimeNs >= frontmostActivatedAtNs
        else { return false }
        let elapsedSinceActivationSec = Double(nowUptimeNs - frontmostActivatedAtNs) / 1_000_000_000.0
        // lastKeyDownAt >= frontmostActivatedAt  <==>  secondsSinceKeyDown <= elapsedSinceActivationSec
        return secondsSinceKeyDown <= elapsedSinceActivationSec
    }

    /// Returns `true` iff `pid` matches the confirmed active `frontmostPid` and `lastKeyDownAt >= frontmostActivatedAt`.
    /// Fails closed (`false`) when uninitialized, deactivated, or when the activation notification lags behind `pid`.
    public func evaluate(
        pid: pid_t,
        secondsSinceKeyDown: Double,
        nowUptimeNs: UInt64,
        maxAgeSeconds: Double = Self.maxAgeSeconds
    ) -> Bool {
        guard pid > 0,
              let activePid = frontmostPid,
              activePid == pid,
              let activatedAt = frontmostActivatedAtNs
        else { return false }
        return Self.isRecent(
            secondsSinceKeyDown: secondsSinceKeyDown,
            nowUptimeNs: nowUptimeNs,
            frontmostActivatedAtNs: activatedAt,
            maxAgeSeconds: maxAgeSeconds
        )
    }
}

public struct ProactivityValueRead: Sendable, Equatable {
    public var value: String?
    public var frame: CGRect?
    /// Length of `AXMarkedTextRange`; nil when the app does not expose it.
    public var markedTextLength: Int?
    /// Where a mail body's text is on screen (all of it, its bounds only, never its words); nil elsewhere.
    public var textBounds: CGRect?
    /// Selected text (best-effort, C0-cleaned and truncated); nil when empty or unsupported.
    public var selectedText: String?
    /// Screen bounds of the current selection (best-effort); nil when unavailable.
    public var selectionBounds: CGRect?
    public init(
        value: String?,
        frame: CGRect?,
        markedTextLength: Int?,
        textBounds: CGRect? = nil,
        selectedText: String? = nil,
        selectionBounds: CGRect? = nil
    ) {
        self.value = value
        self.frame = frame
        self.markedTextLength = markedTextLength
        self.textBounds = textBounds
        self.selectedText = selectedText
        self.selectionBounds = selectionBounds
    }
}

/// The Accessibility reads of one sample, in the safe order the planner asks for them. A reader is never asked for
/// values before the role read proved the element is not secure.
public protocol ProactivityElementReader {
    /// Step 1: the focused element of the app.
    mutating func readFocusedElement() -> ProactivityAXRead<Void>
    /// Step 2: `AXRole`, `AXSubrole`, and optional `AXEditable` (plus `AXValue` settable probe for non-secure
    /// editable roles when `AXEditable` is absent).
    mutating func readRoles() -> ProactivityAXRead<ProactivityRoleRead>
    /// Step 3: `AXNumberOfCharacters`, `AXPosition`, `AXSize`, and `AXMarkedTextRange`, followed by bounded text
    /// (`AXStringForRange` for long documents or `AXValue` for short ones) and optional selection.
    mutating func readValues() -> ProactivityAXRead<ProactivityValueRead>
    /// Step 3 for an `AXWebArea`: whether the person can edit it (`AXValue` settable or `AXEditable`). A mail app's
    /// message you are reading is a web area too (measured in Apple Mail: settable only in the compose body).
    mutating func readWebAreaEditable() -> ProactivityAXRead<Bool>
    /// Step 4 for an editable or browser `AXWebArea`: its frame, marked text, bounded text before the caret (never
    /// the whole document), and where its text is on screen (bounds only, so the card can keep clear of it).
    mutating func readWebAreaValues() -> ProactivityAXRead<ProactivityValueRead>
}

public extension ProactivityElementReader {
    /// A reader that cannot tell whether a web area is editable reads nothing there.
    mutating func readWebAreaEditable() -> ProactivityAXRead<Bool> { .missing }
    mutating func readWebAreaValues() -> ProactivityAXRead<ProactivityValueRead> { .missing }
}

/// What the sensor knows before it touches the focused element.
public struct ProactivitySampleContext: Sendable, Equatable {
    public var bundleId: String?
    public var blockedBundleIds: Set<String>
    public var accessibilityTrusted: Bool
    public var screenLocked: Bool
    public var sessionActive: Bool
    public var screenSharing: Bool
    public var windowFullscreen: Bool
    /// The focused window's title and full-screen state read cleanly; false (an AX error) is privacy unknown.
    public var windowMetadataTrusted: Bool = true
    /// Detected as a private/incognito window via title or bounded browser chrome inspection.
    public var isPrivateWindow: Bool = false
    /// Some process holds secure keyboard input (a password field has focus somewhere): privacy cannot be judged.
    public var secureEventInput: Bool
    /// Local HID idle timer positive typing evidence (`CGEventSource.secondsSinceLastEventType(.hidSystemState, .keyDown) <= 5.0`);
    /// fail-closed (`false`) so read-only Chromium `.missing`-editable `AXWebArea` pages never emit `value` without recent typing.
    public var recentKeyDown: Bool = false

    public init(
        bundleId: String?,
        blockedBundleIds: Set<String> = [],
        accessibilityTrusted: Bool = true,
        screenLocked: Bool = false,
        sessionActive: Bool = true,
        screenSharing: Bool = false,
        windowFullscreen: Bool = false,
        secureEventInput: Bool = false,
        isPrivateWindow: Bool = false,
        recentKeyDown: Bool = false
    ) {
        self.bundleId = bundleId
        self.blockedBundleIds = blockedBundleIds
        self.accessibilityTrusted = accessibilityTrusted
        self.screenLocked = screenLocked
        self.sessionActive = sessionActive
        self.screenSharing = screenSharing
        self.windowFullscreen = windowFullscreen
        self.secureEventInput = secureEventInput
        self.isPrivateWindow = isPrivateWindow
        self.recentKeyDown = recentKeyDown
    }
}

public struct ProactivityElementSample: Sendable, Equatable {
    public var role: String?
    public var subrole: String?
    public var editable: Bool
    public var value: String?
    public var frame: CGRect?
    public var markedTextLength: Int?
    /// A mail body's text bounds, so the card can sit clear of the text.
    public var textBounds: CGRect?
    /// Selected text (C0-cleaned, truncated, omitted on wire when empty).
    public var selectedText: String?
    /// Screen bounds of the current selection (omitted on wire when unavailable).
    public var selectionBounds: CGRect?

    public init(
        role: String? = nil,
        subrole: String? = nil,
        editable: Bool = false,
        value: String? = nil,
        frame: CGRect? = nil,
        markedTextLength: Int? = nil,
        textBounds: CGRect? = nil,
        selectedText: String? = nil,
        selectionBounds: CGRect? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.editable = editable
        self.value = value
        self.frame = frame
        self.markedTextLength = markedTextLength
        self.textBounds = textBounds
        self.selectedText = selectedText
        self.selectionBounds = selectionBounds
    }
}

public struct ProactivitySampleResult: Sendable, Equatable {
    public var element: ProactivityElementSample?
    public var veto: ProactivitySensorVeto?
    /// Logical reader steps completed by `ProactivitySafeReadOrder.sample` (up to 3 for normal elements, 4 for web areas).
    public var axCalls: Int

    public init(element: ProactivityElementSample?, veto: ProactivitySensorVeto?, axCalls: Int) {
        self.element = element
        self.veto = veto
        self.axCalls = axCalls
    }
}

public enum ProactivitySafeReadOrder {
    /// Vetoes that need no Accessibility call: checked first, so a blocked app or a locked screen costs no IPC.
    public static func contextVeto(
        _ context: ProactivitySampleContext,
        policy: ProactivityComposerPolicy? = nil,
        pageOrigin: String? = nil,
        anchorUrl: String? = nil
    ) -> ProactivitySensorVeto? {
        if let bundleId = context.bundleId,
           ProactivitySensor.isBuiltInBlocked(bundleId)
            || context.blockedBundleIds.contains(bundleId)
        {
            return .blockedApp
        }
        if context.screenLocked || !context.sessionActive { return .screenLocked }
        if context.screenSharing { return .screenSharing }
        if !context.accessibilityTrusted { return .axDenied }
        if !context.windowMetadataTrusted { return .unknownPrivacy }
        if context.isPrivateWindow { return .unknownPrivacy }
        if context.windowFullscreen,
           !(policy?.allowsFullscreen(context.bundleId, pageOrigin: pageOrigin, anchorUrl: anchorUrl) ?? false)
        {
            return .fullscreen
        }
        if context.secureEventInput { return .unknownPrivacy }
        return nil
    }

    /// Role first; a secure or unjudgeable element ends the sample before its value is ever asked for.
    /// The composer allowlist and the private-window check run before the focused element is touched; the role read
    /// (secure field, search field, browser composer role) runs before the value is ever asked for.
    public static func sample<Reader: ProactivityElementReader>(
        context: ProactivitySampleContext,
        policy: ProactivityComposerPolicy,
        windowTitle: String?,
        pageOrigin: String? = nil,
        anchorUrl: String? = nil,
        extraExclusionOrigins: [String] = [],
        reader: inout Reader
    ) -> ProactivitySampleResult {
        if let veto = contextVeto(context, policy: policy, pageOrigin: pageOrigin, anchorUrl: anchorUrl) {
            return ProactivitySampleResult(element: nil, veto: veto, axCalls: 0)
        }
        if let veto = policy.preElementVeto(
            bundleId: context.bundleId, windowTitle: windowTitle, pageOrigin: pageOrigin, anchorUrl: anchorUrl,
            extraExclusionOrigins: extraExclusionOrigins
        ) {
            return ProactivitySampleResult(element: nil, veto: veto, axCalls: 0)
        }
        switch reader.readFocusedElement() {
        case .value: break
        case .missing: return ProactivitySampleResult(element: nil, veto: .noFocus, axCalls: 1)
        case .timedOut: return ProactivitySampleResult(element: nil, veto: .axTimeout, axCalls: 1)
        case .denied: return ProactivitySampleResult(element: nil, veto: .axDenied, axCalls: 1)
        case .failed: return ProactivitySampleResult(element: nil, veto: .unknownPrivacy, axCalls: 1)
        }
        let roles: ProactivityRoleRead
        switch reader.readRoles() {
        case let .value(read): roles = read
        // A role that cannot be read cannot be proved non-secure.
        case .missing, .denied, .failed:
            return ProactivitySampleResult(element: nil, veto: .unknownPrivacy, axCalls: 2)
        case .timedOut: return ProactivitySampleResult(element: nil, veto: .axTimeout, axCalls: 2)
        }
        guard let role = roles.role, !role.isEmpty else {
            return ProactivitySampleResult(element: nil, veto: .unknownPrivacy, axCalls: 2)
        }
        if isSecure(role: role, subrole: roles.subrole) {
            return ProactivitySampleResult(
                element: ProactivityElementSample(role: role, subrole: roles.subrole),
                veto: .secureField,
                axCalls: 2
            )
        }
        if let veto = policy.roleVeto(
            bundleId: context.bundleId, role: role, subrole: roles.subrole,
            pageOrigin: pageOrigin, anchorUrl: anchorUrl
        ) {
            return ProactivitySampleResult(
                element: ProactivityElementSample(role: role, subrole: roles.subrole),
                veto: veto,
                axCalls: 2
            )
        }
        let allowedBrowserDoc = policy.isBrowser(context.bundleId)
            && policy.configured
            && policy.isAllowedBrowserOrigin(pageOrigin, anchorUrl: anchorUrl)
        let webArea = policy.readsWebArea(
            bundleId: context.bundleId, role: role, pageOrigin: pageOrigin, anchorUrl: anchorUrl
        )
        let browserWebArea = webArea && policy.isBrowser(context.bundleId)
        var webAreaEditable = true
        var browserWebAreaAbsentEditable = false
        if webArea {
            // A received message is a web area that cannot be edited: never read. Unknown is never read either.
            // Allowlisted browser document web areas may still expose selected text or document text even when
            // AXValue is not settable or the attribute is absent (Chromium AXWebArea).
            switch reader.readWebAreaEditable() {
            case .value(true): webAreaEditable = true
            case .value(false):
                if !browserWebArea {
                    return ProactivitySampleResult(
                        element: ProactivityElementSample(role: role, subrole: roles.subrole, editable: false),
                        veto: nil,
                        axCalls: 3
                    )
                }
                webAreaEditable = false
            case .missing:
                if !browserWebArea {
                    return ProactivitySampleResult(
                        element: ProactivityElementSample(role: role, subrole: roles.subrole),
                        veto: .unknownPrivacy,
                        axCalls: 3
                    )
                }
                webAreaEditable = false
                browserWebAreaAbsentEditable = true
            case .timedOut:
                return ProactivitySampleResult(
                    element: ProactivityElementSample(role: role, subrole: roles.subrole), veto: .axTimeout, axCalls: 3
                )
            case .denied, .failed:
                return ProactivitySampleResult(
                    element: ProactivityElementSample(role: role, subrole: roles.subrole),
                    veto: .unknownPrivacy,
                    axCalls: 3
                )
            }
        }
        let roleIsEditable = ProactivitySensor.editableRoles.contains(role) && (roles.editable ?? true)
        let editable = (webArea && webAreaEditable) || roleIsEditable
        let browserDocContentRole = allowedBrowserDoc
            && !webArea
            && ProactivitySensor.allowedBrowserDocumentRoles.contains(role)
        let valueCall = webArea ? 4 : 3
        guard editable || browserWebArea || browserDocContentRole else {
            return ProactivitySampleResult(
                element: ProactivityElementSample(role: role, subrole: roles.subrole, editable: false),
                veto: nil,
                axCalls: 2
            )
        }
        let values: ProactivityValueRead
        switch webArea ? reader.readWebAreaValues() : reader.readValues() {
        case let .value(read): values = read
        // A failed value read never yields a value: the element may have changed under it.
        case .missing, .denied, .failed:
            return ProactivitySampleResult(
                element: ProactivityElementSample(role: role, subrole: roles.subrole, editable: editable),
                veto: .unknownPrivacy,
                axCalls: valueCall
            )
        case .timedOut:
            return ProactivitySampleResult(
                element: ProactivityElementSample(role: role, subrole: roles.subrole, editable: editable),
                veto: .axTimeout,
                axCalls: valueCall
            )
        }
        let allowSelection = policy.allowsSelectionRead(
            bundleId: context.bundleId, pageOrigin: pageOrigin, anchorUrl: anchorUrl
        )
        let keepValue = editable || (browserWebAreaAbsentEditable && context.recentKeyDown) || browserDocContentRole
        var element = ProactivityElementSample(
            role: role,
            subrole: roles.subrole,
            editable: editable,
            value: keepValue ? values.value.map(truncated) : nil,
            frame: values.frame,
            markedTextLength: values.markedTextLength,
            textBounds: values.textBounds,
            selectedText: allowSelection ? cleanedSelectedText(values.selectedText) : nil,
            selectionBounds: allowSelection ? values.selectionBounds : nil
        )
        if let marked = values.markedTextLength, marked > 0 {
            // Mid-composition text is not what the person means yet.
            element.value = nil
            element.selectedText = nil
            element.selectionBounds = nil
            return ProactivitySampleResult(element: element, veto: .imeComposing, axCalls: valueCall)
        }
        return ProactivitySampleResult(element: element, veto: nil, axCalls: valueCall)
    }

    /// Single source of truth for secure/password controls shared across direct-focus sampling and table traversal.
    public static func isSecure(role: String?, subrole: String?) -> Bool {
        if role == "AXSecureTextField" { return true }
        if let sub = subrole?.lowercased(),
           sub == "axsecuretextfield" || sub.contains("password") || sub.contains("secure")
        {
            return true
        }
        return false
    }

    /// Single source of truth for blocked non-composer input controls (search fields, combo boxes) shared across
    /// direct-focus `roleVeto` and table traversal.
    public static func isBlockedInputControl(role: String?, subrole: String?) -> Bool {
        if role == "AXSearchField" || role == "AXComboBox" { return true }
        if subrole?.lowercased() == "axsearchfield" { return true }
        return false
    }

    /// Decodes `AXMarkedTextRange`: absent (`present == false`) is `.none`; a present value whose `CFRange` could not
    /// be decoded (or has a negative length) is `.unknown` (fail-closed: never emit text or selection).
    public static func decodeMarkedRange(present: Bool, decodedLength: Int?) -> ProactivityMarkedText {
        guard present else { return .none }
        guard let len = decodedLength, len >= 0 else { return .unknown }
        return .length(len)
    }

    /// Strips C0 control characters while preserving `\t` (`0x09`) and `\n` (`0x0A`), normalizing `\r\n` and
    /// standalone `\r` (`0x0D`) to `\n`, trims outer whitespace, and truncates to `maxValueChars`.
    /// Returns nil when empty so wire JSON omits empty selections.
    public static func cleanedSelectedText(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(value.unicodeScalars.count, ProactivitySensor.maxValueChars))
        var prevWasCR = false
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v == 0x0D {
                scalars.append("\n")
                prevWasCR = true
            } else if v == 0x0A {
                if !prevWasCR {
                    scalars.append("\n")
                }
                prevWasCR = false
            } else {
                prevWasCR = false
                if v == 0x09 {
                    scalars.append("\t")
                } else if v < 0x20 || v == 0x7F {
                    continue
                } else {
                    scalars.append(scalar)
                }
            }
        }
        let trimmed = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return truncated(trimmed)
    }

    /// At most `maxValueChars` UTF-16 code units (what JavaScript's `length` counts, Main's schema limit), cut
    /// between whole scalars so a surrogate pair is never split.
    public static func truncated(_ value: String) -> String {
        if value.utf16.count <= ProactivitySensor.maxValueChars { return value }
        var units = 0
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            let width = scalar.utf16.count
            if units + width > ProactivitySensor.maxValueChars { break }
            units += width
            scalars.append(scalar)
        }
        return String(scalars)
    }
}

// MARK: - Mail web area text

/// What the composer text of a mail web area is made of, as the sensor reads it through text markers.
public protocol ProactivityQuotedText {
    associatedtype Marker
    /// How many blockquotes hold the text at `marker` (WebKit's `AXBlockQuoteLevel` of the element there, which
    /// counts every enclosing blockquote); nil when it cannot be read.
    mutating func quoteLevel(at marker: Marker) -> Int?
    /// The start of the paragraph before `marker` (or of the paragraph `marker` is inside), `marker` itself at the
    /// top of the text; nil when it cannot be read.
    mutating func previousParagraphStart(_ marker: Marker) -> Marker?
    /// No AX call: whether two markers are the same position.
    func same(_ a: Marker, _ b: Marker) -> Bool
    /// The character offset of `marker` in the text (one call); nil when it cannot be read.
    mutating func offset(of marker: Marker) -> Int?
    /// The marker at a character offset (one call): where a read bounded to `maxValueChars` starts; nil when it
    /// cannot be read.
    mutating func marker(atOffset offset: Int) -> Marker?
    /// The text from `start` to `end`; nil when it cannot be read.
    mutating func text(from start: Marker, to end: Marker) -> String?
    /// No AX call: whether the read's time (`ProactivityMailText.budgetSeconds`) is spent. Checked before each step,
    /// so a slow app that answers every call just inside the messaging timeout cannot hold the sensor for 36 of them.
    var spent: Bool { get }
    /// Where all of the text is on screen (`ProactivityMailText.boundsCalls`), bounds only; nil when it cannot be read.
    mutating func textBounds() -> CGRect?
}

public extension ProactivityQuotedText {
    var spent: Bool { false }
    mutating func textBounds() -> CGRect? { nil }
}

/// The Mail path's whole read: the person's text before the caret (or nothing of a quote) and where the body's text is.
public enum ProactivityMailRead: Sendable, Equatable {
    case text(String, bounds: CGRect?)
    case quoted(bounds: CGRect?)
    case failed
    case timedOut
}

public enum ProactivityQuotedTextRead: Sendable, Equatable {
    case text(String)
    /// The caret is inside quoted text (a reply's or forward's original message): nothing is read.
    case quoted
    case failed
    /// The read's time was spent before it ended: nothing is read.
    case timedOut
}

public enum ProactivityMarkedText: Sendable, Equatable {
    case none
    case length(Int)
    case unknown
}

public enum ProactivityMailText {
    /// Paragraphs with text walked back from the caret at most. A blank line (a paragraph of only its line break)
    /// does not count: people press Return a few times between paragraphs.
    public static let maxParagraphs = 8
    /// Paragraphs walked back at most, blank ones included, so the calls stay bounded.
    public static let maxSteps = 32
    /// Worst case per read: 2 calls for the caret's quote level (the element there, its level), 1 for its offset,
    /// 5 per paragraph (its start, whether that is a real position, the element there, its level, its offset), 1 to
    /// bound the start to `maxValueChars` before the caret (the marker there) and 2 for the text (the range, its
    /// string): 2 + 1 + 5 × 32 + 1 + 2 = 166. The Mail path's whole sample adds the focus, the role, the editability
    /// and the batched frame and selection read (4) and the marked text length (1). The hard bound is the time
    /// (`budgetSeconds`); the calls say what it buys.
    public static let maxCalls = 2 + 1 + 5 * maxSteps + 1 + 2
    /// Where the body's text is on screen, for the card to keep clear of it: its first and last markers (one batched
    /// call), their range and its bounds. Bounds only, never words; within the same time.
    public static let boundsCalls = 3
    /// The longest the Mail path may take from its first step (the editability read), whatever each call does inside
    /// the 150 ms messaging timeout (measured in Apple Mail: at most 5.4 ms, P95 1.35 ms). Past it, nothing is read,
    /// a text already read included: at most this plus one call's timeout.
    public static let budgetSeconds = 0.25

    /// The person's own text before the caret: nothing when the caret is in quoted text, and never past the
    /// paragraph where quoted text starts (a reply written below the original); at most `maxParagraphs` paragraphs
    /// and `maxValueChars` (its end). Any read that fails reads nothing.
    public static func beforeCaret<Text: ProactivityQuotedText>(
        _ caret: Text.Marker, in text: inout Text
    ) -> ProactivityQuotedTextRead {
        guard let caretLevel = text.quoteLevel(at: caret) else { return .failed }
        if caretLevel > 0 { return .quoted }
        if text.spent { return .timedOut }
        guard let caretOffset = text.offset(of: caret) else { return .failed }
        var start = caret
        var startOffset = caretOffset
        var paragraphs = 0
        for _ in 0..<maxSteps where paragraphs < maxParagraphs {
            if text.spent { return .timedOut }
            guard let previous = text.previousParagraphStart(start) else { return .failed }
            if text.same(previous, start) { break }
            if text.spent { return .timedOut }
            guard let level = text.quoteLevel(at: previous) else { return .failed }
            if level > 0 { break }
            if text.spent { return .timedOut }
            guard let offset = text.offset(of: previous) else { return .failed }
            // More than its line break: a paragraph with text, which counts toward the limit.
            if startOffset - offset > 1 { paragraphs += 1 }
            start = previous
            startOffset = offset
        }
        if text.spent { return .timedOut }
        // The read itself asks for at most `maxValueChars`: never the whole paragraph or document.
        var from = start
        if caretOffset - startOffset > ProactivitySensor.maxValueChars {
            guard let bounded = text.marker(atOffset: caretOffset - ProactivitySensor.maxValueChars)
            else { return .failed }
            from = bounded
        }
        if text.spent { return .timedOut }
        guard let read = text.text(from: from, to: caret) else { return .failed }
        // A read that ended past the budget is not used either.
        if text.spent { return .timedOut }
        return .text(tail(read))
    }

    /// The whole Mail read: the text before the caret, then where the body's text is. The time is checked once more
    /// after the last call: a read that ended past `budgetSeconds` gives nothing, a text read in time included. Bounds
    /// that cannot be read only leave the card in the body's corner; the text stays.
    public static func read<Text: ProactivityQuotedText>(
        _ caret: Text.Marker, in text: inout Text
    ) -> ProactivityMailRead {
        let before = beforeCaret(caret, in: &text)
        let bounds: CGRect?
        switch before {
        case .failed: return .failed
        case .timedOut: return .timedOut
        case .text, .quoted: bounds = text.spent ? nil : text.textBounds()
        }
        if text.spent { return .timedOut }
        switch before {
        case let .text(value): return .text(value, bounds: bounds)
        default: return .quoted(bounds: bounds)
        }
    }

    /// What the marked text (an input method composing) of a web area is: none, a length, or unknown when its range is
    /// there but its length could not be read (then nothing is read, as for any failed read).
    public static func markedText(rangePresent: Bool, length: Any?) -> ProactivityMarkedText {
        guard rangePresent else { return .none }
        guard let length = length as? Int, length >= 0 else { return .unknown }
        return .length(length)
    }

    /// The last `maxValueChars` UTF-16 units, cut between whole scalars.
    static func tail(_ value: String) -> String {
        if value.utf16.count <= ProactivitySensor.maxValueChars { return value }
        var units = 0
        var scalars: [Unicode.Scalar] = []
        for scalar in value.unicodeScalars.reversed() {
            let width = scalar.utf16.count
            if units + width > ProactivitySensor.maxValueChars { break }
            units += width
            scalars.append(scalar)
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars.reversed())
        return String(view)
    }
}

// MARK: - Window identity

public struct ProactivityCGWindow: Sendable, Equatable {
    public var windowId: Int
    public var ownerPid: Int32
    public var bounds: CGRect
    public var layer: Int
    public init(windowId: Int, ownerPid: Int32, bounds: CGRect, layer: Int = 0) {
        self.windowId = windowId
        self.ownerPid = ownerPid
        self.bounds = bounds
        self.layer = layer
    }

    /// One `CGWindowListCopyWindowInfo` entry; nil when it lacks a number, owner or bounds.
    public init?(info: [String: Any]) {
        guard let number = info[kCGWindowNumber as String] as? Int,
              let pid = info[kCGWindowOwnerPID as String] as? Int,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary)
        else { return nil }
        self.init(
            windowId: number,
            ownerPid: Int32(pid),
            bounds: bounds,
            layer: info[kCGWindowLayer as String] as? Int ?? 0
        )
    }
}

public enum ProactivityWindowMatcher {
    /// Bounds equal within this, to absorb the half-point rounding between AX and CoreGraphics.
    public static let tolerance: CGFloat = 0.5

    /// The CGWindowID of the AX window: the one normal window of `pid` whose bounds equal `axFrame`. Two such
    /// windows, or none, give nil; there is no nearest-frame fallback, so a same-frame sibling is never picked.
    public static func match(pid: Int32, axFrame: CGRect, candidates: [ProactivityCGWindow]) -> Int? {
        let matches = candidates.filter {
            $0.ownerPid == pid && $0.layer == 0 && sameBounds($0.bounds, axFrame)
        }
        return matches.count == 1 ? matches[0].windowId : nil
    }

    static func sameBounds(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}

// MARK: - Screen sharing heuristic

public enum ProactivityScreenSharing {
    /// Owners of on-screen windows that point to this screen being shared or recorded. A heuristic, and honest about
    /// it: owner names need no Screen Recording permission (window titles would), so only processes whose on-screen
    /// windows mostly exist while sharing or recording are listed:
    /// - `ScreenSharingAgent`: someone is viewing or controlling this Mac (macOS Screen Sharing / Remote Management);
    /// - `CptHost`: Zoom's screen-share host process;
    /// - `OBS`: OBS Studio with a window on screen, treated as recording.
    /// Loom is not listed: its menu-bar item is an on-screen window of the same owner whenever it runs.
    /// Meet, Teams and Slack huddles sharing from a browser or the app itself are not visible this way; Main's manual
    /// pause covers them. `screencaptureui` is deliberately not listed: it also owns the thumbnail every screenshot
    /// shows for a few seconds, exactly when the person wants to send that screenshot.
    public static let sharingWindowOwners: Set<String> = ["ScreenSharingAgent", "CptHost", "OBS"]
    /// Session-dictionary keys some macOS versions set while the screen is shared; read when present.
    public static let sessionSharingKeys: [String] = ["CGSSessionScreenIsShared", "kCGSSessionScreenIsShared"]

    public static func isSharing(ownerNames: [String], session: [String: Any] = [:]) -> Bool {
        if sessionSharingKeys.contains(where: { (session[$0] as? Bool) == true }) { return true }
        return ownerNames.contains { sharingWindowOwners.contains($0) }
    }
}

// MARK: - Computer Use activity

public enum ProactivityComputerUse {
    /// A Computer Use run is driving this Mac when another process of this same helper app (the Computer Use daemon)
    /// has a window on screen: the daemon is an accessory app that shows windows (its border, cursor and overlays)
    /// only while it works. The sensor itself never shows one.
    public static func isActive(windowOwners: [(pid: Int32, bundleId: String?)], ownPid: Int32, ownBundleId: String?)
        -> Bool
    {
        guard let ownBundleId else { return false }
        return windowOwners.contains { $0.pid != ownPid && $0.bundleId == ownBundleId }
    }
}

// MARK: - Page origin

public enum ProactivityPageOrigin {
    /// A browser page's `scheme://host[:port]`, lower-case, with path, query, fragment and user info dropped; nil for
    /// anything that is not an http or https URL with a host. It never leaves Main and is never logged.
    public static func normalize(_ raw: String) -> String? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              !host.contains(where: { $0 == "/" || $0 == "?" || $0 == "#" || $0.isWhitespace })
        else { return nil }
        let hostPart = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let origin = components.port.map { "\(scheme)://\(hostPart):\($0)" } ?? "\(scheme)://\(hostPart)"
        return origin.utf8.count <= 300 ? origin : nil
    }
}

/// What a window's `AXDocument` (or resolved browser `AXWebArea` `AXURL`) says, by kind: a local file's path; or,
/// in a browser, its page's origin (for the person's exclusions) and, on allowed anchor hosts, its URL (for lanes T
/// and R). Rejects control characters BEFORE trimming, uniformly rejects userinfo (`@` in authority) on both ASCII
/// and non-ASCII paths, and safely percent-encodes non-ASCII path/query/fragment scalars on valid `https://` URLs.
public enum ProactivityWindowDocument {
    public static func read(
        _ document: String?, isBrowser: Bool
    ) -> (documentPath: String?, pageOrigin: String?, anchorUrl: String?) {
        let parsed = readWithExclusion(document, isBrowser: isBrowser)
        return (parsed.documentPath, parsed.pageOrigin, parsed.anchorUrl)
    }

    /// Parses a window's `AXDocument` or browser `AXWebArea` `AXURL`, checking raw `percentEncodedPath` BEFORE
    /// `anchorUrl` normalization/dropping so explicit-port or overlong URLs with forbidden path encodings (`%2f`,
    /// `%2e`, `%00`) or `..` segments NEVER downgrade to an authorized `pageOrigin` with `anchorUrl == nil`, while
    /// still preserving `exclusionOrigin` for deny-only site-exclusion checks.
    public static func readWithExclusion(
        _ document: String?, isBrowser: Bool
    ) -> (documentPath: String?, pageOrigin: String?, anchorUrl: String?, exclusionOrigin: String?) {
        guard let document, !containsControlChar(document) else { return (nil, nil, nil, nil) }
        let trimmed = document.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return (nil, nil, nil, nil) }
        if let url = URL(string: trimmed), url.isFileURL {
            return (url.path, nil, nil, nil)
        }
        guard isBrowser else { return (nil, nil, nil, nil) }
        guard !authorityContainsUserinfo(trimmed) else { return (nil, nil, nil, nil) }
        let candidate: String
        if !trimmed.allSatisfy(\.isASCII) || URL(string: trimmed) == nil || URLComponents(string: trimmed) == nil {
            guard let escaped = sanitizeNonASCIIHttpsURL(trimmed) else { return (nil, nil, nil, nil) }
            candidate = escaped
        } else {
            candidate = trimmed
        }
        let origin = ProactivityPageOrigin.normalize(candidate)
        if let components = URLComponents(string: candidate),
           ProactivityComposerPolicy.hasForbiddenEncodedPath(components)
        {
            return (nil, nil, nil, origin)
        }
        return (nil, origin, ProactivityAnchorURL.normalize(candidate), origin)
    }

    private static func containsControlChar(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    internal static func authorityContainsUserinfo(_ raw: String) -> Bool {
        guard let schemeRange = raw.range(of: "://") else { return false }
        let afterScheme = raw[schemeRange.upperBound...]
        let splitIdx = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        return afterScheme[..<splitIdx].contains("@")
    }

    /// Safely percent-encodes non-ASCII scalars in the path/query/fragment of a credential-free `https://` URL.
    /// Rejects non-https schemes, userinfo (`@` in authority), non-ASCII hosts, control characters, and overlong URLs.
    static func sanitizeNonASCIIHttpsURL(_ raw: String) -> String? {
        guard raw.utf8.count <= ProactivityAnchorURL.maxBytes, !containsControlChar(raw) else { return nil }
        let schemeLen = "https://".count
        guard raw.count > schemeLen, raw.prefix(schemeLen).lowercased() == "https://" else { return nil }
        let afterScheme = raw.dropFirst(schemeLen)
        let splitIdx = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<splitIdx]
        guard !authority.isEmpty,
              authority.allSatisfy({ $0.isASCII && !$0.isWhitespace }),
              !authority.contains("@")
        else { return nil }
        let rest = afterScheme[splitIdx...]
        var out = "https://" + authority
        out.reserveCapacity(raw.utf8.count + 32)
        for scalar in rest.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return nil }
            if scalar.isASCII && scalar != " " {
                out.unicodeScalars.append(scalar)
            } else {
                for byte in String(scalar).utf8 {
                    out.append(String(format: "%%%02X", byte))
                }
            }
            if out.utf8.count > ProactivityAnchorURL.maxBytes { return nil }
        }
        guard URLComponents(string: out) != nil else { return nil }
        return out
    }
}

// MARK: - Bounded Browser Privacy, URL Resolution, and Table Reading

/// Tri-state outcome of bounded browser private-window chrome inspection: `.indeterminate` fails closed.
public enum ProactivityPrivacyCheckResult: Sendable, Equatable {
    case normal
    case privateWindow
    case indeterminate
}

/// Bounded cache (max 16 entries) for immutable browser private/incognito window verdicts, matched by caller-supplied
/// `sameWindow` (e.g. `CFEqual` for `AXUIElement`).
/// - Caches ONLY definite `.privateWindow` or non-empty-tree `.normal` outcomes.
/// - Cold trees (`cacheNormal == false`, e.g. 0 inspected children before AX activation) are NEVER cached as `.normal`.
/// - `.indeterminate` (error/timeout/truncation) is NEVER cached and invalidates any prior entry for that window.
/// - `bypassCache == true` forces a live scan.
/// - Never caches `documentURL`, `focusedElement`, or `allowSelection`.
/// - Cleared on PID switch, app deactivation, AX activation, or policy reset.
public struct ProactivityPrivateWindowCache<Window> {
    public static var maxEntries: Int { 16 }
    private var pid: pid_t = 0
    private var entries: [(window: Window, isPrivate: Bool)] = []

    public init() {}

    public var count: Int { entries.count }

    public mutating func clear() {
        pid = 0
        entries.removeAll()
    }

    public mutating func syncPid(_ currentPid: pid_t) {
        if pid != currentPid {
            pid = currentPid
            entries.removeAll()
        }
    }

    public func lookup(
        _ window: Window, pid currentPid: pid_t, sameWindow: (Window, Window) -> Bool
    ) -> Bool? {
        guard pid == currentPid else { return nil }
        return entries.first(where: { sameWindow($0.window, window) })?.isPrivate
    }

    public mutating func invalidate(
        _ window: Window, pid currentPid: pid_t, sameWindow: (Window, Window) -> Bool
    ) {
        guard pid == currentPid else { return }
        entries.removeAll(where: { sameWindow($0.window, window) })
    }

    public mutating func record(
        _ window: Window, pid currentPid: pid_t, result: ProactivityPrivacyCheckResult,
        cacheNormal: Bool = true,
        sameWindow: (Window, Window) -> Bool
    ) {
        syncPid(currentPid)
        // Monotonic privacy invariant: once a window is confirmed .privateWindow for this PID, never downgrade or invalidate it.
        if let existing = lookup(window, pid: currentPid, sameWindow: sameWindow), existing {
            return
        }
        let isPrivate: Bool
        switch result {
        case .normal:
            guard cacheNormal else {
                invalidate(window, pid: currentPid, sameWindow: sameWindow)
                return
            }
            isPrivate = false
        case .privateWindow:
            isPrivate = true
        case .indeterminate:
            invalidate(window, pid: currentPid, sameWindow: sameWindow)
            return
        }
        if let idx = entries.firstIndex(where: { sameWindow($0.window, window) }) {
            entries[idx].isPrivate = isPrivate
            return
        }
        if entries.count >= Self.maxEntries {
            entries.removeFirst()
        }
        entries.append((window: window, isPrivate: isPrivate))
    }

    public mutating func check(
        _ window: Window, pid currentPid: pid_t,
        bypassCache: Bool = false,
        sameWindow: (Window, Window) -> Bool,
        scan: () -> (result: ProactivityPrivacyCheckResult, inspectedChildren: Int)
    ) -> ProactivityPrivacyCheckResult {
        syncPid(currentPid)
        let prior = lookup(window, pid: currentPid, sameWindow: sameWindow)
        if !bypassCache, let prior {
            return prior ? .privateWindow : .normal
        }
        let outcome = scan()
        // Monotonic privacy invariant: a confirmed .privateWindow for this PID + CFEqual window is immutable
        // and cannot be downgraded by weak/empty/indeterminate rescan evidence even under bypassCache.
        if prior == true {
            return .privateWindow
        }
        record(
            window,
            pid: currentPid,
            result: outcome.result,
            cacheNormal: outcome.inspectedChildren > 0,
            sameWindow: sameWindow
        )
        return outcome.result
    }
}

/// Role and chrome labels read from a single browser chrome AX node.
public struct ProactivityBrowserChromeNode: Sendable, Equatable {
    public var role: String?
    public var labels: [String]
    public init(role: String?, labels: [String] = []) {
        self.role = role
        self.labels = labels
    }
}

/// Pure, bounded tree traversals for Chromium browser privacy detection and `AXWebArea` URL resolution.
public enum ProactivityBrowserPrivacy {
    public static let privateChromeMaxDepth = 3
    public static let privateChromeMaxVisited = 128
    public static let privateChromeMaxChildren = 64

    public static let urlAncestorMaxDepth = 12
    public static let urlBfsMaxDepth = 6
    public static let urlBfsMaxVisited = 48
    public static let urlBfsMaxChildren = 16
    public static let urlBfsBudgetSeconds = 0.1

    public static func isPrivateTitle(_ title: String?) -> Bool {
        let lower = (title ?? "").lowercased()
        return ProactivitySensor.privateWindowTitleMarkers.contains(where: { lower.contains($0) })
    }

    public static func matchesPrivateChromeLabel(_ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        let lower = text.lowercased()
        return ProactivitySensor.privateChromeMarkers.contains(where: { lower.contains($0) })
    }

    /// Roles skipped during private-chrome inspection because they hold untrusted page content, tab titles,
    /// bookmark/sidebar lists, or menus.
    public static let privateChromeSkippedRoles: Set<String> = [
        ProactivitySensor.webAreaRole, "AXTabGroup", "AXTab", "AXRadioButton",
        "AXMenuBar", "AXMenu", "AXScrollArea", "AXList", "AXOutline",
    ]

    /// Bounded shallow BFS over browser window chrome (`depth <= 3`, `visited <= 128`, max 64 children per container)
    /// to detect incognito/private windows even when macOS Chrome omits "Incognito" from the window title.
    /// Returns `.indeterminate` (fail-closed) on timeout, AX read error, or incomplete scan truncation.
    /// Never descends into `AXWebArea`, tab bars (`AXTabGroup`/`AXTab`/`AXRadioButton`), menus (`AXMenuBar`/`AXMenu`),
    /// or scrollable bookmark/sidebar containers (`AXScrollArea`/`AXList`/`AXOutline`).
    public static func detectPrivateChrome<Node>(
        root: Node,
        inspect: (Node) -> ProactivityBrowserChromeNode?,
        children: (Node) -> [Node]?,
        maxDepth: Int = privateChromeMaxDepth,
        maxVisited: Int = privateChromeMaxVisited,
        maxChildren: Int = privateChromeMaxChildren,
        isExpired: () -> Bool = { false }
    ) -> ProactivityPrivacyCheckResult {
        detectPrivateChromeWithEvidence(
            root: root,
            inspect: inspect,
            children: children,
            maxDepth: maxDepth,
            maxVisited: maxVisited,
            maxChildren: maxChildren,
            isExpired: isExpired
        ).result
    }

    /// Same bounded BFS as `detectPrivateChrome`, also returning `inspectedChildren` (number of non-root chrome
    /// nodes inspected) so callers never cache `.normal` for a cold/empty AX tree (`inspectedChildren == 0`).
    public static func detectPrivateChromeWithEvidence<Node>(
        root: Node,
        inspect: (Node) -> ProactivityBrowserChromeNode?,
        children: (Node) -> [Node]?,
        maxDepth: Int = privateChromeMaxDepth,
        maxVisited: Int = privateChromeMaxVisited,
        maxChildren: Int = privateChromeMaxChildren,
        isExpired: () -> Bool = { false }
    ) -> (result: ProactivityPrivacyCheckResult, inspectedChildren: Int) {
        var queue: [(Node, Int)] = [(root, 0)]
        var idx = 0
        var truncated = false
        var inspectedChildren = 0
        while idx < queue.count {
            if isExpired() { return (.indeterminate, inspectedChildren) }
            if idx >= maxVisited { return (.indeterminate, inspectedChildren) }
            let (node, depth) = queue[idx]
            idx += 1
            guard let info = inspect(node) else { return (.indeterminate, inspectedChildren) }
            if isExpired() { return (.indeterminate, inspectedChildren) }
            guard let nodeRole = info.role, !nodeRole.isEmpty else { return (.indeterminate, inspectedChildren) }
            if privateChromeSkippedRoles.contains(nodeRole) { continue }
            if depth > 0 { inspectedChildren += 1 }
            if depth > 0, info.labels.contains(where: matchesPrivateChromeLabel) {
                return (.privateWindow, inspectedChildren)
            }
            if depth < maxDepth {
                guard let kids = children(node) else { return (.indeterminate, inspectedChildren) }
                if isExpired() { return (.indeterminate, inspectedChildren) }
                if kids.count > maxChildren { truncated = true }
                for kid in kids.prefix(maxChildren) {
                    if queue.count >= maxVisited {
                        truncated = true
                        break
                    }
                    queue.append((kid, depth + 1))
                }
            }
        }
        return (truncated ? .indeterminate : .normal, inspectedChildren)
    }

    /// Resolves the active `AXWebArea` URL strictly bound to `focused` for positive document authorization:
    /// Walks up from `focused` (`0...urlAncestorMaxDepth`), checking `isExpired()` at every step.
    /// Fails closed (`nil`) on missing/empty role, missing parent, depth overflow, missing/mismatched `ownerWindow`,
    /// or empty/unreadable `AXURL`. NEVER falls back to `windowDocument` or BFS.
    public static func resolveBoundFocusWebAreaURL<Node>(
        focused: Node,
        window: Node,
        role: (Node) -> String?,
        parent: (Node) -> Node?,
        url: (Node) -> String?,
        ownerWindow: (Node) -> Node?,
        sameWindow: (Node, Node) -> Bool,
        isExpired: () -> Bool = { false }
    ) -> String? {
        var cur = focused
        for _ in 0...urlAncestorMaxDepth {
            if isExpired() { return nil }
            guard let r = role(cur), !r.isEmpty else { return nil }
            if r == ProactivitySensor.webAreaRole {
                if isExpired() { return nil }
                guard let owner = ownerWindow(cur), sameWindow(owner, window) else { return nil }
                if isExpired() { return nil }
                let found = url(cur)
                return (found?.isEmpty == false) ? found : nil
            }
            if isExpired() { return nil }
            guard let next = parent(cur) else { return nil }
            cur = next
        }
        return nil
    }

    /// Resolves a window-level browser URL strictly for exclusion evidence and `focused == nil` non-content metadata.
    /// NEVER used to authorize document roles, values, selections, or fullscreen reading.
    /// In BFS, any candidate `AXWebArea` MUST have a non-nil `ownerWindow` matching `window` (`owner == nil` is skipped).
    public static func resolveWindowMetadataURL<Node>(
        window: Node,
        windowDocument: String? = nil,
        role: (Node) -> String?,
        url: (Node) -> String?,
        children: (Node) -> [Node],
        ownerWindow: (Node) -> Node?,
        sameWindow: (Node, Node) -> Bool,
        isExpired: () -> Bool = { false }
    ) -> String? {
        if let windowDocument, !windowDocument.isEmpty {
            return windowDocument
        }
        var queue: [(Node, Int)] = [(window, 0)]
        var idx = 0
        while idx < queue.count, idx < urlBfsMaxVisited {
            if isExpired() { return nil }
            let (node, depth) = queue[idx]
            idx += 1
            if role(node) == ProactivitySensor.webAreaRole {
                if isExpired() { return nil }
                guard let owner = ownerWindow(node), sameWindow(owner, window) else { continue }
                if isExpired() { return nil }
                if let found = url(node), !found.isEmpty { return found }
                continue
            }
            if depth < urlBfsMaxDepth {
                if isExpired() { return nil }
                for kid in children(node).prefix(urlBfsMaxChildren) where queue.count < urlBfsMaxVisited {
                    queue.append((kid, depth + 1))
                }
            }
        }
        return nil
    }
}

/// Bounded, two-phase `AXTable` -> Markdown pipe-table extractor for verified allowlisted browser document pages.
/// Phase 1 reads ONLY role/subrole; blocked or unknown subtrees are pruned with ZERO text/value reads.
public enum ProactivityTableReader {
    public static let maxRows = 12
    public static let maxCols = 8
    public static let maxUTF8Bytes = 2_000
    public static let maxAncestorDepth = 6
    public static let maxCellDepth = 4
    public static let maxCellNodes = 8
    public static let maxTotalNodes = 128
    public static let budgetSeconds = 0.1

    /// Explicit allowlist of roles permitted during table traversal.
    public static let allowedRoles: Set<String> = [
        "AXTable", "AXRow", "AXCell", "AXStaticText", "AXTextArea",
        "AXTextField", "AXGroup", "AXHeading", "AXLink", "AXList",
    ]
    /// Explicitly blocked roles whose subtrees are pruned immediately with zero text reads.
    public static let blockedRoles: Set<String> = [
        "AXSecureTextField", "AXSearchField", "AXComboBox",
    ]
    /// Subset of `allowedRoles` eligible for Phase 2 text/value extraction.
    public static let textReadableRoles: Set<String> = [
        "AXStaticText", "AXTextArea", "AXTextField", "AXHeading", "AXLink", "AXCell",
    ]

    public static func isAllowedRole(_ role: String?, subrole: String?) -> Bool {
        guard let role, !role.isEmpty else { return false }
        if ProactivitySafeReadOrder.isSecure(role: role, subrole: subrole) { return false }
        if ProactivitySafeReadOrder.isBlockedInputControl(role: role, subrole: subrole) { return false }
        return allowedRoles.contains(role)
    }

    public static func isTextReadableRole(_ role: String?) -> Bool {
        guard let role else { return false }
        return textReadableRoles.contains(role)
    }

    /// Returns true when `node` or an ancestor within `maxDepth` hops has a table role (`AXCell`/`AXRow`/`AXTable`).
    /// Checks `isExpired()` before every AX callback.
    public static func hasTableAncestor<Node>(
        from node: Node,
        maxDepth: Int = 2,
        role: (Node) -> String?,
        parent: (Node) -> Node?,
        isExpired: () -> Bool = { false }
    ) -> Bool {
        var cur: Node? = node
        for _ in 0...maxDepth {
            if isExpired() { return false }
            guard let candidate = cur else { return false }
            if let r = role(candidate), ProactivitySensor.browserTableRoles.contains(r) {
                return true
            }
            if isExpired() { return false }
            cur = parent(candidate)
        }
        return false
    }

    /// Two-phase bounded table read:
    /// - Phase 1 (`readRole`): reads ONLY `[AXRole, AXSubrole]`. Any blocked/unknown role immediately prunes its
    ///   entire subtree without calling `readText` or `children`.
    /// - Phase 2 (`readText`): called ONLY for nodes that passed `isAllowedRole` AND `isTextReadableRole`.
    public static func readMarkdownTable<Node>(
        from focused: Node,
        readRole: (Node) -> ProactivityRoleRead?,
        readText: (Node) -> String?,
        parent: (Node) -> Node?,
        rows: (Node) -> [Node],
        children: (Node) -> [Node],
        maxTotalNodes: Int = maxTotalNodes,
        isExpired: () -> Bool = { false }
    ) -> String? {
        guard !isExpired() else { return nil }
        var visitedNodes = 0
        func inspectRole(_ node: Node) -> ProactivityRoleRead? {
            guard !isExpired(), visitedNodes < maxTotalNodes else { return nil }
            visitedNodes += 1
            return readRole(node)
        }

        var tableNode: Node?
        var focusedRole: String?
        var cur: Node? = focused
        for hop in 0...maxAncestorDepth {
            guard let node = cur, let roleInfo = inspectRole(node) else { break }
            guard isAllowedRole(roleInfo.role, subrole: roleInfo.subrole) else { return nil }
            if hop == 0 { focusedRole = roleInfo.role }
            if roleInfo.role == "AXTable" {
                tableNode = node
                break
            }
            if isExpired() { return nil }
            cur = parent(node)
        }
        guard !isExpired(), visitedNodes < maxTotalNodes else { return nil }

        let rowNodes: [Node]
        if let table = tableNode {
            if isExpired() { return nil }
            let direct = rows(table)
            if !direct.isEmpty {
                rowNodes = Array(direct.prefix(maxRows))
            } else {
                if isExpired() { return nil }
                var foundRows: [Node] = []
                for child in children(table) {
                    guard let roleInfo = inspectRole(child) else { break }
                    if roleInfo.role == "AXRow" && isAllowedRole(roleInfo.role, subrole: roleInfo.subrole) {
                        foundRows.append(child)
                        if foundRows.count >= maxRows { break }
                    }
                }
                rowNodes = foundRows
            }
        } else if focusedRole == "AXRow" || focusedRole == "AXCell" {
            rowNodes = [focused]
        } else {
            return nil
        }

        var lines: [String] = []
        var totalBytes = 0
        var headerEmitted = false

        for row in rowNodes {
            guard !isExpired(), visitedNodes < maxTotalNodes, let rowRole = inspectRole(row) else { break }
            guard isAllowedRole(rowRole.role, subrole: rowRole.subrole) else { continue }
            let rawCells: [(Node, ProactivityRoleRead)]
            if rowRole.role == "AXCell" {
                rawCells = [(row, rowRole)]
            } else {
                if isExpired() { break }
                var cellEntries: [(Node, ProactivityRoleRead)] = []
                var fallbackEntries: [(Node, ProactivityRoleRead)] = []
                for kid in children(row) {
                    guard !isExpired(), visitedNodes < maxTotalNodes, let kidRole = inspectRole(kid) else { break }
                    guard isAllowedRole(kidRole.role, subrole: kidRole.subrole) else { continue }
                    if kidRole.role == "AXCell" {
                        cellEntries.append((kid, kidRole))
                        if cellEntries.count >= maxCols { break }
                    } else if fallbackEntries.count < maxCols {
                        fallbackEntries.append((kid, kidRole))
                    }
                }
                rawCells = cellEntries.isEmpty ? fallbackEntries : cellEntries
            }
            guard !rawCells.isEmpty else { continue }
            var formattedCells: [String] = []
            formattedCells.reserveCapacity(rawCells.count)
            var interrupted = false
            for (cell, cellRole) in rawCells {
                if isExpired() || visitedNodes >= maxTotalNodes {
                    interrupted = true
                    break
                }
                formattedCells.append(extractCellText(
                    cell, rootRole: cellRole, inspectRole: inspectRole, readText: readText,
                    children: children, isExpired: isExpired
                ))
            }
            if interrupted && formattedCells.count < rawCells.count { break }
            guard formattedCells.contains(where: { !$0.isEmpty }) else { continue }
            let line = "| " + formattedCells.joined(separator: " | ") + " |"
            let needed = line.utf8.count + (lines.isEmpty ? 0 : 1)
            if totalBytes + needed > maxUTF8Bytes {
                if lines.isEmpty {
                    let clipped = truncateUTF8(line, maxBytes: maxUTF8Bytes)
                    return clipped.isEmpty ? nil : clipped
                }
                break
            }
            lines.append(line)
            totalBytes += needed
            if !headerEmitted {
                headerEmitted = true
                let sep = "| " + Array(repeating: "---", count: formattedCells.count).joined(separator: " | ") + " |"
                let sepNeeded = sep.utf8.count + 1
                if totalBytes + sepNeeded <= maxUTF8Bytes {
                    lines.append(sep)
                    totalBytes += sepNeeded
                }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func extractCellText<Node>(
        _ root: Node,
        rootRole: ProactivityRoleRead,
        inspectRole: (Node) -> ProactivityRoleRead?,
        readText: (Node) -> String?,
        children: (Node) -> [Node],
        isExpired: () -> Bool
    ) -> String {
        guard isAllowedRole(rootRole.role, subrole: rootRole.subrole) else { return "" }
        var parts: [String] = []
        if isTextReadableRole(rootRole.role), !isExpired(), let t = readText(root), !t.isEmpty {
            let cleaned = cleanCellFragment(t)
            if !cleaned.isEmpty { parts.append(cleaned) }
        }
        if isExpired() { return parts.joined(separator: " ") }
        var queue: [(Node, Int)] = []
        for kid in children(root).prefix(maxCellNodes) {
            queue.append((kid, 1))
        }
        var idx = 0
        var cellVisited = 1
        while idx < queue.count, cellVisited < maxCellNodes {
            if isExpired() { break }
            let (node, depth) = queue[idx]
            idx += 1
            guard let roleInfo = inspectRole(node) else { break }
            cellVisited += 1
            // Phase 1 gate: prune blocked or unknown role subtrees with ZERO text or children reads.
            guard isAllowedRole(roleInfo.role, subrole: roleInfo.subrole) else { continue }
            if isTextReadableRole(roleInfo.role), !isExpired(), let t = readText(node), !t.isEmpty {
                let cleaned = cleanCellFragment(t)
                if !cleaned.isEmpty { parts.append(cleaned) }
            }
            if depth < maxCellDepth, !isExpired() {
                for kid in children(node) where queue.count < maxCellNodes {
                    queue.append((kid, depth + 1))
                }
            }
        }
        return parts.joined(separator: " ")
    }

    private static func cleanCellFragment(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D {
                scalars.append(" ")
            } else if v < 0x20 || v == 0x7F {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
            .replacingOccurrences(of: "|", with: "\\|")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        if value.utf8.count <= maxBytes { return value }
        var bytes = 0
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            let w = scalar.utf8.count
            if bytes + w > maxBytes { break }
            bytes += w
            scalars.append(scalar)
        }
        return String(scalars)
    }
}

/// Lanes T and R use the focused tab's URL to distinguish discussions on the same site (REQ-TR-01).
/// Read only the window's `AXDocument`. Never read page text or log the URL.
public enum ProactivityAnchorURL {
    public static let maxBytes = 2048
    static let exactHosts: Set<String> = [
        "github.com", "linear.app", "notion.so", "www.notion.so", "docs.google.com", "drive.google.com",
        "mail.google.com", "outlook.office.com", "outlook.office365.com", "outlook.live.com",
    ]

    /// Only Gmail uses the fragment to identify the thread. Main validates each provider's route.
    public static func normalize(_ raw: String) -> String? {
        guard raw.utf8.count <= maxBytes else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil, components.port == nil,
              let host = components.host?.lowercased(), isAnchorHost(host)
        else { return nil }
        // Require a literal ASCII host even when Foundation decodes escapes or maps Unicode to ASCII.
        let authority = trimmed.dropFirst("https://".count).prefix { !"/?#".contains($0) }
        guard authority.allSatisfy(\.isASCII), authority.lowercased() == host else { return nil }
        components.scheme = "https"
        components.host = host
        if host != "mail.google.com" { components.fragment = nil }
        guard let url = components.string, url.utf8.count <= maxBytes else { return nil }
        return url
    }

    static func isAnchorHost(_ host: String) -> Bool {
        if exactHosts.contains(host) { return true }
        // Keep the single workspace label in sync with SUITE_HOST and SLACK_HOST in anchor-trigger.ts.
        let workspace = /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.(?:slack\.com|feishu\.cn|larksuite\.com)/
        return host.wholeMatch(of: workspace) != nil
    }

    /// Whether a focus with this veto may name its anchor. Lane F's value vetoes that say only "no composer here"
    /// (a page, not a draft box) still name it; every privacy veto (a private, excluded, full-screen or unjudgeable
    /// window, a secure field, a locked or shared screen, a blocked app, denied Accessibility) names nothing.
    public static func mayCarry(veto: ProactivitySensorVeto?) -> Bool {
        switch veto {
        case nil, .notAllowlisted?, .noFocus?, .imeComposing?: return true
        default: return false
        }
    }
}

// MARK: - Clipboard snapshot

public enum ProactivityClipboardPollAction: Sendable, Equatable { case ignore, syncCountOnly, inspect }

public enum ProactivityClipboardSnapshot {
    /// The most clipboard bytes the sensor keeps in memory for one paste; a larger clipboard is not snapshotted and
    /// the paste is refused rather than lose the person's clipboard.
    public static let maxBytes = 32 * 1024 * 1024
    public static let internalRestoreType = "surf.comma.proactivity.clipboard-restore"
    /// Types whose presence makes an item secret or short-lived. The sensor never copies such an item, and so never
    /// replaces a clipboard holding one: restoring without it would lose the person's secret.
    public static let excludedTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
    ]

    public static func pollAction(changeCount: Int, ownWrites: Set<Int>, types: Set<String>) -> ProactivityClipboardPollAction {
        if ownWrites.contains(changeCount) { return .ignore }
        return types.contains(internalRestoreType) ? .syncCountOnly : .inspect
    }

    static func isSensitive(_ type: String) -> Bool {
        excludedTypes.contains(type) || type.lowercased().contains("password")
    }

    /// True when any item carries a secret or short-lived type: judged from the types alone, before any data is read,
    /// so a password's bytes are never brought into this process.
    public static func holdsSensitive(_ itemTypes: [[String]]) -> Bool {
        itemTypes.contains { types in types.contains(where: isSensitive) }
    }

    /// The whole clipboard to keep for the restore, or nil when it may not be replaced at all: it holds a secret or
    /// short-lived item, or it is over `maxBytes`. A nil refuses the paste and leaves the clipboard untouched.
    public static func filter(
        _ items: [[(type: String, data: Data)]], maxBytes: Int = maxBytes
    ) -> [[(type: String, data: Data)]]? {
        if items.contains(where: { item in item.contains { isSensitive($0.type) } }) { return nil }
        let total = items.reduce(0) { sum, item in sum + item.reduce(0) { $0 + $1.data.count } }
        return total <= maxBytes ? items : nil
    }
}

// MARK: - Wire

public enum ProactivityWindowCachePolicy {
    public static let ttlNanoseconds: UInt64 = 1_000_000_000
    /// Notifications that must invalidate `windowCache` immediately (including `AXTitleChanged` on browser tab switch).
    public static let invalidatingNotifications: Set<String> = [
        "AXTitleChanged", "AXFocusedWindowChanged", "AXMainWindowChanged",
        "AXWindowMoved", "AXWindowResized", "AXFocusedUIElementChanged",
    ]
    /// Browsers NEVER reuse cached `windowCache` metadata (title/URL/origin/frame) to eliminate cross-tab TOCTOU.
    /// Immutable window-level private/incognito chrome verdicts are cached separately in `ProactivityPrivateWindowCache`.
    public static func shouldCache(_ info: ProactivityWindowInfo, isBrowser: Bool = false) -> Bool {
        if isBrowser { return false }
        return info.windowId != nil && info.frame != nil
    }
    public static func shouldReuse(cachedPid: pid_t, requestPid: pid_t, cachedAtUptimeNs: UInt64, nowUptimeNs: UInt64) -> Bool {
        cachedPid == requestPid && nowUptimeNs >= cachedAtUptimeNs && (nowUptimeNs - cachedAtUptimeNs) < ttlNanoseconds
    }
    public static func shouldInvalidate(forNotification notification: String) -> Bool {
        invalidatingNotifications.contains(notification)
    }
}

public struct ProactivityWindowInfo: Sendable, Equatable {
    public var windowId: Int?
    public var title: String?
    public var frame: CGRect?
    public var documentPath: String?
    /// A browser page's normalized origin (`ProactivityPageOrigin`); nil elsewhere.
    public var pageOrigin: String?
    /// A browser page's URL on an anchor host (`ProactivityAnchorURL`); nil elsewhere.
    public var anchorUrl: String?
    public var fullscreen: Bool
    /// The window's title and full-screen state were read without an Accessibility error. When false nothing about
    /// the window can be judged, so no value is read (never sent).
    public var metadataTrusted: Bool = true
    /// Detected as a private/incognito window via title or bounded browser chrome inspection (never sent).
    public var isPrivateWindow: Bool = false
    /// Internal-only deny evidence (e.g., window `AXDocument` origin and bound focus origin) used exclusively for
    /// site-exclusion checks; never serialized on the wire and never used to authorize reads.
    public var exclusionOrigins: [String] = []
    public init(
        windowId: Int?, title: String?, frame: CGRect?, documentPath: String?, pageOrigin: String? = nil,
        anchorUrl: String? = nil, fullscreen: Bool, metadataTrusted: Bool = true, isPrivateWindow: Bool = false,
        exclusionOrigins: [String] = []
    ) {
        self.metadataTrusted = metadataTrusted
        self.isPrivateWindow = isPrivateWindow
        self.exclusionOrigins = exclusionOrigins
        self.anchorUrl = anchorUrl
        self.windowId = windowId
        self.title = title
        self.frame = frame
        self.documentPath = documentPath
        self.pageOrigin = pageOrigin
        self.fullscreen = fullscreen
    }
}

public struct ProactivityAppInfo: Sendable, Equatable {
    public var bundleId: String
    public var name: String
    public var pid: Int32
    /// `CFBundleShortVersionString`, for a paste adapter's verified version range.
    public var appVersion: String?
    public init(bundleId: String, name: String, pid: Int32, appVersion: String? = nil) {
        self.bundleId = bundleId
        self.name = name
        self.pid = pid
        self.appVersion = appVersion
    }
}

/// What the paste needs of the system once the file is on the clipboard.
public protocol ProactivityPasteTarget {
    /// The focused window's number and the focused element's identity in the card's app, read now (not cached);
    /// nil when either cannot be read.
    mutating func liveTarget() -> (windowId: Int?, elementHash: Int?)
    /// The clipboard's change count now.
    mutating func clipboardChangeCount() -> Int
    /// ⌘V to the card's app, once.
    mutating func postCommandV()
    /// Puts back the clipboard the paste saved.
    mutating func restoreClipboard()
}

public enum ProactivityPasteOutcome: Sendable, Equatable {
    case posted
    /// Another field or window has the focus: no ⌘V; the saved clipboard went back if it was still the paste's.
    case focusMoved
    /// Someone copied after the paste wrote the file: no ⌘V, and the clipboard, theirs now, is left alone.
    case clipboardMoved
}

public enum ProactivityPaste {
    /// The last step, once the file is on the clipboard (`writtenChangeCount`). The focus is read again (another
    /// field of the same app focused meanwhile gets nothing: its notification queues behind this paste), and the
    /// clipboard must still hold the paste's file, checked after those reads and once more right before ⌘V. A copy
    /// made meanwhile is never pasted and never overwritten.
    public static func post<Target: ProactivityPasteTarget>(
        to target: inout Target, windowId: Int, elementHash: Int, writtenChangeCount: Int
    ) -> ProactivityPasteOutcome {
        let live = target.liveTarget()
        guard target.clipboardChangeCount() == writtenChangeCount else { return .clipboardMoved }
        guard live.windowId == windowId, live.elementHash == elementHash else {
            _ = restoreIfStillOurs(&target, writtenChangeCount: writtenChangeCount)
            return .focusMoved
        }
        guard target.clipboardChangeCount() == writtenChangeCount else { return .clipboardMoved }
        target.postCommandV()
        return .posted
    }

    /// Puts the saved clipboard back only while it still holds what the paste wrote (`writtenChangeCount`): after a
    /// paste given up, or after one confirmed in the draft. A copy made since stays. True when it was put back.
    public static func restoreIfStillOurs<Target: ProactivityPasteTarget>(
        _ target: inout Target, writtenChangeCount: Int
    ) -> Bool {
        guard target.clipboardChangeCount() == writtenChangeCount else { return false }
        target.restoreClipboard()
        return true
    }
}

/// The focus epoch: it moves when the person moves the focus to another element, window or app. A focus notification
/// for the element that already has the focus is no move: WebKit posts `AXFocusedUIElementChanged` for Mail's message
/// body on each new paragraph, and counting it would take the card away while the person keeps writing.
public struct ProactivityFocusEpoch {
    public private(set) var value = 0
    /// A focus notification came and no sample has read the focused element since.
    public private(set) var pending = false
    private var last: AnyHashable?

    public init() {}

    /// A focus notification: a move unless the next read finds the same element focused.
    public mutating func noteFocusNotification() { pending = true }

    /// A focus notification, with the focused element's identity read at once (one call, never its value): whether
    /// the focus moved (another element, or none read). Main is told before the new element is read, so a card goes
    /// at once; the same element (Mail's body on a new paragraph) is no move.
    public mutating func observeNotification(focused: AnyHashable?) -> Bool {
        let before = value
        pending = true
        settle(focused: focused)
        return value != before
    }

    /// Another app is active: always a move.
    public mutating func moveNow() {
        value += 1
        pending = false
        last = nil
    }

    /// A read of the focused element (`nil`: none, or not read). A pending notification is a move unless the same
    /// element is still focused.
    public mutating func settle(focused: AnyHashable?) {
        if pending, focused == nil || focused != last { value += 1 }
        pending = false
        last = focused
    }
}

public struct ProactivityFocus: Sendable, Equatable {
    public var requestId: String?
    public var seq: Int
    public var app: ProactivityAppInfo?
    public var window: ProactivityWindowInfo?
    public var element: ProactivityElementSample?
    public var cjkInputSource: Bool
    /// Moves on every focused-element, focused-window or main-window change and app activation.
    public var focusChangeEpoch: Int
    /// `CFHash` of the focused element, masked to 53 bits so JavaScript reads it exactly; nil without one.
    public var elementHash: Int?
    public var veto: ProactivitySensorVeto?

    public init(
        requestId: String? = nil,
        seq: Int,
        app: ProactivityAppInfo?,
        window: ProactivityWindowInfo?,
        element: ProactivityElementSample?,
        cjkInputSource: Bool,
        focusChangeEpoch: Int = 0,
        elementHash: Int? = nil,
        veto: ProactivitySensorVeto?
    ) {
        self.requestId = requestId
        self.seq = seq
        self.app = app
        self.window = window
        self.element = element
        self.cjkInputSource = cjkInputSource
        self.focusChangeEpoch = focusChangeEpoch
        self.elementHash = elementHash
        self.veto = veto
    }

    /// The same focus apart from its sequence number and request, to send only what changed.
    public func sameContent(as other: ProactivityFocus) -> Bool {
        app == other.app && window == other.window && element == other.element
            && cjkInputSource == other.cjkInputSource && veto == other.veto
            && focusChangeEpoch == other.focusChangeEpoch && elementHash == other.elementHash
    }

    /// An element identity that fits a JavaScript number exactly.
    public static func elementHash(_ hash: UInt) -> Int {
        Int(hash & 0x1F_FFFF_FFFF_FFFF)
    }
}

public enum ProactivitySensorOutbound: Sendable, Equatable {
    case hello(token: String, pid: Int32, accessibilityGranted: Bool)
    case focus(ProactivityFocus)
    case clipboard(changeCount: Int, filePaths: [String])
    case environment(
        locked: Bool, sessionActive: Bool, screenSharing: Bool, accessibilityGranted: Bool, computerUseActive: Bool
    )
    case pasteResult(
        requestId: String, posted: Bool, reason: PasteRejection?, snapshotId: String?, writtenChangeCount: Int?,
        changeCount: Int? = nil
    )
    case restoreResult(requestId: String, restored: Bool, changeCount: Int? = nil)
    case copyResult(requestId: String, ok: Bool, changeCount: Int)
    /// The tracked window moved or was resized (its frame), or is no longer on screen (nil).
    case windowGeometry(windowId: Int, frame: CGRect?)
    /// The focus moved to another element, seen before that element is read: Main takes the card away at once.
    case focusMoved(focusChangeEpoch: Int)
    /// Clipboard image saved to the sensor's private temp directory as a PNG screenshot.
    case clipboardScreenshot(
        path: String, changeCount: Int, bundleId: String?, appName: String?, windowTitle: String?
    )

    public enum PasteRejection: String, Sendable {
        case clipboardChanged = "clipboard_changed"
        case focusMoved = "focus_moved"
        case elementMoved = "element_moved"
        case appMoved = "app_moved"
        case writeFailed = "write_failed"
        case notTrusted = "not_trusted"
    }
}

public enum ProactivitySensorCommand: Sendable, Equatable {
    case sample(requestId: String)
    case pasteFile(
        requestId: String, path: String, expectedPid: Int32, expectedWindowId: Int, expectedElementHash: Int,
        expectedFocusChangeEpoch: Int, expectedChangeCount: Int
    )
    case restoreClipboard(requestId: String, snapshotId: String)
    case discardClipboard(snapshotId: String)
    case copyFile(requestId: String, path: String)
    case configure(
        blockedBundleIds: [String], allowedBundleIds: [String], browserBundleIds: [String],
        allowedBrowserOriginHosts: [String], blockedWindowPatterns: [String], webAreaComposerBundleIds: [String] = [],
        allowAllApps: Bool = false
    )
    /// A configure whose lists are over their limits: the sensor stops reading values until a valid one.
    case configureRejected
    /// Follow this window's frame while lanes R and T's rows sit beside it (`window_geometry` on each change).
    case trackWindow(windowId: Int)
    case untrackWindow
    case shutdown
}

/// Lanes R and T's rows follow their window: its frame read at the display's pace while tracked, and said only when it
/// changed (a drag or a resize, as it happens), or once when the window left the screen.
public struct ProactivityWindowGeometryTracker: Sendable {
    public private(set) var windowId: Int?
    private var last: CGRect?
    private var gone = false

    public init() {}

    public mutating func track(_ windowId: Int?) {
        if windowId == self.windowId { return }
        self.windowId = windowId
        last = nil
        gone = false
    }

    /// The next frame read (nil: not on screen): what to say, or nil when nothing changed.
    public mutating func read(_ frame: CGRect?) -> ProactivitySensorOutbound? {
        guard let windowId else { return nil }
        guard let frame else {
            if gone { return nil }
            gone = true
            last = nil
            return .windowGeometry(windowId: windowId, frame: nil)
        }
        gone = false
        if let last, last == frame { return nil }
        last = frame
        return .windowGeometry(windowId: windowId, frame: frame)
    }
}

public enum ProactivitySensorWire {
    /// One line (no newline) for an outbound message. Nullable fields are written as `null`, never left out: the
    /// Main schema requires them.
    public static func encode(_ message: ProactivitySensorOutbound) -> Data {
        let object: [String: Any]
        switch message {
        case let .hello(token, pid, granted):
            object = [
                "type": "hello", "token": token, "protocol": ProactivitySensor.protocolVersion,
                "pid": Int(pid), "accessibilityGranted": granted,
            ]
        case let .focus(focus):
            object = focusObject(focus)
        case let .clipboard(changeCount, filePaths):
            object = [
                "type": "clipboard", "changeCount": changeCount,
                "filePaths": Array(filePaths.prefix(ProactivitySensor.maxClipboardPaths)),
            ]
        case let .focusMoved(epoch):
            object = ["type": "focus_moved", "focusChangeEpoch": max(0, epoch)]
        case let .environment(locked, sessionActive, screenSharing, granted, computerUse):
            object = [
                "type": "environment", "locked": locked, "sessionActive": sessionActive,
                "screenSharing": screenSharing, "accessibilityGranted": granted, "computerUseActive": computerUse,
            ]
        case let .pasteResult(requestId, posted, reason, snapshotId, written, changeCount):
            var body: [String: Any] = [
                "type": "paste_result", "requestId": requestId, "status": posted ? "posted" : "rejected",
                "reason": reason?.rawValue ?? NSNull(), "snapshotId": snapshotId ?? NSNull(),
                "writtenChangeCount": written ?? NSNull(),
            ]
            if let changeCount { body["changeCount"] = changeCount }
            object = body
        case let .restoreResult(requestId, restored, changeCount):
            var body: [String: Any] = ["type": "restore_result", "requestId": requestId, "restored": restored]
            if let changeCount { body["changeCount"] = changeCount }
            object = body
        case let .copyResult(requestId, ok, changeCount):
            object = ["type": "copy_result", "requestId": requestId, "ok": ok, "changeCount": changeCount]
        case let .windowGeometry(windowId, frame):
            object = ["type": "window_geometry", "windowId": windowId, "frame": rectObject(frame)]
        case let .clipboardScreenshot(path, changeCount, bundleId, appName, windowTitle):
            object = [
                "type": "clipboard_screenshot", "path": path, "changeCount": changeCount,
                "bundleId": bundleId.map { String($0.prefix(255)) } ?? NSNull(),
                "appName": appName.map { String($0.prefix(160)) } ?? NSNull(),
                "windowTitle": windowTitle.map { String($0.prefix(512)) } ?? NSNull(),
            ]
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    static func focusObject(_ focus: ProactivityFocus) -> [String: Any] {
        var object: [String: Any] = [
            "type": "focus",
            "seq": focus.seq,
            "cjkInputSource": focus.cjkInputSource,
            "focusChangeEpoch": max(0, focus.focusChangeEpoch),
            "elementHash": focus.elementHash ?? NSNull(),
            "veto": focus.veto?.rawValue ?? NSNull(),
        ]
        if let requestId = focus.requestId { object["requestId"] = requestId }
        if let app = focus.app {
            object["app"] = [
                "bundleId": app.bundleId, "name": String(app.name.prefix(160)), "pid": Int(app.pid),
                "appVersion": app.appVersion.map { String($0.prefix(64)) } ?? NSNull(),
            ]
        } else {
            object["app"] = NSNull()
        }
        if let window = focus.window {
            // A vetoed focus carries no page origin; its window's local document and anchor URL only under a
            // no-composer veto (any app may show a document), never under a privacy veto.
            let vetoed = focus.veto != nil
            let mayCarry = ProactivityAnchorURL.mayCarry(veto: focus.veto)
            object["window"] = [
                "windowId": window.windowId ?? NSNull(),
                "title": window.title.map { String($0.prefix(512)) } ?? NSNull(),
                "frame": rectObject(window.frame),
                "documentPath": mayCarry
                    ? (window.documentPath.flatMap { $0.utf8.count <= 1024 ? $0 : nil } ?? NSNull()) : NSNull(),
                "pageOrigin": vetoed
                    ? NSNull()
                    : (window.pageOrigin.flatMap(ProactivityPageOrigin.normalize).map { $0 as Any } ?? NSNull()),
                "anchorUrl": mayCarry
                    ? (window.anchorUrl.flatMap(ProactivityAnchorURL.normalize).map { $0 as Any } ?? NSNull())
                    : NSNull(),
                "fullscreen": window.fullscreen,
            ] as [String: Any]
        } else {
            object["window"] = NSNull()
        }
        if let element = focus.element {
            // A vetoed focus never carries a value or selection.
            let value: Any = focus.veto == nil ? (element.value.map(ProactivitySafeReadOrder.truncated) ?? NSNull()) : NSNull()
            var elemObj: [String: Any] = [
                "role": element.role.map { String($0.prefix(64)) } ?? NSNull(),
                "subrole": element.subrole.map { String($0.prefix(64)) } ?? NSNull(),
                "editable": element.editable,
                "value": value,
                "frame": rectObject(element.frame),
                "markedTextLength": element.markedTextLength ?? NSNull(),
                "textBounds": rectObject(element.textBounds),
            ]
            if focus.veto == nil {
                if let selected = ProactivitySafeReadOrder.cleanedSelectedText(element.selectedText) {
                    elemObj["selectedText"] = selected
                }
                if let bounds = element.selectionBounds,
                   bounds.origin.x.isFinite, bounds.origin.y.isFinite,
                   bounds.width.isFinite, bounds.height.isFinite,
                   let rect = rectObject(bounds) as? [String: Double]
                {
                    elemObj["selectionBounds"] = rect
                }
            }
            object["element"] = elemObj
        } else {
            object["element"] = NSNull()
        }
        return object
    }

    static func rectObject(_ rect: CGRect?) -> Any {
        guard let rect, rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite
        else { return NSNull() }
        return [
            "x": Double(rect.origin.x), "y": Double(rect.origin.y),
            "width": Double(max(0, rect.width)), "height": Double(max(0, rect.height)),
        ]
    }

    /// One line from Main; nil for anything malformed or unknown, which the sensor ignores.
    public static func decode(_ line: Data) -> ProactivitySensorCommand? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = object["type"] as? String
        else { return nil }
        let requestId = object["requestId"] as? String
        switch type {
        case "sample":
            return requestId.map { .sample(requestId: $0) }
        case "paste_file":
            guard let requestId,
                  let path = object["path"] as? String,
                  let pid = object["expectedPid"] as? Int,
                  let windowId = object["expectedWindowId"] as? Int,
                  let elementHash = object["expectedElementHash"] as? Int,
                  let focusEpoch = object["expectedFocusChangeEpoch"] as? Int,
                  let changeCount = object["expectedChangeCount"] as? Int
            else { return nil }
            return .pasteFile(
                requestId: requestId, path: path, expectedPid: Int32(pid),
                expectedWindowId: windowId, expectedElementHash: elementHash,
                expectedFocusChangeEpoch: focusEpoch, expectedChangeCount: changeCount
            )
        case "restore_clipboard":
            guard let requestId, let snapshotId = object["snapshotId"] as? String else { return nil }
            return .restoreClipboard(requestId: requestId, snapshotId: snapshotId)
        case "discard_clipboard":
            return (object["snapshotId"] as? String).map { .discardClipboard(snapshotId: $0) }
        case "copy_file":
            guard let requestId, let path = object["path"] as? String else { return nil }
            return .copyFile(requestId: requestId, path: path)
        case "configure":
            guard let blocked = object["blockedBundleIds"] as? [String],
                  let allowed = object["allowedBundleIds"] as? [String],
                  let browsers = object["browserBundleIds"] as? [String],
                  let hosts = object["allowedBrowserOriginHosts"] as? [String],
                  let patterns = object["blockedWindowPatterns"] as? [String]
            else { return nil }
            // Absent from an older Main: no web area composer, allowlist mode.
            guard let webAreas = (object["webAreaComposerBundleIds"] ?? [String]()) as? [String],
                  let allowAllApps = (object["allowAllApps"] ?? false) as? Bool
            else { return nil }
            let ids = ProactivityComposerPolicy.maxBundleIds
            // A list over its limit is never cut to fit: the sensor could not apply the person's exclusions whole,
            // so it reads nothing until a configure that fits arrives.
            guard blocked.count <= ids, allowed.count <= ids, browsers.count <= ids, webAreas.count <= ids,
                  hosts.count <= ProactivityComposerPolicy.maxHosts,
                  patterns.count <= ProactivityComposerPolicy.maxPatterns
            else { return .configureRejected }
            return .configure(
                blockedBundleIds: blocked, allowedBundleIds: allowed, browserBundleIds: browsers,
                allowedBrowserOriginHosts: hosts.map { String($0.lowercased().prefix(255)) },
                blockedWindowPatterns: patterns.map { String($0.lowercased().prefix(255)) },
                webAreaComposerBundleIds: webAreas,
                allowAllApps: allowAllApps
            )
        case "track_window":
            return (object["windowId"] as? Int).flatMap { $0 > 0 ? .trackWindow(windowId: $0) : nil }
        case "untrack_window":
            return .untrackWindow
        case "shutdown":
            return .shutdown
        default:
            return nil
        }
    }
}

public enum ProactivityClipboardScreenshot {
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "webp", "heic", "gif", "bmp",
    ]

    public static func isEphemeralPath(_ path: String) -> Bool {
        let normalized = (path as NSString).standardizingPath
        if normalized.hasPrefix("/tmp/")
            || normalized.hasPrefix("/private/tmp/")
            || normalized.hasPrefix("/var/folders/")
            || normalized.hasPrefix("/private/var/folders/")
            || normalized.contains("/Library/Caches/")
        {
            return true
        }
        return normalized.contains("/Library/Containers/")
            && (normalized.contains("/Data/tmp/")
                || normalized.contains("/Data/Temp/")
                || normalized.contains("/Data/Library/Caches/"))
    }

    public static func shouldCaptureClipboardImage(filePaths: [String], hasImageType: Bool) -> Bool {
        guard hasImageType else { return false }
        if filePaths.isEmpty { return true }
        return filePaths.allSatisfy {
            isEphemeralPath($0) && imageExtensions.contains(($0 as NSString).pathExtension.lowercased())
        }
    }

    /// Window-aware clipboard screenshot gate: rejects `window == nil`, untrusted metadata (including `.indeterminate`
    /// private-chrome scans), and private/incognito windows.
    public static func canCaptureWindow(
        _ window: ProactivityWindowInfo?,
        bundleId: String?,
        policy: ProactivityComposerPolicy,
        blockedBundleIds: Set<String>,
        locked: Bool,
        sessionActive: Bool,
        screenSharing: Bool,
        secureEventInput: Bool
    ) -> Bool {
        guard let window, window.metadataTrusted, !window.isPrivateWindow else { return false }
        return canCapture(
            bundleId: bundleId, windowTitle: window.title, pageOrigin: window.pageOrigin,
            policy: policy, blockedBundleIds: blockedBundleIds, locked: locked,
            sessionActive: sessionActive, screenSharing: screenSharing,
            secureEventInput: secureEventInput, isPrivateWindow: window.isPrivateWindow,
            extraExclusionOrigins: window.exclusionOrigins
        )
    }

    public static func changeCountStable(before: Int, after: Int) -> Bool {
        before == after
    }

    public static func canCapture(
        bundleId: String?, windowTitle: String?, pageOrigin: String? = nil,
        policy: ProactivityComposerPolicy, blockedBundleIds: Set<String>,
        locked: Bool, sessionActive: Bool, screenSharing: Bool, secureEventInput: Bool,
        isPrivateWindow: Bool = false, extraExclusionOrigins: [String] = []
    ) -> Bool {
        guard policy.configured, !locked, sessionActive, !screenSharing, !secureEventInput, !isPrivateWindow,
              let bundleId, !bundleId.isEmpty, !ProactivitySensor.isBuiltInBlocked(bundleId),
              !blockedBundleIds.contains(bundleId)
        else { return false }
        let lower = (windowTitle ?? "").lowercased()
        return !ProactivitySensor.privateWindowTitleMarkers.contains(where: { lower.contains($0) })
            && !policy.excludes(windowTitle: windowTitle, pageOrigin: pageOrigin, extraExclusionOrigins: extraExclusionOrigins)
    }

    public static func writePrivatePNG(_ data: Data, toDir dir: String, fileName: String) -> String? {
        _ = mkdir(dir, 0o700)
        var st = stat()
        guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(), chmod(dir, 0o700) == 0
        else { return nil }
        let path = (dir as NSString).appendingPathComponent(fileName)
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
        if !ok { unlink(path); return nil }
        return path
    }

    private static let pngMagic = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    public static func readPrivatePNG(atPath path: String, inDir dir: String, maxBytes: Int = 15 * 1024 * 1024) -> Data? {
        var dirSt = stat()
        guard lstat(dir, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR, dirSt.st_uid == getuid() else {
            return nil
        }
        let base = URL(fileURLWithPath: dir).resolvingSymlinksInPath().standardizedFileURL.path
        let basePrefix = base.hasSuffix("/") ? base : base + "/"
        let normalized = (path as NSString).standardizingPath
        let parent = URL(fileURLWithPath: (normalized as NSString).deletingLastPathComponent)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let candidate = (parent as NSString).appendingPathComponent((normalized as NSString).lastPathComponent)
        guard candidate.hasPrefix(basePrefix) else { return nil }
        let fd = open(candidate, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(),
              st.st_size > 0, st.st_size <= off_t(maxBytes)
        else { return nil }
        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            if data.count + n > maxBytes { return nil }
            data.append(buf, count: n)
        }
        return data.starts(with: pngMagic) ? data : nil
    }

    public enum PasteboardPayload: Sendable, Equatable { case fileAndPNG(url: URL, png: Data), fileOnly(url: URL) }

    public static func pasteboardPayload(atPath path: String, inDir dir: String) -> PasteboardPayload? {
        let url = URL(fileURLWithPath: path)
        let base = URL(fileURLWithPath: dir).resolvingSymlinksInPath().standardizedFileURL.path
        let basePrefix = base.hasSuffix("/") ? base : base + "/"
        let normalized = (path as NSString).standardizingPath
        let parent = URL(fileURLWithPath: (normalized as NSString).deletingLastPathComponent)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let candidate = (parent as NSString).appendingPathComponent((normalized as NSString).lastPathComponent)
        if candidate.hasPrefix(basePrefix) {
            return readPrivatePNG(atPath: path, inDir: dir).map { .fileAndPNG(url: url, png: $0) }
        }
        guard FileManager.default.isReadableFile(atPath: path) else { return nil }
        return .fileOnly(url: url)
    }

    public static func evictExpired(
        _ shots: inout [(url: URL, createdAt: Date)], now: Date, maxCount: Int = 8, maxAge: TimeInterval = 30 * 60
    ) {
        let cutoff = now.addingTimeInterval(-maxAge)
        while shots.count > maxCount || (shots.first.map { $0.createdAt < cutoff } ?? false) {
            try? FileManager.default.removeItem(at: shots.removeFirst().url)
        }
    }
}

/// Splits a byte stream into lines; a line longer than `maxLine` is dropped whole.
/// One framed item from Main: a line, or a line over the limit that was dropped (its command is unknown, so the
/// sensor must not keep acting on what it had before: see the reader).
public enum ProactivityFrame: Sendable, Equatable {
    case line(Data)
    case overlong
}

public struct ProactivityLineBuffer: Sendable {
    private var pending = Data()
    private var discarding = false
    public let maxLine: Int

    /// The same limit as Main's `SENSOR_MAX_LINE_BYTES`.
    public init(maxLine: Int = 64 * 1024) {
        self.maxLine = maxLine
    }

    public mutating func append(_ bytes: Data) -> [ProactivityFrame] {
        var frames: [ProactivityFrame] = []
        for byte in bytes {
            if byte == 0x0A {
                if !discarding, !pending.isEmpty { frames.append(.line(pending)) }
                pending.removeAll(keepingCapacity: true)
                discarding = false
            } else if !discarding {
                pending.append(byte)
                if pending.count > maxLine {
                    pending.removeAll()
                    discarding = true
                    frames.append(.overlong)
                }
            }
        }
        return frames
    }
}
