import AppKit
import CoreGraphics
import CUShared
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// Short-lived cache of `SCWindow` handles keyed by `CGWindowID`, avoiding a
/// system-wide `SCShareableContent.excludingDesktopWindows` IPC (~50–150ms) on
/// consecutive screenshots of the same window while invalidating immediately on
/// TTL expiry, window-size drift, or capture error.
@available(macOS 14.0, *)
internal final class SCWindowLookupCache: @unchecked Sendable {
    static let shared = SCWindowLookupCache()
    static let defaultTTL: TimeInterval = 2.0

    private struct Entry {
        let window: SCWindow
        let cachedAtUptime: TimeInterval
        let frame: CGRect
    }

    private let lock = NSLock()
    private let ttl: TimeInterval
    private let now: () -> TimeInterval
    private var entries: [CGWindowID: Entry] = [:]

    init(
        ttl: TimeInterval = SCWindowLookupCache.defaultTTL,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.ttl = ttl
        self.now = now
    }

    func lookup(
        windowID: CGWindowID,
        liveBounds: CGRect? = nil,
        now overrideNow: TimeInterval? = nil
    ) -> SCWindow? {
        let current = overrideNow ?? now()
        return lock.withLock {
            guard let entry = entries[windowID] else { return nil }
            let elapsed = current - entry.cachedAtUptime
            guard elapsed >= 0, elapsed < ttl else {
                entries.removeValue(forKey: windowID)
                return nil
            }
            if let liveBounds,
               abs(liveBounds.origin.x - entry.frame.origin.x) > 1.0
               || abs(liveBounds.origin.y - entry.frame.origin.y) > 1.0
               || abs(liveBounds.width - entry.frame.width) > 1.0
               || abs(liveBounds.height - entry.frame.height) > 1.0
            {
                entries.removeValue(forKey: windowID)
                return nil
            }
            return entry.window
        }
    }

    func store(_ window: SCWindow, now overrideNow: TimeInterval? = nil) {
        let current = overrideNow ?? now()
        lock.withLock {
            if entries.count >= 32 {
                entries = entries.filter { current - $0.value.cachedAtUptime < ttl }
            }
            entries[window.windowID] = Entry(
                window: window,
                cachedAtUptime: current,
                frame: window.frame
            )
        }
    }

    func invalidate(windowID: CGWindowID) {
        lock.withLock {
            entries.removeValue(forKey: windowID)
        }
    }

    func invalidateAll() {
        lock.withLock {
            entries.removeAll()
        }
    }
}

enum BackgroundWindowCapture {
    static func captureWindowScreenshot(
        windowID: Int,
        capture: (Int) -> (url: URL, size: CGSize)? = {
            captureWithScreenCaptureKit(windowID: $0) ?? captureWithCGWindowList(windowID: $0)
        },
        preflight: () -> Bool = CGPreflightScreenCaptureAccess
    ) throws -> (url: URL, size: CGSize)? {
        let image = capture(windowID)
        if image == nil, !preflight() { throw ComputerUseError.screenRecordingPermissionRequired }
        return image
    }

    @available(macOS 14.0, *)
    private static func captureWithScreenCaptureKit(windowID: Int) -> (url: URL, size: CGSize)? {
        let box = CaptureResultBox()
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached {
            let result: (url: URL, size: CGSize)? = if let image = await captureWindowImage(windowID: CGWindowID(windowID)),
                                                       let url = writeJPEG(image, prefix: "sckit-capture")
            {
                (url: url, size: CGSize(width: image.width, height: image.height))
            } else {
                nil
            }
            box.set(result)
            semaphore.signal()
        }

        guard semaphore.wait(timeout: .now() + 3) == .success else {
            return nil
        }
        return box.get()
    }

    private static func captureWithCGWindowList(windowID: Int) -> (url: URL, size: CGSize)? {
        guard let image = CGWindowListCreateImage(
            .null,
            .optionIncludingWindow,
            CGWindowID(windowID),
            [.bestResolution, .boundsIgnoreFraming]
        ) else {
            return nil
        }

        let fitted = fitToImageLimits(image)
        return writeJPEG(fitted, prefix: "capture").map {
            (url: $0, size: CGSize(width: fitted.width, height: fitted.height))
        }
    }

    @available(macOS 14.0, *)
    private static func captureWindowImage(windowID: CGWindowID) async -> CGImage? {
        let liveBounds = liveCGWindowBounds(for: windowID)
        if let cached = SCWindowLookupCache.shared.lookup(windowID: windowID, liveBounds: liveBounds) {
            if let image = try? await captureWindowImage(for: cached, frame: liveBounds ?? cached.frame) {
                return image
            }
            SCWindowLookupCache.shared.invalidate(windowID: windowID)
        }

        do {
            // The desktop's own windows (wallpaper, icons) are never asked for: they are not listed.
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }
            SCWindowLookupCache.shared.store(window)
            return try await captureWindowImage(for: window, frame: liveBounds ?? window.frame)
        } catch {
            SCWindowLookupCache.shared.invalidate(windowID: windowID)
            return nil
        }
    }

    @available(macOS 14.0, *)
    private static func captureWindowImage(for window: SCWindow, frame: CGRect) async throws -> CGImage {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = scaleFactor(for: frame)
        // Capture straight at the size the model accepts; click
        // coordinates map through the recorded screenshot size.
        let fitted = AnthropicImageLimits.fittedSize(
            width: Int((frame.width * scale).rounded()),
            height: Int((frame.height * scale).rounded())
        )
        let config = SCStreamConfiguration()
        config.width = fitted.width
        config.height = fitted.height
        config.showsCursor = false

        return try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
    }

    private static func liveCGWindowBounds(for windowID: CGWindowID) -> CGRect? {
        guard windowID != 0,
              let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let row = info.first,
              let dict = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dict),
              !rect.isEmpty
        else {
            return nil
        }
        return rect
    }

    private static func fitToImageLimits(_ image: CGImage) -> CGImage {
        let fitted = AnthropicImageLimits.fittedSize(width: image.width, height: image.height)
        if fitted.width == image.width, fitted.height == image.height { return image }
        guard let context = CGContext(
            data: nil,
            width: fitted.width,
            height: fitted.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: fitted.width, height: fitted.height))
        return context.makeImage() ?? image
    }

    internal static let maxJPEGBytes = 512 * 1024
    internal static let jpegQualitySteps: [CGFloat] = [0.85, 0.72, 0.58]

    internal static func encodeJPEGData(_ image: CGImage, maxBytes: Int = maxJPEGBytes) -> Data? {
        var lastEncoded: Data?
        let jpegUTI = UTType.jpeg.identifier as CFString
        for quality in jpegQualitySteps {
            let buffer = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(buffer, jpegUTI, 1, nil) else {
                continue
            }
            let options: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: quality,
            ]
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                continue
            }
            let data = buffer as Data
            lastEncoded = data
            if data.count <= maxBytes {
                return data
            }
        }
        return lastEncoded
    }

    private static func writeJPEG(_ image: CGImage, prefix: String) -> URL? {
        guard let data = encodeJPEGData(image) else {
            return writePNG(image, prefix: prefix)
        }

        do {
            try ComputerUseSnapshotStore.ensureRootDirectory()
            let url = ComputerUseSnapshotStore.rootURL.appendingPathComponent(
                "\(prefix)-\(UUID().uuidString.lowercased()).jpg"
            )
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private static func writePNG(_ image: CGImage, prefix: String) -> URL? {
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            return nil
        }

        do {
            try ComputerUseSnapshotStore.ensureRootDirectory()
            let url = ComputerUseSnapshotStore.rootURL.appendingPathComponent(
                "\(prefix)-\(UUID().uuidString.lowercased()).png"
            )
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private static func scaleFactor(for frame: CGRect) -> CGFloat {
        scaleFactor(for: frame, screens: NSScreen.screens.map { ($0.frame, $0.backingScaleFactor) })
            ?? NSScreen.main?.backingScaleFactor ?? 1
    }

    static func scaleFactor(for frame: CGRect, screens: [(frame: CGRect, scale: CGFloat)]) -> CGFloat? {
        guard let primary = screens.first else { return nil }
        // SCWindow uses Quartz coordinates. Flip the window around the primary display's top edge.
        var appKitFrame = frame
        appKitFrame.origin.y = primary.frame.maxY - frame.maxY
        var bestScale: CGFloat?
        var bestArea: CGFloat = 0

        for screen in screens {
            let intersection = screen.frame.intersection(appKitFrame)
            guard !intersection.isNull else {
                continue
            }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestScale = screen.scale
            }
        }

        return bestScale
    }
}

private final class CaptureResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (url: URL, size: CGSize)?

    func set(_ value: (url: URL, size: CGSize)?) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func get() -> (url: URL, size: CGSize)? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
