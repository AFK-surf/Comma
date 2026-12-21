import AppKit
import Darwin
import Foundation

/// Detects whether a target process is an Electron / Chromium Embedded Framework app.
/// Results are cached per PID (bounded to 64 entries) behind an `NSLock`.
enum ElectronTargetDetector {
    private final class Cache: @unchecked Sendable {
        static let shared = Cache()
        private let lock = NSLock()
        private var entries: [pid_t: Bool] = [:]
        private let maxEntries = 64

        func value(for pid: pid_t) -> Bool? {
            lock.withLock { entries[pid] }
        }

        func set(_ detected: Bool, for pid: pid_t) {
            lock.withLock {
                if entries.count >= maxEntries {
                    entries.removeAll()
                }
                entries[pid] = detected
            }
        }

        func clear() {
            lock.withLock { entries.removeAll() }
        }
    }

    static func isElectron(pid: pid_t) -> Bool {
        if let cached = Cache.shared.value(for: pid) {
            return cached
        }

        var detected = false
        if let app = NSRunningApplication(processIdentifier: pid) {
            let roots = appRoots(bundleURL: app.bundleURL, executableURL: app.executableURL)
            detected = hasElectronFramework(in: roots)
            if !detected {
                detected = hasChromiumRendererChild(pid: pid)
            }
        }

        Cache.shared.set(detected, for: pid)
        return detected
    }

    static func appRoots(bundleURL: URL?, executableURL: URL?) -> [URL] {
        var roots: [URL] = []
        if let bundleURL {
            roots.append(bundleURL)
        }
        // Stub-launched Electron apps (e.g. Discord Phoenix) keep Electron Framework.framework
        // inside the versioned `.app` bundle owning `executableURL`, not the outer `/Applications` stub.
        if let executableURL {
            var current = executableURL.deletingLastPathComponent()
            while current.path != "/" {
                if current.pathExtension == "app" {
                    if !roots.contains(current) {
                        roots.append(current)
                    }
                    break
                }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path {
                    break
                }
                current = parent
            }
        }
        return roots
    }

    static func hasElectronFramework(
        in appRoots: [URL],
        fileManager: FileManager = .default
    ) -> Bool {
        for url in appRoots {
            let electronFramework = url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
            let chromiumFramework = url.appendingPathComponent("Contents/Frameworks/Chromium Embedded Framework.framework")
            let electronIcon = url.appendingPathComponent("Contents/Resources/electron.icns")
            if fileManager.fileExists(atPath: electronFramework.path)
                || fileManager.fileExists(atPath: chromiumFramework.path)
                || fileManager.fileExists(atPath: electronIcon.path)
            {
                return true
            }
        }
        return false
    }

    static func clearCacheForTesting() {
        Cache.shared.clear()
    }

    private static func hasChromiumRendererChild(pid: pid_t) -> Bool {
        var childPids = [pid_t](repeating: 0, count: 64)
        // `proc_listchildpids` returns the number of PIDs written, not byte count.
        let count = Int(proc_listchildpids(pid, &childPids, Int32(childPids.count * MemoryLayout<pid_t>.stride)))
        guard count > 0 else { return false }

        var pathBuf = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        for i in 0 ..< min(count, childPids.count) {
            let len = proc_pidpath(childPids[i], &pathBuf, UInt32(pathBuf.count))
            guard len > 0 else { continue }
            let path = String(decoding: pathBuf.prefix(Int(len)), as: UTF8.self)
            if path.contains("Helper (Renderer).app") || path.contains("Electron Framework") {
                return true
            }
        }
        return false
    }
}
