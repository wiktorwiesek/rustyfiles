import Foundation

/// A kind of file the search and Quick Select can ask for. The extensions are what a listing
/// can be checked against; the types are what Spotlight is asked for.
enum SearchKind: String, CaseIterable {
    case folder, image, video, audio, document, pdf, archive, app, text, code

    var title: String {
        switch self {
        case .folder: String(localized: "Folders")
        case .image: String(localized: "Images")
        case .video: String(localized: "Videos")
        case .audio: String(localized: "Audio")
        case .document: String(localized: "Documents")
        case .pdf: String(localized: "PDF")
        case .archive: String(localized: "Archives")
        case .app: String(localized: "Applications")
        case .text: String(localized: "Text")
        case .code: String(localized: "Source code")
        }
    }

    /// Lower-case extensions without the dot (the same lists the Rust search uses for `kind:`).
    var exts: [String] {
        switch self {
        case .folder: []
        case .image: ["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "avif", "jxl", "svg", "ico", "icns", "raw", "cr2", "cr3", "nef", "arw", "dng", "orf", "rw2", "psd", "psb"]
        case .video: ["mp4", "m4v", "mov", "mkv", "avi", "wmv", "webm", "flv", "mpg", "mpeg", "m2ts", "mts", "ts", "3gp", "ogv", "vob"]
        case .audio: ["mp3", "m4a", "aac", "flac", "wav", "aiff", "aif", "ogg", "opus", "wma", "alac", "mid", "midi", "caf"]
        case .document:
            ["doc", "docx", "odt", "rtf", "pages", "key", "ppt", "pptx", "odp", "epub", "xls", "xlsx", "xlsm", "ods", "numbers", "csv", "tsv", "pdf", "txt", "md", "markdown", "log", "text", "nfo"]
        case .pdf: ["pdf"]
        case .archive: ["zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "zst", "iso", "dmg", "cab", "lz", "lzma"]
        case .app: ["app", "pkg", "dmg", "exe", "msi", "command", "sh"]
        case .text: ["txt", "md", "markdown", "log", "text", "nfo"]
        case .code:
            ["rs", "swift", "c", "h", "cpp", "hpp", "cc", "m", "mm", "js", "ts", "tsx", "jsx", "py", "rb", "go", "java", "kt", "cs", "php", "html", "css", "scss", "json", "toml", "yaml", "yml", "xml", "sql", "lua", "dart", "zig"]
        }
    }

    /// The uniform type identifiers Spotlight's `kMDItemContentTypeTree` is asked for (any of them).
    var types: [String] {
        switch self {
        case .folder: ["public.folder"]
        case .image: ["public.image"]
        case .video: ["public.movie"]
        case .audio: ["public.audio"]
        case .document: ["public.composite-content", "public.spreadsheet", "public.presentation", "public.plain-text"]
        case .pdf: ["com.adobe.pdf"]
        case .archive: ["public.archive"]
        case .app: ["com.apple.application-bundle"]
        case .text: ["public.plain-text"]
        case .code: ["public.source-code"]
        }
    }

    /// What `kind:` may be followed by (English and Polish, as the search's own words are).
    static func named(_ word: String) -> SearchKind? {
        switch word.lowercased() {
        case "folder", "folders", "dir", "directory", "katalog", "foldery": .folder
        case "image", "images", "picture", "pictures", "photo", "photos", "pic", "obraz", "obrazy", "zdjecie", "zdjęcie", "zdjecia", "zdjęcia", "grafika": .image
        case "video", "videos", "movie", "movies", "film", "filmy", "wideo": .video
        case "audio", "music", "song", "songs", "sound", "muzyka", "dzwiek", "dźwięk": .audio
        case "document", "documents", "doc", "docs", "dokument", "dokumenty": .document
        case "pdf": .pdf
        case "archive", "archives", "zip", "archiwum", "archiwa": .archive
        case "app", "apps", "application", "applications", "program", "programs", "aplikacja", "aplikacje": .app
        case "text", "txt", "tekst": .text
        case "code", "source", "kod": .code
        default: nil
        }
    }

    /// Whether a listed item is of this kind (by name: a folder's extension is not in the listing).
    func matches(name: String, isDir: Bool) -> Bool {
        if self == .folder { return isDir }
        let lower = name.lowercased()
        return exts.contains { lower.hasSuffix("." + $0) }
    }
}

/// What a typed text asks of a name, for Quick Select and for the search's Spotlight and tag
/// criteria (the Rust walk reads the same text for its own part): words that must be in the
/// name ("report 2024"), or one pattern with `*` / `?` ("IMG_*", "*.jpg"); an extension as
/// `.jpg` or `ext:jpg,png`; `kind:video`; and `tag:Red` (`tag:Red,Blue` is either; several
/// `tag:` words all). A phrase in quotes stays one word. Case and accents never matter.
struct NameTerms: Equatable {
    struct Word: Equatable {
        var text: String
        var quoted: Bool
    }

    var words: [Word] = []
    var exts: [String] = []
    /// Every group must be satisfied; a group is satisfied by any one of its tags.
    var tagGroups: [[String]] = []
    var kind: SearchKind?

    private static let extKeys: Set<String> = ["ext", "extension", "rozszerzenie"]
    private static let kindKeys: Set<String> = ["kind", "type", "rodzaj", "typ"]
    private static let tagKeys: Set<String> = ["tag", "tags", "tagi", "etykieta", "etykiety"]

    var isEmpty: Bool { words.isEmpty && exts.isEmpty && tagGroups.isEmpty && kind == nil }

    /// The name part as typed, words joined by a space.
    var nameText: String { words.map(\.text).joined(separator: " ") }

    /// A `*` or `?` in the name part makes it one pattern, matched against the whole name.
    var isPattern: Bool { nameText.contains("*") || nameText.contains("?") }

    /// Splits at spaces outside quotes; quotes are dropped.
    static func tokens(_ text: String) -> [Word] {
        var out: [Word] = []
        var cur = "", quoted = false, inQuote = false, started = false
        for c in text {
            if c == "\"" {
                inQuote.toggle()
                quoted = true
                started = true
            } else if c.isWhitespace && !inQuote {
                if started { out.append(Word(text: cur, quoted: quoted)) }
                cur = ""
                quoted = false
                started = false
            } else {
                cur.append(c)
                started = true
            }
        }
        if started { out.append(Word(text: cur, quoted: quoted)) }
        return out
    }

    static func parse(_ text: String) -> NameTerms {
        var t = NameTerms()
        for w in tokens(text) {
            if let colon = w.text.firstIndex(of: ":") {
                let key = w.text[..<colon].lowercased()
                let value = String(w.text[w.text.index(after: colon)...])
                if tagKeys.contains(key) {
                    let names = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    if !names.isEmpty { t.tagGroups.append(names) }
                    continue
                }
                if extKeys.contains(key) {
                    t.exts += value.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". =")).lowercased() }.filter { !$0.isEmpty }
                    continue
                }
                if kindKeys.contains(key) {
                    if let k = SearchKind.named(value.trimmingCharacters(in: CharacterSet(charactersIn: "= "))) {
                        t.kind = k
                        continue
                    }
                    // the key alone, still being typed: nothing asked yet
                    if value.isEmpty { continue }
                }
            }
            // ".jpg": an extension (a pattern or a phrase is a name)
            if !w.quoted, w.text.count > 1, w.text.hasPrefix("."), !w.text.contains(where: { "*?/".contains($0) }) {
                t.exts.append(String(w.text.dropFirst()).lowercased())
                continue
            }
            t.words.append(w)
        }
        return t
    }

    /// The text for the Rust walk: the name part and the extensions (a kind is its extensions);
    /// tags and folders it can't tell are checked on what it finds.
    var rustText: String {
        var exts = self.exts
        if let kind, kind != .folder {
            let k = kind.exts
            exts = exts.isEmpty ? k : exts.filter { k.contains($0) }
            // asked for an extension the kind does not have: nothing matches
            if exts.isEmpty { exts = ["-"] }
        }
        // the walk reads no quotes: a phrase goes in as its words
        var parts = words.map(\.text)
        if !exts.isEmpty { parts.append("ext:" + exts.joined(separator: ",")) }
        // only tags or folders asked for: every name, which the hits are then checked against
        if parts.isEmpty && (!tagGroups.isEmpty || kind == .folder) { return "*" }
        return parts.joined(separator: " ")
    }

    /// The text with its `tag:` words taken out, and the tag groups they asked for; nil when it has none.
    static func splitTags(_ text: String) -> (rest: String, groups: [[String]])? {
        guard text.lowercased().contains(":") else { return nil }
        var rest: [String] = []
        var groups: [[String]] = []
        for w in tokens(text) {
            if let colon = w.text.firstIndex(of: ":"), tagKeys.contains(w.text[..<colon].lowercased()) {
                let names = w.text[w.text.index(after: colon)...].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if !names.isEmpty { groups.append(names) }
                continue
            }
            rest.append(w.text)
        }
        return groups.isEmpty ? nil : (rest.joined(separator: " "), groups)
    }

    func matcher() -> Matcher { Matcher(self) }

    /// The terms with every comparison already folded, so a list of thousands is checked quickly.
    struct Matcher {
        let terms: NameTerms
        private let pattern: [Unicode.Scalar]?
        private let words: [String]
        private let groups: [Set<String>]

        init(_ terms: NameTerms) {
            self.terms = terms
            pattern = terms.isPattern ? Array(Self.fold(terms.nameText).unicodeScalars) : nil
            words = terms.isPattern ? [] : terms.words.map { Self.fold($0.text) }
            groups = terms.tagGroups.map { Set($0.map(Self.fold)) }
        }

        /// Case and accents aside; letters with a stroke (ł, ø, đ) are not accented letters to Unicode, but to a reader they are.
        static func fold(_ s: String) -> String {
            s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .replacingOccurrences(of: "ł", with: "l").replacingOccurrences(of: "ø", with: "o").replacingOccurrences(of: "đ", with: "d")
        }

        var needsTags: Bool { !groups.isEmpty }

        /// Whether the item passes the extension, kind and tag terms (what the Rust walk does not check).
        func matchesExtras(name: String, isDir: Bool, tags: () -> [String]) -> Bool {
            if let k = terms.kind, !k.matches(name: name, isDir: isDir) { return false }
            if !groups.isEmpty {
                let have = Set(tags().map(Self.fold))
                for g in groups where g.isDisjoint(with: have) { return false }
            }
            return true
        }

        func matches(name: String, isDir: Bool, tags: () -> [String]) -> Bool {
            if !terms.exts.isEmpty {
                let lower = name.lowercased()
                if !terms.exts.contains(where: { lower.hasSuffix("." + $0) }) { return false }
            }
            if let k = terms.kind, !k.matches(name: name, isDir: isDir) { return false }
            if pattern != nil || !words.isEmpty {
                let f = Self.fold(name)
                if let pattern {
                    if !Glob.match(pattern, Array(f.unicodeScalars)) { return false }
                } else {
                    for w in words where !f.contains(w) { return false }
                }
            }
            if !groups.isEmpty {
                let have = Set(tags().map(Self.fold))
                for g in groups where g.isDisjoint(with: have) { return false }
            }
            return true
        }
    }
}

/// `*` (any run of characters) and `?` (one character) against a whole name.
enum Glob {
    static func match(_ p: [Unicode.Scalar], _ s: [Unicode.Scalar]) -> Bool {
        var pi = 0, si = 0, star = -1, mark = 0
        while si < s.count {
            if pi < p.count, p[pi] == "?" || p[pi] == s[si] {
                pi += 1
                si += 1
            } else if pi < p.count, p[pi] == "*" {
                star = pi
                mark = si
                pi += 1
            } else if star >= 0 {
                pi = star + 1
                mark += 1
                si = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

/// The tags of the items of one listing. They are read from the disk (slow on a network
/// volume), so off the main thread: `load` reads what is missing and calls back, and until then
/// `cached` says nothing.
final class TagLookup: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: [String]] = [:]
    private static let queue = DispatchQueue(label: "rf-tags", qos: .userInitiated)

    func cached(_ path: String) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        return cache[path]
    }

    /// The paths among `paths` whose tags have not been read.
    func missing(_ paths: [String]) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths.filter { cache[$0] == nil }
    }

    private var reloadedAt = Date.distantPast
    private var reloading = false

    /// Reads the tags of `paths` again (they may have changed on the disk) while the old values go on being
    /// served, then calls `done` on the main thread with whether any differed. At most one re-read runs at a
    /// time and not more often than every couple of seconds (a refresh can come every few hundred ms).
    func reload(_ paths: [String], done: @escaping @MainActor (Bool) -> Void) {
        lock.lock()
        let skip = reloading || Date().timeIntervalSince(reloadedAt) < 2
        if !skip { reloading = true }
        lock.unlock()
        guard !skip else { return }
        Self.queue.async { [self] in
            var changed = false
            for p in paths {
                let t = (try? URL(fileURLWithPath: p).resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
                lock.lock()
                if cache[p] != t {
                    // a path not read before is new, not changed
                    if cache[p] != nil { changed = true }
                    cache[p] = t
                }
                lock.unlock()
            }
            lock.lock()
            reloading = false
            reloadedAt = Date()
            lock.unlock()
            DispatchQueue.main.async { MainActor.assumeIsolated { done(changed) } }
        }
    }

    /// Reads the tags of `paths` that are not known yet, then calls `done` on the main thread.
    func load(_ paths: [String], done: @escaping @MainActor () -> Void) {
        let todo = missing(paths)
        Self.queue.async { [self] in
            for p in todo {
                let t = (try? URL(fileURLWithPath: p).resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
                lock.lock()
                cache[p] = t
                lock.unlock()
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
        }
    }
}
