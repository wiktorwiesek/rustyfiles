import AppKit

extension Notification.Name {
    /// The saved searches (or their counts) changed: the sidebar lists them again.
    static let rfSavedSearchesChanged = Notification.Name("rustyfiles.savedSearchesChanged")
}

/// Searches kept in the sidebar. A saved search is the address of a search (folder, text and options), so it opens like
/// any search; with the index on it answers at once and, like Recents, is made again when files come or go. The count at
/// the end of its row is the number it finds now.
@MainActor
enum SavedSearches {
    struct Saved: Codable, Equatable {
        var id: String
        var name: String
        var url: String
    }

    private static let key = "savedSearches"

    static var all: [Saved] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([Saved].self, from: data)) ?? []
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: key) }
            NotificationCenter.default.post(name: .rfSavedSearchesChanged, object: nil)
        }
    }

    /// How many each finds (index searches only).
    private(set) static var counts: [String: UInt64] = [:]

    /// Saves the search at `url` under `name`.
    @discardableResult
    static func add(name: String, url: URL) -> Saved {
        let s = Saved(id: UUID().uuidString, name: name, url: url.absoluteString)
        all = all + [s]
        refreshCounts()
        return s
    }

    static func rename(_ id: String, to name: String) {
        var list = all
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].name = name
        all = list
    }

    static func remove(_ id: String) {
        counts[id] = nil
        all = all.filter { $0.id != id }
    }

    /// A name to offer for a search: its text, or its criteria.
    static func suggestedName(_ spec: (root: URL, query: String, options: SearchOptions)) -> String {
        let label = BrowserTab.searchLabel(spec)
        return label.isEmpty ? String(localized: "Search") : label
    }

    /// Asks for a name and saves the search a tab shows.
    static func saveSearch(of url: URL) {
        guard let spec = BrowserTab(url: url).searchSpec else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Save this search to the sidebar")
        alert.informativeText = String(localized: "It stays up to date: open it any time to see what matches now.")
        let field = NSTextField(string: suggestedName(spec))
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        add(name: name.isEmpty ? suggestedName(spec) : name, url: url)
    }

    private static var counting = false

    /// Counts what each saved search finds now (in the background, from the index).
    static func refreshCounts() {
        let list = all
        guard !list.isEmpty, !counting, IndexService.shared.enabled, let handle = IndexService.shared.handle, handle.stats().phase == "ready" else { return }
        counting = true
        let ctx = IndexService.shared.parseContext()
        let jobs: [(String, String, IndexSearchOptions)?] = list.map { s in
            guard let url = URL(string: s.url), let spec = BrowserTab(url: url).searchSpec, spec.options.engine == .index else { return nil }
            let text = NameTerms.splitTags(spec.query)?.rest ?? spec.query
            return (s.id, text, IndexService.shared.searchOptions(scope: spec.root, subfolders: spec.options.subfolders, matchCase: spec.options.matchCase, limit: 0, fuzzy: false, kind: spec.options.kind?.rawValue, exts: spec.options.exts))
        }
        Task.detached(priority: .utility) {
            var out: [String: UInt64] = [:]
            for case let (id, text, opts)? in jobs { out[id] = handle.searchText(text: text, ctx: ctx, opts: opts).total }
            await MainActor.run {
                counting = false
                guard out != counts else { return }
                counts = out
                NotificationCenter.default.post(name: .rfSavedSearchesChanged, object: nil)
            }
        }
    }
}
