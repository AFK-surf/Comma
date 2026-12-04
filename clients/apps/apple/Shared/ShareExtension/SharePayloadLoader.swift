import Foundation
import ImageIO
import LinkPresentation
import UIKit
import UniformTypeIdentifiers

/**
 * Reads what the host app shared (`NSExtensionContext.inputItems`) into a `SharePayload`: Safari's page as
 * `SharePageExtractor.js` read it, a link, text, photos and files.
 *
 * Photos and files go from the system's file straight to a file in `directory` (the sheet's own, which the sheet removes
 * when it closes, and which is made only when something is written in it): nothing shared is read into memory whole.
 * The items are read at once, off the main thread (a nonisolated function, and a child task each), and put together
 * in the order shared. A photo is made a JPEG at most `maxImagePixels` on its
 * long side, read from disk a tile at a time by ImageIO, when it is over 10 MB or neither JPEG nor PNG.
 *
 * Bounds: at most `SharePayload.maxImages` photos and `maxFiles` files, each at most 10 MB, at most
 * `SharePayload.maxTotalBytes` together; names at most `maxNameCharacters`. A link's title and picture come from
 * `LPMetadataProvider` within `metadataTimeout`; the preview's picture is at most `thumbnailPixels`.
 */
enum SharePayloadLoader {
    static let maxImagePixels = 2_560
    static let thumbnailPixels = 192
    static let metadataTimeout: TimeInterval = 4
    static let maxNameCharacters = 100

    enum Failure: Error, Equatable {
        case tooLarge(String)
        case unsupported(String)
    }

    /// Where one sheet keeps its files: a path of its own, not made until a file goes in it.
    static func directoryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("comma-share-\(UUID().uuidString)", isDirectory: true)
    }

    /// What one shared item is, read without loading it.
    private enum Kind: Sendable {
        case page, url, text, nothing
        /// The `n`th photo shared, named `photo-n` when it has no name.
        case image(Int)
        case file
    }

    /// One shared item, read.
    private enum Item: Sendable {
        case page(SharePayload?)
        case attachment(ShareAttachment)
        case failure(Failure)
        case url(URL?)
        case text(String?)
        case nothing
    }

    /// The providers, which the extension's context hands over and only the loader reads from here on.
    private struct Providers: @unchecked Sendable {
        let all: [NSItemProvider]
    }

    /// The payload of `providers`, in the order shared; what is left out is named in `skipped`.
    static func load(_ providers: [NSItemProvider], into directory: URL) async -> (payload: SharePayload, skipped: [SkippedAttachment]) {
        // At most `maxImages` photos and `maxFiles` files are read at all.
        var images = 0, files = 0
        let kinds: [Kind] = providers.map { provider in
            if provider.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier) { return .page }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                guard images < SharePayload.maxImages else { return .nothing }
                images += 1
                return .image(images)
            }
            let fileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier), !fileURL { return .url }
            if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier), !fileURL { return .text }
            if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
                guard files < SharePayload.maxFiles else { return .nothing }
                files += 1
                return .file
            }
            return .nothing
        }
        let shared = Providers(all: providers)
        let items = await withTaskGroup(of: (Int, Item).self) { group in
            for (index, kind) in kinds.enumerated() {
                group.addTask { (index, await read(shared.all[index], as: kind, into: directory)) }
            }
            var items = [Item](repeating: .nothing, count: kinds.count)
            for await (index, item) in group { items[index] = item }
            return items
        }
        var payload = SharePayload()
        var skipped: [SkippedAttachment] = []
        func keep(_ attachment: ShareAttachment) {
            if payload.totalBytes + attachment.byteSize > SharePayload.maxTotalBytes {
                try? FileManager.default.removeItem(at: attachment.fileURL)
                skipped.append(SkippedAttachment(name: attachment.filename, reason: .totalTooLarge))
            } else {
                payload.attachments.append(attachment)
            }
        }
        for item in items {
            switch item {
            case .page(let page?):
                // Safari's page as its JavaScript read it. Without that, the list is nothing to send.
                payload.url = payload.url ?? page.url
                payload.title = payload.title ?? page.title
                payload.summary = payload.summary ?? page.summary
                payload.selection = payload.selection ?? page.selection
                payload.pageText = payload.pageText ?? page.pageText
                payload.imageURL = payload.imageURL ?? page.imageURL
            case .attachment(let attachment):
                keep(attachment)
            case .failure(.tooLarge(let name)):
                skipped.append(SkippedAttachment(name: name, reason: .tooLarge))
            case .failure(.unsupported(let name)):
                skipped.append(SkippedAttachment(name: name, reason: .unsupported))
            case .url(let url?):
                if payload.url == nil, let web = SharePayload.webURL(url.absoluteString) { payload.url = web }
            case .text(let text?):
                // Text that is only a link (a share from an app that shares its link as text) is the link.
                if payload.url == nil, let web = SharePayload.webURL(text), !text.contains(" ") {
                    payload.url = web
                } else if payload.text == nil {
                    payload.text = SharePayload.clean(text, limit: SharePayload.maxPageText, keepLines: true)
                }
            case .page(nil), .url(nil), .text(nil), .nothing:
                break
            }
        }
        if payload.thumbnail == nil, let first = payload.images.first { payload.thumbnail = thumbnail(at: first.fileURL) }
        return (payload, skipped)
    }

    /// The link's title and picture, when the page did not say them (a link shared from an app other than Safari, or a
    /// page without `og:image`).
    static func enrich(_ payload: SharePayload) async -> SharePayload {
        var payload = payload
        guard let url = payload.url, payload.attachments.isEmpty else { return payload }
        if payload.title == nil || (payload.thumbnail == nil && payload.imageURL == nil) {
            let provider = LPMetadataProvider()
            provider.timeout = metadataTimeout
            provider.shouldFetchSubresources = true
            if let metadata = try? await provider.startFetchingMetadata(for: url) {
                if payload.title == nil { payload.title = SharePayload.clean(metadata.title, limit: 300) }
                if payload.thumbnail == nil, let image = metadata.imageProvider ?? metadata.iconProvider,
                   let data = await data(image, UTType.image), data.count <= ShareAttachment.maxBytes {
                    payload.thumbnail = thumbnail(data)
                }
            }
        }
        if payload.thumbnail == nil, let imageURL = payload.imageURL {
            var request = URLRequest(url: imageURL)
            request.timeoutInterval = metadataTimeout
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200, data.count <= ShareAttachment.maxBytes {
                payload.thumbnail = thumbnail(data)
            }
        }
        return payload
    }

    /// A picture at most `pixels` on its long side, as PNG; nil when `data` is no image.
    static func thumbnail(_ data: Data, pixels: Int = thumbnailPixels) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = downsample(source, pixels: pixels) else { return nil }
        return UIImage(cgImage: image).pngData()
    }

    static func thumbnail(at file: URL, pixels: Int = thumbnailPixels) -> Data? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = downsample(source, pixels: pixels) else { return nil }
        return UIImage(cgImage: image).pngData()
    }

    /// A shared photo as it is uploaded, from the file at `source` (the sheet's own copy): as it is when a JPEG or PNG
    /// of at most 10 MB, else a JPEG made smaller beside it, the original removed. An image ImageIO cannot read is
    /// `unsupported`.
    static func uploadable(at source: URL, type: UTType?, name: String) throws -> ShareAttachment {
        let base = shortName((name as NSString).deletingPathExtension, fallback: "photo")
        let size = byteSize(source)
        if size <= ShareAttachment.maxBytes, let type, type.conforms(to: .jpeg) || type.conforms(to: .png) {
            return ShareAttachment(filename: base + (type.conforms(to: .png) ? ".png" : ".jpg"),
                                   contentType: type.preferredMIMEType ?? "image/jpeg", fileURL: source, byteSize: size)
        }
        defer { try? FileManager.default.removeItem(at: source) }
        guard let image = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(image) > 0, let scaled = downsample(image, pixels: maxImagePixels) else {
            throw Failure.unsupported(name)
        }
        let output = source.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".jpg")
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure.unsupported(name)
        }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.unsupported(name) }
        let written = byteSize(output)
        guard written <= ShareAttachment.maxBytes else {
            try? FileManager.default.removeItem(at: output)
            throw Failure.tooLarge(name)
        }
        return ShareAttachment(filename: base + ".jpg", contentType: "image/jpeg", fileURL: output, byteSize: written)
    }

    private static func downsample(_ source: CGImageSource, pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }

    static func byteSize(_ file: URL) -> Int {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// A name for the upload: at most `maxNameCharacters`, its extension kept.
    static func shortName(_ name: String, fallback: String) -> String {
        // A path separator or a line break in a shared name would make another path or another line of the message.
        let trimmed = name.components(separatedBy: CharacterSet(charactersIn: "/:").union(.newlines)).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let ext = (trimmed as NSString).pathExtension
        let stem = (trimmed as NSString).deletingPathExtension
        let room = maxNameCharacters - (ext.isEmpty ? 0 : ext.count + 1)
        guard trimmed.count > maxNameCharacters, room > 0 else { return trimmed }
        return String(stem.prefix(room)) + (ext.isEmpty ? "" : "." + ext)
    }

    // MARK: Providers

    private static func read(_ provider: NSItemProvider, as kind: Kind, into directory: URL) async -> Item {
        do {
            switch kind {
            case .page: return .page(await page(provider).map(SharePayload.init(page:)))
            case .image(let index): return try await image(provider, index: index, into: directory).map(Item.attachment) ?? .nothing
            case .file: return try await file(provider, into: directory).map(Item.attachment) ?? .nothing
            case .url: return .url(await item(provider, UTType.url) as? URL)
            case .text: return .text(await item(provider, UTType.plainText) as? String)
            case .nothing: return .nothing
            }
        } catch let failure as Failure {
            return .failure(failure)
        } catch {
            return .nothing
        }
    }

    private static func page(_ provider: NSItemProvider) async -> [String: Any]? {
        let item = await item(provider, UTType.propertyList)
        let dictionary = item as? NSDictionary
        return dictionary?[NSExtensionJavaScriptPreprocessingResultsKey] as? [String: Any]
    }

    private static func image(_ provider: NSItemProvider, index: Int, into directory: URL) async throws -> ShareAttachment? {
        let type = provider.registeredContentTypes.first { $0.conforms(to: .image) }
        guard let copy = try await copy(provider, type: type ?? .image, into: directory, name: provider.suggestedName,
                                        fallback: "photo-\(index)", limit: nil) else { return nil }
        return try uploadable(at: copy, type: type, name: copy.lastPathComponent)
    }

    private static func file(_ provider: NSItemProvider, into directory: URL) async throws -> ShareAttachment? {
        let type = provider.registeredContentTypes.first { $0.conforms(to: .data) } ?? .data
        guard let copy = try await copy(provider, type: type, into: directory, name: provider.suggestedName, fallback: "file",
                                        limit: ShareAttachment.maxBytes) else { return nil }
        let filename = copy.lastPathComponent
        let mime = UTType(filenameExtension: (filename as NSString).pathExtension)?.preferredMIMEType
            ?? type.preferredMIMEType ?? "application/octet-stream"
        return ShareAttachment(filename: filename, contentType: mime, fileURL: copy, byteSize: byteSize(copy))
    }

    /// The provider's file, copied (on disk) into its own folder in `directory` under the name it was shared with (the
    /// system's copy has a name of its own, "PDF document.pdf"), its extension kept; a file over `limit` is refused
    /// before it is copied. The system removes its own file once the handler returns.
    private static func copy(_ provider: NSItemProvider, type: UTType, into directory: URL, name: String?, fallback: String,
                             limit: Int?) async throws -> URL? {
        let result: Result<URL?, Failure> = await withCheckedContinuation { done in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                guard let url else { return done.resume(returning: .success(nil)) }
                var chosen = name ?? url.lastPathComponent
                if (chosen as NSString).pathExtension.isEmpty, !url.pathExtension.isEmpty { chosen += "." + url.pathExtension }
                let filename = shortName(chosen, fallback: fallback)
                if let limit, byteSize(url) > limit { return done.resume(returning: .failure(.tooLarge(filename))) }
                let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let target = folder.appendingPathComponent(filename)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: target)
                    done.resume(returning: .success(target))
                } catch {
                    done.resume(returning: .success(nil))
                }
            }
        }
        return try result.get()
    }

    private static func item(_ provider: NSItemProvider, _ type: UTType) async -> (any NSSecureCoding)? {
        await withCheckedContinuation { done in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, _ in
                nonisolated(unsafe) let value = value
                done.resume(returning: value)
            }
        }
    }

    private static func data(_ provider: NSItemProvider, _ type: UTType) async -> Data? {
        await withCheckedContinuation { done in
            _ = provider.loadDataRepresentation(for: type) { data, _ in done.resume(returning: data) }
        }
    }
}
