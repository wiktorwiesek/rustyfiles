import Foundation

/// What a search can be asked beyond its text: which engine looks, whether names, contents or
/// both are matched, whether subfolders are searched, and criteria for kind, extension and
/// tags. The first three are remembered; the criteria belong to the search being typed. A
/// search is a place (rustyfiles:search?…), so everything here goes into its address.
struct SearchOptions: Equatable {
    enum Engine: String {
        /// The app's own walk of the disk: names only, finds what Spotlight hasn't indexed.
        case rustyfiles
        /// The Mac's index: names and contents, only for what it has indexed.
        case spotlight
        /// rustyfiles' own file-name index (Settings › Search and index): answers as you type, reads plain-word queries.
        case index
    }

    enum Scope: String {
        case name, content, both
    }

    var engine = Engine.rustyfiles
    var scope = Scope.name
    var subfolders = true
    var kind: SearchKind?
    var exts: [String] = []
    var tags: [String] = []
    /// Letters must match in case (words and regular expressions); the index and its syntax only.
    var matchCase = false

    private enum Key {
        static let engine = "searchEngine", scope = "searchScope", subfolders = "searchSubfolders", matchCase = "searchMatchCase"
    }

    /// What a plain search uses: the index when it is on, else the folder walk.
    static var defaultEngine: Engine { IndexPrefs.enabled ? .index : .rustyfiles }

    /// The engine, scope and subfolders the user chose last.
    static var remembered: SearchOptions {
        get {
            let d = UserDefaults.standard
            var o = SearchOptions()
            o.engine = d.string(forKey: Key.engine).flatMap(Engine.init) ?? defaultEngine
            // the index is off: what was chosen for it falls back to the walk
            if o.engine == .index && !IndexPrefs.enabled { o.engine = .rustyfiles }
            o.scope = d.string(forKey: Key.scope).flatMap(Scope.init) ?? .name
            o.subfolders = d.object(forKey: Key.subfolders) as? Bool ?? true
            o.matchCase = d.bool(forKey: Key.matchCase)
            return o.normalized
        }
        set {
            let d = UserDefaults.standard
            d.set(newValue.engine.rawValue, forKey: Key.engine)
            d.set(newValue.scope.rawValue, forKey: Key.scope)
            d.set(newValue.subfolders, forKey: Key.subfolders)
            d.set(newValue.matchCase, forKey: Key.matchCase)
        }
    }

    /// Contents can only be searched by Spotlight.
    var normalized: SearchOptions {
        var o = self
        if o.engine != .spotlight { o.scope = .name }
        o.exts = o.exts.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }.filter { !$0.isEmpty }
        return o
    }

    var hasCriteria: Bool { kind != nil || !exts.isEmpty || !tags.isEmpty }

    /// Differs from what a plain search does (shown on the options button).
    var isCustomized: Bool {
        var plain = SearchOptions()
        plain.engine = Self.defaultEngine
        return self != plain
    }

    /// The criteria in words, for the title of a search that has no text.
    var summary: String {
        var parts: [String] = []
        if let kind { parts.append(kind.title) }
        if !exts.isEmpty { parts.append(exts.map { "." + $0 }.joined(separator: ", ")) }
        if !tags.isEmpty { parts.append(tags.map { "#" + $0 }.joined(separator: " ")) }
        return parts.joined(separator: " · ")
    }

    /// What goes after `root` and `q` in the search's address (only what is not the default).
    var queryItems: [URLQueryItem] {
        var items: [URLQueryItem] = []
        if engine != .rustyfiles { items.append(URLQueryItem(name: "engine", value: engine.rawValue)) }
        if scope != .name { items.append(URLQueryItem(name: "in", value: scope.rawValue)) }
        if !subfolders { items.append(URLQueryItem(name: "deep", value: "0")) }
        if matchCase { items.append(URLQueryItem(name: "case", value: "1")) }
        if let kind { items.append(URLQueryItem(name: "kind", value: kind.rawValue)) }
        if !exts.isEmpty { items.append(URLQueryItem(name: "ext", value: exts.joined(separator: ","))) }
        for t in tags { items.append(URLQueryItem(name: "tag", value: t)) }
        return items
    }

    init() {}

    init(items: [URLQueryItem]) {
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        engine = value("engine").flatMap(Engine.init) ?? .rustyfiles
        scope = value("in").flatMap(Scope.init) ?? .name
        subfolders = value("deep") != "0"
        matchCase = value("case") == "1"
        kind = value("kind").flatMap(SearchKind.init(rawValue:))
        exts = value("ext")?.split(separator: ",").map(String.init) ?? []
        tags = items.filter { $0.name == "tag" }.compactMap(\.value)
        self = normalized
    }
}

/// A typed text and the options, read together: the words it asks for, and for each engine
/// what it has to be told.
struct SearchPlan {
    let terms: NameTerms
    let options: SearchOptions

    init(text: String, options: SearchOptions) {
        var t = NameTerms.parse(text)
        let o = options.normalized
        t.exts += o.exts
        if let k = o.kind { t.kind = k }
        t.tagGroups += o.tags.map { [$0] }
        terms = t
        self.options = o
    }

    /// Whether what the Rust walk finds has to be checked again (tags and folders it can't tell).
    var needsHitCheck: Bool { !terms.tagGroups.isEmpty || terms.kind == .folder }

    /// The hits that pass the tag and folder criteria; reads the disk, so off the main thread.
    func checked(_ paths: [String]) -> [String] {
        guard needsHitCheck else { return paths }
        let m = terms.matcher()
        return paths.filter { p in
            let url = URL(fileURLWithPath: p)
            let v = try? url.resourceValues(forKeys: [.tagNamesKey, .isDirectoryKey])
            return m.matchesExtras(name: url.lastPathComponent, isDir: v?.isDirectory ?? false) { v?.tagNames ?? [] }
        }
    }

    // MARK: Spotlight

    private static func literal(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"cd"
    }

    private static func any(_ parts: [String]) -> String { parts.count == 1 ? parts[0] : "(" + parts.joined(separator: " || ") + ")" }

    /// The Spotlight query for the text and the criteria; nil when nothing is asked.
    /// Every word must be in the name or (as the scope allows) in the contents; the criteria
    /// narrow it. Spotlight knows only `*` as a wildcard, so `?` is read as one.
    var spotlightQuery: String? {
        var all: [String] = []
        let scope = options.scope
        func name(_ w: String) -> String { "kMDItemFSName == " + Self.literal(w) }
        func content(_ w: String) -> String { "kMDItemTextContent == " + Self.literal("*" + w + "*") }
        if terms.isPattern {
            let glob = terms.nameText.replacingOccurrences(of: "?", with: "*")
            let words = terms.nameText.split(whereSeparator: { "*? ".contains($0) }).map(String.init)
            let inContent = words.map(content)
            switch scope {
            case .name: all.append(name(glob))
            case .content: all += inContent
            case .both:
                if inContent.isEmpty { all.append(name(glob)) } else { all.append("(" + name(glob) + " || (" + inContent.joined(separator: " && ") + "))") }
            }
        } else {
            for w in terms.words {
                switch scope {
                case .name: all.append(name("*" + w.text + "*"))
                case .content: all.append(content(w.text))
                case .both: all.append("(" + name("*" + w.text + "*") + " || " + content(w.text) + ")")
                }
            }
        }
        if !terms.exts.isEmpty { all.append(Self.any(terms.exts.map { name("*." + $0) })) }
        if let k = terms.kind { all.append(Self.any(k.types.map { "kMDItemContentTypeTree == " + Self.literal($0) })) }
        for g in terms.tagGroups { all.append(Self.any(g.map { "kMDItemUserTags == " + Self.literal($0) })) }
        return all.isEmpty ? nil : all.joined(separator: " && ")
    }
}

/// A search that is running somewhere and hands over what it finds as it finds it.
protocol SearchRunning: AnyObject {
    func take() -> [String]
    func isDone() -> Bool
    func cancel()
    func foldersSeen() -> UInt64
}

extension SearchJob: SearchRunning {}

/// A search by Spotlight (`mdfind`, which also reads contents). It says so when the folder isn't
/// in the index, since then it finds nothing whatever is typed.
final class SpotlightJob: SearchRunning, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var hits: [String] = []
        var done = false
        var cancelled = false
        var notIndexed = false
        var process: Process?

        func cancel() {
            lock.lock()
            cancelled = true
            let p = process
            lock.unlock()
            if p?.isRunning == true { p?.terminate() }
        }
    }

    /// The most hits a search keeps (as the Rust walk does).
    private static let maxHits = 50_000
    /// Folders that are one item to the user: what is inside them is not a hit.
    private static let packages: Set<String> = ["app", "bundle", "framework", "photoslibrary", "musiclibrary", "tvlibrary", "plugin", "kext", "xcarchive", "pkg", "rtfd", "pages", "numbers", "key", "imovielibrary", "fcpbundle"]

    private let state = State()
    /// Where the search looked (links resolved: Spotlight reports real paths).
    let root: String

    /// Starts `mdfind` under `root` for `query`. Without `subfolders` only the folder's own
    /// items are kept; hidden items and what is inside packages only as the walk does.
    init(root: URL, query: String, subfolders: Bool, includeHidden: Bool) {
        let roots = Self.spellings(of: root)
        self.root = roots[0]
        let state = self.state
        Thread.detachNewThread {
            Self.run(state, roots: roots, query: query, subfolders: subfolders, includeHidden: includeHidden)
        }
    }

    deinit { state.cancel() }

    func take() -> [String] {
        state.lock.lock()
        defer { state.lock.unlock() }
        let out = state.hits
        state.hits = []
        return out
    }

    func isDone() -> Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.done
    }

    func cancel() { state.cancel() }

    func foldersSeen() -> UInt64 { 0 }

    /// True when the run is over and Spotlight has nothing at all under the folder.
    var notIndexed: Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.done && state.notIndexed
    }

    /// The ways a folder's path may be written in what `mdfind` reports: the real path first
    /// (links resolved, `/private` kept), then the others (`/tmp`, as given).
    static func spellings(of url: URL) -> [String] {
        var out: [String] = []
        if let real = realpath(url.path, nil) {
            out.append(String(cString: real))
            free(real)
        }
        for p in [url.resolvingSymlinksInPath().path, url.standardizedFileURL.path] where !out.contains(p) { out.append(p) }
        return out
    }

    /// Whether a path `mdfind` reported is a hit: below one of the `roots` (spellings of the
    /// folder), and in a direct child when subfolders are off, not hidden, not inside a package.
    /// A path from anywhere else is not.
    static func accepts(_ path: String, roots: [String], subfolders: Bool, includeHidden: Bool) -> Bool {
        for root in roots {
            let base = root.hasSuffix("/") ? root : root + "/"
            guard path.hasPrefix(base), path.count > base.count else { continue }
            let parts = path.dropFirst(base.count).split(separator: "/")
            if !subfolders && parts.count != 1 { return false }
            if !includeHidden && parts.contains(where: { $0.hasPrefix(".") }) { return false }
            for p in parts.dropLast() {
                if let dot = p.lastIndex(of: "."), packages.contains(p[p.index(after: dot)...].lowercased()) { return false }
            }
            return true
        }
        return false
    }

    private static func run(_ s: State, roots: [String], query: String, subfolders: Bool, includeHidden: Bool) {
        defer {
            s.lock.lock()
            s.done = true
            s.lock.unlock()
        }
        let pipe = Pipe()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        // -0: paths end with a NUL, so a name with a newline in it stays one path
        p.arguments = ["-0", "-onlyin", roots[0], query]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        s.lock.lock()
        if s.cancelled {
            s.lock.unlock()
            return
        }
        s.process = p
        s.lock.unlock()
        guard (try? p.run()) != nil else { return }
        // a cancel that came between registering the process and starting it found nothing to stop
        s.lock.lock()
        let late = s.cancelled
        s.lock.unlock()
        if late { p.terminate() }
        let handle = pipe.fileHandleForReading
        var pending = Data()
        var total = 0
        func flush(_ paths: [String]) {
            let kept = paths.filter { accepts($0, roots: roots, subfolders: subfolders, includeHidden: includeHidden) }
            guard !kept.isEmpty else { return }
            s.lock.lock()
            if s.cancelled {
                s.lock.unlock()
                return
            }
            total += kept.count
            s.hits += kept
            s.lock.unlock()
            if total >= maxHits { s.cancel() }
        }
        func paths(_ data: Data) -> [String] { data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            pending.append(chunk)
            guard let last = pending.lastIndex(of: 0) else { continue }
            let head = pending[pending.startIndex..<last]
            pending = Data(pending[(last + 1)...])
            flush(paths(Data(head)))
        }
        if !pending.isEmpty { flush(paths(pending)) }
        p.waitUntilExit()
        // nothing found: is that the answer, or does the index not cover the folder?
        s.lock.lock()
        let empty = total == 0 && !s.cancelled
        s.lock.unlock()
        if empty, hasItems(roots[0]), !isIndexed(roots[0], s) {
            s.lock.lock()
            s.notIndexed = true
            s.lock.unlock()
        }
    }

    /// Whether Spotlight knows anything under `root`: an `mdfind` for any name, stopped at its first
    /// answer (the whole count would walk the index for every empty result). `state` lets a cancel stop it.
    private static func isIndexed(_ root: String, _ s: State?) -> Bool {
        let pipe = Pipe()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["-0", "-onlyin", root, "kMDItemFSName == \"*\""]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        if let s {
            s.lock.lock()
            if s.cancelled {
                s.lock.unlock()
                return true
            }
            s.process = p
            s.lock.unlock()
        }
        guard (try? p.run()) != nil else { return true }
        let first = pipe.fileHandleForReading.availableData
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        return !first.isEmpty
    }

    /// Whether Spotlight knows anything under `root`.
    static func indexed(_ root: String) -> Bool { isIndexed(root, nil) }

    private static func hasItems(_ root: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).contains { !$0.hasPrefix(".") }
    }
}
