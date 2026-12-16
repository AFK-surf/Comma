import Foundation
import ImageIO
import UIKit

/// Closed allowlist of inline-renderable media types, aligned with `@comma/core/chat`
/// (`inlineMedia.ts`) and Android (`InlineMediaPolicy`). iOS additionally retains
/// `.mov` (`video/quicktime`) because AVFoundation natively plays QuickTime uploads
/// admitted by core `protocol.ts` and `group_files.ex`. Active or mismatched formats
/// (SVG, HTML, PDF, extension/MIME conflicts) fail closed to file chips.
private enum InlineMediaPolicy {
    static let maxInlineImageBytes = 10_000_000
    static let maxWorkspacePathLength = 1024

    private static let byExtension: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "mp4": "video/mp4",
        "m4v": "video/mp4",
        "mov": "video/quicktime",
        "webm": "video/webm",
    ]
    private static let aliases: [String: String] = [
        "image/jpg": "image/jpeg",
        "video/x-m4v": "video/mp4",
    ]
    private static let allowed: Set<String> = Set(byExtension.values)
    private static let taskFolderPattern = try! NSRegularExpression(
        pattern: #"^/task/(?:[A-Za-z0-9_-][A-Za-z0-9._-]*/)*[A-Za-z0-9_-][A-Za-z0-9._-]*$"#
    )
    private static let taskUploadPattern = try! NSRegularExpression(
        pattern: #"^/task/([A-Za-z0-9_-]+)/uploads/[A-Za-z0-9_-]+-[A-Za-z0-9._-]+$"#
    )

    static func mediaType(fileName: String?, mimeType: String?) -> String? {
        let withoutQuery = (fileName ?? "")
            .split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: { $0 == "?" || $0 == "#" })
            .first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let basename = withoutQuery
            .split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == "\\" })
            .last.map(String.init) ?? ""
        let dot = basename.lastIndex(of: ".")
        let hasExtension = dot.map { $0 > basename.startIndex } ?? false
        let ext = hasExtension ? String(basename[basename.index(after: dot!)...]).lowercased() : ""
        let byExt = hasExtension ? byExtension[ext] : nil
        let rawDeclared = (mimeType ?? "")
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        if rawDeclared.isEmpty || rawDeclared == "application/octet-stream" {
            return byExt
        }
        let declared = aliases[rawDeclared] ?? rawDeclared
        guard allowed.contains(declared) else { return nil }
        if !hasExtension { return declared }
        return byExt == declared ? declared : nil
    }

    static func declaredByteSize(of attachment: ChatAttachment) -> Int? {
        if let size = attachment.size { return size }
        if let blob = attachment.blob?.value as? [String: Any],
           let size = (blob["size"] as? NSNumber)?.intValue {
            return size
        }
        return nil
    }

    static func safeUploadPath(_ path: String) -> Bool {
        guard path.count <= maxWorkspacePathLength, path.hasPrefix("/uploads/") else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.contains("..") && !segments.contains(".")
    }

    static func isTaskFilePath(_ path: String) -> Bool {
        guard path.count <= maxWorkspacePathLength else { return false }
        let range = NSRange(path.startIndex..., in: path)
        guard taskFolderPattern.firstMatch(in: path, range: range) != nil else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    /// Extracts `<taskId>` from `/task/<taskId>/uploads/<id>-<name>` when present,
    /// matching core `protocol.ts` (`taskFileTask` / `taskFileOwner`). Plain task
    /// workspace paths such as `/task/design/uploads/final.png` return `nil`.
    static func taskID(inTaskPath path: String) -> String? {
        guard isTaskFilePath(path) else { return nil }
        let range = NSRange(path.startIndex..., in: path)
        guard let match = taskUploadPattern.firstMatch(in: path, range: range),
              let taskRange = Range(match.range(at: 1), in: path) else {
            return nil
        }
        return String(path[taskRange])
    }
}

/// A loaded message's media and its existing file source. The gallery adds no history reads.
struct ChatMediaItem: Identifiable, Sendable {
    enum Kind: Sendable { case image, video }
    let id: String
    let messageID: String
    let attachment: ChatAttachment
    let source: CoreJSON
    let cacheKey: String
    let kind: Kind
    let mediaType: String
    var isVideo: Bool { kind == .video }

    init?(messageID: String, position: Int, attachment: ChatAttachment, group: String, conversation: String) {
        let candidateName = attachment.fileName ?? attachment.title ?? attachment.workspacePath
        guard let resolvedType = InlineMediaPolicy.mediaType(fileName: candidateName, mimeType: attachment.mimeType) else {
            return nil
        }
        if resolvedType.hasPrefix("image/") {
            if let size = InlineMediaPolicy.declaredByteSize(of: attachment),
               size <= 0 || size > InlineMediaPolicy.maxInlineImageBytes {
                return nil
            }
            kind = .image
        } else if resolvedType.hasPrefix("video/") {
            kind = .video
        } else {
            return nil
        }
        let source: [String: Any]
        // Resolve sent media through its canonical message, as downloads and the web client do.
        if let index = attachment.index {
            source = ["source": "attachment", "group": group, "conversation": conversation, "message": messageID, "index": index]
        } else if let agent = attachment.agentID, let blob = attachment.blob?.value {
            source = ["source": "agent-blob", "group": group, "agent": agent, "blobRef": blob]
        } else if let path = attachment.workspacePath, InlineMediaPolicy.safeUploadPath(path) {
            source = ["source": "group-file", "group": group, "path": path]
        } else if let path = attachment.workspacePath, InlineMediaPolicy.isTaskFilePath(path) {
            let taskID = InlineMediaPolicy.taskID(inTaskPath: path) ?? conversation
            source = ["source": "group-file", "group": group, "path": path, "task": taskID]
        } else { return nil }
        id = "\(messageID):\(position)"
        self.messageID = messageID
        self.attachment = attachment
        self.source = CoreJSON(value: source)
        self.mediaType = resolvedType
        cacheKey = String(decoding: (try? JSONSerialization.data(withJSONObject: source, options: .sortedKeys)) ?? Data(), as: UTF8.self)
    }

    init?(message: ChatItem, file: ChatFile, position: Int, group: String, conversation: String) {
        guard let resolvedType = InlineMediaPolicy.mediaType(fileName: file.name, mimeType: nil) else { return nil }
        self.init(messageID: message.id, position: message.attachments.count + position,
                  attachment: ChatAttachment(blockType: resolvedType.hasPrefix("image/") ? "image" : "file", index: nil, fileName: file.name, title: nil,
                                             mimeType: resolvedType, size: nil, workspacePath: file.path, width: nil, height: nil,
                                             blob: nil, agentID: nil), group: group, conversation: conversation)
    }

    static func items(in rows: [ChatRow], group: String, conversation: String) -> [Self] {
        rows.flatMap { row in
            row.message.map { message in
                message.attachments.enumerated().compactMap {
                    Self(messageID: message.id, position: $0.offset, attachment: $0.element, group: group, conversation: conversation)
                } + message.files.enumerated().compactMap {
                    Self(message: message, file: $0.element, position: $0.offset, group: group, conversation: conversation)
                }
            } ?? []
        }
    }
}

/// At most three reads/decodes at once per open chat. Cancelled offscreen tiles leave the waiting queue.
actor ChatMediaReads {
    private var active = 0
    private var waiting: [(UUID, CheckedContinuation<Void, any Error>)] = []

    func acquire() async throws {
        try Task.checkCancellation()
        if active < 3 { active += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in waiting.append((id, continuation)) }
        } onCancel: { Task { await self.cancel(id) } }
        // A cancellation can race the handoff of a slot.
        if Task.isCancelled { release(); throw CancellationError() }
    }

    func release() {
        if waiting.isEmpty { active -= 1 } else { waiting.removeFirst().1.resume() }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.0 == id }) else { return }
        waiting.remove(at: index).1.resume(throwing: CancellationError())
    }
}

enum ChatImageDecode {
    /// Image I/O downsamples before decoding and applies EXIF orientation; the original never decodes whole.
    @concurrent static func image(data: Data, maxPixel: Int) async throws -> UIImage {
        try Task.checkCancellation()
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let source = CGImageSourceCreateWithData(data as CFData, options)
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary) else {
            throw CoreError(code: "invalid_image", message: String(localized: "That photo couldn’t be read."))
        }
        try Task.checkCancellation()
        return UIImage(cgImage: image)
    }
}
