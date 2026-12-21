import AppKit
import ApplicationServices
import Carbon
import CUBackground
import CUShared
import Darwin
import Foundation

// `CommaComputerUseDaemon --proactivity-sensor --socket <path>`: the light focus and clipboard sensor of Comma's
// proactive file card. Main starts it through LaunchServices as the Comma Computer Use helper, so it reads with that
// helper's Accessibility grant, in a process apart from the Computer Use daemon: it never starts the daemon's socket
// server, `VirtualDesktopRecovery`, `ComputerUseCore` or `SessionRegistry`, and has a 150 ms Accessibility timeout of
// its own. It never reads any user file, asks for no Screen Recording, and never activates or takes focus. For non-blocked,
// non-browser, non-private desktop apps it may opt in `AXManualAccessibility` (or fallback `AXEnhancedUserInterface`)
// on demand and restores any attribute it enabled on blocklist update, policy rejection, or exit. Its only input event
// is the single ⌘V of a `paste_file` Main sent after the person clicked the card; it never posts Enter or Return.
//
// Decisions are in CUShared `ProactivitySensorCore.swift`; this file makes the system calls.

@available(macOS 14.0, *)
@MainActor
func startProactivitySensor() {
    signal(SIGPIPE, SIG_IGN)
    let environment = ProcessInfo.processInfo.environment
    guard let token = environment["COMMA_PROACTIVITY_SENSOR_TOKEN"], token.count >= 16 else {
        fputs("The proactivity sensor needs COMMA_PROACTIVITY_SENSOR_TOKEN.\n", stderr)
        exit(1)
    }
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: "--socket"), index + 1 < arguments.count else {
        fputs("The proactivity sensor needs --socket <path>.\n", stderr)
        exit(1)
    }
    let runtime = ProactivitySensorRuntime(socketPath: arguments[index + 1], token: token)
    ProactivitySensorRuntime.shared = runtime
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    do {
        try runtime.start()
    } catch {
        fputs("The proactivity sensor could not connect: \(error)\n", stderr)
        exit(1)
    }
    app.run()
}

/// `--proactivity-accessibility-prompt`: the system prompt that lists this helper under Accessibility, then the
/// Accessibility pane if it is still not trusted. Exits at once; reads nothing.
@MainActor
func promptProactivityAccessibility() {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    if !AXIsProcessTrustedWithOptions(options),
       let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
        NSWorkspace.shared.open(url)
    }
    exit(0)
}

private let sensorAXObserverCallback: AXObserverCallback = { _, _, notification, _ in
    ProactivitySensorRuntime.shared?.notified(notification as String)
}

/// Notifications that move the focus to another element, window or tab: each one is a new focus epoch.
private let focusChangeNotifications: Set<String> = [
    kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
]

/// Its state is confined: socket and sampling state to `work`, observers to the main thread, the input-source flag to
/// its lock.
final class ProactivitySensorRuntime: @unchecked Sendable {
    /// The one runtime of the process; the AX observer callback is a C function and finds it here.
    static var shared: ProactivitySensorRuntime?

    private let socketPath: String
    private let token: String
    private var fd: Int32 = -1
    /// Accessibility reads, pasteboard reads and writes, and commands: one serial queue, never the main thread.
    private let work = DispatchQueue(label: "surf.comma.proactivity-sensor.work", qos: .userInitiated)
    private let writer = DispatchQueue(label: "surf.comma.proactivity-sensor.writer")
    private let systemWide = AXUIElementCreateSystemWide()

    // State of `work`.
    private var blockedBundleIds: Set<String> = []
    /// Default-deny until Main's first `configure`.
    private var policy = ProactivityComposerPolicy()
    private var focusEpoch = ProactivityFocusEpoch()
    private var nextSnapshot = 0
    private var sampleScheduled = false
    private var lastSampleAt: DispatchTime = .init(uptimeNanoseconds: 0)
    private var lastFocus: ProactivityFocus?
    private var seq = 0
    private var windowCache: (pid: pid_t, info: ProactivityWindowInfo, cachedAt: DispatchTime)?
    /// Bounded cache (max 16) for immutable browser private/incognito window verdicts keyed by `CFEqual(axWindow)`.
    /// Never stores `documentURL`, `focusedElement`, or `allowSelection`; never caches cold trees or `.indeterminate`.
    private var privateWindowCache = ProactivityPrivateWindowCache<AXUIElement>()
    /// Single-slot long-document window tracker to suppress cursor-only (arrow key) false triggers.
    private var lastRangeWindow = ProactivityBoundedText.LastRangeWindow()
    /// Monotonic activation tracker so pre-switch or deactivated-panel keystrokes never leak into read-only docs.
    private var recentKeyDown = ProactivityRecentKeyDown()
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var ownWrites: Set<Int> = []
    private var snapshots: [String: (items: [[(type: String, data: Data)]], written: Int, pid: pid_t)] = [:]
    private var snapshotOrder: [String] = []
    private var environment = SensorEnvironment()
    private var lastSentEnvironment: SensorEnvironment?
    private let clipShotDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("comma-clip-shots-\(getpid())", isDirectory: true)
    private var clipShots: [(url: URL, createdAt: Date)] = []

    // Read on `work`, written on main.
    private let cjkLock = NSLock()
    private var cjkInputSourceValue = false

    // Shared across `work`, reader thread, and signal handlers.
    private let axStateLock = NSLock()
    private var exiting = false
    private var enabledAXApps: [pid_t: (app: AXUIElement, attr: String, bundleId: String)] = [:]
    private var observedAXPids: Set<pid_t> = []
    private var attemptedAXPids: [pid_t: UInt8] = [:] // 1=PhaseA, 2=PhaseA unsupported, 4=PhaseB
    private var lastReprobeAt: [pid_t: DispatchTime] = [:]

    // Main-thread state.
    private var observer: AXObserver?
    private var observedPid: pid_t = 0
    private var timers: [DispatchSourceTimer] = []
    private var signalSources: [DispatchSourceSignal] = []
    /// The window lanes R and T's rows sit beside, and its frame read at the display's pace while it is tracked.
    private var geometry = ProactivityWindowGeometryTracker()
    private var geometryTimer: DispatchSourceTimer?

    struct SensorEnvironment: Equatable {
        var locked = false
        var sessionActive = true
        var screenSharing = false
        var accessibilityGranted = false
        var computerUseActive = false
    }

    init(socketPath: String, token: String) {
        self.socketPath = socketPath
        self.token = token
    }

    // MARK: Start and end

    @MainActor
    func start() throws {
        AXUIElementSetMessagingTimeout(systemWide, ProactivitySensor.axMessagingTimeout)
        try connect()
        let granted = AXIsProcessTrusted()
        environment.accessibilityGranted = granted
        send(.hello(token: token, pid: getpid(), accessibilityGranted: granted))
        // The count Main compares against before any paste; what was on the pasteboard before the sensor started is
        // not a file the person just copied, so no paths.
        let initialCount = lastChangeCount
        work.async { [weak self] in self?.send(.clipboard(changeCount: initialCount, filePaths: [])) }
        startReader()
        refreshInputSource()

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
                ?? NSWorkspace.shared.frontmostApplication
            let pid = app?.processIdentifier ?? 0
            let activatedAt = DispatchTime.now().uptimeNanoseconds
            self?.work.async {
                self?.focusEpoch.moveNow()
                self?.privateWindowCache.clear()
                self?.lastRangeWindow.clear()
                self?.recentKeyDown.noteActivated(pid: pid, nowUptimeNs: activatedAt)
            }
            MainActor.assumeIsolated { self?.observeFrontmostApp() }
        }
        workspace.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            self?.work.async {
                self?.privateWindowCache.clear()
                self?.lastRangeWindow.clear()
                self?.recentKeyDown.noteDeactivated(pid: pid)
            }
        }
        workspace.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateEnvironment { $0.sessionActive = false } }
        workspace.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateEnvironment { $0.sessionActive = true } }
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in self?.updateEnvironment { $0.locked = true } }
        distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in self?.updateEnvironment { $0.locked = false } }
        distributed.addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshInputSource() }
        }

        observeFrontmostApp()
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            s.setEventHandler { [weak self] in self?.exitNow() }; s.resume(); signalSources.append(s)
        }
        // The pasteboard has no change notification: its count is read every 250 ms (one integer read).
        timers.append(repeating(every: .milliseconds(250)) { [weak self] in self?.pollPasteboard() })
        // Sharing and the Accessibility grant are re-read every second (one window-list call).
        timers.append(repeating(every: .seconds(1)) { [weak self] in self?.pollEnvironment() })
        // Fallback polling for focused Qt/Electron composers that do not emit app-level value-changed notifications.
        timers.append(repeating(every: .milliseconds(350)) { [weak self] in self?.pollFocusedInputIfNeeded() })
        work.async { [weak self] in self?.pollEnvironment() }
    }

    private func repeating(every interval: DispatchTimeInterval, _ run: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: work)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
        timer.setEventHandler(handler: run)
        timer.resume()
        return timer
    }

    /// Ends the process at once: Main stops waiting for it within 500 ms of `shutdown` or a closed socket.
    private func exitNow() {
        guard restoreAX(matching: nil, markExiting: true) else { return }
        try? FileManager.default.removeItem(at: clipShotDir)
        if fd >= 0 { close(fd) }
        exit(0)
    }

    @discardableResult
    private func restoreAX(matching blocked: Set<String>?, markExiting: Bool = false) -> Bool {
        var toRestore: [(AXUIElement, String)] = []
        axStateLock.lock()
        if markExiting { if exiting { axStateLock.unlock(); return false }; exiting = true }
        for (pid, e) in Array(enabledAXApps) where blocked == nil || blocked!.contains(e.bundleId) {
            toRestore.append((e.app, e.attr)); enabledAXApps.removeValue(forKey: pid); observedAXPids.remove(pid)
            attemptedAXPids.removeValue(forKey: pid); lastReprobeAt.removeValue(forKey: pid)
        }
        if blocked == nil { observedAXPids.removeAll(); attemptedAXPids.removeAll(); lastReprobeAt.removeAll() }
        axStateLock.unlock()
        for (app, attr) in toRestore {
            AXUIElementSetMessagingTimeout(app, 0.05); _ = AXUIElementSetAttributeValue(app, attr as CFString, kCFBooleanFalse)
        }
        return true
    }

    private func hasActiveAX(pid: pid_t) -> Bool {
        axStateLock.lock()
        defer { axStateLock.unlock() }
        return enabledAXApps[pid] != nil || observedAXPids.contains(pid)
    }

    private func reprobeAXIfReset(pid: pid_t, bundleId: String) {
        let now = DispatchTime.now()
        axStateLock.lock()
        guard !exiting, let flags = attemptedAXPids[pid], flags != 0,
              lastReprobeAt[pid].map({ now >= $0 + .seconds(5) }) ?? true
        else { axStateLock.unlock(); return }
        let useFallback = (flags & 2) != 0 && ProactivityAXActivationPolicy.enhancedUIFallbackBundleIds.contains(bundleId)
        if (flags & 2) != 0 && !useFallback { axStateLock.unlock(); return }
        lastReprobeAt[pid] = now
        axStateLock.unlock()
        let attr = useFallback ? "AXEnhancedUserInterface" : "AXManualAccessibility"
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, ProactivitySensor.axMessagingTimeout)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attr as CFString, &raw) == .success,
              (raw as? Bool) == false else { return }
        axStateLock.lock()
        enabledAXApps.removeValue(forKey: pid); observedAXPids.remove(pid); attemptedAXPids.removeValue(forKey: pid)
        axStateLock.unlock()
        probeAX(pid: pid, bundleId: bundleId, fallback: false, bypassCooldown: true)
        if useFallback { probeAX(pid: pid, bundleId: bundleId, fallback: true, bypassCooldown: true) }
    }

    @discardableResult
    private func probeAX(pid: pid_t, bundleId: String, fallback: Bool, bypassCooldown: Bool = false) -> Bool {
        let now = DispatchTime.now()
        let bit: UInt8 = fallback ? 4 : 1
        axStateLock.lock()
        let flags = attemptedAXPids[pid] ?? 0
        let coolingDown = !bypassCooldown && !observedAXPids.contains(pid)
            && (lastReprobeAt[pid].map({ now < $0 + .seconds(5) }) ?? false)
        let skip = exiting || coolingDown || (fallback ? ((flags & 2) == 0 || (flags & 4) != 0) : ((flags & 1) != 0))
        if !skip { attemptedAXPids[pid] = flags | bit }
        axStateLock.unlock()
        if skip { return false }
        let attr = fallback ? "AXEnhancedUserInterface" : "AXManualAccessibility"
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, ProactivitySensor.axMessagingTimeout)
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, attr as CFString, &raw)
        var canEnable = false
        if !fallback {
            switch ProactivityAXActivationPolicy.manualAccessibilityAction(
                readError: err.rawValue, currentValue: raw as? Bool
            ) {
            case .alreadyEnabled:
                axStateLock.lock(); if !exiting { observedAXPids.insert(pid); lastReprobeAt[pid] = DispatchTime.now() }; axStateLock.unlock()
                return false
            case .attemptEnable:
                canEnable = true
            case .retryLater:
                canEnable = false
            }
        } else {
            if err == .success && (raw as? Bool) == true {
                axStateLock.lock(); if !exiting { observedAXPids.insert(pid); lastReprobeAt[pid] = DispatchTime.now() }; axStateLock.unlock()
                return false
            }
            canEnable = (err == .success && (raw as? Bool) == false) || err == .noValue
        }
        let setErr: AXError? = canEnable ? AXUIElementSetAttributeValue(app, attr as CFString, kCFBooleanTrue) : nil
        guard canEnable, setErr == .success else {
            axStateLock.lock()
            if !fallback, let setErr, ProactivityAXBatch.attribute(forAXError: setErr.rawValue) == .absent {
                if !exiting { attemptedAXPids[pid] = (attemptedAXPids[pid] ?? 1) | 2 }
                axStateLock.unlock()
                return false
            }
            let next = ProactivityAXActivationPolicy.nextAttemptFlags(
                current: attemptedAXPids[pid] ?? 0, fallback: fallback,
                readError: err.rawValue, setError: setErr?.rawValue
            )
            if next.flags == 0 { attemptedAXPids.removeValue(forKey: pid) } else { attemptedAXPids[pid] = next.flags }
            if next.clearedTransient { lastReprobeAt[pid] = DispatchTime.now() }
            axStateLock.unlock()
            return false
        }
        axStateLock.lock()
        for p in Array(attemptedAXPids.keys) where kill(p, 0) != 0 && errno == ESRCH {
            enabledAXApps.removeValue(forKey: p); observedAXPids.remove(p)
            attemptedAXPids.removeValue(forKey: p); lastReprobeAt.removeValue(forKey: p)
        }
        let undo = exiting || (enabledAXApps.count >= ProactivityAXActivationPolicy.maxTrackedApps && enabledAXApps[pid] == nil)
        if !undo { enabledAXApps[pid] = (app, attr, bundleId); lastReprobeAt[pid] = DispatchTime.now() }
        axStateLock.unlock()
        if undo { AXUIElementSetMessagingTimeout(app, 0.05); _ = AXUIElementSetAttributeValue(app, attr as CFString, kCFBooleanFalse); return false }
        // AX tree just became live for this app: clear any cached window privacy state so the next sample re-scans.
        privateWindowCache.clear()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.reattachObserverIfFrontmost(pid: pid) }
        }
        for ms in [150, 450] {
            work.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                guard let self, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self.windowCache = nil; self.privateWindowCache.clear(); self.sampleNow(requestId: nil)
            }
        }
        return true
    }

    // MARK: Socket

    private func connect() throws {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw DaemonWireError.socketCreate(errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(socket)
            throw DaemonWireError.socketConnect(ENAMETOOLONG, path: socketPath)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, length) }
        }
        guard result == 0 else {
            let code = errno
            close(socket)
            throw DaemonWireError.socketConnect(code, path: socketPath)
        }
        var noSigPipe: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        fd = socket
    }

    private func startReader() {
        let socket = fd
        let thread = Thread { [weak self] in
            var buffer = ProactivityLineBuffer()
            var bytes = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = read(socket, &bytes, bytes.count)
                if count <= 0 { break }
                for frame in buffer.append(Data(bytes[0..<count])) {
                    guard case let .line(line) = frame else {
                        // A command too long to read may have been a configure: the old policy cannot be trusted
                        // any more, so the sensor reads nothing until Main sends one that fits.
                        fputs("The proactivity sensor dropped an overlong command and stopped reading values.\n", stderr)
                        self?.work.async { self?.handle(.configureRejected) }
                        continue
                    }
                    guard let command = ProactivitySensorWire.decode(line) else { continue }
                    if command == .shutdown {
                        self?.exitNow()
                        return
                    }
                    self?.work.async { self?.handle(command) }
                }
            }
            // Main went away: nothing is left to report to.
            self?.exitNow()
        }
        thread.name = "proactivity-sensor-reader"
        thread.start()
    }

    private func send(_ message: ProactivitySensorOutbound) {
        var line = ProactivitySensorWire.encode(message)
        guard !line.isEmpty else { return }
        line.append(0x0A)
        let socket = fd
        writer.async { [weak self] in
            let ok = line.withUnsafeBytes { raw -> Bool in
                var offset = 0
                while offset < raw.count {
                    let written = write(socket, raw.baseAddress! + offset, raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += written
                }
                return true
            }
            if !ok { self?.exitNow() }
        }
    }

    // MARK: Commands (on `work`)

    private func handle(_ command: ProactivitySensorCommand) {
        switch command {
        case let .sample(requestId):
            sampleNow(requestId: requestId)
        case let .pasteFile(requestId, path, pid, windowId, elementHash, focusEpoch, changeCount):
            pasteFile(requestId: requestId, path: path, expectedPid: pid, expectedWindowId: windowId,
                      expectedElementHash: elementHash, expectedFocusChangeEpoch: focusEpoch,
                      expectedChangeCount: changeCount)
        case let .restoreClipboard(requestId, snapshotId):
            restoreClipboard(requestId: requestId, snapshotId: snapshotId)
        case let .discardClipboard(snapshotId):
            dropSnapshot(snapshotId)
        case let .copyFile(requestId, path):
            let pasteboard = NSPasteboard.general
            guard let payload = ProactivityClipboardScreenshot.pasteboardPayload(atPath: path, inDir: clipShotDir.path) else {
                send(.copyResult(requestId: requestId, ok: false, changeCount: pasteboard.changeCount))
                return
            }
            pasteboard.clearContents()
            let ok = writePayloadToPasteboard(payload, to: pasteboard)
            let count = pasteboard.changeCount
            noteOwnWrite(count)
            send(.copyResult(requestId: requestId, ok: ok, changeCount: count))
        case let .configure(blocked, allowed, browsers, hosts, patterns, webAreas, allowAllApps):
            blockedBundleIds = Set(blocked)
            restoreAX(matching: blockedBundleIds)
            policy = ProactivityComposerPolicy(
                configured: true, allowedBundleIds: Set(allowed), browserBundleIds: Set(browsers),
                allowedBrowserOriginHosts: hosts, blockedWindowPatterns: patterns,
                webAreaComposerBundleIds: Set(webAreas),
                allowAllApps: allowAllApps
            )
            windowCache = nil
            privateWindowCache.clear()
            lastRangeWindow.clear()
            lastFocus = nil
            scheduleSampleOnWork()
        case .configureRejected:
            // Over the limits: unconfigured again, which reads no value anywhere.
            restoreAX(matching: nil)
            policy = ProactivityComposerPolicy()
            privateWindowCache.clear()
            lastRangeWindow.clear()
            lastFocus = nil
            scheduleSampleOnWork()
        case let .trackWindow(windowId):
            geometry.track(windowId)
            if geometryTimer == nil {
                // About one read per display frame (one window-list call for one window), only while tracked.
                geometryTimer = repeating(every: .milliseconds(16)) { [weak self] in self?.readGeometry() }
            }
            readGeometry()
        case .untrackWindow:
            geometry.track(nil)
            geometryTimer?.cancel()
            geometryTimer = nil
        case .shutdown:
            exitNow()
        }
    }

    private func writeFileToPasteboard(path: String, to pasteboard: NSPasteboard) -> Bool {
        guard let payload = ProactivityClipboardScreenshot.pasteboardPayload(atPath: path, inDir: clipShotDir.path) else {
            return false
        }
        return writePayloadToPasteboard(payload, to: pasteboard)
    }

    private func writePayloadToPasteboard(_ payload: ProactivityClipboardScreenshot.PasteboardPayload, to pasteboard: NSPasteboard) -> Bool {
        switch payload {
        case let .fileAndPNG(url, png):
            let item = NSPasteboardItem()
            item.setData(url.dataRepresentation, forType: .fileURL)
            item.setData(png, forType: .png)
            return pasteboard.writeObjects([item])
        case let .fileOnly(url):
            return pasteboard.writeObjects([url as NSURL])
        }
    }

    /// The tracked window's frame now (top-left origin, as the focus's frames), or nil when it is not on screen.
    private func readGeometry() {
        guard let windowId = geometry.windowId else { return }
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowId)) as? [[String: Any]] ?? []
        let info = list.first { ($0[kCGWindowNumber as String] as? Int) == windowId }
        let onScreen = (info?[kCGWindowIsOnscreen as String] as? Bool) ?? false
        let frame = onScreen ? info.flatMap(ProactivityCGWindow.init(info:))?.bounds : nil
        if let message = geometry.read(frame) { send(message) }
    }

    private func pasteFile(
        requestId: String, path: String, expectedPid: Int32, expectedWindowId: Int, expectedElementHash: Int,
        expectedFocusChangeEpoch: Int, expectedChangeCount: Int
    ) {
        let pasteboard = NSPasteboard.general
        func reject(_ reason: ProactivitySensorOutbound.PasteRejection) {
            send(.pasteResult(
                requestId: requestId, posted: false, reason: reason, snapshotId: nil, writtenChangeCount: nil,
                changeCount: pasteboard.changeCount
            ))
        }
        guard AXIsProcessTrusted() else { return reject(.notTrusted) }
        guard pasteboard.changeCount == expectedChangeCount else { return reject(.clipboardChanged) }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPid else {
            return reject(.appMoved)
        }
        windowCache = nil
        guard readWindow(pid: expectedPid, bundleId: nil)?.info.windowId == expectedWindowId else { return reject(.focusMoved) }
        let focused = focusedElement(pid: expectedPid)
        focusEpoch.settle(focused: focused.map { AnyHashable($0) })
        guard focused.map({ ProactivityFocus.elementHash(CFHash($0)) }) == expectedElementHash,
              focusEpoch.value == expectedFocusChangeEpoch
        else { return reject(.elementMoved) }
        // A clipboard holding a secret is never replaced; its types decide, before any of its bytes are read.
        // One read of the items and the count: the types decide first, then the same items' data is copied, and the
        // count must not have moved while it was.
        let items = pasteboard.pasteboardItems ?? []
        let snapCount = pasteboard.changeCount
        guard snapCount == expectedChangeCount else { return reject(.clipboardChanged) }
        if ProactivityClipboardSnapshot.holdsSensitive(items.map { $0.types.map(\.rawValue) }) {
            return reject(.writeFailed)
        }
        let raw: [[(type: String, data: Data)]] = items.map { item in
            item.types.compactMap { type in type.rawValue == ProactivityClipboardSnapshot.internalRestoreType ? nil : item.data(forType: type).map { (type: type.rawValue, data: $0) } }
        }
        guard pasteboard.changeCount == snapCount else { return reject(.clipboardChanged) }
        // Secret or short-lived items are never copied; a clipboard too large to keep is not replaced at all.
        guard let saved = ProactivityClipboardSnapshot.filter(raw) else { return reject(.writeFailed) }
        // The last moment before the write: nothing moved and nothing was copied meanwhile.
        guard pasteboard.changeCount == expectedChangeCount,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPid
        else { return reject(.clipboardChanged) }
        guard focusEpoch.value == expectedFocusChangeEpoch, !focusEpoch.pending else { return reject(.elementMoved) }
        // `clearContents` moves the count by exactly one and the write after it does not (measured on macOS 27): any
        // other count means another app wrote in between. The paste stops there and touches the clipboard no more.
        let cleared = pasteboard.clearContents()
        noteOwnWrite(cleared)
        guard cleared == expectedChangeCount + 1 else { return reject(.clipboardChanged) }
        var target = LivePasteTarget(
            pid: expectedPid,
            readTarget: { [unowned self] in
                self.windowCache = nil
                let window = self.readWindow(pid: expectedPid, bundleId: nil)?.info.windowId
                let element = self.focusedElement(pid: expectedPid).map { ProactivityFocus.elementHash(CFHash($0)) }
                return (window, element)
            },
            restore: { [unowned self] in
                self.restore(saved, on: pasteboard)
                self.noteOwnWrite(pasteboard.changeCount)
            }
        )
        let wrote = writeFileToPasteboard(path: path, to: pasteboard)
        guard wrote else {
            // The saved clipboard goes back only if nothing else was written since the clear.
            _ = ProactivityPaste.restoreIfStillOurs(&target, writtenChangeCount: cleared)
            return reject(.writeFailed)
        }
        let written = pasteboard.changeCount
        guard written == cleared else { return reject(.clipboardChanged) }
        // The focus is read again right before ⌘V, and the clipboard must still hold the file after those reads.
        switch ProactivityPaste.post(
            to: &target, windowId: expectedWindowId, elementHash: expectedElementHash, writtenChangeCount: written
        ) {
        case .posted: break
        case .focusMoved: return reject(.elementMoved)
        case .clipboardMoved: return reject(.clipboardChanged)
        }
        nextSnapshot += 1
        let snapshotId = "s\(nextSnapshot)"
        snapshots[snapshotId] = (saved, written, expectedPid)
        snapshotOrder.append(snapshotId)
        while snapshotOrder.count > 4 { dropSnapshot(snapshotOrder[0]) }
        // A snapshot Main never settles is let go after 10 s: the sensor keeps no clipboard copy for long.
        work.asyncAfter(deadline: .now() + .seconds(10)) { [weak self] in self?.dropSnapshot(snapshotId) }
        send(.pasteResult(
            requestId: requestId, posted: true, reason: nil, snapshotId: snapshotId, writtenChangeCount: written,
            changeCount: written
        ))
    }

    private func restoreClipboard(requestId: String, snapshotId: String) {
        let pasteboard = NSPasteboard.general
        guard let snapshot = snapshots[snapshotId] else {
            return send(.restoreResult(requestId: requestId, restored: false, changeCount: pasteboard.changeCount))
        }
        dropSnapshot(snapshotId)
        // Moved to another app: the clipboard stays as it is.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshot.pid else {
            return send(.restoreResult(requestId: requestId, restored: false, changeCount: pasteboard.changeCount))
        }
        // The person copied something after the paste: theirs stays.
        var target = LivePasteTarget(
            pid: snapshot.pid,
            readTarget: { (nil, nil) },
            restore: { [unowned self] in
                self.restore(snapshot.items, on: pasteboard)
                self.noteOwnWrite(pasteboard.changeCount)
            }
        )
        let restored = ProactivityPaste.restoreIfStillOurs(&target, writtenChangeCount: snapshot.written)
        send(.restoreResult(requestId: requestId, restored: restored, changeCount: pasteboard.changeCount))
    }

    /// The focused element's identity in `pid`, one Accessibility call; nil when there is none.
    private func focusedElement(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, ProactivitySensor.axMessagingTimeout)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID()
        else { return nil }
        return (raw as! AXUIElement)
    }

    /// The items are made before the clear, so the clear and the write follow the caller's count check at once.
    private func restore(_ items: [[(type: String, data: Data)]], on pasteboard: NSPasteboard) {
        let restored = items.map { entries -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for entry in entries where entry.type != ProactivityClipboardSnapshot.internalRestoreType { item.setData(entry.data, forType: NSPasteboard.PasteboardType(entry.type)) }
            return item
        }
        pasteboard.clearContents()
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }

    private func dropSnapshot(_ requestId: String) {
        snapshots[requestId] = nil
        snapshotOrder.removeAll { $0 == requestId }
    }

    private func noteOwnWrite(_ changeCount: Int) {
        ownWrites.insert(changeCount)
        if ownWrites.count > 16 { ownWrites.remove(ownWrites.min()!) }
    }

    // MARK: Pasteboard (on `work`)

    private func pollPasteboard() {
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        let types = Set((pasteboard.types ?? []).map(\.rawValue))
        switch ProactivityClipboardSnapshot.pollAction(changeCount: count, ownWrites: ownWrites, types: types) {
        case .ignore: return
        case .syncCountOnly: send(.clipboard(changeCount: count, filePaths: [])); return
        case .inspect: break
        }
        var paths: [String] = []
        if types.isDisjoint(with: ProactivitySensor.concealedPasteboardTypes),
           types.contains(NSPasteboard.PasteboardType.fileURL.rawValue)
        {
            let urls = pasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] ?? []
            paths = urls.prefix(ProactivitySensor.maxClipboardPaths).map(\.path)
                .filter { $0.utf8.count <= 1024 }
        }
        let nonEphemeralPaths = paths.filter { !ProactivityClipboardScreenshot.isEphemeralPath($0) }
        send(.clipboard(changeCount: count, filePaths: nonEphemeralPaths))
        let hasImageType = types.contains(NSPasteboard.PasteboardType.png.rawValue)
            || types.contains(NSPasteboard.PasteboardType.tiff.rawValue)
        if ProactivityClipboardScreenshot.shouldCaptureClipboardImage(filePaths: paths, hasImageType: hasImageType) {
            captureClipboardScreenshot(pasteboard: pasteboard, changeCount: count)
        }
    }

    private func captureClipboardScreenshot(pasteboard: NSPasteboard, changeCount: Int) {
        let beforeChangeCount = pasteboard.changeCount
        guard beforeChangeCount == changeCount else { return }
        let items = pasteboard.pasteboardItems ?? []
        guard !ProactivityClipboardSnapshot.holdsSensitive(items.map { $0.types.map(\.rawValue) }),
              let front = NSWorkspace.shared.frontmostApplication
        else { return }
        let focused = policy.isBrowser(front.bundleIdentifier) ? focusedElement(pid: front.processIdentifier) : nil
        let win = readWindow(
            pid: front.processIdentifier, bundleId: front.bundleIdentifier, focused: focused, bypassCache: true
        )?.info
        guard ProactivityClipboardScreenshot.canCaptureWindow(
            win, bundleId: front.bundleIdentifier, policy: policy, blockedBundleIds: blockedBundleIds,
            locked: environment.locked, sessionActive: environment.sessionActive,
            screenSharing: environment.screenSharing, secureEventInput: IsSecureEventInputEnabled()
        ) else { return }
        let png: Data? = pasteboard.data(forType: .png).flatMap { $0.count <= 15 * 1024 * 1024 ? $0 : nil }
            ?? pasteboard.data(forType: .tiff).flatMap {
                $0.count <= 32 * 1024 * 1024 ? NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) : nil
            }
        guard ProactivityClipboardScreenshot.changeCountStable(before: beforeChangeCount, after: pasteboard.changeCount),
              let png, !png.isEmpty, png.count <= 15 * 1024 * 1024
        else { return }
        let now = Date()
        let name = "clip-\(changeCount)-\(Int(now.timeIntervalSince1970)).png"
        guard let saved = ProactivityClipboardScreenshot.writePrivatePNG(png, toDir: clipShotDir.path, fileName: name) else { return }
        clipShots.append((URL(fileURLWithPath: saved), now))
        ProactivityClipboardScreenshot.evictExpired(&clipShots, now: now)
        send(.clipboardScreenshot(path: saved, changeCount: changeCount, bundleId: front.bundleIdentifier, appName: front.localizedName, windowTitle: win?.title))
    }

    // MARK: Environment

    private func updateEnvironment(_ change: @escaping (inout SensorEnvironment) -> Void) {
        work.async { [weak self] in
            guard let self else { return }
            change(&self.environment)
            self.sendEnvironmentIfChanged()
            self.lastFocus = nil
            self.scheduleSampleOnWork()
        }
    }

    private func pollEnvironment() {
        ProactivityClipboardScreenshot.evictExpired(&clipShots, now: Date())
        environment.accessibilityGranted = AXIsProcessTrusted()
        // The lock notifications say only changes; the session dictionary also covers a screen locked at start.
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        if !session.isEmpty {
            if let locked = session["CGSSessionScreenIsLocked"] as? Bool {
                environment.locked = locked
            } else {
                environment.locked = false
            }
            if let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool {
                environment.sessionActive = onConsole
            }
        }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        environment.screenSharing = ProactivityScreenSharing.isSharing(
            ownerNames: windows.compactMap { $0[kCGWindowOwnerName as String] as? String }, session: session
        )
        let ownerPids = Set(windows.compactMap { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value })
        environment.computerUseActive = ProactivityComputerUse.isActive(
            windowOwners: ownerPids.map { pid in
                (pid: pid, bundleId: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
            },
            ownPid: getpid(),
            ownBundleId: Bundle.main.bundleIdentifier
        )
        if sendEnvironmentIfChanged() {
            lastFocus = nil
            scheduleSampleOnWork()
        }
    }

    @discardableResult
    private func sendEnvironmentIfChanged() -> Bool {
        guard environment != lastSentEnvironment else { return false }
        lastSentEnvironment = environment
        send(.environment(
            locked: environment.locked, sessionActive: environment.sessionActive,
            screenSharing: environment.screenSharing, accessibilityGranted: environment.accessibilityGranted,
            computerUseActive: environment.computerUseActive
        ))
        return true
    }

    @MainActor
    private func refreshInputSource() {
        // TIS calls must run on the main thread.
        var cjk = false
        if let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
           let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages)
        {
            let languages = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as? [String] ?? []
            cjk = languages.contains { ["zh", "ja", "ko"].contains(String($0.prefix(2))) }
        }
        cjkLock.lock()
        cjkInputSourceValue = cjk
        cjkLock.unlock()
        scheduleSample()
    }

    private var cjkInputSource: Bool {
        cjkLock.lock()
        defer { cjkLock.unlock() }
        return cjkInputSourceValue
    }

    // MARK: Observing the frontmost app (main thread)

    @MainActor
    private func observeFrontmostApp() {
        let front = NSWorkspace.shared.frontmostApplication
        let pid = front?.processIdentifier ?? 0
        let activatedAt = DispatchTime.now().uptimeNanoseconds
        let pidChanged = pid != observedPid
        if pidChanged {
            attachObserver(pid: pid, bundleId: front?.bundleIdentifier ?? "")
        }
        work.async { [weak self] in
            if pidChanged {
                self?.privateWindowCache.clear()
                self?.lastRangeWindow.clear()
                self?.recentKeyDown.noteObserved(pid: pid, nowUptimeNs: activatedAt)
            }
            self?.windowCache = nil
            self?.scheduleSampleOnWork()
        }
    }

    @MainActor
    private func attachObserver(pid: pid_t, bundleId: String) {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        observedPid = pid
        let blocked = ProactivitySensor.isBuiltInBlocked(bundleId)
        // A blocked app gets no observer: the sensor makes no Accessibility call into it.
        if pid > 0, !blocked, AXIsProcessTrusted() {
            var created: AXObserver?
            if AXObserverCreate(pid, sensorAXObserverCallback, &created) == .success, let created {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, ProactivitySensor.axMessagingTimeout)
                for name in [
                    kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                    kAXMainWindowChangedNotification, kAXTitleChangedNotification,
                    kAXValueChangedNotification, kAXSelectedTextChangedNotification,
                    kAXWindowMovedNotification, kAXWindowResizedNotification,
                ] {
                    // Best-effort per-notification registration; missing title notification stays safe
                    // because browser windows never reuse `windowCache`.
                    _ = AXObserverAddNotification(created, app, name as CFString, nil)
                }
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
                observer = created
            }
        }
    }

    @MainActor
    private func reattachObserverIfFrontmost(pid: pid_t) {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == pid else { return }
        attachObserver(pid: pid, bundleId: front.bundleIdentifier ?? "")
    }

    // MARK: Sampling (on `work`)

    /// An Accessibility notification came. A focus notification reads the focused element's identity at once (one
    /// call, no value): another element, or none, is a new epoch and Main hears of it before the new element is read.
    /// Then a sample is scheduled as for any notification.
    func notified(_ notification: String) {
        let moved = focusChangeNotifications.contains(notification)
        work.async { [weak self] in
            guard let self else { return }
            if moved {
                let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                let focused = pid > 0 ? self.focusedElement(pid: pid) : nil
                if self.focusEpoch.observeNotification(focused: focused.map { AnyHashable($0) }) {
                    self.lastRangeWindow.clear()
                    self.send(.focusMoved(focusChangeEpoch: self.focusEpoch.value))
                }
            }
            if moved || ProactivityWindowCachePolicy.shouldInvalidate(forNotification: notification) {
                self.windowCache = nil
            }
            self.scheduleSampleOnWork()
        }
    }

    /// Any thread: a notification came. Samples coalesce to one per 50 ms.
    func scheduleSample() {
        work.async { [weak self] in
            // Window notifications also mean the cached window may be stale.
            self?.windowCache = nil
            self?.scheduleSampleOnWork()
        }
    }

    private func scheduleSampleOnWork() {
        guard !sampleScheduled else { return }
        sampleScheduled = true
        let earliest = lastSampleAt + .milliseconds(ProactivitySensor.minSampleIntervalMs)
        work.asyncAfter(deadline: max(earliest, .now())) { [weak self] in
            guard let self else { return }
            self.sampleScheduled = false
            self.sampleNow(requestId: nil)
        }
    }

    private func pollFocusedInputIfNeeded() {
        guard policy.configured, !environment.locked, environment.sessionActive, !environment.screenSharing,
              environment.accessibilityGranted, !IsSecureEventInputEnabled(),
              DispatchTime.now() >= lastSampleAt + .milliseconds(250),
              let front = NSWorkspace.shared.frontmostApplication,
              let bundleId = front.bundleIdentifier, !bundleId.isEmpty,
              !ProactivitySensor.isBuiltInBlocked(bundleId), !blockedBundleIds.contains(bundleId),
              let last = lastFocus, last.app?.pid == front.processIdentifier
        else { return }
        let isBrowser = policy.isBrowser(bundleId)
        let isAllowedBrowserOrigin = isBrowser
            && last.window?.isPrivateWindow != true
            && policy.isAllowedBrowserOrigin(last.window?.pageOrigin, anchorUrl: last.window?.anchorUrl)
        guard ProactivityAXActivationPolicy.shouldPollFocusedInput(
            veto: last.veto,
            editable: last.element?.editable == true,
            axEnabled: hasActiveAX(pid: front.processIdentifier),
            isBrowser: isBrowser,
            isAllowedBrowserOrigin: isAllowedBrowserOrigin
        ) else { return }
        sampleNow(requestId: nil)
    }

    private func sampleNow(requestId: String?) {
        lastSampleAt = .now()
        let front = NSWorkspace.shared.frontmostApplication
        let app = front.map {
            ProactivityAppInfo(
                bundleId: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "", pid: $0.processIdentifier,
                appVersion: $0.bundleURL.flatMap { Bundle(url: $0) }?
                    .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            )
        }
        let nowUptimeNs = DispatchTime.now().uptimeNanoseconds
        let keyDownAge = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        let hasRecentKeyDown = app.map {
            recentKeyDown.evaluate(pid: $0.pid, secondsSinceKeyDown: keyDownAge, nowUptimeNs: nowUptimeNs)
        } ?? false
        var context = ProactivitySampleContext(
            bundleId: app?.bundleId,
            blockedBundleIds: blockedBundleIds,
            accessibilityTrusted: environment.accessibilityGranted || AXIsProcessTrusted(),
            screenLocked: environment.locked,
            sessionActive: environment.sessionActive,
            screenSharing: environment.screenSharing,
            secureEventInput: IsSecureEventInputEnabled(),
            recentKeyDown: hasRecentKeyDown
        )
        var window: ProactivityWindowInfo?
        var result: ProactivitySampleResult
        var elementHash: Int?
        if let app, ProactivitySafeReadOrder.contextVeto(context, policy: policy) == nil {
            let isBrowser = policy.isBrowser(app.bundleId)
            let initialFocused: AXUIElement? = isBrowser ? focusedElement(pid: app.pid) : nil
            let readWin = readWindow(pid: app.pid, bundleId: app.bundleId, focused: initialFocused)
            window = readWin?.info
            context.windowFullscreen = window?.fullscreen ?? false
            context.windowMetadataTrusted = window?.metadataTrusted ?? false
            context.isPrivateWindow = window?.isPrivateWindow ?? false
            let exclusionOrigins = window?.exclusionOrigins ?? []
            let canActivateAX = ProactivityAXActivationPolicy.shouldActivate(
                context: context, policy: policy, bundleId: app.bundleId,
                windowTitle: window?.title, pageOrigin: window?.pageOrigin,
                isPrivateWindow: window?.isPrivateWindow ?? false,
                extraExclusionOrigins: exclusionOrigins
            )
            if isBrowser && initialFocused == nil {
                // Never grab a newly appeared focus element in this same sample after Phase A activation;
                // only schedule one follow-up sample when Phase A actually performed a fresh activation (0 Hz steady state).
                if canActivateAX && probeAX(pid: app.pid, bundleId: app.bundleId, fallback: false) {
                    scheduleSampleOnWork()
                }
                let veto = ProactivitySafeReadOrder.contextVeto(
                    context, policy: policy, pageOrigin: window?.pageOrigin, anchorUrl: window?.anchorUrl
                ) ?? policy.preElementVeto(
                    bundleId: app.bundleId, windowTitle: window?.title, pageOrigin: window?.pageOrigin,
                    anchorUrl: window?.anchorUrl, extraExclusionOrigins: exclusionOrigins
                )
                result = ProactivitySampleResult(element: nil, veto: veto ?? .noFocus, axCalls: 0)
                focusEpoch.settle(focused: nil)
            } else {
                if canActivateAX { probeAX(pid: app.pid, bundleId: app.bundleId, fallback: false) }
                let isAllowedBrowserDoc = isBrowser && policy.configured
                    && policy.isAllowedBrowserOrigin(window?.pageOrigin, anchorUrl: window?.anchorUrl)
                let allowSelection = policy.allowsSelectionRead(
                    bundleId: app.bundleId, pageOrigin: window?.pageOrigin, anchorUrl: window?.anchorUrl
                )
                var reader = AXElementReader(
                    app: AXUIElementCreateApplication(app.pid),
                    isBrowser: isBrowser,
                    isAllowedBrowserDoc: isAllowedBrowserDoc,
                    allowSelection: allowSelection,
                    expectedFocused: initialFocused,
                    expectedWindow: readWin?.axWindow,
                    lastRangeWindow: lastRangeWindow
                )
                result = ProactivitySafeReadOrder.sample(
                    context: context, policy: policy, windowTitle: window?.title,
                    pageOrigin: window?.pageOrigin, anchorUrl: window?.anchorUrl,
                    extraExclusionOrigins: exclusionOrigins,
                    reader: &reader
                )
                lastRangeWindow = reader.lastRangeWindow
                if reader.drifted {
                    scheduleSampleOnWork()
                }
                if canActivateAX, result.veto == .noFocus || (result.veto == nil && result.element?.editable == false) {
                    if ProactivityAXActivationPolicy.needsEnhancedUIFallback(for: result, bundleId: app.bundleId) {
                        probeAX(pid: app.pid, bundleId: app.bundleId, fallback: true)
                    }
                    reprobeAXIfReset(pid: app.pid, bundleId: app.bundleId)
                }
                elementHash = reader.element.map { ProactivityFocus.elementHash(CFHash($0)) }
                focusEpoch.settle(focused: reader.element.map { AnyHashable($0) })
            }
        } else {
            focusEpoch.settle(focused: nil)
            result = ProactivitySampleResult(
                element: nil, veto: app == nil ? .noFocus : ProactivitySafeReadOrder.contextVeto(context, policy: policy),
                axCalls: 0
            )
        }
        var focus = ProactivityFocus(
            requestId: requestId, seq: seq, app: app,
            // A blocked app's window title is not sent either.
            window: result.veto == .blockedApp ? nil : window,
            element: result.element, cjkInputSource: cjkInputSource, focusChangeEpoch: focusEpoch.value,
            elementHash: elementHash, veto: result.veto
        )
        if requestId == nil, let lastFocus, lastFocus.sameContent(as: focus) { return }
        seq += 1
        focus.seq = seq
        lastFocus = focus
        send(.focus(focus))
    }

    /// The focused window of `pid`: AX focused/main window (1-2 IPC) and its attributes (1 batched IPC), and its CGWindowID
    /// by strict pid + bounds match. Non-browser windows are cached briefly (1s TTL); browsers NEVER reuse cached
    /// `windowCache` title/URL/origin metadata (eliminates cross-tab TOCTOU), and only cache immutable window-level
    /// private-chrome verdicts in `privateWindowCache` (bypassed when `bypassCache == true`, never caching cold trees).
    private func readWindow(
        pid: pid_t, bundleId: String?, focused: AXUIElement? = nil, bypassCache: Bool = false
    ) -> (info: ProactivityWindowInfo, axWindow: AXUIElement?)? {
        let isBrowser = policy.isBrowser(bundleId)
        if !isBrowser, !bypassCache, let c = windowCache, ProactivityWindowCachePolicy.shouldReuse(
            cachedPid: c.pid, requestPid: pid,
            cachedAtUptimeNs: c.cachedAt.uptimeNanoseconds, nowUptimeNs: DispatchTime.now().uptimeNanoseconds
        ) { return (c.info, nil) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, ProactivitySensor.axMessagingTimeout)
        var raw: CFTypeRef?
        var err = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &raw)
        let untrusted = ProactivityWindowInfo(
            windowId: nil, title: nil, frame: nil, documentPath: nil, fullscreen: false, metadataTrusted: false
        )
        if ProactivityWindowFallback.shouldFallbackToMainWindow(focusedError: err.rawValue) {
            raw = nil
            err = AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &raw)
        }
        // No focused/main window is a plain answer; any other error leaves the window unjudgeable (not cached).
        if ProactivityWindowFallback.shouldFallbackToMainWindow(focusedError: err.rawValue) { return nil }
        guard err == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return (untrusted, nil) }
        let window = raw as! AXUIElement
        let names = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXDocumentAttribute, "AXFullScreen"]
        // A title or full-screen read that failed is never taken as "" or false.
        guard case let .values(values) = copyBatch(window, names) else { return (untrusted, window) }
        let title = values[0] as? String
        let frame = rect(position: values[1], size: values[2])
        var isPrivateWindow = ProactivityBrowserPrivacy.isPrivateTitle(title)
        var metadataTrusted = true
        if isBrowser && !isPrivateWindow {
            let privacyVerdict = privateWindowCache.check(
                window, pid: pid, bypassCache: bypassCache, sameWindow: { CFEqual($0, $1) }
            ) {
                let chromeDeadline = DispatchTime.now() + .milliseconds(50)
                return ProactivityBrowserPrivacy.detectPrivateChromeWithEvidence(
                    root: window,
                    inspect: { copyChromeNode($0) },
                    children: { copyAXElementsPaged($0, kAXChildrenAttribute, limit: ProactivityBrowserPrivacy.privateChromeMaxChildren + 1) },
                    isExpired: { DispatchTime.now() >= chromeDeadline }
                )
            }
            switch privacyVerdict {
            case .normal:
                isPrivateWindow = false
            case .privateWindow:
                isPrivateWindow = true
            case .indeterminate:
                // Timeout, incomplete scan, or AX error: fail closed (invalidates any stale .normal cache entry).
                metadataTrusted = false
            }
        }
        // A browser page's origin (site exclusions) and, on anchor hosts, its URL (lanes T and R); never logged,
        // and never read for private/incognito or untrusted windows.
        // Strict separation: window AXDocument / BFS URLs are deny-only exclusion evidence (and non-content metadata
        // when `focused == nil`); positive document authorization comes ONLY from `resolveBoundFocusWebAreaURL`.
        var documentPath: String?
        var pageOrigin: String?
        var anchorUrl: String?
        var exclusionOrigins: [String] = []
        if metadataTrusted && !isPrivateWindow {
            if isBrowser {
                let rawWindowDoc = values[3] as? String
                if let docOrigin = ProactivityWindowDocument.readWithExclusion(rawWindowDoc, isBrowser: true).exclusionOrigin {
                    exclusionOrigins.append(docOrigin)
                }
                let urlDeadline = DispatchTime.now() + ProactivityBrowserPrivacy.urlBfsBudgetSeconds
                if let focused {
                    if let resolved = ProactivityBrowserPrivacy.resolveBoundFocusWebAreaURL(
                        focused: focused,
                        window: window,
                        role: { copyAXString($0, kAXRoleAttribute) },
                        parent: { copyAXElement($0, kAXParentAttribute) },
                        url: { copyAXURLString($0) },
                        ownerWindow: { copyAXElement($0, kAXWindowAttribute) },
                        sameWindow: { CFEqual($0, $1) },
                        isExpired: { DispatchTime.now() >= urlDeadline }
                    ) {
                        let parsed = ProactivityWindowDocument.readWithExclusion(resolved, isBrowser: true)
                        pageOrigin = parsed.pageOrigin
                        anchorUrl = parsed.anchorUrl
                        if let boundOrigin = parsed.exclusionOrigin, !exclusionOrigins.contains(boundOrigin) {
                            exclusionOrigins.append(boundOrigin)
                        }
                    }
                } else {
                    if let resolved = ProactivityBrowserPrivacy.resolveWindowMetadataURL(
                        window: window,
                        windowDocument: rawWindowDoc,
                        role: { copyAXString($0, kAXRoleAttribute) },
                        url: { copyAXURLString($0) },
                        children: { copyAXElementsPaged($0, kAXChildrenAttribute, limit: ProactivityBrowserPrivacy.urlBfsMaxChildren) ?? [] },
                        ownerWindow: { copyAXElement($0, kAXWindowAttribute) },
                        sameWindow: { CFEqual($0, $1) },
                        isExpired: { DispatchTime.now() >= urlDeadline }
                    ) {
                        let parsed = ProactivityWindowDocument.readWithExclusion(resolved, isBrowser: true)
                        pageOrigin = parsed.pageOrigin
                        anchorUrl = parsed.anchorUrl
                        if let metaOrigin = parsed.exclusionOrigin, !exclusionOrigins.contains(metaOrigin) {
                            exclusionOrigins.append(metaOrigin)
                        }
                    }
                }
            } else {
                let parsed = ProactivityWindowDocument.read(values[3] as? String, isBrowser: false)
                documentPath = parsed.documentPath
            }
        }
        let fullscreen = (values[4] as? Bool) ?? false
        var windowId: Int?
        if let frame {
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
            windowId = ProactivityWindowMatcher.match(
                pid: pid, axFrame: frame, candidates: list.compactMap(ProactivityCGWindow.init(info:))
            )
        }
        if windowId == nil, let wid = Self.axWindowId(of: window) {
            windowId = wid
        }
        let info = ProactivityWindowInfo(
            windowId: windowId, title: title, frame: frame, documentPath: documentPath, pageOrigin: pageOrigin,
            anchorUrl: anchorUrl, fullscreen: fullscreen, metadataTrusted: metadataTrusted,
            isPrivateWindow: isPrivateWindow, exclusionOrigins: exclusionOrigins
        )
        windowCache = ProactivityWindowCachePolicy.shouldCache(info, isBrowser: isBrowser)
            ? (pid, info, DispatchTime.now()) : nil
        return (info, window)
    }

    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let axGetWindow: AXUIElementGetWindowFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
    }()

    private static func axWindowId(of window: AXUIElement) -> Int? {
        guard let axGetWindow else { return nil }
        var wid: CGWindowID = 0
        guard axGetWindow(window, &wid) == .success, wid > 0 else { return nil }
        return Int(wid)
    }
}

// MARK: - Accessibility reads

/// The three element reads in the safe order; each is one Accessibility IPC.
private struct AXElementReader: ProactivityElementReader {
    let app: AXUIElement
    let isBrowser: Bool
    let isAllowedBrowserDoc: Bool
    let allowSelection: Bool
    let expectedFocused: AXUIElement?
    let expectedWindow: AXUIElement?
    var element: AXUIElement?
    var lastRole: String?
    var drifted = false
    var lastRangeWindow: ProactivityBoundedText.LastRangeWindow
    /// When the Mail path's time ends, from its first step (`readWebAreaEditable`).
    var mailDeadline: DispatchTime?

    init(
        app: AXUIElement,
        isBrowser: Bool = false,
        isAllowedBrowserDoc: Bool = false,
        allowSelection: Bool = true,
        expectedFocused: AXUIElement? = nil,
        expectedWindow: AXUIElement? = nil,
        lastRangeWindow: ProactivityBoundedText.LastRangeWindow = .init()
    ) {
        self.app = app
        self.isBrowser = isBrowser
        self.isAllowedBrowserDoc = isAllowedBrowserDoc
        self.allowSelection = allowSelection
        self.expectedFocused = expectedFocused
        self.expectedWindow = expectedWindow
        self.lastRangeWindow = lastRangeWindow
        AXUIElementSetMessagingTimeout(app, ProactivitySensor.axMessagingTimeout)
    }

    /// Verifies that the focused element and focused window have not drifted mid-sample on browser tabs.
    /// For browsers, BOTH `expectedFocused` and `expectedWindow` must be non-nil and match live AX state.
    private mutating func verifyNotDrifted() -> Bool {
        guard isBrowser else { return true }
        guard let expectedFocused, let expectedWindow else {
            drifted = true
            return false
        }
        do {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID(),
                  CFEqual(raw as! AXUIElement, expectedFocused)
            else {
                drifted = true
                return false
            }
        }
        do {
            var raw: CFTypeRef?
            var err = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &raw)
            if ProactivityWindowFallback.shouldFallbackToMainWindow(focusedError: err.rawValue) {
                raw = nil
                err = AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &raw)
            }
            guard err == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID(),
                  CFEqual(raw as! AXUIElement, expectedWindow)
            else {
                drifted = true
                return false
            }
        }
        return true
    }

    mutating func readFocusedElement() -> ProactivityAXRead<Void> {
        if isBrowser {
            guard let expectedFocused else { return .missing }
            element = expectedFocused
            return .value(())
        }
        if let expectedFocused {
            element = expectedFocused
            return .value(())
        }
        var raw: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &raw)
        switch error {
        case .success:
            guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return .missing }
            element = (raw as! AXUIElement)
            return .value(())
        case .cannotComplete: return .timedOut
        case .apiDisabled: return .denied
        case .noValue, .attributeUnsupported, .notImplemented: return .missing
        default: return .failed
        }
    }

    mutating func readRoles() -> ProactivityAXRead<ProactivityRoleRead> {
        guard let element else { return .missing }
        switch copyBatch(element, [kAXRoleAttribute, kAXSubroleAttribute, "AXEditable"]) {
        case .timedOut: return .timedOut
        case .failed: return .failed
        case let .values(values):
            let role = values[0] as? String
            let subrole = values[1] as? String
            lastRole = role
            return ProactivityRoleRead.resolve(
                role: role,
                subrole: subrole,
                axEditable: values[2] as? Bool,
                probeValueSettable: {
                    var settable = DarwinBoolean(false)
                    switch AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) {
                    case .success: return .value(settable.boolValue)
                    case .cannotComplete: return .timedOut
                    case .apiDisabled: return .denied
                    case .attributeUnsupported, .noValue, .notImplemented: return .missing
                    default: return .failed
                    }
                }
            )
        }
    }

    mutating func readValues() -> ProactivityAXRead<ProactivityValueRead> {
        guard let element else { return .missing }
        guard verifyNotDrifted() else { return .failed }
        let values: [Any?]
        switch copyBatch(element, [kAXNumberOfCharactersAttribute, kAXPositionAttribute, kAXSizeAttribute, "AXMarkedTextRange"]) {
        case .timedOut: return .timedOut
        case .failed: return .failed
        case let .values(read): values = read
        }
        var decodedMarkedLen: Int?
        if let range = values[3], CFGetTypeID(range as CFTypeRef) == AXValueGetTypeID() {
            var cfRange = CFRange()
            if AXValueGetValue(range as! AXValue, .cfRange, &cfRange) {
                decodedMarkedLen = cfRange.length
            }
        }
        let marked: Int?
        switch ProactivitySafeReadOrder.decodeMarkedRange(present: values[3] != nil, decodedLength: decodedMarkedLen) {
        case .none: marked = nil
        case let .length(length): marked = length
        // Present AXMarkedTextRange that failed CFRange decoding: fail closed (never emit text or selection).
        case .unknown: return .failed
        }
        let charCount = (values[0] as? NSNumber)?.intValue
        var text: String?
        var rangeWin = lastRangeWindow
        let valueRead = ProactivityBoundedText.readValue(
            characterCount: { charCount.map { .value($0) } ?? .missing },
            selectedRangeLocation: { readSelectedTextRangeLocation(for: element) },
            readFullValue: { copyAXValueRead(element) },
            readRange: { readRangeText(for: element, range: $0) },
            lastWindow: &rangeWin,
            elementKey: AnyHashable(element)
        )
        lastRangeWindow = rangeWin
        switch valueRead {
        case .timedOut: return .timedOut
        case .denied: return .denied
        case .failed: return .failed
        case .missing: text = nil
        case let .value(readText): text = readText
        }
        if isAllowedBrowserDoc, let role = lastRole {
            let tableDeadline = DispatchTime.now() + ProactivityTableReader.budgetSeconds
            let isExpired: () -> Bool = { DispatchTime.now() >= tableDeadline }
            let inTable = ProactivitySensor.browserTableRoles.contains(role)
                || ((role == "AXStaticText" || role == "AXGroup")
                    && ProactivityTableReader.hasTableAncestor(
                        from: element,
                        maxDepth: 2,
                        role: { copyAXString($0, kAXRoleAttribute) },
                        parent: { copyAXElement($0, kAXParentAttribute) },
                        isExpired: isExpired
                    ))
            if inTable, !isExpired(), let table = readBoundedTable(for: element, deadline: tableDeadline) {
                text = table
            } else if (text ?? "").isEmpty, role == "AXHeading", !isExpired() {
                text = copyAXString(element, kAXTitleAttribute)
            }
        }
        let (selectedText, selectionBounds) = allowSelection ? readSelection(for: element) : (nil, nil)
        guard verifyNotDrifted() else { return .failed }
        return .value(ProactivityValueRead(
            value: text,
            frame: rect(position: values[1], size: values[2]),
            markedTextLength: marked,
            selectedText: selectedText,
            selectionBounds: selectionBounds
        ))
    }

    private func readSelectedTextRangeLocation(
        for element: AXUIElement, deadline: DispatchTime? = nil
    ) -> ProactivityAXRead<Int> {
        if let deadline, DispatchTime.now() >= deadline { return .timedOut }
        var rangeRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef)
        if let deadline, DispatchTime.now() >= deadline { return .timedOut }
        switch err {
        case .success:
            guard let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return .missing }
            var cfRange = CFRange()
            guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &cfRange) else { return .failed }
            return .value(cfRange.location)
        case .cannotComplete:
            return .timedOut
        case .apiDisabled:
            return .denied
        case .attributeUnsupported, .noValue, .notImplemented:
            return .missing
        default:
            return .failed
        }
    }

    private func readRangeText(
        for element: AXUIElement, range: CFRange, deadline: DispatchTime? = nil
    ) -> ProactivityAXRead<String?> {
        if let deadline, DispatchTime.now() >= deadline { return .timedOut }
        var r = range
        guard let rv = AXValueCreate(.cfRange, &r) else { return .failed }
        let (raw, err) = parameterizedWithError(element, kAXStringForRangeParameterizedAttribute, rv)
        if let deadline, DispatchTime.now() >= deadline { return .timedOut }
        switch err {
        case .success:
            return .value(raw as? String)
        case .cannotComplete:
            return .timedOut
        case .apiDisabled:
            return .denied
        case .attributeUnsupported, .parameterizedAttributeUnsupported, .noValue, .notImplemented:
            return .missing
        default:
            return .failed
        }
    }

    private func copyAXValueRead(
        _ element: AXUIElement, deadline: DispatchTime? = nil
    ) -> ProactivityAXRead<String?> {
        if let deadline, DispatchTime.now() >= deadline { return .timedOut }
        var valRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valRef)
        if let deadline, DispatchTime.now() >= deadline { return .timedOut }
        switch err {
        case .success:
            return .value(valRef as? String)
        case .cannotComplete:
            return .timedOut
        case .apiDisabled:
            return .denied
        case .attributeUnsupported, .noValue, .notImplemented:
            return .missing
        default:
            return .failed
        }
    }

    private func copyAXCharacterCount(
        _ element: AXUIElement, deadline: DispatchTime? = nil
    ) -> ProactivityAXRead<Int> {
        if let deadline, DispatchTime.now() >= deadline { return .timedOut }
        var countRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef)
        if let deadline, DispatchTime.now() >= deadline { return .timedOut }
        switch err {
        case .success:
            if let count = (countRef as? NSNumber)?.intValue { return .value(count) }
            return .missing
        case .cannotComplete:
            return .timedOut
        case .apiDisabled:
            return .denied
        case .attributeUnsupported, .noValue, .notImplemented:
            return .missing
        default:
            return .failed
        }
    }

    /// Two-phase bounded table read: Phase 1 reads ONLY `[AXRole, AXSubrole]`; Phase 2 reads bounded text via
    /// `ProactivityBoundedText.readValue` (never copying oversized `AXValue`) with `AXTitle` fallback ONLY for
    /// nodes that passed `isAllowedRole` and `isTextReadableRole`. Shares a strict 100ms deadline across every IPC.
    private func readBoundedTable(for focused: AXUIElement, deadline: DispatchTime) -> String? {
        let isExpired: () -> Bool = { DispatchTime.now() >= deadline }
        return ProactivityTableReader.readMarkdownTable(
            from: focused,
            readRole: { node in
                guard !isExpired(),
                      case let .values(vals) = copyBatch(node, [kAXRoleAttribute, kAXSubroleAttribute])
                else { return nil }
                return ProactivityRoleRead(role: vals[0] as? String, subrole: vals[1] as? String)
            },
            readText: { node in
                ProactivityBoundedText.readTableCellText(
                    characterCount: { copyAXCharacterCount(node, deadline: deadline) },
                    selectedRangeLocation: { readSelectedTextRangeLocation(for: node, deadline: deadline) },
                    readFullValue: { copyAXValueRead(node, deadline: deadline) },
                    readRange: { readRangeText(for: node, range: $0, deadline: deadline) },
                    readTitle: { copyAXString(node, kAXTitleAttribute) },
                    isExpired: isExpired
                )
            },
            parent: { node in
                guard !isExpired() else { return nil }
                return copyAXElement(node, kAXParentAttribute)
            },
            rows: { node in
                guard !isExpired() else { return [] }
                return copyAXElementsPaged(node, kAXRowsAttribute, limit: ProactivityTableReader.maxRows) ?? []
            },
            children: { node in
                guard !isExpired() else { return [] }
                return copyAXElementsPaged(node, kAXChildrenAttribute, limit: ProactivityTableReader.maxCols) ?? []
            },
            isExpired: isExpired
        )
    }

    /// Best-effort, fail-open read of selected text and its screen bounds. Unsupported attributes or errors return
    /// `(nil, nil)` and never fail the sample.
    private func readSelection(for element: AXUIElement) -> (String?, CGRect?) {
        var selRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selRef) == .success,
              let cleaned = ProactivitySafeReadOrder.cleanedSelectedText(selRef as? String)
        else { return (nil, nil) }
        var rangeRef: CFTypeRef?
        var bounds: CGRect?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeRef,
           let raw = parameterized(element, kAXBoundsForRangeParameterizedAttribute, rangeRef),
           CFGetTypeID(raw) == AXValueGetTypeID()
        {
            var rect = CGRect.zero
            if AXValueGetValue(raw as! AXValue, .cgRect, &rect),
               rect.origin.x.isFinite, rect.origin.y.isFinite,
               rect.width.isFinite, rect.height.isFinite,
               rect.width > 0, rect.height > 0
            {
                bounds = rect
            }
        }
        return (cleaned, bounds)
    }

    /// Best-effort, fail-open read of a WebKit text-marker selection's text and screen bounds within `deadline`.
    private func readWebAreaSelection(
        for element: AXUIElement, markerRange: CFTypeRef, deadline: DispatchTime
    ) -> (String?, CGRect?) {
        guard DispatchTime.now() < deadline else { return (nil, nil) }
        let rawText = parameterized(element, "AXStringForTextMarkerRange", markerRange) as? String
        let cleaned = ProactivitySafeReadOrder.cleanedSelectedText(rawText)
        guard let cleaned else {
            return DispatchTime.now() < deadline ? readSelection(for: element) : (nil, nil)
        }
        var bounds: CGRect?
        if DispatchTime.now() < deadline,
           let rawBounds = parameterized(element, "AXBoundsForTextMarkerRange", markerRange),
           CFGetTypeID(rawBounds) == AXValueGetTypeID()
        {
            var rect = CGRect.zero
            if AXValueGetValue(rawBounds as! AXValue, .cgRect, &rect),
               rect.origin.x.isFinite, rect.origin.y.isFinite,
               rect.width.isFinite, rect.height.isFinite,
               rect.width > 0, rect.height > 0
            {
                bounds = rect
            }
        }
        return (cleaned, bounds)
    }

    /// Whether the web area's `AXValue` can be set: true in an editable WebKit view (Apple Mail's compose body).
    /// On Chromium `AXWebArea`, `AXValue` settable often returns `attributeUnsupported`/`noValue`; try `AXEditable`
    /// first and return `.missing` (absent) rather than `.failed`, keeping real IPC/permission errors fail-closed.
    mutating func readWebAreaEditable() -> ProactivityAXRead<Bool> {
        mailDeadline = .now() + ProactivityMailText.budgetSeconds
        guard let element else { return .missing }
        var settable = DarwinBoolean(false)
        switch AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) {
        case .success: return .value(settable.boolValue)
        case .cannotComplete: return .timedOut
        case .apiDisabled: return .denied
        case .attributeUnsupported, .noValue, .notImplemented:
            var raw: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &raw) {
            case .success:
                if let editable = raw as? Bool { return .value(editable) }
                return .missing
            case .cannotComplete: return .timedOut
            case .apiDisabled: return .denied
            case .attributeUnsupported, .noValue, .notImplemented: return .missing
            default: return .failed
            }
        default: return .failed
        }
    }

    private mutating func readChromiumWebAreaValues(
        for element: AXUIElement, frame: CGRect?, marked: Int?, deadline: DispatchTime
    ) -> ProactivityAXRead<ProactivityValueRead> {
        if DispatchTime.now() >= deadline { return .timedOut }
        let text: String?
        var rangeWin = lastRangeWindow
        let valueRead = ProactivityBoundedText.readValue(
            characterCount: { copyAXCharacterCount(element, deadline: deadline) },
            selectedRangeLocation: { readSelectedTextRangeLocation(for: element, deadline: deadline) },
            readFullValue: { copyAXValueRead(element, deadline: deadline) },
            readRange: { readRangeText(for: element, range: $0, deadline: deadline) },
            lastWindow: &rangeWin,
            elementKey: AnyHashable(element)
        )
        lastRangeWindow = rangeWin
        switch valueRead {
        case .timedOut: return .timedOut
        case .denied: return .denied
        case .failed: return .failed
        case .missing: text = nil
        case let .value(s): text = s.map(ProactivitySafeReadOrder.truncated)
        }
        let (selectedText, selectionBounds) = (allowSelection && DispatchTime.now() < deadline)
            ? readSelection(for: element)
            : (nil, nil)
        return .value(ProactivityValueRead(
            value: text,
            frame: frame,
            markedTextLength: marked,
            selectedText: selectedText,
            selectionBounds: selectionBounds
        ))
    }

    /// A WebKit composer (Apple Mail's body) has no `AXValue`: its text comes from text markers, only the
    /// `maxValueChars` before the caret. Chromium `AXWebArea` falls back to bounded `AXSelectedText` + `AXValue`
    /// when WebKit text marker attributes are unsupported or absent.
    mutating func readWebAreaValues() -> ProactivityAXRead<ProactivityValueRead> {
        guard let element else { return .missing }
        guard verifyNotDrifted() else { return .failed }
        let deadline = mailDeadline ?? .now() + ProactivityMailText.budgetSeconds
        if DispatchTime.now() >= deadline { return .timedOut }
        let values: [Any?]
        switch copyBatch(element, [
            "AXSelectedTextMarkerRange", kAXPositionAttribute, kAXSizeAttribute, "AXTextInputMarkedTextMarkerRange",
        ]) {
        case .timedOut: return .timedOut
        case .failed: return .failed
        case let .values(read): values = read
        }
        let frame = rect(position: values[1], size: values[2])
        if DispatchTime.now() >= deadline { return .timedOut }
        var marked: Int?
        let range = values[3]
        if let range {
            let (rawLength, _) = parameterizedWithError(element, "AXLengthForTextMarkerRange", range as CFTypeRef)
            switch ProactivityMailText.markedText(rangePresent: true, length: rawLength) {
            case .none: marked = nil
            case let .length(length): marked = length
            // Composing with an input method, or not: unknown, so nothing is read (REQ-SENS-04).
            case .unknown: return .failed
            }
        }
        guard let selection = values[0],
              CFGetTypeID(selection as CFTypeRef) == AXTextMarkerRangeGetTypeID()
        else {
            if isBrowser {
                let res = readChromiumWebAreaValues(for: element, frame: frame, marked: marked, deadline: deadline)
                return verifyNotDrifted() ? res : .failed
            }
            let (selectedText, selectionBounds) = (allowSelection && DispatchTime.now() < deadline)
                ? readSelection(for: element)
                : (nil, nil)
            guard verifyNotDrifted() else { return .failed }
            return .value(ProactivityValueRead(
                value: nil,
                frame: frame,
                markedTextLength: marked,
                selectedText: selectedText,
                selectionBounds: selectionBounds
            ))
        }
        let caret = AXTextMarkerRangeCopyStartMarker(selection as! AXTextMarkerRange)
        var text = AXWebAreaText(area: element, deadline: deadline)
        switch ProactivityMailText.read(caret, in: &text) {
        case let .text(value, bounds):
            let (selectedText, selectionBounds) = allowSelection
                ? readWebAreaSelection(for: element, markerRange: selection as CFTypeRef, deadline: deadline)
                : (nil, nil)
            guard verifyNotDrifted() else { return .failed }
            return .value(ProactivityValueRead(
                value: value,
                frame: frame,
                markedTextLength: marked,
                textBounds: bounds,
                selectedText: selectedText,
                selectionBounds: selectionBounds
            ))
        case let .quoted(bounds):
            // The caret is in someone else's quoted words: nothing of them is read.
            guard verifyNotDrifted() else { return .failed }
            return .value(ProactivityValueRead(value: nil, frame: frame, markedTextLength: marked, textBounds: bounds))
        case .failed:
            if isBrowser && text.failedDueToUnsupported {
                let res = readChromiumWebAreaValues(for: element, frame: frame, marked: marked, deadline: deadline)
                return verifyNotDrifted() ? res : .failed
            }
            return .failed
        case .timedOut:
            return .timedOut
        }
    }
}

/// A mail web area's text through WebKit's text markers (`ProactivityMailText` bounds the calls).
private struct AXWebAreaText: ProactivityQuotedText {
    let area: AXUIElement
    let deadline: DispatchTime
    var failedDueToUnsupported = false

    var spent: Bool { DispatchTime.now() >= deadline }

    /// From the first to the last text marker (`ProactivityMailText.boundsCalls`), the time checked before each call.
    mutating func textBounds() -> CGRect? {
        guard !spent, case let .values(read) = copyBatch(area, ["AXStartTextMarker", "AXEndTextMarker"]),
              let start = read[0], let end = read[1], !spent,
              let range = parameterized(
                  area, "AXTextMarkerRangeForUnorderedTextMarkers", [start as CFTypeRef, end as CFTypeRef] as CFArray
              ),
              !spent,
              let raw = parameterized(area, "AXBoundsForTextMarkerRange", range),
              CFGetTypeID(raw) == AXValueGetTypeID()
        else { return nil }
        var bounds = CGRect.zero
        guard AXValueGetValue(raw as! AXValue, .cgRect, &bounds), bounds.width > 0, bounds.height > 0 else { return nil }
        return bounds
    }

    mutating func quoteLevel(at marker: AXTextMarker) -> Int? {
        let (raw, err) = parameterizedWithError(area, "AXUIElementForTextMarker", marker)
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            if isUnsupportedAXError(err) { failedDueToUnsupported = true }
            return nil
        }
        var level: CFTypeRef?
        switch AXUIElementCopyAttributeValue(raw as! AXUIElement, "AXBlockQuoteLevel" as CFString, &level) {
        case .success: return level as? Int
        // Text outside any blockquote may not carry the attribute at all.
        case .attributeUnsupported, .noValue, .notImplemented: return 0
        default: return nil
        }
    }

    mutating func previousParagraphStart(_ marker: AXTextMarker) -> AXTextMarker? {
        let (raw, err) = parameterizedWithError(area, "AXPreviousParagraphStartTextMarkerForTextMarker", marker)
        guard let raw, CFGetTypeID(raw) == AXTextMarkerGetTypeID() else {
            if isUnsupportedAXError(err) { failedDueToUnsupported = true }
            return nil
        }
        let (validRaw, validErr) = parameterizedWithError(area, "AXTextMarkerIsValid", raw)
        guard let valid = validRaw as? Bool else {
            if isUnsupportedAXError(validErr) { failedDueToUnsupported = true }
            return nil
        }
        // Before the first paragraph WebKit answers a marker that is no position (measured in Apple Mail): the top.
        return valid ? (raw as! AXTextMarker) : marker
    }

    func same(_ a: AXTextMarker, _ b: AXTextMarker) -> Bool { CFEqual(a, b) }

    mutating func offset(of marker: AXTextMarker) -> Int? {
        let (raw, err) = parameterizedWithError(area, "AXIndexForTextMarker", marker)
        guard let idx = raw as? Int else {
            if isUnsupportedAXError(err) { failedDueToUnsupported = true }
            return nil
        }
        return idx
    }

    mutating func marker(atOffset offset: Int) -> AXTextMarker? {
        let (raw, err) = parameterizedWithError(area, "AXTextMarkerForIndex", NSNumber(value: max(0, offset)))
        guard let raw, CFGetTypeID(raw) == AXTextMarkerGetTypeID() else {
            if isUnsupportedAXError(err) { failedDueToUnsupported = true }
            return nil
        }
        return (raw as! AXTextMarker)
    }

    mutating func text(from start: AXTextMarker, to end: AXTextMarker) -> String? {
        let (range, rangeErr) = parameterizedWithError(
            area, "AXTextMarkerRangeForUnorderedTextMarkers", [start, end] as CFArray
        )
        guard let range else {
            if isUnsupportedAXError(rangeErr) { failedDueToUnsupported = true }
            return nil
        }
        let (raw, textErr) = parameterizedWithError(area, "AXStringForTextMarkerRange", range)
        guard let str = raw as? String else {
            if isUnsupportedAXError(textErr) { failedDueToUnsupported = true }
            return nil
        }
        return str
    }
}

private func isUnsupportedAXError(_ error: AXError) -> Bool {
    error == .attributeUnsupported
        || error == .parameterizedAttributeUnsupported
        || error == .noValue
        || error == .notImplemented
}

/// One parameterized read; nil for any error.
private func parameterized(_ element: AXUIElement, _ name: String, _ parameter: CFTypeRef) -> CFTypeRef? {
    parameterizedWithError(element, name, parameter).0
}

private func parameterizedWithError(_ element: AXUIElement, _ name: String, _ parameter: CFTypeRef) -> (CFTypeRef?, AXError) {
    var value: CFTypeRef?
    let error = AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &value)
    return (error == .success ? value : nil, error)
}

private func copyAXString(_ element: AXUIElement, _ name: String) -> String? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success else { return nil }
    return raw as? String
}

private func copyAXURLString(_ element: AXUIElement) -> String? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &raw) == .success, let raw else {
        return nil
    }
    if let url = raw as? URL { return url.absoluteString }
    if let str = raw as? String { return str }
    return nil
}

private func copyAXElement(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
          let raw, CFGetTypeID(raw) == AXUIElementGetTypeID()
    else { return nil }
    return (raw as! AXUIElement)
}

private func copyAXElementsPaged(_ element: AXUIElement, _ name: String, limit: Int) -> [AXUIElement]? {
    guard limit > 0 else { return [] }
    var raw: CFArray?
    let err = AXUIElementCopyAttributeValues(element, name as CFString, 0, CFIndex(limit), &raw)
    switch err {
    case .success:
        return (raw as? [AXUIElement]) ?? []
    case .attributeUnsupported, .noValue, .notImplemented:
        return []
    default:
        return nil
    }
}

private func copyChromeNode(_ element: AXUIElement) -> ProactivityBrowserChromeNode? {
    let attrs = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXIdentifierAttribute]
    guard case let .values(values) = copyBatch(element, attrs) else { return nil }
    let role = values[0] as? String
    let labels = values.dropFirst().compactMap { ($0 as? String).flatMap { $0.isEmpty ? nil : $0 } }
    return ProactivityBrowserChromeNode(role: role, labels: labels)
}

private enum AXBatch {
    case values([Any?])
    case timedOut
    /// The call failed, or an attribute failed for another reason than being unsupported or empty.
    case failed
}

/// One batched read. An unsupported or empty attribute comes back nil; any other per-attribute error, or a failed
/// call, fails the whole batch closed.
private func copyBatch(_ element: AXUIElement, _ names: [String]) -> AXBatch {
    var raw: CFArray?
    let error = AXUIElementCopyMultipleAttributeValues(
        element, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw
    )
    if error == .cannotComplete { return .timedOut }
    guard error == .success, let array = raw as? [Any], array.count == names.count else { return .failed }
    var statuses: [ProactivityAXAttribute] = []
    let values = array.map { raw -> Any? in
        let decoded = ProactivityAXBatch.decodeBatchValue(raw)
        statuses.append(decoded.status)
        return decoded.value
    }
    return ProactivityAXBatch.trustworthy(statuses) ? .values(values) : .failed
}

private func rect(position: Any?, size: Any?) -> CGRect? {
    guard let position, let size,
          CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
          CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID()
    else { return nil }
    var point = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
          AXValueGetValue(size as! AXValue, .cgSize, &extent)
    else { return nil }
    return CGRect(origin: point, size: extent)
}

/// The paste's last step on this Mac: live focus reads, ⌘V by CGEvent to the card's app, the clipboard put back.
private struct LivePasteTarget: ProactivityPasteTarget {
    let pid: Int32
    let readTarget: () -> (Int?, Int?)
    let restore: () -> Void

    mutating func liveTarget() -> (windowId: Int?, elementHash: Int?) {
        let (window, element) = readTarget()
        return (window, element)
    }

    mutating func clipboardChangeCount() -> Int { NSPasteboard.general.changeCount }

    /// ⌘V once, to the app the card belongs to. Never Return or Enter.
    mutating func postCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        let vKey = CGKeyCode(kVK_ANSI_V)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        if ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: pid) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            down.setIntegerValueField(.eventSourceUserData, value: ForegroundHIDInputDriver.syntheticEventUserDataTag)
            up.setIntegerValueField(.eventSourceUserData, value: ForegroundHIDInputDriver.syntheticEventUserDataTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return
        }
        down.postToPid(pid)
        up.postToPid(pid)
    }

    mutating func restoreClipboard() { restore() }
}
