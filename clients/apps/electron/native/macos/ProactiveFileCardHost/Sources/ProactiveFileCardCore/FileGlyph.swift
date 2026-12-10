/// The quiet mark in the middle of the paper icon, by what the file holds.
/// A type it does not know keeps the paper blank.
public enum FileGlyph: String, CaseIterable, Equatable, Sendable {
    case audio
    case document
    case table
    case slides
    case archive
    case video
    case image
    case design
    case code
    case font
    case blank

    public init(fileExtension: String) {
        let key = FileGlyph.normalized(fileExtension).lowercased()
        self = FileGlyph.byExtension[key] ?? .blank
    }

    /// The type as written under the glyph: upper case, letters and digits
    /// only, four at most. A longer type is written by its usual short name
    /// (`MARKDOWN` as `MD`), or not at all: a cut-off name (`MARKDO`) reads as a fault.
    public static func label(forExtension fileExtension: String) -> String {
        let full = normalized(fileExtension).uppercased()
        let label = shortNames[full] ?? full
        return label.count <= 4 ? label : ""
    }

    private static let shortNames: [String: String] = [
        "JPEG": "JPG", "TIFF": "TIF", "MARKDOWN": "MD", "MPEG": "MPG", "YAML": "YML", "TEXT": "TXT",
    ]

    private static func normalized(_ fileExtension: String) -> String {
        String(fileExtension.unicodeScalars.filter { scalar in
            scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
        }.map(Character.init).prefix(16))
    }

    private static let byExtension: [String: FileGlyph] = {
        var table: [String: FileGlyph] = [:]
        func add(_ glyph: FileGlyph, _ extensions: String) {
            for item in extensions.split(separator: " ") { table[String(item)] = glyph }
        }
        add(.audio, "m4a mp3 wav aac aiff aif flac ogg opus mid midi caf amr wma")
        add(.document, "pdf md markdown txt rtf doc docx pages odt epub tex log")
        add(.table, "xls xlsx csv tsv numbers ods")
        add(.slides, "key ppt pptx odp")
        add(.archive, "zip tar gz tgz bz2 xz 7z rar zst")
        add(.video, "mp4 mov m4v mkv avi webm wmv flv mpg mpeg 3gp")
        add(.image, "png jpg jpeg heic heif gif webp tif tiff bmp avif raw svg ico")
        add(.design, "fig sketch psd ai eps indd aep xd")
        add(.code, """
            js mjs cjs ts tsx jsx py rb go rs swift java kt kts c h cpp hpp cc cs php sh zsh \
            json yaml yml toml xml html htm css scss less sql vue dart lua ipynb ex exs
            """)
        add(.font, "ttf otf woff woff2")
        return table
    }()
}
