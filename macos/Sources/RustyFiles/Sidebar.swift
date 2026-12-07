import AppKit

/// The sidebar (workspace.rs `sidebar`): Home, "Pinned" and its folders, the drives, Trash;
/// Settings below a divider at the bottom. Items are 32 high, rounded 6; the selected one
/// stands on a glass lens that slides from item to item (HyperGlass's sidebar lens). No
/// background of its own: the window's glass shows.
@MainActor
final class SidebarView: FlippedView {
    enum Kind { case home, place, pinned, group, session, cloud, drive, tag, tree, trash, settings, header, saved, frequent }

    struct Item {
        let kind: Kind
        let title: String
        let icon: String
        let url: URL?
        /// A tag's colour (drawn as a dot in place of the icon).
        var color: NSColor? = nil
        /// The folder tree: how deep, and whether it has folders inside (a chevron).
        var depth = 0
        var expandable = false
        /// The "Pinned" header: folders dropped on it get pinned (workspace.rs `pin_dropped`).
        var pinHeader = false
        var expanded = false
        /// A drive: how full it is (0…1) and "used / total", for its bar.
        var used: Double? = nil
        var space: String? = nil
        /// A drive that can be ejected: an eject button at the end of its row (Windows issue 406).
        var ejectable = false
        /// A favorites group's header: its id (a favorite carries the id of its group), whether it is
        /// open and how many favorites it holds.
        var groupID: String? = nil
        var count = 0
        /// A favorite's colour (its icon is drawn in it), and a favorite whose folder this Mac doesn't have.
        var favColor: FavColor? = nil
        var missing = false
        /// The "Sessions" header, whose menu saves the open window's tabs.
        var sessionHeader = false
        /// A saved search's live count, shown at the end of its row; the saved search's id.
        var badge: String? = nil
        var savedID: String? = nil
    }

    /// A USB stick, a disc, a disk image, a server: what macOS can eject.
    static func isEjectable(_ url: URL) -> Bool {
        let v = try? url.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsLocalKey, .volumeIsInternalKey])
        return v?.volumeIsEjectable == true || v?.volumeIsRemovable == true || v?.volumeIsLocal == false || v?.volumeIsInternal == false
    }

    /// The folder tree's open folders (paths), kept across starts.
    private var expanded: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "treeExpanded") ?? []) {
        didSet { UserDefaults.standard.set(Array(expanded), forKey: "treeExpanded") }
    }

    func toggle(_ item: Item) {
        guard let p = item.url?.standardizedFileURL.path else { return }
        if expanded.contains(p) { expanded.remove(p) } else { expanded.insert(p) }
        reload()
    }

    /// The folders inside `dir` (not hidden, not packages), by name.
    private static func subfolders(_ dir: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isHiddenKey]
        let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return all.filter {
            let v = try? $0.resourceValues(forKeys: Set(keys))
            return v?.isDirectory == true && v?.isPackage != true
        }
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        .prefix(400).map { $0 }
    }

    private func treeItems(_ dir: URL, depth: Int, title: String? = nil, icon: String = "folder") -> [Item] {
        let path = dir.standardizedFileURL.path
        let open = expanded.contains(path)
        let kids = open ? Self.subfolders(dir) : []
        let hasKids = open ? !kids.isEmpty : true
        var out = [Item(kind: .tree, title: title ?? FileManager.default.displayName(atPath: path), icon: icon, url: dir,
                        depth: depth, expandable: hasKids, expanded: open)]
        for k in kids { out += treeItems(k, depth: depth + 1) }
        return out
    }

    /// Appearance › Follow the open folder: the tree opens down to it.
    func follow(_ url: URL) {
        guard AppSettings.showsSection(.tree), AppSettings.treeFollows, url.isFileURL else { return }
        let target = url.standardizedFileURL.path
        let roots = [FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path, "/"]
        guard let root = roots.first(where: { target == $0 || target.hasPrefix($0 == "/" ? "/" : $0 + "/") }) else { return }
        var add: [String] = []
        // by path, so it ends at "/" whatever a URL above the root comes back as (issue 429:
        // "/.." and then "/../.." made the same walk endless, here on the main thread)
        var d = (target as NSString).deletingLastPathComponent
        while d.count >= root.count, d.hasPrefix(root) {
            add.append(d)
            if d == root || d == "/" { break }
            let up = (d as NSString).deletingLastPathComponent
            if up.isEmpty || up == d { break }
            d = up
        }
        let new = Set(add).subtracting(expanded)
        guard !new.isEmpty else { return }
        expanded.formUnion(new)
        reload()
    }

    var onSelect: ((Item) -> Void)?
    var onEject: ((URL) -> Void)?

    private static let ejectStateChanged = Notification.Name("rfSidebarEjectStateChanged")
    private static var ejecting: Set<String> = []

    static func isEjecting(_ volume: URL) -> Bool { ejecting.contains(volume.standardizedFileURL.path) }

    static func beginEject(_ volume: URL) -> Bool {
        guard ejecting.insert(volume.standardizedFileURL.path).inserted else { return false }
        NotificationCenter.default.post(name: ejectStateChanged, object: nil)
        return true
    }

    static func endEject(_ volume: URL) {
        ejecting.remove(volume.standardizedFileURL.path)
        NotificationCenter.default.post(name: ejectStateChanged, object: nil)
    }

    @objc private func refreshEjectIndicators() { list.refreshEjectIndicators() }
    var onOpenInNewTab: ((URL) -> Void)?
    /// Several folders as tabs, in this order.
    var onOpenTabs: (([URL]) -> Void)?
    var onOpenInNewWindow: ((URL) -> Void)?
    var onDiskUsage: ((URL) -> Void)?
    /// A saved session in the sidebar was chosen (see `SessionAction`), or "Save session…" from its header.
    var onSession: ((String, SessionAction) -> Void)?
    var onSaveSession: (() -> Void)?

    /// The menu of a folder in the sidebar, which the address bar's segments show too (issue
    /// 331): open here / in a new tab / in a new window, pin, copy the path, Terminal,
    /// Properties and Disk usage. Callers add their own items to the end.
    func folderMenu(_ url: URL, pinnable: Bool = true, open: @escaping () -> Void) -> MenuBuilder {
        let b = MenuBuilder()
        b.add(String(localized: "Open"), "square-arrow-out-up-right", open)
        b.add(String(localized: "Open in new tab"), "square-plus") { [weak self] in self?.onOpenInNewTab?(url) }
        b.add(String(localized: "Open in new window"), "app-window") { [weak self] in self?.onOpenInNewWindow?(url) }
        b.separator()
        if pinnable {
            let pinned = MenuActions.isPinned(url)
            b.add(pinned ? String(localized: "Unpin from sidebar") : String(localized: "Pin to sidebar"), pinned ? "pin-off" : "pin") {
                MenuActions.setPinned(url, !pinned)
            }
        }
        b.add(String(localized: "Copy path"), "clipboard-copy") { MenuActions.copyPaths([url]) }
        b.add(String(localized: "Open in Terminal"), "square-terminal") { MenuActions.openInTerminal(url) }
        b.add(String(localized: "Properties"), "wrench", key: "i") { PropertiesWindow.show([url]) }
        b.add(String(localized: "Disk usage"), "chart-pie") { [weak self] in self?.onDiskUsage?(url) }
        return b
    }

    // MARK: favorites: groups, colours, sessions

    /// A name asked for in a small dialog; nil when cancelled or left empty.
    private func askName(_ title: String, _ message: String, initial: String, button: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// "New group…": asks for a name; `moving` is a favorite that goes into the new group.
    func newGroup(moving url: URL? = nil) {
        guard let name = askName(String(localized: "New group"), String(localized: "Favorites can be sorted into groups in the sidebar."),
                                 initial: "", button: String(localized: "Create")) else { return }
        let id = FavoritesStore.shared.addGroup(name)
        if let url { FavoritesStore.shared.move(url, to: id, before: nil) }
    }

    private func renameGroup(_ id: String, _ current: String) {
        guard let name = askName(String(localized: "Rename group"), "", initial: current, button: String(localized: "Rename")) else { return }
        FavoritesStore.shared.renameGroup(id, to: name)
    }

    /// What a favorite's menu has beyond a folder's: its colour, its group and its place in it.
    func addFavoriteItems(_ b: MenuBuilder, _ url: URL) {
        let store = FavoritesStore.shared
        b.separator()
        b.sub(String(localized: "Colour"), "palette") { m in
            let current = store.color(of: url)
            for c in FavColor.allCases {
                m.add(c.title, checked: current == c) { store.setColor(url, c) }.image = TagStore.dot(c.color)
            }
            m.separator()
            m.add(String(localized: "No colour"), checked: current == nil) { store.setColor(url, nil) }
        }
        b.sub(String(localized: "Move to group"), "folders") { [weak self] m in
            let here = store.groupID(of: url)
            m.add(String(localized: "Pinned"), checked: here == FavGroup.defaultID) { store.move(url, to: FavGroup.defaultID, before: nil) }
            for g in store.data.liveGroups {
                m.add(g.name, checked: here == g.id) { store.move(url, to: g.id, before: nil) }
            }
            m.separator()
            m.add(String(localized: "New group…"), "folder-plus") { self?.newGroup(moving: url) }
        }
        let siblings = store.groupID(of: url).map { store.data.live(in: $0).map(\.path) } ?? []
        let at = siblings.firstIndex(of: store.key(url))
        b.add(String(localized: "Move up"), "arrow-up", enabled: (at ?? 0) > 0) { store.nudge(url, by: -1) }
        b.add(String(localized: "Move down"), "arrow-down", enabled: at.map { $0 < siblings.count - 1 } ?? false) { store.nudge(url, by: 1) }
    }

    /// The menu of a group's header.
    func groupMenu(_ id: String) -> NSMenu? {
        let store = FavoritesStore.shared
        let groups = store.data.liveGroups
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return nil }
        let b = MenuBuilder()
        let folders = store.data.live(in: id).map { store.url($0.path) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        b.add(String(localized: "Open all in tabs"), "square-plus", enabled: !folders.isEmpty) { [weak self] in
            self?.onOpenTabs?(folders)
        }
        b.separator()
        b.add(String(localized: "Rename group…"), "pencil") { [weak self] in self?.renameGroup(id, groups[i].name) }
        b.add(String(localized: "New group…"), "folder-plus") { [weak self] in self?.newGroup() }
        b.separator()
        b.add(String(localized: "Move up"), "arrow-up", enabled: i > 0) { store.nudgeGroup(id, by: -1) }
        b.add(String(localized: "Move down"), "arrow-down", enabled: i < groups.count - 1) { store.nudgeGroup(id, by: 1) }
        b.separator()
        b.add(String(localized: "Delete group"), "trash") { store.deleteGroup(id) }
        return b.done()
    }

    /// The menu of the "Pinned" header (and of its “…” button).
    func pinnedHeaderMenu() -> NSMenu {
        let b = MenuBuilder()
        b.add(String(localized: "New group…"), "folder-plus") { [weak self] in self?.newGroup() }
        b.separator()
        b.add(String(localized: "Colour the sidebar icons"), "palette", checked: AppSettings.sidebarColorIcons) { AppSettings.sidebarColorIcons.toggle() }
        b.add(String(localized: "Sync favorites with iCloud Drive"), "cloud", checked: AppSettings.syncFavorites) { AppSettings.syncFavorites.toggle() }
        return b.done()
    }

    /// The menu of the "Sessions" header.
    func sessionsHeaderMenu() -> NSMenu {
        let b = MenuBuilder()
        b.add(String(localized: "Save session…"), "save") { [weak self] in self?.onSaveSession?() }
        return b.done()
    }

    /// The menu of a saved search.
    func savedMenu(_ id: String) -> NSMenu? {
        guard let saved = SavedSearches.all.first(where: { $0.id == id }), let url = URL(string: saved.url) else { return nil }
        let b = MenuBuilder()
        b.add(String(localized: "Open"), "square-arrow-out-up-right") { [weak self] in self?.onSelect?(Item(kind: .saved, title: saved.name, icon: "bookmark", url: url)) }
        b.add(String(localized: "Open in new tab"), "square-plus") { [weak self] in self?.onOpenInNewTab?(url) }
        b.separator()
        b.add(String(localized: "Rename…"), "pencil") { [weak self] in
            guard let name = self?.askName(String(localized: "Rename search"), "", initial: saved.name, button: String(localized: "Rename")) else { return }
            SavedSearches.rename(id, to: name)
        }
        b.add(String(localized: "Remove from the sidebar"), "trash") { SavedSearches.remove(id) }
        return b.done()
    }

    /// The menu of a saved session.
    func sessionMenu(_ name: String) -> NSMenu {
        let b = MenuBuilder()
        b.add(String(localized: "Open"), "square-arrow-out-up-right") { [weak self] in self?.onSession?(name, .open) }
        b.add(String(localized: "Open in new window"), "app-window") { [weak self] in self?.onSession?(name, .openInNewWindow) }
        b.separator()
        b.add(String(localized: "Replace with this window"), "rotate-cw") { [weak self] in self?.onSession?(name, .update) }
        b.add(String(localized: "Delete session"), "trash") { [weak self] in self?.onSession?(name, .delete) }
        return b.done()
    }

    /// Development aid (RF_DEMO_SIDEBAR_MENU).
    func demoMenu(_ which: String) { list.demoMenu(which) }
    var selectedURL: URL? {
        didSet {
            if let u = selectedURL, u != oldValue { follow(u) }
            list.needsDisplay = true
            bottom.needsDisplay = true
            placeLens(animated: true)
        }
    }

    private let scroll = NSScrollView()
    /// The scrolled content: the lens, and over it the items.
    private let document = FlippedView()
    /// A row's lens: 32 high, so rounded 14 (glass.rs `LENS_MAX_RADIUS`).
    private let lens = LensView(cornerRadius: 14)
    private let list = SidebarListView()
    private let divider = Divider()
    private let bottom = SidebarListView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        document.addSubview(lens)
        document.addSubview(list)
        lens.isHidden = true
        scroll.documentView = document
        list.owner = self
        bottom.owner = self
        [scroll, divider, bottom].forEach(addSubview)
        bottom.items = [Item(kind: .settings, title: String(localized: "Settings"), icon: "settings", url: BrowserTab.settingsURL)]
        bottom.hasLens = false
        reload()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(self, selector: #selector(volumesChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshEjectIndicators), name: Self.ejectStateChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(volumesChanged), name: .rfPinsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(volumesChanged), name: .rfSessionsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged(_:)), name: .rfSettingsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(volumesChanged), name: .rfSavedSearchesChanged, object: nil)
        // saved searches count what they find: counted again when the index changes
        NotificationCenter.default.addObserver(forName: .rfIndexChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SavedSearches.refreshCounts() }
        }
        SavedSearches.refreshCounts()
        // the Trash's count: after anything recorded or trashed here, and when the app comes back (Finder may have trashed)
        for name in [Notification.Name.rfTrashChanged, .rfHistoryChanged, NSApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshTrash), name: name, object: nil)
        }
        refreshTrash()
    }

    /// What every disk's Trash holds, read off the main thread: the sidebar's Trash shows the total and its menu lists the disks.
    private(set) var trashes: [(folder: URL, disk: String, count: Int)] = []

    @objc private func refreshTrash() {
        Task.detached(priority: .utility) {
            let counts = TrashBin.counts()
            await MainActor.run { [weak self] in
                guard let self, counts.map({ "\($0.folder.path)#\($0.count)" }) != self.trashes.map({ "\($0.folder.path)#\($0.count)" }) else { return }
                self.trashes = counts
                self.reload()
            }
        }
    }

    /// The Trash's menu: open it, and the Trash of each other disk that has one.
    func trashMenu() -> NSMenu? {
        let b = MenuBuilder()
        let home = Item(kind: .trash, title: String(localized: "Trash"), icon: "trash", url: TrashBin.url)
        b.add(String(localized: "Open"), "square-arrow-out-up-right") { [weak self] in self?.onSelect?(home) }
        b.add(String(localized: "Open in new tab"), "square-plus") { [weak self] in self?.onOpenInNewTab?(TrashBin.url) }
        b.add(String(localized: "Open in new window"), "app-window") { [weak self] in self?.onOpenInNewWindow?(TrashBin.url) }
        let others = trashes.dropFirst()
        if !others.isEmpty { b.separator() }
        for t in others {
            let item = Item(kind: .place, title: String(localized: "Trash on “\(t.disk)”"), icon: "trash", url: t.folder)
            let count = t.count
            b.add(String(localized: "Trash on “\(t.disk)” (\(count))"), "trash") { [weak self] in self?.onSelect?(item) }
        }
        return b.done()
    }

    @objc private func settingsChanged(_ note: Notification) {
        if ["sidebarHidden", "sidebarTree", "tagList", "hiddenPlaces", "sidebarDriveSpace", "sidebarColorIcons", "indexEnabled", "compactSidebar", "sidebarTextPercent"].contains(AppSettings.changedKey(note)) { reload() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func volumesChanged() { reload() }

    /// A pinned folder's icon: the known folders have their own (on macOS icons), as in Finder.
    static func placeIcon(_ url: URL) -> String {
        let fm = FileManager.default
        let known: [(FileManager.SearchPathDirectory, String)] = [
            (.desktopDirectory, "place-desktop"), (.downloadsDirectory, "place-downloads"), (.documentDirectory, "place-documents"),
            (.picturesDirectory, "place-pictures"), (.musicDirectory, "place-music"), (.moviesDirectory, "place-movies"),
        ]
        let path = url.standardizedFileURL.path
        for (dir, icon) in known where fm.urls(for: dir, in: .userDomainMask).first?.standardizedFileURL.path == path { return icon }
        return path == fm.homeDirectoryForCurrentUser.standardizedFileURL.path ? "place-home" : "folder"
    }

    func reload() {
        let fm = FileManager.default
        var items: [Item] = [Item(kind: .home, title: String(localized: "Home"), icon: "house", url: BrowserTab.homeURL)]
        // under Home, the two folders a Mac user goes to that Finder's sidebar hides or buries
        if AppSettings.showsSection(.libraries) {
            if !AppSettings.hidesPlace(URL(fileURLWithPath: "/Applications")) {
                items.append(Item(kind: .place, title: fm.displayName(atPath: "/Applications"), icon: "app-window-mac", url: URL(fileURLWithPath: "/Applications")))
            }
            if let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first, !AppSettings.hidesPlace(lib) {
                items.append(Item(kind: .place, title: String(localized: "Library"), icon: "library", url: lib))
            }
        }
        if AppSettings.showsSection(.pinned) {
            items.append(Item(kind: .header, title: String(localized: "Pinned"), icon: "", url: nil, pinHeader: true))
            for block in FavoritesStore.shared.blocks {
                let groupID = block.group?.id ?? FavGroup.defaultID
                if let g = block.group {
                    let open = !FavoritesStore.shared.isCollapsed(g.id)
                    items.append(Item(kind: .group, title: g.name, icon: "", url: nil, expanded: open, groupID: g.id, count: block.urls.count))
                    if !open { continue }
                }
                for url in block.urls {
                    var item = Item(kind: .pinned, title: fm.displayName(atPath: url.path), icon: Self.placeIcon(url), url: url)
                    item.groupID = groupID
                    item.favColor = FavoritesStore.shared.color(of: url)
                    // a favorite from another Mac whose folder isn't here stays, dimmed
                    item.missing = !fm.fileExists(atPath: url.path)
                    items.append(item)
                }
            }
        }
        // folders visited most often (from the folder history)
        if AppSettings.showsSection(.frequent) {
            let skip = Set(FavoritesStore.shared.urls.map { $0.standardizedFileURL.path })
            let frequent = FolderHistory.frequent(limit: 5, skipping: skip)
            if !frequent.isEmpty {
                items.append(Item(kind: .header, title: String(localized: "Frequent"), icon: "", url: nil))
                for url in frequent { items.append(Item(kind: .frequent, title: fm.displayName(atPath: url.path), icon: Self.placeIcon(url), url: url)) }
            }
        }
        // what the file-name index answers: Recents, big files, duplicates; and the searches saved to stay live
        if AppSettings.showsSection(.search), AppSettings.indexEnabled || !SavedSearches.all.isEmpty {
            items.append(Item(kind: .header, title: String(localized: "Search"), icon: "", url: nil))
            if AppSettings.indexEnabled {
                items.append(Item(kind: .place, title: String(localized: "Recents"), icon: "clock", url: BrowserTab.recentsURL))
                items.append(Item(kind: .place, title: String(localized: "Large files"), icon: "weight", url: BrowserTab.largeURL))
                items.append(Item(kind: .place, title: String(localized: "Duplicates"), icon: "copy", url: BrowserTab.duplicatesURL))
            }
            for saved in SavedSearches.all {
                var item = Item(kind: .saved, title: saved.name, icon: "bookmark", url: URL(string: saved.url))
                item.savedID = saved.id
                item.badge = SavedSearches.counts[saved.id].map { $0.formatted() }
                items.append(item)
            }
        }
        // saved sessions (Settings › Sidebar sections): a click opens one
        if AppSettings.showsSection(.sessions), !NamedSessions.all.isEmpty {
            var header = Item(kind: .header, title: String(localized: "Sessions"), icon: "", url: nil)
            header.sessionHeader = true
            items.append(header)
            for s in NamedSessions.all { items.append(Item(kind: .session, title: s.name, icon: "layers", url: nil)) }
        }
        // iCloud Drive and the File Provider folders (Dropbox, Google Drive, OneDrive, Box…)
        if AppSettings.showsSection(.cloud) {
            let clouds = Self.cloudPlaces()
            if !clouds.isEmpty {
                items.append(Item(kind: .header, title: String(localized: "Cloud"), icon: "", url: nil))
                items += clouds.map { Item(kind: .cloud, title: $0.title, icon: "cloud", url: $0.url) }
            }
        }
        let keys: [URLResourceKey] = [.volumeLocalizedNameKey, .volumeIsLocalKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        // no .skipHiddenVolumes: macOS hides browsable volumes from that list, e.g. virtiofs
        // shared folders (issue 1023) - filter on volumeIsBrowsable ourselves instead
        let volumes = (fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.volumeIsBrowsableKey]))?.volumeIsBrowsable ?? false }
        if !volumes.isEmpty, AppSettings.showsSection(.drives) {
            items.append(Item(kind: .header, title: String(localized: "Drives"), icon: "", url: nil))
            for v in volumes where !AppSettings.hidesPlace(v) {
                let values = try? v.resourceValues(forKeys: Set(keys))
                let icon = values?.volumeIsLocal == false ? "server" : "hard-drive"
                var item = Item(kind: .drive, title: values?.volumeLocalizedName ?? v.lastPathComponent, icon: icon, url: v)
                // a usage bar under the name (red above 90 %); a server that does not answer gets none
                if values?.volumeIsLocal != false, let total = values?.volumeTotalCapacity, total > 0, let free = values?.volumeAvailableCapacity {
                    let used = max(total - free, 0)
                    item.used = Double(used) / Double(total)
                    item.space = "\(formatSize(bytes: UInt64(used))) / \(formatSize(bytes: UInt64(total)))"
                }
                item.ejectable = Self.isEjectable(v)
                items.append(item)
            }
        }
        // the folder tree (Settings › Appearance › Sidebar sections)
        if AppSettings.showsSection(.tree) {
            items.append(Item(kind: .header, title: String(localized: "Folders"), icon: "", url: nil))
            items += treeItems(fm.homeDirectoryForCurrentUser, depth: 0, icon: "house")
            items += treeItems(URL(fileURLWithPath: "/"), depth: 0, title: (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? "/", icon: "hard-drive")
        }
        // Tags (Settings › Appearance › Sidebar sections): a click lists what has the tag
        if AppSettings.showsSection(.tags), !TagStore.all.isEmpty {
            items.append(Item(kind: .header, title: String(localized: "Tags"), icon: "", url: nil))
            for t in TagStore.all {
                items.append(Item(kind: .tag, title: t.name, icon: "tag", url: TagStore.url(t.name), color: TagStore.color(t.color)))
            }
        }
        defer { needsLayout = true }
        items.append(Item(kind: .trash, title: String(localized: "Trash"), icon: "trash", url: fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"),
                          count: trashes.reduce(0) { $0 + $1.count }))
        list.items = items
        needsLayout = true
    }

    /// The cloud folders this Mac syncs: iCloud Drive, then each File Provider root under
    /// ~/Library/CloudStorage by its provider's name (the account added when one has several).
    static func cloudPlaces() -> [(title: String, url: URL)] {
        let fm = FileManager.default
        let lib = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        var out: [(String, URL)] = []
        let icloud = lib.appendingPathComponent("Mobile Documents/com~apple~CloudDocs")
        if fm.fileExists(atPath: icloud.path) { out.append(("iCloud Drive", icloud)) }
        let roots = ((try? fm.contentsOfDirectory(at: lib.appendingPathComponent("CloudStorage"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let names: [String: String] = ["GoogleDrive": "Google Drive", "OneDrive": "OneDrive", "Dropbox": "Dropbox", "Box": "Box", "pCloudDrive": "pCloud Drive"]
        let providers = roots.map { $0.lastPathComponent.split(separator: "-", maxSplits: 1).map(String.init) }
        for (url, parts) in zip(roots, providers) {
            let provider = names[parts[0]] ?? parts[0]
            let several = providers.filter { $0[0] == parts[0] }.count > 1
            let title = several && parts.count > 1 ? "\(provider) (\(parts[1]))" : provider
            out.append((title, url))
        }
        return out.filter { !AppSettings.hidesPlace($0.1) }
    }

    override func layout() {
        super.layout()
        // bottom block: divider (mx_2) then Settings in a px_2 py_1 wrapper
        let bottomH: CGFloat = 4 + 32 + 4
        bottom.frame = NSRect(x: 0, y: bounds.height - bottomH, width: bounds.width, height: bottomH)
        divider.frame = NSRect(x: 8, y: bottom.frame.minY - 1, width: bounds.width - 16, height: 1)
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width, height: divider.frame.minY)
        document.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: max(list.contentHeight, scroll.contentSize.height))
        list.frame = document.bounds
        placeLens(animated: false)
    }

    private func placeLens(animated: Bool) {
        lens.move(to: list.selectedRect ?? .zero, animated: animated && !inLiveResize)
    }

    func clicked(_ item: Item) { onSelect?(item) }

    /// File URLs compared in their standard form; other places (Settings) as they are.
    static func norm(_ u: URL) -> URL { u.isFileURL ? u.standardizedFileURL : u }
}

/// One column of sidebar items (`px_2`, `py_1`, `gap_0p5`).
@MainActor
final class SidebarListView: HoverView {
    weak var owner: SidebarView?
    /// The item a drag is over (drawn as a drop target).
    private var dropIndex: Int? { didSet { if dropIndex != oldValue { needsDisplay = true } } }
    var items: [SidebarView.Item] = [] { didSet { refreshEjectIndicators() } }
    private final class EjectIndicator: NSProgressIndicator {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private var ejectIndicators: [String: EjectIndicator] = [:]

    func refreshEjectIndicators() {
        needsDisplay = true
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let rows = rects()
        var active: Set<String> = []
        for (i, item) in items.enumerated() {
            guard item.ejectable, let url = item.url, SidebarView.isEjecting(url) else { continue }
            let path = url.standardizedFileURL.path
            active.insert(path)
            let spinner = ejectIndicators[path] ?? EjectIndicator(frame: .zero)
            spinner.frame = ejectRect(i, row: rows[i])
            if ejectIndicators[path] == nil {
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.isIndeterminate = true
                spinner.setAccessibilityLabel(String(localized: "Ejecting…"))
                addSubview(spinner)
                spinner.startAnimation(nil)
                ejectIndicators[path] = spinner
            }
        }
        for path in Set(ejectIndicators.keys).subtracting(active) {
            ejectIndicators.removeValue(forKey: path)?.removeFromSuperview()
        }
    }
    /// The list in the scroll view has a lens under its selected item; the bottom one draws
    /// the Fluent selection (fill and pill) itself.
    var hasLens = true

    /// The places' names, at Settings › Appearance › Sidebar text size.
    static var itemFont: NSFont {
        let pct = AppSettings.sidebarTextPercent
        return pct == 100 ? Metrics.textSm : NSFontManager.shared.convert(Metrics.textSm, toSize: (Metrics.textSm.pointSize * CGFloat(pct) / 100).rounded())
    }

    private func rects() -> [NSRect] {
        var y: CGFloat = 4
        return items.map { item in
            let compact = AppSettings.compactSidebar
            var h: CGFloat = item.kind == .header ? (compact ? 6 : 12) + 16 + 4 : (compact ? 24 : (item.kind == .group ? 28 : 32))
            // a drive's bar, and its numbers under it (Settings › Show drive space in numbers)
            if item.used != nil { h = AppSettings.sidebarDriveSpace ? 54 : 38 }
            let r = NSRect(x: 8, y: y, width: bounds.width - 16, height: h)
            y += h + 2
            return r
        }
    }

    var contentHeight: CGFloat { (rects().last?.maxY ?? 0) + 4 }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        registerForDraggedTypes([.fileURL] + ArchiveDrag.draggedTypes)
    }

    /// Where files dropped on item `i` go (a folder, a drive), or nil (Home, Settings).
    private func dropURL(_ i: Int) -> URL? {
        let item = items[i]
        if item.kind == .tag { return item.url }
        guard let url = item.url, url.isFileURL, item.kind != .header else { return nil }
        return url
    }

    private func dragOperation(_ info: NSDraggingInfo) -> NSDragOperation {
        let pt = convert(info.draggingLocation, from: nil)
        // near the top or the bottom edge, the list scrolls under the drag (Windows issue 301)
        if let clip = enclosingScrollView?.contentView {
            let v = visibleRect, edge: CGFloat = 28
            let dy: CGFloat = pt.y < v.minY + edge ? -12 : (pt.y > v.maxY - edge ? 12 : 0)
            if dy != 0 {
                let y = min(max(clip.bounds.origin.y + dy, 0), max(bounds.height - clip.bounds.height, 0))
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
                enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }
        let urls = FileListController.droppedURLs(info)
        fileDrag = !urls.isEmpty
        // on the "Pinned" header or a group's, folders get pinned there (files are ignored, as in Explorer)
        if let h = rects().firstIndex(where: { $0.contains(pt) }), items[h].pinHeader || items[h].kind == .group {
            dropIndex = Self.folders(urls).isEmpty ? nil : h
            return dropIndex == nil ? [] : .link
        }
        dropIndex = index(at: pt).flatMap { dropURL($0) != nil ? $0 : nil }
        // out of an archive: into folders and drives only
        if ArchiveDrag.carries(info) {
            if let i = dropIndex, items[i].kind == .trash || items[i].kind == .tag { dropIndex = nil }
            return dropIndex == nil ? [] : .copy
        }
        guard let i = dropIndex, let dest = dropURL(i), !urls.isEmpty else { return [] }
        if items[i].kind == .trash { return .delete }
        if items[i].kind == .tag { return .link }
        return FileListController.dropKind(info, urls, into: dest) == .copy ? .copy : .move
    }

    // (asked again while the pointer rests, so the edge keeps scrolling)
    override func wantsPeriodicDraggingUpdates() -> Bool { true }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { springed(dragOperation(sender)) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { springed(dragOperation(sender)) }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        spring.cancel()
        dropIndex = nil
        fileDrag = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        spring.cancel()
        dropIndex = nil
        fileDrag = false
    }

    /// Spring-loaded folders: a drag that rests on a folder or a drive of the sidebar opens it.
    private lazy var spring = SpringLoader<Int>(
        open: { [weak self] i in
            guard let self, self.items.indices.contains(i) else { return }
            self.owner?.clicked(self.items[i])
        },
        stillOver: { [weak self] i in
            guard let self, let window = self.window, self.items.indices.contains(i) else { return false }
            return window.convertToScreen(self.convert(self.rects()[i], to: nil)).contains(NSEvent.mouseLocation)
        })

    private func springed(_ op: NSDragOperation) -> NSDragOperation {
        if op != [], let i = dropIndex, dropURL(i) != nil, ![.trash, .tag, .header, .group].contains(items[i].kind) {
            spring.hover(i)
        } else {
            spring.hover(nil)
        }
        return op
    }

    /// While files are dragged over the sidebar, the "Pinned" header says it takes them.
    private var fileDrag = false { didSet { if fileDrag != oldValue { needsDisplay = true } } }

    private static func folders(_ urls: [URL]) -> [URL] {
        urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])).map { $0.isDirectory == true && $0.isPackage != true } ?? false }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        spring.cancel()
        defer {
            dropIndex = nil
            fileDrag = false
        }
        if ArchiveDrag.carries(sender) {
            guard let i = dropIndex, let dest = dropURL(i) else { return false }
            ArchiveDrag.drop(into: dest, window: window)
            return true
        }
        let urls = FileListController.droppedURLs(sender)
        if let i = dropIndex, items[i].pinHeader || items[i].kind == .group {
            for d in Self.folders(urls) where !MenuActions.isPinned(d) { FavoritesStore.shared.pin(d, group: items[i].groupID ?? FavGroup.defaultID) }
            return true
        }
        guard let i = dropIndex, let dest = dropURL(i) else { return false }
        if items[i].kind == .tag {
            // dropped on a tag: the files get it
            let name = items[i].title
            for u in urls {
                var tags = (try? u.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
                if !tags.contains(name) { tags.append(name) }
                try? (u as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
            }
            TagStore.edited()
            return true
        }
        if items[i].kind == .trash {
            // apps get the App Deleter's sheet, as with ⌘⌫; after the drag has ended
            if AppSettings.detectAppsOnDelete, !AppDeleter.apps(in: urls).isEmpty {
                DispatchQueue.main.async { AppDeleter.review(urls, over: self.window) { _ in } }
                return true
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let pairs = (try? FileOps.trash(urls)) ?? []
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { FileUndo.shared.record(.moves(pairs), title: String(localized: "Move to Trash")) }
                }
            }
            return true
        }
        Transfer(FileListController.dropKind(sender, urls, into: dest), urls, into: dest).start(window: window) { _ in }
        return true
    }

    /// The selected item's box, where the lens goes.
    var selectedRect: NSRect? {
        guard hasLens else { return nil }
        let selected = owner?.selectedURL.map(SidebarView.norm)
        return zip(items, rects()).first { $0.0.url.map(SidebarView.norm) == selected && $0.0.kind != .header }?.1
    }

    private func index(at p: NSPoint) -> Int? {
        rects().firstIndex { $0.contains(p) }.flatMap { items[$0].kind == .header ? nil : $0 }
    }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        let hot = hoverPoint.flatMap(index(at:))
        let selected = owner?.selectedURL.map(SidebarView.norm)
        for (i, (item, r)) in zip(items, rects()).enumerated() {
            if item.kind == .header {
                if item.pinHeader, fileDrag {
                    if dropIndex == i { Draw.roundedRect(r, radius: Metrics.radiusSmall, fill: p.selection) }
                    Draw.icon("pin", in: NSRect(x: r.minX + 8, y: r.minY + 12, width: 12, height: 16), size: 12, color: p.accent)
                    Draw.text(String(localized: "Drop here to pin"), in: NSRect(x: r.minX + 24, y: r.minY + 12, width: r.width - 32, height: 16),
                              font: Metrics.textXsSemibold, color: p.accent)
                    continue
                }
                // px_2, pt_3, pb_1, text_xs semibold, tertiary
                Draw.text(item.title, in: NSRect(x: r.minX + 8, y: r.minY + (AppSettings.compactSidebar ? 6 : 12), width: r.width - 16, height: 16), font: Metrics.textXsSemibold, color: p.textTertiary)
                // the header's menu button, while the pointer is on the header
                if headerHasMenu(i), hoverPoint.map({ r.contains($0) }) == true {
                    let hotButton = hoverPoint.map { headerButtonRect(i).contains($0) } ?? false
                    Draw.icon("ellipsis", in: headerButtonRect(i), size: 14, color: hotButton ? p.text : p.textTertiary)
                }
                continue
            }
            // the selected item stands on the lens: no fill, no pill
            let isSelected = item.url.map { SidebarView.norm($0) == selected } ?? false
            if dropIndex == i {
                // a drop target: the selection fill with an accent outline
                Draw.roundedRect(r, radius: Metrics.radiusSmall, fill: p.selection)
                p.accent.setStroke()
                let ring = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: Metrics.radiusSmall, yRadius: Metrics.radiusSmall)
                ring.lineWidth = 1
                ring.stroke()
            } else if isSelected && (!hasLens || !AppSettings.isGlass) {
                Draw.roundedRect(r, radius: Metrics.radiusSmall, fill: p.selection)
                Draw.selectionPill(in: r, accent: p.accent)
            } else if isSelected && !p.dark {
                Draw.roundedRect(r, radius: 14, fill: p.tabActive.withAlphaComponent(0.60))
            } else if !isSelected && hot == i {
                Draw.roundedRect(r, radius: Metrics.radiusSmall, fill: p.hover)
            }
            // a favorites group: a chevron and its name, as a header that folds
            if item.kind == .group {
                Draw.icon(item.expanded ? "chevron-down" : "chevron-right", in: NSRect(x: r.minX + 6, y: r.minY, width: 12, height: r.height), size: 12, color: p.textTertiary)
                Draw.text(item.title, in: NSRect(x: r.minX + 22, y: r.minY, width: max(r.width - 22 - 8 - (item.expanded ? 0 : 24), 0), height: r.height),
                          font: Metrics.textXsSemibold, color: p.textSecondary)
                if !item.expanded {
                    Draw.text("\(item.count)", in: NSRect(x: r.maxX - 32, y: r.minY, width: 24, height: r.height), font: Metrics.textXs, color: p.textTertiary, align: .right)
                }
                continue
            }
            // px_2, icon 16, gap_2, text_sm
            let iconColor = iconTint(item, p)
            if item.kind == .tag {
                let dot = NSRect(x: r.minX + 8 + 2, y: r.midY - 6, width: 12, height: 12)
                if let c = item.color {
                    c.setFill()
                    NSBezierPath(ovalIn: dot).fill()
                } else {
                    p.textSecondary.setStroke()
                    NSBezierPath(ovalIn: dot.insetBy(dx: 0.5, dy: 0.5)).stroke()
                }
            } else if item.kind == .tree {
                // indented by depth; a chevron before the folders that have folders inside
                let x = r.minX + 4 + CGFloat(item.depth) * 14
                if item.expandable {
                    Draw.icon(item.expanded ? "chevron-down" : "chevron-right", in: NSRect(x: x, y: r.minY, width: 12, height: r.height), size: 12, color: p.textTertiary)
                }
                Draw.icon(item.icon, in: NSRect(x: x + 14, y: r.minY, width: 16, height: r.height), size: 16, color: iconColor)
                Draw.text(item.title, in: NSRect(x: x + 14 + 16 + 8, y: r.minY, width: max(r.maxX - (x + 38) - 4, 0), height: r.height), font: Self.itemFont, color: p.text)
                continue
            } else {
                Draw.icon(item.icon, in: NSRect(x: r.minX + 8, y: r.minY, width: 16, height: r.height), size: 16, color: iconColor)
            }
            // (an ejectable drive's name and bar make room for its eject button)
            let ejectW: CGFloat = item.ejectable ? 22 : 0
            if item.ejectable, let url = item.url, !SidebarView.isEjecting(url) {
                let hotEject = hoverPoint.map { ejectRect(i).contains($0) } ?? false
                Draw.icon("eject", in: ejectRect(i), size: 14, color: hotEject ? p.text : p.textTertiary)
            }
            if let used = item.used {
                // the name, a 2 px bar 5 under it, the numbers 2 under that (workspace.rs sidebar drives)
                let x = r.minX + 8 + 16 + 8, w = r.width - 40 - ejectW
                Draw.text(item.title, in: NSRect(x: x, y: r.minY + 6, width: w, height: 20), font: Self.itemFont, color: p.text)
                let bar = NSRect(x: x, y: r.minY + 6 + 20 + 3, width: w, height: 2)
                Draw.roundedRect(bar, radius: 1, fill: p.pressed)
                Draw.roundedRect(NSRect(x: bar.minX, y: bar.minY, width: bar.width * CGFloat(min(max(used, 0), 1)), height: 2), radius: 1, fill: used > 0.9 ? p.danger : p.accent)
                if AppSettings.sidebarDriveSpace, let space = item.space {
                    Draw.text(space, in: NSRect(x: x, y: bar.maxY + 2, width: w, height: 16), font: Metrics.textXs, color: p.textTertiary)
                }
                continue
            }
            let badgeText = item.badge ?? (item.kind == .trash && item.count > 0 ? "\(item.count)" : nil)
            let badgeW: CGFloat = badgeText == nil ? 0 : 40
            Draw.text(item.title, in: NSRect(x: r.minX + 8 + 16 + 8, y: r.minY, width: r.width - 40 - ejectW - badgeW, height: r.height), font: Self.itemFont,
                      color: item.missing ? p.textTertiary : p.text)
            // a saved search's count, or the Trash's items on every disk
            if let badge = badgeText {
                Draw.text(badge, in: NSRect(x: r.maxX - 8 - badgeW, y: r.minY, width: badgeW, height: r.height), font: Metrics.textXs, color: p.textTertiary, align: .right)
            }
        }
        // where a dragged favorite or group would land
        if let drop {
            if let box = drop.box {
                Draw.roundedRect(box, radius: Metrics.radiusSmall, fill: p.selection)
                p.accent.setStroke()
                let ring = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: Metrics.radiusSmall, yRadius: Metrics.radiusSmall)
                ring.lineWidth = 1
                ring.stroke()
            }
            if let line = drop.line {
                p.accent.setFill()
                NSBezierPath(roundedRect: line, xRadius: 1, yRadius: 1).fill()
            }
        }
    }

    /// An icon's colour: a favorite's own, else (Settings › Colour the sidebar icons) one by kind,
    /// else the usual accent or grey; dimmed when the folder isn't on this Mac.
    private func iconTint(_ item: SidebarView.Item, _ p: Palette) -> NSColor {
        let usual: NSColor = [.home, .place, .pinned, .cloud].contains(item.kind) ? p.accent : p.textSecondary
        var c = usual
        if let own = item.favColor {
            c = own.color
        } else if AppSettings.sidebarColorIcons {
            c = Self.kindTint(item) ?? (item.kind == .tree ? p.accent : usual)
        } else if item.kind == .tree {
            c = p.accent
        }
        return item.missing ? c.withAlphaComponent(0.4) : c
    }

    /// The colours of the sidebar's icons by kind, near the ones Finder gives its places.
    private static func kindTint(_ item: SidebarView.Item) -> NSColor? {
        switch item.icon {
        case "house", "place-home": return .systemBlue
        case "place-desktop": return .systemTeal
        case "place-downloads": return .systemGreen
        case "place-documents": return .systemOrange
        case "place-pictures": return .systemPink
        case "place-music": return .systemRed
        case "place-movies": return .systemPurple
        case "app-window-mac": return .systemBlue
        case "library": return .systemBrown
        case "cloud": return .systemCyan
        case "hard-drive": return .systemGray
        case "server": return .systemTeal
        case "layers": return .systemIndigo
        case "trash", "settings": return .systemGray
        case "folder": return item.kind == .pinned || item.kind == .tree ? .systemBlue : nil
        default: return nil
        }
    }

    /// The headers with a menu button: "Pinned" and "Sessions".
    private func headerHasMenu(_ i: Int) -> Bool { items[i].pinHeader || items[i].sessionHeader }

    private func headerButtonRect(_ i: Int) -> NSRect {
        let r = rects()[i]
        // level with the header's title, which sits higher in a compact sidebar
        return NSRect(x: r.maxX - 8 - 20, y: r.minY + (AppSettings.compactSidebar ? 4 : 10), width: 20, height: 20)
    }

    /// The row under `p` of any kind, headers included.
    private func row(at p: NSPoint) -> Int? { rects().firstIndex { $0.contains(p) } }

    /// Where an ejectable drive's eject button is: at the end of its row, centred on the name.
    private func ejectRect(_ i: Int, row: NSRect? = nil) -> NSRect {
        let r = row ?? rects()[i]
        let midY = items[i].used != nil ? r.minY + 6 + 10 : r.midY
        return NSRect(x: r.maxX - 8 - 16, y: midY - 8, width: 16, height: 16)
    }

    /// A middle click on a place opens it in a new tab (issue 325).
    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2, let i = index(at: convert(event.locationInWindow, from: nil)), let url = items[i].url else { return }
        owner?.onOpenInNewTab?(url)
    }

    // MARK: favorites and groups reordered by dragging (workspace.rs `move_pin`)

    /// Where the pointer went down on a favorite or a group's header, whether it has moved
    /// since, and, once it has, where letting go would put it: a line or a box to draw, and
    /// what to do there.
    private var press: (index: Int, at: NSPoint)?
    private var dragging = false
    private var drop: (line: NSRect?, box: NSRect?, apply: () -> Void)? { didSet { needsDisplay = true } }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        press = index(at: p).flatMap { [.pinned, .group].contains(items[$0].kind) ? ($0, p) : nil }
        dragging = false
        drop = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard dragging || hypot(p.x - press.at.x, p.y - press.at.y) > 4 else { return }
        dragging = true
        autoscroll(with: event)
        drop = items[press.index].kind == .group ? groupDropSpot(press.index, p) : favoriteDropSpot(press.index, p)
    }

    /// How far `y` is from a row (0 inside it).
    private func gap(_ r: NSRect, _ y: CGFloat) -> CGFloat { r.contains(NSPoint(x: r.midX, y: y)) ? 0 : min(abs(y - r.minY), abs(y - r.maxY)) }

    private func line(_ r: NSRect, at y: CGFloat) -> NSRect { NSRect(x: r.minX + 4, y: y - 1, width: r.width - 8, height: 2) }

    /// Letting go of favorite `i` at `p`: before or after the favorite nearest, or at the start
    /// of the group whose header is nearest (the end, when it is folded).
    private func favoriteDropSpot(_ i: Int, _ p: NSPoint) -> (line: NSRect?, box: NSRect?, apply: () -> Void)? {
        guard let url = items[i].url else { return nil }
        let r = rects()
        let rows = items.indices.filter { items[$0].kind == .pinned || items[$0].kind == .group || items[$0].pinHeader }
        guard let t = rows.min(by: { gap(r[$0], p.y) < gap(r[$1], p.y) }), t != i else { return nil }
        let store = FavoritesStore.shared
        if items[t].kind == .pinned, let at = items[t].url, let group = items[t].groupID {
            if p.y < r[t].midY {
                return (line(r[t], at: r[t].minY - 1), nil, { store.move(url, to: group, before: at) })
            }
            // after it: before the next one of its group (not the one being moved), or last
            let next = items.indices.dropFirst(t + 1).first { $0 != i && items[$0].kind == .pinned && items[$0].groupID == group }.flatMap { items[$0].url }
            return (line(r[t], at: r[t].maxY + 1), nil, { store.move(url, to: group, before: next) })
        }
        let group = items[t].groupID ?? FavGroup.defaultID
        let first = items.indices.first { items[$0].kind == .pinned && items[$0].groupID == group && $0 != i }.flatMap { items[$0].url }
        return (nil, r[t], { store.move(url, to: group, before: first) })
    }

    /// Letting go of group `i` at `p`: before the first group whose header is below the pointer, or last.
    private func groupDropSpot(_ i: Int, _ p: NSPoint) -> (line: NSRect?, box: NSRect?, apply: () -> Void)? {
        let r = rects()
        let heads = items.indices.filter { items[$0].kind == .group && $0 != i }
        guard let last = heads.last, let id = items[i].groupID else { return nil }
        let store = FavoritesStore.shared
        if let before = heads.first(where: { r[$0].midY > p.y }) {
            // (the target is named now: the list may be reloaded by the time the pointer is let go)
            let beforeID = items[before].groupID
            return (line(r[before], at: r[before].minY - 1), nil, { store.moveGroup(id, before: beforeID) })
        }
        // after the last group and its favorites
        var end = last
        while end + 1 < items.count, items[end + 1].kind == .pinned { end += 1 }
        return (line(r[end], at: r[end].maxY + 1), nil, { store.moveGroup(id, before: nil) })
    }

    override func mouseUp(with event: NSEvent) {
        defer { press = nil; dragging = false; drop = nil }
        if dragging {
            drop?.apply()
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        // a header's “…” button opens its menu
        if let h = row(at: p), items[h].kind == .header, headerHasMenu(h), headerButtonRect(h).insetBy(dx: -4, dy: -4).contains(p), let owner {
            let menu = items[h].pinHeader ? owner.pinnedHeaderMenu() : owner.sessionsHeaderMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: headerButtonRect(h).minX, y: headerButtonRect(h).maxY + 2), in: self)
            return
        }
        guard let i = index(at: p) else { return }
        if items[i].ejectable, let url = items[i].url, ejectRect(i).insetBy(dx: -4, dy: -4).contains(p) {
            owner?.onEject?(url)
            return
        }
        // a group's header folds and opens it
        if items[i].kind == .group, let id = items[i].groupID {
            FavoritesStore.shared.toggleCollapsed(id)
            return
        }
        if items[i].kind == .session {
            owner?.onSession?(items[i].title, .open)
            return
        }
        // the tree's chevron opens and closes; the rest of the row goes there
        if items[i].kind == .tree, items[i].expandable, chevronRect(i).insetBy(dx: -4, dy: -6).contains(p) {
            owner?.toggle(items[i])
            return
        }
        owner?.clicked(items[i])
    }

    private func chevronRect(_ i: Int) -> NSRect {
        let r = rects()[i]
        return NSRect(x: r.minX + 4 + CGFloat(items[i].depth) * 14, y: r.midY - 6, width: 12, height: 12)
    }

    /// A place that is a folder (pinned, a drive, Applications, Library) gets the Windows app's
    /// sidebar menu (workspace.rs): open here / in a new tab / in a new window, pin or unpin,
    /// copy the path, Terminal; a drive that can be ejected also offers Eject. A favorite adds
    /// its colour, group and place; the headers and the groups have menus of their own. Home
    /// and Settings have none, as on Windows; the Trash's lists its disks.
    override func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        return row(at: p).flatMap(menu(forRow:))
    }

    /// The menu of row `i`: a header, a group, a session or a place.
    private func menu(forRow i: Int) -> NSMenu? {
        guard let owner else { return nil }
        let item = items[i]
        if item.pinHeader { return owner.pinnedHeaderMenu() }
        if item.sessionHeader { return owner.sessionsHeaderMenu() }
        if item.kind == .group, let id = item.groupID { return owner.groupMenu(id) }
        if item.kind == .session { return owner.sessionMenu(item.title) }
        if item.kind == .trash { return owner.trashMenu() }
        if item.kind == .saved, let id = item.savedID { return owner.savedMenu(id) }
        guard item.kind != .header, let url = item.url, url.isFileURL else { return nil }
        let b = owner.folderMenu(url, pinnable: item.kind != .drive) { owner.clicked(item) }
        if item.kind == .pinned { owner.addFavoriteItems(b, url) }
        // a cloud folder, a drive, Applications or Library can be hidden on its own (issue 141)
        if [.cloud, .drive, .place].contains(item.kind) {
            b.separator()
            b.add(String(localized: "Hide this place"), "eye-off") { AppSettings.hiddenPlaces.append(url.standardizedFileURL.path) }
        }
        if item.kind == .drive {
            if item.ejectable {
                b.separator()
                let busy = SidebarView.isEjecting(url)
                b.add(busy ? String(localized: "Ejecting…") : String(localized: "Eject"), "eject", enabled: !busy) { owner.onEject?(url) }
            }
        }
        return b.done()
    }

    /// Development aid (RF_DEMO_SIDEBAR_MENU): opens the menu of the first row of that kind.
    func demoMenu(_ which: String) {
        let i: Int?
        switch which {
        case "favorite": i = items.firstIndex { $0.kind == .pinned && $0.favColor != nil } ?? items.firstIndex { $0.kind == .pinned }
        case "group": i = items.firstIndex { $0.kind == .group }
        case "header": i = items.firstIndex { $0.pinHeader }
        default: i = items.firstIndex { $0.kind == .session }
        }
        guard let i, let menu = menu(forRow: i) else { return }
        let r = rects()[i]
        menu.popUp(positioning: nil, at: NSPoint(x: r.minX + 60, y: r.midY), in: self)
    }
}

/// What a saved session's menu in the sidebar asks for.
enum SessionAction { case open, openInNewWindow, update, delete }

/// The 6 px handle on the sidebar's right edge.
@MainActor
/// The gap between the two panes of a dual pane: dragged, it moves the split (workspace.rs,
/// Windows issue 284); a double click puts it back in the middle.
final class PaneDivider: FlippedView {
    /// The pointer's x (y, with the panes one above the other) in the superview's coordinates while
    /// dragging; nil: back to the middle.
    var onDrag: ((CGFloat?) -> Void)?
    /// The panes lie one above the other: the gap is a horizontal strip and moves up and down.
    var vertical = false { didSet { if vertical != oldValue { window?.invalidateCursorRects(for: self) } } }

    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: vertical ? .resizeUpDown : .resizeLeftRight) }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDrag?(nil) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let sv = superview else { return }
        let p = sv.convert(event.locationInWindow, from: nil)
        onDrag?(vertical ? p.y : p.x)
    }
}

final class SidebarResizeHandle: FlippedView {
    var onDrag: ((CGFloat) -> Void)?
    private var start: (x: CGFloat, width: CGFloat)?
    var currentWidth: () -> CGFloat = { Metrics.sidebarWidth }

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    override func mouseDown(with event: NSEvent) { start = (event.locationInWindow.x, currentWidth()) }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        onDrag?(min(max(start.width + event.locationInWindow.x - start.x, Metrics.sidebarMin), Metrics.sidebarMax))
    }

    override func mouseUp(with event: NSEvent) { start = nil }
}

/// Dual pane: the pane's own folder above it (Windows' dual_pane_paths, discussion 732). The
/// address bar shows only the active pane's; this says where the other one is. A click on it
/// makes that pane the active one.
@MainActor
final class PanePathStrip: FlippedView {
    var text = "" { didSet { if text != oldValue { needsDisplay = true; toolTip = text } } }
    var active = false { didSet { if active != oldValue { needsDisplay = true } } }
    var onClick: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingHead
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Metrics.textXs, .foregroundColor: active ? p.text : p.textSecondary, .paragraphStyle: style,
        ]
        let h = (text as NSString).size(withAttributes: attrs).height
        (text as NSString).draw(in: NSRect(x: 12, y: (bounds.height - h) / 2, width: bounds.width - 24, height: h), withAttributes: attrs)
    }
}
