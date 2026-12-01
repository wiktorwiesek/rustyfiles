import AppKit

/// The search field's options menu: engine, what to match, subfolders, and the criteria (kind,
/// extension, tags) that narrow the search typed next.
extension BrowserWindowController {
    /// What Enter in the search field does now, as the field's hint says it.
    var searchHint: String {
        let o = searchOptions
        if o.engine == .index {
            return String(localized: "Results appear as you type · Enter lists them · ↓ picks one")
        }
        if o.engine == .spotlight {
            switch o.scope {
            case .name: return String(localized: "Filter by name · Enter searches with Spotlight")
            case .content: return String(localized: "Filter by name · Enter searches file contents with Spotlight")
            case .both: return String(localized: "Filter by name · Enter searches names and contents with Spotlight")
            }
        }
        return o.subfolders ? String(localized: "Filter by name · Enter searches subfolders") : String(localized: "Filter by name · Enter searches this folder only")
    }

    /// The field was opened: engine, scope and subfolders as last chosen, no criteria.
    func beginSearchSession() {
        searchOptions = .remembered
        navBar.omnibar.optionsButton.isOn = false
    }

    private func changeSearchOptions(_ change: (inout SearchOptions) -> Void) {
        var o = searchOptions
        change(&o)
        o = o.normalized
        searchOptions = o
        SearchOptions.remembered = o
        navBar.omnibar.optionsButton.isOn = o.isCustomized
        navBar.omnibar.refreshHint()
    }

    /// Development aid (RF_DEMO_SEARCH_MENU): the field open and its options menu showing.
    func demoSearchMenu() {
        navBar.omnibar.begin(.filter)
        navBar.omnibar.field.stringValue = "zebrafruit"
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showSearchOptions(from: self.navBar.omnibar.optionsButton)
        }
    }

    func showSearchOptions(from button: IconButton) {
        let o = searchOptions
        let b = MenuBuilder()
        func header(_ title: String) { b.menu.addItem(NSMenuItem.sectionHeader(title: title)) }

        header(String(localized: "Search with"))
        if IndexPrefs.enabled {
            b.add(String(localized: "Index"), "zap", checked: o.engine == .index) { [weak self] in self?.changeSearchOptions { $0.engine = .index } }
                .subtitle = String(localized: "Instant, understands “pdfs from last month”")
        }
        b.add(IndexPrefs.enabled ? String(localized: "Folder walk") : "rustyfiles", "folder-search", checked: o.engine == .rustyfiles) { [weak self] in self?.changeSearchOptions { $0.engine = .rustyfiles } }
            .subtitle = String(localized: "Looks through the folders, names only")
        b.add("Spotlight", "search", checked: o.engine == .spotlight) { [weak self] in self?.changeSearchOptions { $0.engine = .spotlight } }
            .subtitle = String(localized: "The Mac’s index, also searches contents")

        header(String(localized: "Match"))
        for (scope, title) in [(SearchOptions.Scope.name, String(localized: "Names")), (.content, String(localized: "Contents")), (.both, String(localized: "Names and contents"))] {
            b.add(title, checked: o.scope == scope) { [weak self] in
                self?.changeSearchOptions {
                    // contents are only in Spotlight's index
                    if scope != .name { $0.engine = .spotlight }
                    $0.scope = scope
                }
            }
        }
        b.separator()
        b.add(String(localized: "Include subfolders"), checked: o.subfolders) { [weak self] in self?.changeSearchOptions { $0.subfolders.toggle() } }
        if o.engine == .index {
            b.add(String(localized: "Match case"), checked: o.matchCase) { [weak self] in self?.changeSearchOptions { $0.matchCase.toggle() } }
        }

        header(String(localized: "Only"))
        b.sub(String(localized: "Kind"), "file") { k in
            k.add(String(localized: "Any kind"), checked: o.kind == nil) { [weak self] in self?.changeSearchOptions { $0.kind = nil } }
            k.separator()
            for kind in SearchKind.allCases {
                k.add(kind.title, checked: o.kind == kind) { [weak self] in self?.changeSearchOptions { $0.kind = kind } }
            }
        }
        let extTitle = o.exts.isEmpty ? String(localized: "Extension…") : String(localized: "Extension: \(o.exts.map { "." + $0 }.joined(separator: ", "))…")
        b.add(extTitle, "file-type", checked: !o.exts.isEmpty) { [weak self] in
            guard let self else { return }
            let initial = self.searchOptions.exts.joined(separator: ", ")
            guard let text = TagPrompt.ask(String(localized: "Extensions to look for (jpg, png)"), initial: initial) else { return }
            let list = text.split(whereSeparator: { ", ".contains($0) }).map(String.init)
            self.changeSearchOptions { $0.exts = list }
        }
        let tags = TagStore.all
        b.sub(o.tags.isEmpty ? String(localized: "Tags") : String(localized: "Tags: \(o.tags.joined(separator: ", "))"), "tag") { t in
            if tags.isEmpty {
                t.add(String(localized: "No tags"), enabled: false) {}
            }
            for tag in tags {
                let item = t.add(tag.name, checked: o.tags.contains(tag.name)) { [weak self] in
                    self?.changeSearchOptions {
                        if let i = $0.tags.firstIndex(of: tag.name) { $0.tags.remove(at: i) } else { $0.tags.append(tag.name) }
                    }
                }
                if let c = TagStore.color(tag.color) { item.image = TagStore.dot(c) }
            }
            if !o.tags.isEmpty {
                t.separator()
                t.add(String(localized: "Any tag")) { [weak self] in self?.changeSearchOptions { $0.tags = [] } }
            }
        }
        if o.hasCriteria {
            b.separator()
            b.add(String(localized: "Clear kind, extension and tags")) { [weak self] in
                self?.changeSearchOptions {
                    $0.kind = nil
                    $0.exts = []
                    $0.tags = []
                }
            }
        }
        // a search worth keeping: it goes to the sidebar and stays up to date
        let text = navBar.omnibar.field.stringValue.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty || o.hasCriteria {
            b.separator()
            b.add(String(localized: "Save this search to the sidebar…"), "bookmark") { [weak self] in self?.saveSearchFromField(text) }
        }
        button.pop(b.done())
    }

    /// Keeps the search typed in the field (in the folder shown) in the sidebar.
    func saveSearchFromField(_ text: String) {
        let root = tab.searchSpec?.root ?? (tab.url.isFileURL && !tab.isPage ? tab.url : FileManager.default.homeDirectoryForCurrentUser)
        SavedSearches.saveSearch(of: BrowserTab.searchURL(root: root, query: text, options: searchOptions.normalized))
    }
}
