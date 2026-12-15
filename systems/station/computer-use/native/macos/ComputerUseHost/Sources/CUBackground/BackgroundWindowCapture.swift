import AppKit
import CoreGraphics
import CUShared
import Foundation
@preconcurrency import ScreenCaptureKit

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
        do {
            // The desktop's own windows (wallpaper, icons) are never asked for: they are not listed.
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }

            let filter = SCContentFilter(desktopIndependentWindow: window)
            let scale = scaleFactor(for: window.frame)
            // Capture straight at the size the model accepts; click
            // coordinates map through the recorded screenshot size.
            let fitted = AnthropicImageLimits.fittedSize(
                width: Int((window.frame.width * scale).rounded()),
                height: Int((window.frame.height * scale).rounded())
            )
            let config = SCStreamConfiguration()
            config.width = fitted.width
            config.height = fitted.height
            config.showsCursor = false

            return try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            return nil
        }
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
        let bitmap = NSBitmapImageRep(cgImage: image)
        var lastEncoded: Data?
        for quality in jpegQualitySteps {
            guard let data = bitmap.representation(
                using: .jpeg,
                properties: [.compressionFactor: quality]
            ) else {
                continue
            }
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
