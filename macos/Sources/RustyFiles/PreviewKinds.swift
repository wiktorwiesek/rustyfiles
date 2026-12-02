import Foundation

/// Which rich preview a file gets in the preview pane and on Space (everything else is left to
/// Quick Look): by the file's extension and name, never by reading it, so the pane can decide on
/// the main thread. A file that turns out not to be what its extension says (a ".db" that is not
/// SQLite, an ".xlsx" that is not a zip) makes the preview report that, and the pane falls back.
enum RichKind: Equatable {
    case markdown
    case code(CodeLanguage)
    case json
    case jsonLines
    case delimited(UInt8)
    case sqlite
    case workbook
    case html
    case font
    case subtitles
    case epub
    case comic
}

/// The languages the code preview colours; each has its own small tokenizer settings (SyntaxHighlighter).
enum CodeLanguage: String, Equatable {
    case swift, python, javascript, typescript, rust, go, c, cpp, java, kotlin, csharp, php
    case shell, ruby, perl, lua, sql, css, yaml, toml, ini, xml, json, dockerfile, makefile, markdown, plain

    var title: String {
        switch self {
        case .swift: "Swift"
        case .python: "Python"
        case .javascript: "JavaScript"
        case .typescript: "TypeScript"
        case .rust: "Rust"
        case .go: "Go"
        case .c: "C"
        case .cpp: "C++"
        case .java: "Java"
        case .kotlin: "Kotlin"
        case .csharp: "C#"
        case .php: "PHP"
        case .shell: "Shell"
        case .ruby: "Ruby"
        case .perl: "Perl"
        case .lua: "Lua"
        case .sql: "SQL"
        case .css: "CSS"
        case .yaml: "YAML"
        case .toml: "TOML"
        case .ini: "INI"
        case .xml: "XML"
        case .json: "JSON"
        case .dockerfile: "Dockerfile"
        case .makefile: "Makefile"
        case .markdown: "Markdown"
        case .plain: String(localized: "Plain text")
        }
    }
}

enum RichPreview {
    private static let languages: [String: CodeLanguage] = [
        "swift": .swift, "py": .python, "pyw": .python, "js": .javascript, "mjs": .javascript, "cjs": .javascript, "jsx": .javascript,
        "ts": .typescript, "tsx": .typescript, "mts": .typescript, "rs": .rust, "go": .go, "c": .c, "h": .c, "cc": .cpp, "cpp": .cpp,
        "cxx": .cpp, "hpp": .cpp, "hh": .cpp, "hxx": .cpp, "m": .c, "mm": .cpp, "java": .java, "kt": .kotlin, "kts": .kotlin,
        "cs": .csharp, "php": .php, "sh": .shell, "bash": .shell, "zsh": .shell, "fish": .shell, "command": .shell, "rb": .ruby,
        "pl": .perl, "pm": .perl, "lua": .lua, "sql": .sql, "css": .css, "scss": .css, "less": .css, "yaml": .yaml, "yml": .yaml,
        "toml": .toml, "ini": .ini, "cfg": .ini, "conf": .ini, "properties": .ini, "xml": .xml, "plist": .xml, "svg": .xml,
        "xsd": .xml, "xsl": .xml, "xslt": .xml, "storyboard": .xml, "xib": .xml, "dockerfile": .dockerfile, "mk": .makefile,
        "gradle": .java, "env": .ini, "gitignore": .plain, "editorconfig": .ini,
    ]
    private static let names: [String: CodeLanguage] = [
        "dockerfile": .dockerfile, "containerfile": .dockerfile, "makefile": .makefile, "gnumakefile": .makefile,
        "podfile": .ruby, "gemfile": .ruby, "rakefile": .ruby, "vagrantfile": .ruby, "package.swift": .swift,
        ".gitignore": .plain, ".gitattributes": .plain, ".zshrc": .shell, ".bashrc": .shell, ".bash_profile": .shell,
        ".zprofile": .shell, ".env": .ini, ".editorconfig": .ini,
    ]
    private static let sqliteExtensions: Set<String> = ["sqlite", "sqlite3", "db", "db3", "sqlitedb", "s3db"]

    static func kind(of url: URL) -> RichKind? {
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent.lowercased()
        switch ext {
        case "md", "markdown", "mdown", "mkd": return .markdown
        case "json", "jsonc", "json5", "webmanifest", "geojson", "ipynb", "xcstrings": return .json
        case "jsonl", "ndjson": return .jsonLines
        case "csv": return .delimited(0)
        case "tsv", "tab": return .delimited(0x09)
        case "psv": return .delimited(0x7C)
        case "xlsx", "xlsm", "ods": return .workbook
        case "html", "htm", "xhtml": return .html
        case "ttf", "otf", "ttc", "otc", "woff": return .font
        case "srt", "vtt": return .subtitles
        case "epub": return .epub
        case "cbz": return .comic
        default: break
        }
        if sqliteExtensions.contains(ext) { return .sqlite }
        if let language = names[name] { return .code(language) }
        if let language = languages[ext] { return .code(language) }
        return nil
    }
}

/// How much of a file each preview reads. A bigger file shows its beginning and says so.
enum PreviewLimits {
    /// Source code and config: coloured, so bounded by what a text view colours quickly.
    static let codeBytes = 1 << 20
    /// JSON is re-indented, which makes it longer than it was.
    static let jsonBytes = 4 << 20
    /// The longest line of code that is drawn; the rest of it is cut with an ellipsis.
    static let lineLength = 2_000
    /// A delimited file up to this size is read whole (so sorting and Find cover all of it).
    static let wholeFileBytes = 24 << 20
    static let wholeFileRows = 400_000
    /// Rows on a page of a table, and the bytes one page of a streamed file may take.
    static let pageRows = 1_000
    static let pageBytes = 8 << 20
    static let columns = 300
    /// The most text one cell keeps (the rest is cut), in bytes.
    static let cellBytes = 4_000
    /// A worksheet's XML (as stored, after unzipping) and the rows and cells that are kept of it.
    static let sheetXMLBytes = 160 << 20
    static let sheetRows = 100_000
    /// JSON Lines and subtitles: the part of the file that is listed.
    static let listBytes = 32 << 20
    static let listRows = 200_000
    /// HTML, Markdown and EPUB chapters: the text that is rendered.
    static let documentBytes = 2 << 20
    static let epubResourceBytes = 8 << 20
    static let comicPageBytes = 40 << 20
}

enum PreviewReadError: Error, LocalizedError {
    case unsupported
    case tooLarge
    case corrupt(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "This file can’t be previewed here.")
        case .tooLarge: String(localized: "This part of the file is too large to preview.")
        case .corrupt(let why): why
        }
    }
}

/// Reading text files for the previews: a bounded prefix, decoded by its byte order mark or as UTF-8,
/// with a legacy code page as the last resort.
enum PreviewText {
    struct Prefix {
        var data: Data
        var truncated: Bool
        var fileSize: Int64
    }

    nonisolated static func readPrefix(_ url: URL, limit: Int) throws -> Prefix {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int64((try? handle.seekToEnd()) ?? 0)
        try handle.seek(toOffset: 0)
        let data = try handle.read(upToCount: limit) ?? Data()
        return Prefix(data: data, truncated: size > Int64(data.count), fileSize: size)
    }

    /// Whether the bytes look like text: no NUL among the first 8 KB (UTF-16 with a byte order mark is text).
    nonisolated static func looksLikeText(_ data: Data) -> Bool {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return true }
        return !data.prefix(8192).contains(0)
    }

    /// `data` as text; a prefix cut in the middle of a character loses only that character.
    nonisolated static func decode(_ data: Data, truncated: Bool = false) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return decode(data.dropFirst(3), truncated: truncated) }
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data, encoding: .utf16LittleEndian) ?? "" }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16BigEndian) ?? "" }
        if let s = String(data: data, encoding: .utf8) { return s }
        if truncated {
            // the cut may fall inside a multi-byte character: drop up to three bytes
            for drop in 1...3 where data.count > drop {
                if let s = String(data: data.dropLast(drop), encoding: .utf8) { return s }
            }
        }
        var converted: NSString?
        var lossy = ObjCBool(false)
        let encoding = NSString.stringEncoding(
            for: data, encodingOptions: [.suggestedEncodingsKey: [NSNumber(value: String.Encoding.windowsCP1250.rawValue)], .useOnlySuggestedEncodingsKey: false],
            convertedString: &converted, usedLossyConversion: &lossy)
        if encoding != 0, let converted { return converted as String }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// A number of bytes as people write it ("3,2 MB").
    nonisolated static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}
