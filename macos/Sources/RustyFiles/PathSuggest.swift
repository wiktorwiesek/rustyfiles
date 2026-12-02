import AppKit

/// Folder names offered under the address bar while a location is typed (adapted from the idea of Strata Files' path bar, MIT):
/// a path (`~/Doc`, `/Volumes/…`) lists the folders inside as you type; a relative one (`github/acme`) walks down from the
/// folder shown; a name alone finds that folder among those visited most, and with the index on, anywhere on disk.
enum PathSuggest {
    struct Item: Equatable {
        let url: URL
        let score: Int
    }

    static let limit = 10

    /// How well `name` fits `typed`: the start of the name, the start of a word, inside, or the letters in order. nil: not at all.
    nonisolated static func score(_ typed: String, _ name: String) -> Int? {
        let q = typed.lowercased().folding(options: .diacriticInsensitive, locale: nil), n = name.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        guard !q.isEmpty else { return 0 }
        if n == q { return 130 }
        if n.hasPrefix(q) { return 100 - min(n.count - q.count, 40) / 2 }
        if let r = n.range(of: q) {
            let before = r.lowerBound == n.startIndex ? nil : n[n.index(before: r.lowerBound)]
            return before.map { !$0.isLetter && !$0.isNumber } ?? true ? 70 : 50
        }
        var i = q.startIndex
        for c in n where i < q.endIndex && c == q[i] { i = q.index(after: i) }
        return i == q.endIndex && q.count >= 3 ? 20 : nil
    }

    /// The folders (not apps) inside `directory`.
    nonisolated static func subfolders(of directory: String, showHidden: Bool) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
        let base = URL(fileURLWithPath: directory, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: keys, options: showHidden ? [] : [.skipsHiddenFiles]) else { return [] }
        return urls.prefix(5000).filter { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return false }
            return v.isDirectory == true && v.isPackage != true
        }
    }

    /// The folders in `path`'s parent whose names fit its last part (all of them after a trailing "/").
    nonisolated static func inside(_ path: String, showHidden: Bool) -> [Item] {
        let trailing = path.hasSuffix("/")
        let dir = trailing ? path : (path as NSString).deletingLastPathComponent
        let prefix = trailing ? "" : (path as NSString).lastPathComponent
        return subfolders(of: dir.isEmpty ? "/" : dir, showHidden: showHidden || prefix.hasPrefix(".")).compactMap { url in
            score(prefix, url.lastPathComponent).map { Item(url: url, score: $0 + (prefix.isEmpty ? 0 : 0)) }
        }
    }

    /// What can be offered without the index: folders inside a typed path, inside the folder shown, and visited folders.
    nonisolated static func local(_ typed: String, current: URL, visited: [URL], showHidden: Bool) -> [Item] {
        let t = typed.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return [] }
        var found: [String: Item] = [:]
        func keep(_ i: Item) {
            let key = i.url.standardizedFileURL.path
            if found[key].map({ $0.score < i.score }) ?? true { found[key] = i }
        }
        if t.hasPrefix("/") || t.hasPrefix("~") {
            for i in inside((t as NSString).expandingTildeInPath + (t.hasSuffix("/") && t.count > 1 && !(t as NSString).expandingTildeInPath.hasSuffix("/") ? "/" : ""), showHidden: showHidden) { keep(i) }
        } else {
            for i in inside(current.appendingPathComponent(t).path + (t.hasSuffix("/") ? "/" : ""), showHidden: showHidden) { keep(Item(url: i.url, score: i.score + 30)) }
            if !t.contains("/") {
                for (rank, url) in visited.enumerated() {
                    if let s = score(t, url.lastPathComponent) { keep(Item(url: url, score: s + max(0, 24 - rank) + 10)) }
                }
            }
        }
        return found.values.sorted { $0.score != $1.score ? $0.score > $1.score : $0.url.path < $1.url.path }
    }

    /// The list shown: local and indexed folders together, best first.
    nonisolated static func merge(_ local: [Item], indexed: [String], typed: String) -> [URL] {
        var all = local
        for (rank, path) in indexed.enumerated() {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            all.append(Item(url: url, score: (score(typed, url.lastPathComponent) ?? 20) + 8 - rank / 3))
        }
        var seen = Set<String>()
        var out: [URL] = []
        for i in all.sorted(by: { $0.score != $1.score ? $0.score > $1.score : $0.url.path < $1.url.path }) where seen.insert(i.url.standardizedFileURL.path).inserted {
            out.append(i.url)
            if out.count == limit { break }
        }
        return out
    }
}
