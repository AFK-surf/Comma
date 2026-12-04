import Foundation

/// A file the share sheet uploads with the message: a shared photo (made small enough) or a shared file, kept on disk
/// in the sheet's own temporary directory (`SharePayloadLoader`) and sent from there, never held in memory whole.
struct ShareAttachment: Equatable, Sendable {
    static let maxBytes = 10_000_000
    let filename: String
    let contentType: String
    let fileURL: URL
    let byteSize: Int
    var isImage: Bool { contentType.hasPrefix("image/") }
}

/// A shared item left out of the message, and why.
struct SkippedAttachment: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// Over `ShareAttachment.maxBytes`.
        case tooLarge
        /// The shared items together are over `SharePayload.maxTotalBytes`.
        case totalTooLarge
        /// An image the system cannot read (an SVG, a damaged file).
        case unsupported
    }
    let name: String
    let reason: Reason
}

/**
 * What was shared to Comma, as the share sheet shows and sends it: a web page (Safari's page, read by
 * `SharePageExtractor.js`, or a link with its title), text, or up to four photos and four files.
 */
struct SharePayload: Equatable, Sendable {
    /// Characters of a page's selection and text, as `SharePageExtractor.js` caps them.
    static let maxSelection = 4_000
    static let maxPageText = 6_000
    static let maxImages = 4
    static let maxFiles = 4
    /// Everything shared together, so the extension stays well inside its memory and the upload stays short.
    static let maxTotalBytes = 25_000_000

    var url: URL?
    var title: String?
    /// The page's description (`og:description` or `meta[name=description]`).
    var summary: String?
    /// What the person selected on the page.
    var selection: String?
    /// The page's own text (its article or main part), its spaces collapsed.
    var pageText: String?
    /// Text shared by itself (a note, a message).
    var text: String?
    /// The page's image, to load for the preview (`og:image`).
    var imageURL: URL?
    /// The preview's picture: the page's image or the first photo, small.
    var thumbnail: Data?
    var attachments: [ShareAttachment] = []

    var isEmpty: Bool { url == nil && (text ?? "").isEmpty && attachments.isEmpty }
    var images: [ShareAttachment] { attachments.filter(\.isImage) }
    var files: [ShareAttachment] { attachments.filter { !$0.isImage } }
    var totalBytes: Int { attachments.reduce(0) { $0 + $1.byteSize } }

    /// A page as Safari's JavaScript preprocessing gives it (`SharePageExtractor.js`'s `completionFunction` argument).
    init(page: [String: Any]) {
        url = (page["url"] as? String).flatMap(Self.webURL)
        title = Self.clean(page["title"] as? String, limit: 300)
        summary = Self.clean(page["description"] as? String, limit: 600)
        selection = Self.clean(page["selection"] as? String, limit: Self.maxSelection, keepLines: true)
        pageText = Self.clean(page["pageText"] as? String, limit: Self.maxPageText)
        imageURL = (page["imageURL"] as? String).flatMap(Self.webURL)
    }

    init(url: URL? = nil, title: String? = nil, summary: String? = nil, selection: String? = nil, pageText: String? = nil,
         text: String? = nil, imageURL: URL? = nil, thumbnail: Data? = nil, attachments: [ShareAttachment] = []) {
        self.url = url; self.title = title; self.summary = summary; self.selection = selection; self.pageText = pageText
        self.text = text; self.imageURL = imageURL; self.thumbnail = thumbnail; self.attachments = attachments
    }

    /// An http(s) URL, else nil.
    static func webURL(_ value: String) -> URL? {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    /// Trimmed, at most `limit` characters, nil when empty; spaces collapsed unless `keepLines`.
    static func clean(_ value: String?, limit: Int, keepLines: Bool = false) -> String? {
        guard var value else { return nil }
        if keepLines {
            value = value.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
                .joined(separator: "\n")
                .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        } else {
            value = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        return value.count > limit ? String(value.prefix(limit)) : value
    }
}

/**
 * The message the share sheet sends: what the person wrote, then the page's title and address and what they selected on
 * it, or the text shared. A page's own text never goes in the message, which the chat shows as the person's words: it
 * goes as a file beside it (`pageDocument`), as photos and files do.
 *
 * Bounds: the message is at most `maxMessageBytes` of UTF-8, under the server's 16,000-byte limit for a message with
 * the lines `CommaClient.send` adds for at most 8 attachments; what was quoted gives way first, then the person's words.
 */
enum ShareMessageFormatter {
    static let maxMessageBytes = 12_000
    /// Page text shorter than this says too little to send as a file.
    static let minPageDocumentCharacters = 280
    static let pageDocumentName = "shared-page.md"

    static func message(note: String, payload: SharePayload?) -> String {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        var head: [String] = []
        var quoted: String?
        if let payload, let url = payload.url {
            var link: [String] = []
            if let title = payload.title, title != url.absoluteString { link.append(title) }
            link.append(url.absoluteString)
            head.append(link.joined(separator: "\n"))
            quoted = payload.selection
        }
        var plain: String?
        if let text = payload?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            if payload?.url == nil && note.isEmpty { plain = text } else { quoted = [quoted, text].compactMap { $0 }.joined(separator: "\n\n") }
        }
        func joined(_ note: String, _ quote: String?, _ plain: String?) -> String {
            ([note].filter { !$0.isEmpty } + head + [quote.map(Self.quote), plain].compactMap { $0 }).joined(separator: "\n\n")
        }
        var result = joined(note, quoted, plain)
        guard result.utf8.count > maxMessageBytes else { return result }
        // Over the limit: the quote gives way first, then the shared text, then the person's words.
        let fixed = joined(note, nil, nil).utf8.count
        if let quote = quoted {
            let room = maxMessageBytes - fixed - 4 - (plain.map { $0.utf8.count + 2 } ?? 0)
            quoted = room > 8 ? truncated(quote, bytes: room) : nil
            result = joined(note, quoted, plain)
        }
        if result.utf8.count > maxMessageBytes, let text = plain {
            plain = truncated(text, bytes: max(0, maxMessageBytes - joined(note, quoted, nil).utf8.count - 2))
            result = joined(note, quoted, plain)
        }
        if result.utf8.count > maxMessageBytes {
            let others = joined("", quoted, plain).utf8.count
            result = joined(truncated(note, bytes: max(0, maxMessageBytes - others - 2)), quoted, plain)
        }
        return truncated(result, bytes: maxMessageBytes)
    }

    /// Something to send: words, or anything shared.
    static func canSend(note: String, payload: SharePayload?) -> Bool {
        !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(payload?.isEmpty ?? true)
    }

    /// The page as a Markdown file for the message: its title, address, description and text. Nil when the page's text
    /// says too little.
    static func pageDocument(_ payload: SharePayload?) -> String? {
        guard let payload, let url = payload.url, let text = payload.pageText,
              text.count >= minPageDocumentCharacters else { return nil }
        var lines = ["# " + (payload.title ?? url.host ?? url.absoluteString), "", url.absoluteString]
        if let summary = payload.summary { lines += ["", quote(summary)] }
        lines += ["", text]
        return lines.joined(separator: "\n") + "\n"
    }

    /// At most `bytes` of UTF-8, cut between characters, with an ellipsis when cut.
    static func truncated(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let ellipsis = "…"
        var budget = bytes - ellipsis.utf8.count
        guard budget > 0 else { return "" }
        var out = ""
        for character in text {
            let size = String(character).utf8.count
            if size > budget { break }
            out.append(character); budget -= size
        }
        return out + ellipsis
    }

    private static func quote(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
    }
}
