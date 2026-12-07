import AppKit

/// One tab: its folder, its own back/forward history, and what to restore when it comes back.
@MainActor
final class BrowserTab {
    var url: URL {
        didSet { if url != oldValue { stopDiskScan() } }
    }

    func stopDiskScan() {
        disk?.cancel()
        disk = nil
    }

    func stopDiskScansInBothPanes() {
        stopDiskScan()
        right?.stopDiskScan()
    }
    var back: [URL] = []
    var forward: [URL] = []
    var folder: Folder?
    var error: (text: String, needsAccess: Bool)?
    /// Set while the tab shows a folder inside an archive.
    var archive: ArchiveView?
    var selection: [String] = []
    var scrollY: CGFloat?
    var loadID = 0
    /// A listing that stopped half way because its tab was not on screen (a password was to be
    /// asked for): listed again when the tab is shown.
    var needsListing = false
    /// A search's walk and what it has found so far.
    var search: SearchRunning?
    /// What the running search was asked, for checking what it finds.
    var searchPlan: SearchPlan?
    /// The disk usage walk of a disk usage tab.
    var disk: DiskScan?
    /// Dual pane (workspace.rs `Tab.right`): the right pane's own place and history.
    var right: BrowserTab?
    var searchHits: [String] = []
    var searchDone = false
    /// Sync Browsing, on a dual pane's left tab: the folders the two panes last showed in step, and
    /// whether the other pane could not follow the last move (`SyncBrowsing`).
    var syncAnchor: (left: URL, right: URL)?
    var syncLost = false
    /// The walk has finished, and how many batches of its hits are still being checked.
    var searchWalkDone = false
    var searchChecking = 0
    /// The search stopped at the most hits it keeps.
    var searchTruncated = false
    /// What the tab shows comes from the file-name index: it is made again when the index changes.
    var liveIndex = false
    /// The tab fell back to the folder walk because the index was not ready: it is made again once it is.
    var waitsForIndex = false

    /// Whether a change of the index makes a tab ask again: what it shows comes from the index, or it waits for the index.
    /// A search of a folder the index cannot serve (an external disk, ~/Library) never waits: it would restart for good.
    static func reloadsOnIndexChange(live: Bool, waits: Bool, indexReady: Bool) -> Bool { live || (waits && indexReady) }

    /// Whether a search with the index engine, run by the walk instead, is waiting for the index to become ready.
    static func waitsForIndex(engineIsIndex: Bool, served: Bool, indexReady: Bool) -> Bool { engineIsIndex && !served && !indexReady }

    init(url: URL) { self.url = url.standardizedFileURL }

    /// The Settings page is a place a tab goes to, like a folder (Location::Settings on Windows).
    static let settingsURL = URL(string: "rustyfiles:settings")!
    /// The Home page (Location::Home on Windows): quick access, drives, recent items.
    static let homeURL = URL(string: "rustyfiles:home")!
    /// Files changed in the last 7 days across the indexed folders (the index's Recents).
    static let recentsURL = URL(string: "rustyfiles:recents")!
    /// The biggest files of the indexed folders.
    static let largeURL = URL(string: "rustyfiles:large")!
    /// Files of the same content (a page of its own).
    static let duplicatesURL = URL(string: "rustyfiles:duplicates")!
    var isRecents: Bool { url == Self.recentsURL }
    var isLarge: Bool { url == Self.largeURL }
    var isDuplicates: Bool { url == Self.duplicatesURL }
    var isSettings: Bool { url == Self.settingsURL }
    var isHome: Bool { url == Self.homeURL }
    /// A page of the app's own rather than a folder.
    var isPage: Bool { isSettings || isHome || diskRoot != nil || isDuplicates }
    /// A tag's results (rustyfiles:tag/<name>): the files that have it, from anywhere.
    var tagName: String? { TagStore.name(of: url) }
    /// A Finder smart folder shown here (rustyfiles:smart/<file>).
    var smartFolder: URL? { SmartFolder.file(of: url) }

    /// A search (rustyfiles:search?root=…&q=…, Location::Search on Windows): names matching
    /// `query` in `root` and every folder under it.
    static func searchURL(root: URL, query: String, options: SearchOptions = SearchOptions()) -> URL {
        var c = URLComponents()
        c.scheme = "rustyfiles"
        c.path = "search"
        c.queryItems = [URLQueryItem(name: "root", value: root.path), URLQueryItem(name: "q", value: query)] + options.queryItems
        return c.url!
    }

    /// Disk usage of a folder (rustyfiles:diskusage?root=…, Location::DiskUsage).
    static func diskUsageURL(_ root: URL) -> URL {
        var c = URLComponents()
        c.scheme = "rustyfiles"
        c.path = "diskusage"
        c.queryItems = [URLQueryItem(name: "root", value: root.path)]
        return c.url!
    }

    var diskRoot: URL? {
        guard url.scheme == "rustyfiles", let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.path == "diskusage",
            let root = c.queryItems?.first(where: { $0.name == "root" })?.value
        else { return nil }
        return URL(fileURLWithPath: root)
    }

    var searchSpec: (root: URL, query: String, options: SearchOptions)? {
        guard url.scheme == "rustyfiles", let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.path == "search",
            let root = c.queryItems?.first(where: { $0.name == "root" })?.value, let q = c.queryItems?.first(where: { $0.name == "q" })?.value
        else { return nil }
        return (URL(fileURLWithPath: root), q, SearchOptions(items: c.queryItems ?? []))
    }

    /// What names a search: its text, or the criteria when it has none.
    static func searchLabel(_ s: (root: URL, query: String, options: SearchOptions)) -> String {
        s.query.isEmpty ? s.options.summary : s.query
    }

    var info: TabInfo {
        if isSettings { return TabInfo(title: String(localized: "Settings"), icon: "settings") }
        if isHome { return TabInfo(title: String(localized: "Home"), icon: "house") }
        if let tag = tagName { return TabInfo(title: tag, icon: "tag") }
        if isRecents { return TabInfo(title: String(localized: "Recents"), icon: "clock") }
        if isLarge { return TabInfo(title: String(localized: "Large files"), icon: "weight") }
        if isDuplicates { return TabInfo(title: String(localized: "Duplicates"), icon: "copy") }
        if let s = smartFolder { return TabInfo(title: s.deletingPathExtension().lastPathComponent, icon: "folder-search") }
        if let s = searchSpec { return TabInfo(title: "“\(Self.searchLabel(s))”", icon: "search") }
        if let r = diskRoot { return TabInfo(title: String(localized: "Disk usage — \(FileManager.default.displayName(atPath: r.path))"), icon: "chart-pie") }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.standardizedFileURL
        if url == home { return TabInfo(title: fm.displayName(atPath: url.path), icon: "house") }
        if url.lastPathComponent == ".Trash" { return TabInfo(title: String(localized: "Trash"), icon: "trash") }
        let isVolume = (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) ?? false
        if isVolume || url.path == "/" {
            let name = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? url.lastPathComponent
            return TabInfo(title: name, icon: "hard-drive")
        }
        return TabInfo(title: fm.displayName(atPath: url.path), icon: "folder")
    }
}

/// Everything in the window, on the glass: the palette's `window_bg` wash, then the bars,
/// the sidebar and the card.
@MainActor
final class RootView: FlippedView {
    var onLayout: (() -> Void)?
    /// Where the title bar and the sidebar are: a theme can colour them (Settings › Themes).
    var titleBand = NSRect.zero
    var sidebarBand = NSRect.zero

    /// Settings › Appearance › Interface scale: everything in the window drawn this much
    /// bigger (or smaller), as a higher display resolution would otherwise shrink it. The
    /// views lay out in the smaller (or larger) bounds and AppKit scales the drawing, so text
    /// and icons stay sharp.
    var scale: CGFloat = 1 {
        didSet {
            guard scale != oldValue else { return }
            setFrameSize(frame.size)
            needsLayout = true
            needsDisplay = true
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let b = NSSize(width: newSize.width / scale, height: newSize.height / scale)
        if bounds.size != b { setBoundsSize(b) }
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        p.windowBg.setFill()
        dirtyRect.fill()
        for (colour, band) in [(p.titlebarBg, titleBand), (p.sidebarBg, sidebarBand)] {
            guard let colour else { continue }
            colour.setFill()
            band.intersection(dirtyRect).fill(using: .sourceOver)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        func redraw(_ v: NSView) {
            v.needsDisplay = true
            v.subviews.forEach(redraw)
        }
        redraw(self)
    }
}

/// A browser window laid out as rustyfiles on Windows: title bar with tabs, navigation row,
/// sidebar, and the content card.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private let root = RootView()
    private var frameView: FlippedView?
    private var backdrop: NSView?
    private let titleBar = TitleBarView()
    let navBar = NavBarView()
    private let sidebar = SidebarView()
    private let handle = SidebarResizeHandle()
    private let paneDivider = PaneDivider()
    private let syncBadge = SyncBadge()
    private let bookmarksBar = BookmarksBar()
    /// A star or coffee question at the bottom, now and then (Support).
    private let supportStrip = SupportStrip()
    private let leftPath = PanePathStrip(), rightPath = PanePathStrip()
    private var lastPaneArea: NSRect = .zero
    /// The first pane's share of this window's dual pane (0.5: half each). It starts from the kept one
    /// for the arrangement, is taken again when the arrangement changes, and a dragged gap changes it
    /// and the kept one; set from elsewhere (a restored window) it leaves the setting alone.
    var paneShare: CGFloat = AppSettings.paneShare(AppSettings.paneArrangement) {
        didSet { if paneShare != oldValue { root.needsLayout = true } }
    }
    /// Watches for the mouse's side buttons (Back and Forward) anywhere in this window.
    private var mouseMonitor: Any?
    /// The left (or only) pane, and the right one of a dual pane.
    let leftList = FileListController()
    let rightList = FileListController()
    private var tabs: [BrowserTab] = []
    private var active = 0
    /// Dual pane: the right pane has the keyboard (and the address bar, Back, Up…).
    private var rightActive = false
    private var dual: Bool { tabs.indices.contains(active) && tabs[active].right != nil }
    var isDualPane: Bool { dual }
    /// The pane that has the keyboard: what the address bar, the menus and the keys act on.
    var list: FileListController { dual && rightActive ? rightList : leftList }
    var tab: BrowserTab { dual && rightActive ? tabs[active].right! : tabs[active] }

    /// The list showing `t`, when it is shown (a pane of the active tab).
    private func listFor(_ t: BrowserTab) -> FileListController? {
        guard tabs.indices.contains(active) else { return nil }
        if t === tabs[active] { return leftList }
        if let r = tabs[active].right, t === r { return rightList }
        return nil
    }

    /// The panes of the active tab with their lists.
    private var panes: [(BrowserTab, FileListController)] {
        guard tabs.indices.contains(active) else { return [] }
        return [(tabs[active], leftList)] + (tabs[active].right.map { [($0, rightList)] } ?? [])
    }
    private var watcher: DirectoryWatcher?
    /// The index's results under the search field as it is typed in.
    let dropdown = SearchDropdown()
    /// The folders offered under the address bar while a location is typed.
    let pathDropdown = SearchDropdown()
    private var pathVisited: [URL]?
    private var pathSequence = 0

    private var sidebarWidth: CGFloat = {
        let w = UserDefaults.standard.double(forKey: "sidebarWidth")
        return w > 0 ? w : Metrics.sidebarWidth
    }()
    private var sidebarShown = !UserDefaults.standard.bool(forKey: "sidebarHidden")

    var onClose: ((BrowserWindowController) -> Void)?

    var current: URL { tab.url }

    init(url: URL, selecting name: String? = nil) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.tabbingMode = .disallowed
        // An empty compact toolbar makes the title bar 40 px tall with the window buttons
        // centred in it, where the Windows app has its title bar. (Moving AppKit's title bar
        // views by hand instead stops the window from redrawing.)
        window.toolbar = NSToolbar(identifier: "rustyfiles.titlebar")
        window.toolbarStyle = .unifiedCompact
        window.minSize = NSSize(width: 720, height: 420)
        super.init(window: window)

        let frame = FlippedView()
        frameView = frame
        root.frame = frame.bounds
        root.autoresizingMask = [.width, .height]
        frame.addSubview(root)
        window.contentView = frame
        applyMaterial()
        applyScale()
        [sidebar, handle, leftList.card, rightList.card, leftPath, rightPath, paneDivider, syncBadge, navBar, bookmarksBar, supportStrip, titleBar].forEach(root.addSubview)
        bookmarksBar.onOpen = { [weak self] url, newTab in
            if newTab { self?.openTab(url) } else { self?.navigate(to: url) }
        }
        bookmarksBar.current = { [weak self] in self.map { $0.tab.isPage ? nil : $0.tab.url } ?? nil }
        leftPath.onClick = { [weak self] in self?.focusPane(right: false) }
        rightPath.onClick = { [weak self] in self?.focusPane(right: true) }
        paneDivider.onDrag = { [weak self] pointer in
            guard let self else { return }
            let arrangement = AppSettings.paneArrangement
            if let pointer, self.lastPaneArea.width > 0 {
                self.paneShare = PaneGeometry.share(at: pointer, in: self.lastPaneArea, arrangement)
            } else {
                self.paneShare = 0.5
            }
            AppSettings.setPaneShare(self.paneShare, arrangement)
        }
        rightList.card.isHidden = true
        syncBadge.isHidden = true
        root.onLayout = { [weak self] in self?.layoutRoot() }

        window.center()
        // the size and place of the last window closed (issue 966): a window still closing may
        // hold the autosave name, and then the new one would keep the default size
        if !window.setFrameAutosaveName("rustyfiles.window") { window.setFrameUsingName("rustyfiles.window") }
        window.delegate = self
        wire()
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged(_:)), name: .rfSettingsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(indexChanged), name: .rfIndexChanged, object: nil)
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp]) { [weak self] event in
            let taken = MainActor.assumeIsolated { self?.takesSideButton(event) ?? false }
            return taken ? nil : event
        }

        tabs = [BrowserTab(url: url)]
        tab.selection = name.map { [$0] } ?? []
        load(tab)
        refreshTabs()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        list.focus()
    }

    // MARK: layout

    private func layoutRoot() {
        let b = root.bounds
        titleBar.frame = NSRect(x: 0, y: 0, width: b.width, height: Metrics.titleBarHeight)
        navBar.frame = NSRect(x: 0, y: Metrics.titleBarHeight, width: b.width, height: Metrics.navRowHeight)
        // Settings › Appearance › Bookmarks bar: under the address bar, across the window
        let bar = AppSettings.bookmarksBar ? BookmarksBar.height : 0
        bookmarksBar.isHidden = bar == 0
        bookmarksBar.frame = NSRect(x: 0, y: Metrics.titleBarHeight + Metrics.navRowHeight, width: b.width, height: bar)
        let top = Metrics.titleBarHeight + Metrics.navRowHeight + bar
        let sw = sidebarShown ? sidebarWidth : 0
        sidebar.isHidden = !sidebarShown
        handle.isHidden = !sidebarShown
        sidebar.frame = NSRect(x: 0, y: top, width: sw, height: b.height - top)
        let bands = (NSRect(x: 0, y: 0, width: b.width, height: Metrics.titleBarHeight), sidebarShown ? sidebar.frame : .zero)
        if root.titleBand != bands.0 || root.sidebarBand != bands.1 {
            (root.titleBand, root.sidebarBand) = bands
            root.needsDisplay = true
        }
        handle.frame = NSRect(x: sw - 3, y: top, width: 6, height: b.height - top)
        // no sidebar: the card keeps the 8 px margin on the left too
        let left = sidebarShown ? sw : 8
        // the star / coffee strip, when one is due, across the bottom under the cards
        supportStrip.kind = Support.strip
        let strip: CGFloat = supportStrip.kind == nil ? 0 : SupportStrip.height
        supportStrip.isHidden = strip == 0
        supportStrip.frame = NSRect(x: sw, y: b.height - strip, width: b.width - sw, height: strip)
        let area = NSRect(x: left, y: top, width: b.width - left - Metrics.cardRightMargin, height: b.height - top - Metrics.bottomSpacer - strip)
        rightList.card.isHidden = !dual
        paneDivider.isHidden = !dual
        syncBadge.isHidden = !(dual && AppSettings.syncBrowsing)
        let paths = dual && AppSettings.dualPanePaths
        leftPath.isHidden = !paths
        rightPath.isHidden = !paths
        if dual {
            // two cards side by side (or one above the other), 6 apart (workspace.rs dual pane);
            // the gap moves the split. With the pane paths on, each card gives its top 22 px to its path.
            let arrangement = AppSettings.paneArrangement
            let g = PaneGeometry.split(area, arrangement, share: paneShare)
            let strip: CGFloat = paths ? 22 : 0
            for (card, path, r) in [(leftList.card, leftPath, g.first), (rightList.card, rightPath, g.second)] {
                path.frame = NSRect(x: r.minX, y: r.minY, width: r.width, height: strip)
                card.frame = NSRect(x: r.minX, y: r.minY + strip, width: r.width, height: r.height - strip)
            }
            if paths, let r = tabs[active].right {
                leftPath.text = Self.paneTitle(tabs[active])
                rightPath.text = Self.paneTitle(r)
                leftPath.active = !rightActive
                rightPath.active = rightActive
            }
            paneDivider.vertical = arrangement == .stacked
            paneDivider.frame = g.divider
            let s = SyncBadge.size
            syncBadge.frame = NSRect(x: g.divider.midX - s / 2, y: g.divider.midY - s / 2, width: s, height: s)
            lastPaneArea = area
        } else {
            leftList.card.frame = area
        }
        leftList.card.isActivePane = dual && !rightActive
        rightList.card.isActivePane = dual && rightActive
    }

    /// The interface scale; a bigger one takes the taller title bar, so the window buttons
    /// stay level with the grown tabs.
    private func applyScale() {
        let s = AppSettings.interfaceScale
        window?.toolbarStyle = s >= 1.2 ? .unified : .unifiedCompact
        root.scale = s
        titleBar.needsLayout = true
    }

    func windowDidBecomeKey(_ notification: Notification) { list.updateCommands() }

    /// Edit › Undo and Redo, ⌘Z and ⇧⌘Z, work on file operations (text being edited keeps its own).
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { FileUndo.shared.manager }

    func windowWillClose(_ notification: Notification) {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        // keep its frame for the next window, and give the name up for it
        window?.saveFrame(usingName: "rustyfiles.window")
        window?.setFrameAutosaveName("")
        tabs.forEach { $0.stopDiskScansInBothPanes() }
        onClose?(self)
    }

    /// A text file edited in the preview pane with unsaved changes: asks before the window goes.
    /// A comment being typed in the pane is written first (ending the edit does that).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.makeFirstResponder(nil)
        return PreviewPane.confirmDiscardingEdits(in: sender)
    }

    /// A setting changed: the list takes what concerns it; colours redraw everywhere (and
    /// lenses find their places again, or go, when the material changed).
    @objc private func settingsChanged(_ note: Notification) {
        let key = AppSettings.changedKey(note)
        if key == "material" || key == "theme" { applyMaterial() }
        if key == "interfacePercent" { applyScale() }
        if key == "tabPath" || key == "tabCloseButtons" || key == "tabsFitNames" || key == "tabTerminal" { refreshTabs() }
        if key == "paneArrangement" { paneShare = AppSettings.paneShare(AppSettings.paneArrangement) }
        if key == "syncBrowsing" {
            // a new start: the panes are taken to be in step where they are
            tabs.forEach { ($0.syncAnchor, $0.syncLost) = (nil, false) }
        }
        if key == "syncBrowsing" || key == "toolbarAdded" || key == "toolbarHidden" { refreshSyncUI() }
        if key == "dualPanePaths" || key == "bookmarksBar" || key == "support" { root.needsLayout = true }
        if key == "compactWindow" {
            [leftList, rightList].forEach { $0.card.applyCompact(); $0.card.needsLayout = true }
            root.needsLayout = true
            titleBar.needsLayout = true
            titleBar.strip.needsDisplay = true
            navBar.needsLayout = true
        }
        leftList.apply(settingKey: key)
        rightList.apply(settingKey: key)
        func redraw(_ v: NSView) {
            v.needsDisplay = true
            v.needsLayout = true
            v.subviews.forEach(redraw)
        }
        redraw(root)
    }

    /// What the window is made of (Settings › Appearance › Window material).
    ///
    /// - Liquid Glass: one sheet of glass for the whole window, as HyperGlass is one sheet on
    ///   Windows; frosted so text reads over anything behind it, reaching the window's edge,
    ///   where it bends the light. No window shadow: with it macOS draws a black 1 px outline
    ///   round the window, a dark line round the glass.
    /// - Translucent: macOS's translucent window material, the desktop's tone showing.
    /// - Solid: an opaque window, as Finder; the palette paints it.
    private func applyMaterial() {
        guard let window, let frameView else { return }
        backdrop?.removeFromSuperview()
        backdrop = nil
        // Black (OLED) is opaque whatever the material
        let material: AppSettings.Material = AppSettings.theme == .black ? .solid : AppSettings.material
        let view: NSView?
        switch material {
        case .glass:
            let g = NSGlassEffectView()
            g.style = .regular
            g.cornerRadius = Metrics.windowRadius
            view = g
        case .finder:
            let v = NSVisualEffectView()
            v.material = .sidebar
            v.blendingMode = .behindWindow
            v.state = .followsWindowActiveState
            view = v
        case .solid:
            view = nil
        }
        let glass = material == .glass
        window.isOpaque = material == .solid
        window.backgroundColor = material == .solid ? .windowBackgroundColor : .clear
        window.hasShadow = !glass
        if let view {
            view.frame = frameView.bounds
            view.autoresizingMask = [.width, .height]
            frameView.addSubview(view, positioned: .below, relativeTo: nil)
            backdrop = view
        }
        window.invalidateShadow()
    }

    // MARK: wiring

    private func wire() {
        navBar.sidebarToggle.action = { [weak self] _ in self?.toggleSidebar(nil) }
        titleBar.plus.action = { [weak self] _ in self?.newTab(nil) }
        titleBar.strip.onSelect = { [weak self] i in self?.activate(i) }
        titleBar.strip.onClose = { [weak self] i in self?.closeTab(at: i) }
        titleBar.strip.onTerminal = { [weak self] i in
            guard let self, self.tabs.indices.contains(i), self.tabs[i].url.isFileURL else { return }
            MenuActions.openInTerminal(self.tabs[i].url)
        }

        navBar.back.action = { [weak self] _ in self?.goBack(nil) }
        navBar.forward.action = { [weak self] _ in self?.goForward(nil) }
        navBar.up.action = { [weak self] _ in self?.goUp(nil) }
        navBar.refresh.action = { [weak self] _ in self?.refresh(nil) }
        navBar.statusCenter.action = { [weak self] _ in self?.toggleStatusCenter() }
        NotificationCenter.default.addObserver(self, selector: #selector(statusChanged), name: .rfStatusCenterChanged, object: nil)
        let omni = navBar.omnibar
        omni.breadcrumb.onNavigate = { [weak self] url in self?.navigate(to: url) }
        omni.breadcrumb.onHome = { [weak self] in self?.goHome(nil) }
        omni.breadcrumb.onConnectToServer = { [weak self] in self?.connectToServer(nil) }
        omni.breadcrumb.onOpenInNewTab = { [weak self] url in self?.openTab(url) }
        omni.breadcrumb.folderMenu = { [weak self] url in
            guard let self else { return nil }
            return self.sidebar.folderMenu(url) { [weak self] in self?.navigate(to: url) }.done()
        }
        omni.onSubmitPath = { [weak self] text in self?.submitPath(text) }
        omni.onSearch = { [weak self] text in self?.runSearch(text) }
        omni.onOptions = { [weak self] button in self?.showSearchOptions(from: button) }
        omni.onBeginSearch = { [weak self] in self?.beginSearchSession() }
        omni.searchHint = { [weak self] in self?.searchHint ?? "" }
        omni.searchWithoutText = { [weak self] in self?.searchOptions.hasCriteria ?? false }
        omni.onFilter = { [weak self] text in
            self?.list.filter = text
            self?.list.commandBar.filter.isOn = !text.isEmpty
            self?.updateDropdown(text)
        }
        omni.onMove = { [weak self] by in
            guard let self else { return false }
            return (self.navBar.omnibar.mode == .path ? self.pathDropdown : self.dropdown).move(by)
        }
        omni.onOpenPicked = { [weak self] in
            guard let self else { return false }
            return (self.navBar.omnibar.mode == .path ? self.pathDropdown : self.dropdown).openPicked()
        }
        omni.onEnded = { [weak self] in
            self?.dropdown.close()
            self?.pathDropdown.close()
            self?.pathVisited = nil
        }
        omni.onPathText = { [weak self] text in self?.updatePathSuggestions(text) }
        omni.onComplete = { [weak self] in self?.pathDropdown.pickedOrFirst.map { $0.path + "/" } }
        pathDropdown.onOpen = { [weak self] url, _ in
            self?.navBar.omnibar.end()
            self?.navigate(to: url)
        }
        dropdown.onOpen = { [weak self] url, isDir in
            guard let self else { return }
            self.navBar.omnibar.end()
            if isDir { self.navigate(to: url) } else { self.navigate(to: url.deletingLastPathComponent(), selecting: url.lastPathComponent) }
        }

        sidebar.onSelect = { [weak self] item in
            guard let self else { return }
            guard let url = item.url else { return }
            // a folder opened from the sidebar takes the keyboard: the arrows work in the list at
            // once (the sidebar is mouse-only and would stay first responder); Columns marks its first row
            let opensFolder = url.isFileURL && item.kind != .trash
            self.navigateTakingKeyboard(to: url, markFirst: opensFolder)
        }
        sidebar.onEject = { [weak self] url in self?.eject(url) }
        sidebar.onSession = { [weak self] name, action in self?.sessionAction(name, action) }
        sidebar.onSaveSession = { [weak self] in self?.saveNamedSession() }
        handle.currentWidth = { [weak self] in self?.sidebarWidth ?? Metrics.sidebarWidth }
        handle.onDrag = { [weak self] w in
            guard let self else { return }
            self.sidebarWidth = w
            UserDefaults.standard.set(Double(w), forKey: "sidebarWidth")
            self.root.needsLayout = true
        }

        wireList(leftList, right: false)
        wireList(rightList, right: true)
        sidebar.onOpenInNewTab = { [weak self] url in self?.openTab(url) }
        sidebar.onOpenInNewWindow = { url in AppDelegate.shared.openWindow(at: url) }
        sidebar.onDiskUsage = { [weak self] url in self?.navigate(to: BrowserTab.diskUsageURL(url)) }
        sidebar.onOpenTabs = { [weak self] urls in self?.openTabs(urls) }
        titleBar.strip.menuFor = { [weak self] i in self?.tabMenu(i) }
        titleBar.strip.onMove = { [weak self] from, to in self?.moveTab(from, to) }
        titleBar.strip.onTearOff = { [weak self] i, at in self?.tearOff(i, at: at) }
        titleBar.strip.dropFolder = { [weak self] i in
            guard let t = self?.tabs[safe: i], !t.isPage, t.url.isFileURL, t.archive == nil else { return nil }
            return t.url
        }
        titleBar.strip.onDropFiles = { [weak self] i, info in
            guard let self, let t = self.tabs[safe: i] else { return false }
            if ArchiveDrag.carries(info) {
                ArchiveDrag.drop(into: t.url, window: self.window)
                return true
            }
            let urls = FileListController.droppedURLs(info)
            self.list.transfer(urls, into: t.url, kind: FileListController.dropKind(info, urls, into: t.url), selectHere: false)
            return true
        }
    }

    /// One pane's list: what it asks for is done in its pane, which first takes the keyboard.
    private func wireList(_ l: FileListController, right: Bool) {
        func pane(_ f: @escaping (BrowserWindowController) -> Void) -> () -> Void {
            { [weak self] in
                guard let self else { return }
                self.focusPane(right: right)
                f(self)
            }
        }
        l.onFocus = { [weak self] in self?.focusPane(right: right) }
        l.onOpenFolder = { url in pane { $0.navigate(to: url) }() }
        l.onColumnFolder = { url in pane { $0.navigateTakingKeyboard(to: url, markFirst: true, markOrigin: true) }() }
        l.onColumnFile = { url in pane { $0.navigateTakingKeyboard(to: url.deletingLastPathComponent(), selecting: url.lastPathComponent, markFirst: false) }() }
        l.onOpenInNewTab = { [weak self] url in self?.openTab(url) }
        l.onOpenInBackgroundTab = { [weak self] url in self?.openTab(url, activate: false) }
        l.onReveal = { url in pane { $0.navigate(to: url.deletingLastPathComponent(), selecting: url.lastPathComponent) }() }
        l.onShowInFolder = { [weak self] url in self?.openTab(url.deletingLastPathComponent(), activate: true, selecting: url.lastPathComponent) }
        l.onOpenInNewWindow = { url in AppDelegate.shared.openWindow(at: url) }
        l.onRefresh = pane { $0.refresh(nil) }
        l.onToggleDualPane = { [weak self] in self?.toggleDualPane(nil) }
        l.commandBar.syncBrowsing.action = { _ in AppSettings.syncBrowsing.toggle() }
        l.isDualPane = { [weak self] in self?.isDualPane ?? false }
        l.onGoUp = pane { $0.goUp(nil) }
        l.onTypeToFilter = { [weak self] text in
            guard let self else { return }
            self.focusPane(right: right)
            self.navBar.omnibar.begin(filterWith: text)
        }
        l.onColumnsBack = pane { $0.goUp(nil, alwaysSelecting: true) }
        l.shelfPane.onTransfer = { [weak self] kind, urls in
            guard let self, let dest = l.url, dest.isFileURL, !urls.isEmpty else { return }
            Transfer(kind, urls, into: dest).start(window: self.window, finished: { _ in }, ended: { summary in
                // moved items have left their places: the shelf is done with them, unless something stayed
                // (skipped, stopped, or never started)
                if kind == .move, summary.skipped.isEmpty, summary.failure == nil, !summary.cancelled { ShelfStore.clear() }
            })
        }
        l.shelfPane.onReveal = { url in pane { $0.navigate(to: url.deletingLastPathComponent(), selecting: url.lastPathComponent) }() }
        l.onDiskUsage = { url in pane { $0.navigate(to: BrowserTab.diskUsageURL(url)) }() }
        l.onOpenDiskImage = { url in pane { $0.openDiskImage(url) }() }
        l.onBack = pane { $0.goBack(nil) }
        l.onSwipe = { back in pane { back ? $0.goBack(nil) : $0.goForward(nil) }() }
        l.canSwipe = { [weak self] back in
            guard let self, let t = right ? self.tabs[self.active].right : self.tabs[self.active] else { return false }
            return back ? !t.back.isEmpty : !t.forward.isEmpty
        }
        l.onChange = { [weak self] in
            guard let self, self.list === l else { return }
            self.updateChrome()
        }
        l.onError = { [weak self] text in self?.showError(text) }
        l.devPeer = { [weak self] in
            guard let self, self.isDualPane else { return nil }
            let other = right ? self.leftList : self.rightList
            let local = other.archiveIsNil && other.url?.isFileURL == true
            return DevPeer(folder: local ? other.url : nil, selection: local ? other.selectedURLs : [], selfIsRight: right)
        }
        l.onReload = { names, rename in pane { $0.reload(selecting: names, rename: rename) }() }
        l.commandBar.filter.action = { _ in pane { $0.focusSearch(nil) }() }
    }

    // MARK: dual pane

    /// What a pane's path strip says: the folder's path (~ for the home folder), else the page's title.
    private static func paneTitle(_ t: BrowserTab) -> String {
        t.url.isFileURL && !t.isPage ? (t.url.path as NSString).abbreviatingWithTildeInPath : t.info.title
    }

    /// The pane `right` takes the keyboard: the address bar, Back, Up and the menus follow it.
    private func focusPane(right: Bool) {
        guard dual, right != rightActive else { return }
        navBar.omnibar.end()
        rightActive = right
        watch()
        updateChrome()
        root.needsLayout = true
        leftList.card.needsDisplay = true
        rightList.card.needsDisplay = true
    }

    /// View › Dual Pane: a second folder beside the first in this tab (the same folder to
    /// start with), or back to one.
    @objc func toggleDualPane(_ sender: Any?) {
        let t = tabs[active]
        if t.right != nil {
            saveTabState()
            t.right?.search?.cancel()
            t.right?.stopDiskScan()
            t.right = nil
            rightActive = false
            leftList.card.isActivePane = false
            root.needsLayout = true
            showTab()
        } else {
            saveTabState()
            let r = BrowserTab(url: tab.isPage ? FileManager.default.homeDirectoryForCurrentUser : tab.url)
            t.right = r
            (t.syncAnchor, t.syncLost) = (nil, false)
            rightActive = true
            root.needsLayout = true
            load(r)
            updateChrome()
        }
        leftList.updateCommands()
        rightList.updateCommands()
    }

    // MARK: tabs

    private func refreshTabs() {
        defer { AppDelegate.shared.saveSession() }
        // tabs of folders with the same name each get the folder above that tells them apart
        let hints = TabStripView.hints(tabs.map { $0.isPage || !$0.url.isFileURL ? nil : $0.url })
        titleBar.strip.tabs = tabs.enumerated().map { i, t in
            var info = t.info
            if !t.isPage, t.url.isFileURL {
                info.path = (t.url.path as NSString).abbreviatingWithTildeInPath
                info.hint = hints[i]
            }
            return info
        }
        titleBar.strip.active = active
        titleBar.needsLayout = true
        window?.title = tab.info.title
    }

    private func saveTabState() {
        for (t, l) in panes where l.url == t.url {
            t.selection = l.selectedNames
            t.scrollY = l.scrollY
        }
    }

    private func activate(_ i: Int) {
        guard i != active, tabs.indices.contains(i) else { return }
        saveTabState()
        active = i
        navBar.omnibar.end()
        showTab()
        refreshTabs()
    }

    /// Shows the active tab: its pane, or both of a dual pane.
    private func showTab() {
        if !dual { rightActive = false }
        root.needsLayout = true
        // a tab that came from a saved session hasn't been listed yet: it is, now
        for (t, l) in panes {
            // (loadID 0: never listed. A load that is running isn't started again by switching tabs.)
            if t.loadID == 0 || t.needsListing { load(t) } else { show(t, in: l) }
        }
        watch()
        updateChrome()
        list.focus()
    }

    /// Shows `t` in its list `l`.
    private func show(_ t: BrowserTab, in l: FileListController) {
        if t.isSettings {
            l.showSettings()
        } else if t.isHome {
            l.showHome()
        } else if t.isDuplicates {
            l.showDuplicates()
        } else if let root = t.diskRoot {
            t.disk = l.showDiskUsage(root, scan: t.disk) { [weak t] scan in t?.disk = scan }
        } else if let folder = t.folder {
            l.show(folder, at: t.url, selecting: t.selection, scrollTo: t.scrollY, archive: t.archive)
        } else if let error = t.error {
            l.show(error: error.text, at: t.url, needsAccess: error.needsAccess)
        } else if t.loadID == 0 {
            // a tab never listed yet (the other tabs of a restored session, issue 1094): list it
            // now, instead of leaving the last tab's folder on screen
            load(t)
        }
    }

    /// `t` changed: shown again where it is shown (and the chrome, when it has the keyboard).
    private func refreshPane(_ t: BrowserTab) {
        guard let l = listFor(t) else { return }
        show(t, in: l)
        if t === tab {
            watch()
            updateChrome()
            l.focus()
        }
    }

    @objc func newTab(_ sender: Any?) {
        saveTabState()
        // General › A new tab opens: Home, or the folder of the tab it opens from
        let here = tab.isPage ? BrowserTab.homeURL : tab.url
        let t = BrowserTab(url: AppSettings.newTabOpens == "current" ? here : BrowserTab.homeURL)
        tabs.insert(t, at: active + 1)
        active += 1
        navBar.omnibar.end()
        load(t)
        refreshTabs()
        if AppSettings.newTabAddress { DispatchQueue.main.async { [weak self] in self?.navBar.omnibar.begin(.path) } }
    }

    override func newWindowForTab(_ sender: Any?) { newTab(sender) }

    @objc func closeTab(_ sender: Any?) { closeTab(at: active) }

    /// Tabs closed in this window, newest last ("Reopen closed tab", ⇧⌘T).
    private var closedTabs: [URL] = []

    /// A new tab right after the active one, showing `url`.
    func openTab(_ url: URL, activate: Bool? = nil, selecting name: String? = nil) {
        saveTabState()
        let t = BrowserTab(url: url)
        if let name { t.selection = [name] }
        tabs.insert(t, at: active + 1)
        // General › Always switch to a newly opened tab; off: it waits behind the current one
        guard activate ?? AppSettings.switchToNewTab else {
            refreshTabs()
            return
        }
        active += 1
        navBar.omnibar.end()
        load(t)
        refreshTabs()
    }

    /// Several tabs after the active one, in the order given (when new tabs don't take over, each
    /// lands right after the active one, so they go in last to first).
    func openTabs(_ urls: [URL]) {
        for url in AppSettings.switchToNewTab ? urls : urls.reversed() { openTab(url) }
    }

    /// How many times each tab's listing was started (the self-test's).
    var tabLoadCounts: [Int] { tabs.map(\.loadID) }
    /// Which tabs wait to be listed again when shown (the self-test's).
    var tabsNeedingListing: [Bool] { tabs.map(\.needsListing) }

    /// This window for `RustyFiles --state` (StateAPI): its tabs, each one's folder and selection.
    func scriptState() -> [String: Any] {
        func pane(_ t: BrowserTab) -> (path: Any, kind: String, selection: [String]) {
            let kind = t.isHome ? "home" : t.isSettings ? "settings" : t.diskRoot != nil ? "disk_usage" : t.searchSpec != nil ? "search"
                : t.tagName != nil ? "tag" : t.smartFolder != nil ? "smart_folder" : "folder"
            let path: Any = t.searchSpec.map { $0.root.path } ?? (kind == "folder" && t.url.isFileURL ? t.url.path as Any : NSNull())
            var sel: [String] = []
            if kind == "folder" || kind == "search" {
                if let l = listFor(t), l.url == t.url {
                    sel = l.selectedURLs.prefix(StateAPI.selectionMost).map(\.path)
                } else if t.url.isFileURL {
                    sel = t.selection.prefix(StateAPI.selectionMost).map { t.url.appendingPathComponent($0).path }
                }
            }
            return (path, kind, sel)
        }
        let list = tabs.enumerated().map { i, t -> [String: Any] in
            let shown = i == active && t.right != nil && rightActive ? t.right! : t
            let p = pane(shown)
            var d: [String: Any] = ["path": p.path, "kind": p.kind, "selection": p.selection]
            if let r = t.right {
                let o = pane(shown === r ? t : r)
                d["other_path"] = o.path
                d["other_selection"] = o.selection
            }
            return d
        }
        return ["active": window?.isMainWindow ?? false, "active_tab": active, "tabs": list]
    }

    /// The tabs' addresses, in order (paths, or rustyfiles:home / :settings).
    var tabAddresses: [String] { tabs.map { Sessions.string($0.url) } }
    var activeTab: Int { active }
    /// Each tab's right pane in a dual pane ("" for a tab with one pane), and whether the right pane has the keyboard.
    var tabRights: [String] { tabs.map { $0.right.map { Sessions.string($0.url) } ?? "" } }
    /// Each tab's Back / Forward stacks, and each right pane's (empty for a tab with one pane), for the session saved at quit.
    var tabHistories: [PaneHistory] { tabs.map { PaneHistory(of: $0) } }
    var tabRightHistories: [PaneHistory] { tabs.map { $0.right.map { PaneHistory(of: $0) } ?? PaneHistory() } }
    var rightPaneActive: Bool { dual && rightActive }

    /// How the window stands now, for a saved session.
    var windowLayout: WindowLayout {
        WindowLayout(frame: window.map { NSStringFromRect($0.frame) }, paneShare: Double(paneShare),
                     sidebarWidth: Double(sidebarWidth), sidebarShown: sidebarShown)
    }

    /// Puts the window as a session left it: where it stood (when that is still on a screen),
    /// the sidebar and the split of a dual pane. Not kept as settings: it is this window's.
    private func apply(_ layout: WindowLayout) {
        if let s = layout.frame, let window {
            let frame = NSRectFromString(s)
            if frame.width >= window.minSize.width, frame.height >= window.minSize.height,
                NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
                window.setFrame(frame, display: true)
            }
        }
        if let share = layout.paneShare, share > 0.1, share < 0.9 { paneShare = CGFloat(share) }
        if let w = layout.sidebarWidth, w > 0 { sidebarWidth = CGFloat(w) }
        if let shown = layout.sidebarShown { sidebarShown = shown }
        root.needsLayout = true
    }

    /// Opens these addresses as the window's tabs (a saved session), with the right panes of a
    /// dual pane and the window's layout when it has them. Folders that are gone are passed over.
    func restore(
        _ addresses: [String], active a: Int, rights: [String]? = nil, rightActive right: Bool = false, layout: WindowLayout? = nil,
        histories: [PaneHistory]? = nil, rightHistories: [PaneHistory]? = nil
    ) {
        var made: [BrowserTab] = []
        var chosen: Int?
        for (n, address) in addresses.enumerated() {
            guard let url = Sessions.url(address) else { continue }
            if n == a { chosen = made.count }
            let t = BrowserTab(url: url)
            if let h = histories, h.indices.contains(n) { h[n].apply(to: t) }
            if let r = rights, r.indices.contains(n), !r[n].isEmpty, let ru = Sessions.url(r[n]) {
                t.right = BrowserTab(url: ru)
                if let h = rightHistories, h.indices.contains(n), let pane = t.right { h[n].apply(to: pane) }
            }
            made.append(t)
        }
        guard !made.isEmpty else { return }
        tabs.forEach { $0.stopDiskScansInBothPanes() }
        tabs = made
        active = chosen ?? min(max(a, 0), made.count - 1)
        rightActive = right && tabs[active].right != nil
        if let layout { apply(layout) }
        root.needsLayout = true
        load(tab)
        // the other pane of a dual pane (the active one is `tab`)
        for (t, _) in panes where t !== tab { load(t) }
        refreshTabs()
    }

    // MARK: command palette (command_palette.rs)

    @objc func toggleShelf(_ sender: Any?) { list.shelfShown.toggle() }
    @objc func toggleBookmarksBar(_ sender: Any?) { AppSettings.bookmarksBar.toggle() }
    /// Bookmarks › Bookmark This Folder: the folder shown goes on the bar (which shows itself).
    @objc func bookmarkThisFolder(_ sender: Any?) {
        guard !tab.isPage, tab.url.isFileURL else { return }
        Bookmarks.add([tab.url])
        if !AppSettings.bookmarksBar { AppSettings.bookmarksBar = true }
    }
    @objc func addToShelf(_ sender: Any?) { list.addToShelf() }

    /// Go › Disk Usage: where the space under the open folder goes (or the home folder's).
    @objc func showDiskUsage(_ sender: Any?) {
        let root = tab.url.isFileURL ? tab.url : (tab.searchSpec?.root ?? tab.diskRoot ?? FileManager.default.homeDirectoryForCurrentUser)
        navigate(to: BrowserTab.diskUsageURL(root))
    }

    @objc func showCommandPalette(_ sender: Any?) { CommandPalette.show(.all, over: self) }

    /// Edit › Quick Select…: select, add or remove the items of the active pane by name, pattern, extension or tag.
    @objc func quickSelect(_ sender: Any?) { QuickSelectPanel.show(over: self) }
    @objc func showFolderHistory(_ sender: Any?) { CommandPalette.show(.folders, over: self) }
    @objc func searchTabs(_ sender: Any?) { CommandPalette.show(.tabs, over: self) }

    /// The open tabs of every window, then the ones closed here (most recent first), for the
    /// palette's tab search (issue 79).
    func paletteTabs() -> [PaletteEntry] {
        var out: [PaletteEntry] = []
        for c in AppDelegate.shared.controllers {
            for (i, t) in c.tabs.enumerated() {
                let info = t.info
                let detail = t.url.isFileURL ? t.url.path : ""
                out.append(PaletteEntry(title: info.title, detail: detail, icon: info.icon, hint: c === self && i == c.active ? String(localized: "Current") : "") { [weak c] in
                    guard let c else { return }
                    c.window?.makeKeyAndOrderFront(nil)
                    c.activate(i)
                })
            }
        }
        for url in closedTabs.reversed() {
            let info = BrowserTab(url: url).info
            out.append(PaletteEntry(title: info.title, detail: url.isFileURL ? url.path : "", icon: "rotate-ccw", hint: String(localized: "Closed")) { [weak self] in
                guard let self else { return }
                if let i = self.closedTabs.lastIndex(of: url) { self.closedTabs.remove(at: i) }
                self.openTab(url, activate: true)
            })
        }
        return out
    }

    @objc func reopenClosedTab(_ sender: Any?) {
        guard let url = closedTabs.popLast() else { return }
        openTab(url)
    }

    private func closeTabs(_ indices: [Int]) {
        guard !indices.isEmpty else { return }
        let keep = tabs.indices.filter { !indices.contains($0) }
        guard !keep.isEmpty else { return window?.performClose(nil) ?? () }
        saveTabState()
        let current = tabs[active]
        closedTabs += indices.map { tabs[$0].url }
        indices.forEach { tabs[$0].stopDiskScansInBothPanes() }
        tabs = keep.map { tabs[$0] }
        active = tabs.firstIndex { $0 === current } ?? min(keep.firstIndex { $0 > indices.min()! } ?? 0, tabs.count - 1)
        showTab()
        refreshTabs()
    }

    /// The tab menu (workspace.rs `tab_menu`).
    private func tabMenu(_ i: Int) -> NSMenu {
        let b = MenuBuilder()
        let n = tabs.count
        b.add(String(localized: "New tab"), "plus", key: "t") { [weak self] in self?.newTab(nil) }
        b.add(String(localized: "Duplicate tab"), "copy") { [weak self] in
            guard let self else { return }
            self.activate(i)
            self.openTab(self.tabs[i].url)
        }
        b.add(String(localized: "Move to new window"), "app-window", enabled: n > 1) { [weak self] in
            guard let self, self.tabs.indices.contains(i) else { return }
            let url = self.tabs[i].url
            self.closeTabs([i])
            AppDelegate.shared.openWindow(at: url)
        }
        if tabs.indices.contains(i), tabs[i].searchSpec != nil {
            b.separator()
            let url = tabs[i].url
            b.add(String(localized: "Save this search to the sidebar…"), "bookmark") { SavedSearches.saveSearch(of: url) }
        }
        b.separator()
        b.add(String(localized: "Save session…"), "save") { [weak self] in self?.saveNamedSession() }
        let saved = NamedSessions.all
        if !saved.isEmpty {
            b.sub(String(localized: "Open session"), "folder-open") { m in
                for s in saved { m.add(s.name) { [weak self] in self?.openNamedSession(s) } }
            }
            b.sub(String(localized: "Delete session"), "trash") { m in
                for s in saved { m.add(s.name) { [weak self] in
                    NamedSessions.delete(s.name)
                    if self?.sessionName == s.name { self?.sessionName = nil }
                } }
            }
        }
        b.separator()
        b.add(String(localized: "Close other tabs"), enabled: n > 1) { [weak self] in self?.closeTabs((0..<n).filter { $0 != i }) }
        b.add(String(localized: "Close tabs to the left"), enabled: i > 0) { [weak self] in self?.closeTabs(Array(0..<i)) }
        b.add(String(localized: "Close tabs to the right"), enabled: i < n - 1) { [weak self] in self?.closeTabs(Array((i + 1)..<n)) }
        b.add(String(localized: "Close all tabs")) { [weak self] in self?.window?.performClose(nil) }
        b.add(String(localized: "Close tab"), "x", key: "w") { [weak self] in self?.closeTab(at: i) }
        b.separator()
        b.add(String(localized: "Reopen closed tab"), "rotate-ccw", key: "t", mods: [.command, .shift], enabled: !closedTabs.isEmpty) { [weak self] in
            self?.reopenClosedTab(nil)
        }
        return b.done()
    }

    // MARK: named sessions

    /// The saved session this window was opened from or saved as; its name stands beside the tabs.
    var sessionName: String? {
        didSet {
            titleBar.sessionName = sessionName
            titleBar.needsLayout = true
        }
    }

    /// Tab menu › Save session…: this window's tabs under a name.
    func saveNamedSession() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Save session")
        alert.informativeText = String(localized: "This window's tabs, its dual panes and its layout are saved under this name; Open session in the tab menu opens them in a new window.")
        let field = NSTextField(string: sessionName ?? String(localized: "Session \(NamedSessions.all.count + 1)"))
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        storeSession(named: name)
    }

    /// This window's tabs, both panes of a dual pane and its layout, saved (or replaced) under `name`.
    func storeSession(named name: String) {
        saveTabState()
        let rights = tabRights
        NamedSessions.save(.init(name: name, tabs: tabAddresses, active: active, rights: rights.contains { !$0.isEmpty } ? rights : nil,
                                 rightActive: rightPaneActive ? true : nil, layout: windowLayout))
        sessionName = name
    }

    /// Tab menu › Open session: in a new window, or in this one (Settings); `inNewWindow` decides it instead.
    func openNamedSession(_ s: NamedSessions.Saved, inNewWindow: Bool? = nil) {
        if !(inNewWindow ?? !AppSettings.sessionsInThisWindow) {
            closedTabs += tabs.map(\.url)
            restore(s.tabs, active: s.active, rights: s.rights, rightActive: s.rightActive ?? false, layout: s.layout)
            sessionName = s.name
        } else {
            let home = BrowserTab.homeURL
            let wc = AppDelegate.shared.openWindow(at: home)
            wc.restore(s.tabs, active: s.active, rights: s.rights, rightActive: s.rightActive ?? false, layout: s.layout)
            wc.sessionName = s.name
        }
    }

    /// A saved session's menu in the sidebar.
    private func sessionAction(_ name: String, _ action: SessionAction) {
        guard let s = NamedSessions.all.first(where: { $0.name == name }) else { return }
        switch action {
        case .open: openNamedSession(s)
        case .openInNewWindow: openNamedSession(s, inNewWindow: true)
        case .update: storeSession(named: name)
        case .delete:
            NamedSessions.delete(name)
            if sessionName == name { sessionName = nil }
        }
    }

    /// A tab dragged to another place in the strip.
    private func moveTab(_ from: Int, _ to: Int) {
        guard tabs.indices.contains(from), tabs.indices.contains(to), from != to else { return }
        let activeTab = tabs[active]
        tabs.insert(tabs.remove(at: from), at: to)
        active = tabs.firstIndex { $0 === activeTab } ?? active
        refreshTabs()
    }

    /// A tab dragged out of the strip: a window of its own, its top left where it was let go.
    private func tearOff(_ i: Int, at point: NSPoint) {
        guard tabs.count > 1, tabs.indices.contains(i) else { return }
        if i == active { saveTabState() }
        let t = tabs[i]
        closeTabs([i])
        let wc = AppDelegate.shared.openWindow(at: t.url, selecting: t.selection.first)
        wc.window?.setFrameTopLeftPoint(NSPoint(x: point.x - 60, y: point.y + 20))
    }

    private func closeTab(at i: Int) {
        guard tabs.indices.contains(i) else { return }
        if tabs.count == 1 {
            // Settings › Closing the last tab: the window stays and the tab goes Home
            if AppSettings.lastTabClose == "home" {
                if !tabs[0].isHome || tabs[0].right != nil {
                    closedTabs.append(tabs[0].url)
                    if tabs[0].right != nil { toggleDualPane(nil) }
                    navigate(to: BrowserTab.homeURL)
                }
                return
            }
            window?.performClose(nil)
            return
        }
        if i == active { saveTabState() }
        closedTabs.append(tabs[i].url)
        tabs[i].stopDiskScansInBothPanes()
        tabs.remove(at: i)
        if i < active || active >= tabs.count { active = max(active - 1, 0) }
        showTab()
        refreshTabs()
    }

    @objc func selectNextTab(_ sender: Any?) { activate((active + 1) % tabs.count) }
    @objc func selectPreviousTab(_ sender: Any?) { activate((active - 1 + tabs.count) % tabs.count) }
    /// ⌃1…⌃8: that tab, if there is one; ⌃9: the last tab.
    @objc func selectTabByNumber(_ sender: Any?) {
        guard let n = (sender as? NSMenuItem)?.tag, n >= 1 else { return }
        let i = n == 9 ? tabs.count - 1 : n - 1
        if tabs.indices.contains(i), i != active { activate(i) }
    }

    // MARK: navigation

    /// A folder opened with the mouse from the sidebar or a side column takes the keyboard: the arrows
    /// work in the list at once. Columns marks its first row (`markFirst`), or with `markOrigin` the
    /// folder this one was left from when the click went up the path; a list already there only takes focus.
    func navigateTakingKeyboard(to url: URL, selecting name: String? = nil, markFirst: Bool, markOrigin: Bool = false) {
        let target = url.isFileURL ? url.standardizedFileURL : url
        var name = name
        if target != tab.url, list.viewMode == .columns {
            let here = tab.url.path, up = target.path == "/" ? "/" : target.path + "/"
            if markOrigin, tab.url.isFileURL, here.hasPrefix(up), here != target.path {
                name = here.dropFirst(up.count).split(separator: "/").first.map(String.init)
            } else if markFirst, name == nil {
                list.selectFirstIn = target
            }
        }
        navigate(to: url, selecting: name)
        if !tab.isPage { list.focus() }
    }

    func navigate(to url: URL, selecting name: String? = nil) {
        let url = url.isFileURL ? url.standardizedFileURL : url
        guard url != tab.url else { return }
        // Settings always gets a single pane: asked for from a split tab, it opens in a tab of
        // its own, as on Windows (a pane showing Settings could not be left again, issue 969)
        if url == BrowserTab.settingsURL, dual {
            if let i = tabs.firstIndex(where: { $0.isSettings && $0.right == nil }) { return activate(i) }
            return openTab(url, activate: true)
        }
        let old = tab.url
        saveTabState()
        tab.back.append(tab.url)
        tab.forward.removeAll()
        tab.url = url
        tab.selection = name.map { [$0] } ?? []
        tab.scrollY = nil
        navBar.omnibar.end()
        load(tab)
        refreshTabs()
        syncFollow(from: old)
    }

    /// Takes `t` (the pane that is not being driven) to `url`, as a move of its own history.
    private func move(_ t: BrowserTab, to url: URL) {
        saveTabState()
        t.back.append(t.url)
        t.forward.removeAll()
        t.url = url.standardizedFileURL
        t.selection = []
        t.scrollY = nil
        load(t)
        refreshTabs()
    }

    /// Sync Browsing: the pane that has the keyboard just moved from `old`; the other pane follows
    /// when it has the same way to go, else it stays and the panes show they are out of step.
    private func syncFollow(from old: URL) {
        guard AppSettings.syncBrowsing, dual else { return }
        let host = tabs[active]
        let source = tab
        let other = rightActive ? host : host.right!
        // a move from or to anything but a plain folder (Home, Settings, a search, an archive) ends the
        // pairing; the panes are taken to be in step again at the next folder move
        guard Self.isPlainFolder(source.url), Self.isPlainFolder(old), Self.isPlainFolder(other.url) else {
            host.syncAnchor = nil
            host.syncLost = false
            refreshSyncUI()
            return
        }
        let anchor = host.syncAnchor ?? (rightActive ? (left: other.url, right: old) : (left: old, right: other.url))
        let (mine, theirs) = rightActive ? (anchor.right, anchor.left) : (anchor.left, anchor.right)
        if let dest = SyncBrowsing.target(from: mine, to: source.url, otherAnchor: theirs, isFolder: SyncBrowsing.isFolderOnDisk) {
            host.syncLost = false
            host.syncAnchor = rightActive ? (left: dest, right: source.url) : (left: source.url, right: dest)
            if dest.path != other.url.path { move(other, to: dest) }
        } else {
            host.syncAnchor = anchor
            host.syncLost = true
        }
        refreshSyncUI()
    }

    private static func isPlainFolder(_ url: URL) -> Bool { url.isFileURL && ArchivePlace.locate(url) == nil }

    /// The sync badge on the handle, and the command bar's Sync button, show the state.
    private func refreshSyncUI() {
        guard tabs.indices.contains(active) else { return }
        let on = AppSettings.syncBrowsing && dual
        let lost = on && tabs[active].syncLost
        syncBadge.isHidden = !on
        syncBadge.lost = lost
        for l in [leftList, rightList] {
            let b = l.commandBar.syncBrowsing
            b.isOn = on && !lost
            b.isEnabled = dual
            b.tint = lost ? { _ in NSColor.systemOrange } : { $0.text }
            b.toolTip = lost ? String(localized: "Sync browsing: the other pane doesn’t have this folder") : String(localized: "Sync browsing")
            b.needsDisplay = true
        }
    }

    /// The mouse's side buttons: 4 goes Back, 5 Forward, in the pane under the pointer (in the
    /// sidebar or a bar: the pane that has the keyboard). The press is taken too, so no view reads
    /// it as a click.
    private func takesSideButton(_ event: NSEvent) -> Bool {
        guard event.window === window, let back = MouseNav.isBack(button: event.buttonNumber) else { return false }
        if event.type == .otherMouseUp { sideButton(back: back, at: root.convert(event.locationInWindow, from: nil)) }
        return true
    }

    /// `p` is in the window's root view.
    func sideButton(back: Bool, at p: NSPoint) {
        focusPane(at: p)
        if back { goBack(nil) } else { goForward(nil) }
    }

    /// The pane under `p` (in the window's root view) takes the keyboard; elsewhere nothing changes.
    func focusPane(at p: NSPoint) {
        guard dual, let i = PaneGeometry.pane(at: p, first: leftList.card.frame, second: rightList.card.frame) else { return }
        focusPane(right: i == 1)
    }

    /// Lists the tab's folder off the main thread: a slow or hung disk never stalls the window.
    private func load(_ t: BrowserTab, keepScroll: Bool = false) {
        t.loadID += 1
        t.needsListing = false
        let id = t.loadID
        let url = t.url
        if t.isPage {
            refreshPane(t)
            return
        }
        if t.searchSpec == nil { t.search?.cancel(); t.search = nil }
        if let spec = t.searchSpec {
            if t === tab { updateChrome() }
            return startSearch(t, spec, id: id, live: keepScroll)
        }
        let pl = listFor(t) ?? list
        if listFor(t) != nil, ArchivePlace.locate(url) == nil { pl.prepareLayout(for: url) }
        // Recents come newest first and Large files biggest first, unless the list has a layout of its own for them
        if (t.isRecents || t.isLarge), listFor(t) != nil, !AppSettings.syncLayout, FolderLayouts.get(url) == nil {
            pl.sortKey = t.isLarge ? .size : .modified
            pl.ascending = false
        }
        var column = pl.sortKey.sort
        var ascending = pl.ascending
        let first = pl.foldersFirst, hidden = pl.showHidden
        if t === tab { updateChrome() }
        // Recents and Large files are asked of the index (and made again when it changes)
        t.liveIndex = t.isRecents || t.isLarge
        var indexQuery: (IndexHandle, () -> [String])?
        if t.liveIndex {
            guard IndexService.shared.enabled, IndexService.shared.ready, let handle = IndexService.shared.handle else {
                // waiting for the first scan, or the index is off
                IndexService.shared.start()
                t.folder = nil
                t.error = (IndexService.shared.enabled
                    ? String(localized: "The index is being built. This list appears when it is ready.")
                    : String(localized: "This list comes from the search index, which is off. Turn it on in Settings › Search and index."), false)
                refreshPane(t)
                return
            }
            if t.isRecents {
                let since = Int64(Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970)
                indexQuery = (handle, { handle.recentFiles(since: since, limit: 2000).map(\.path) })
            } else {
                let min = UInt64(AppSettings.largeFileMB) * 1_000_000
                let q = IndexQuery(words: [], excluded: [], exts: [], kind: nil, onlyFiles: true, sizeMin: min, sizeMax: nil, mtimeFrom: nil, mtimeTo: nil, dateLabel: nil, pattern: nil, regex: nil, pathTerms: [], inNames: [], scope: nil, caseSensitive: false, includeHidden: false, subfolders: true, natural: false)
                indexQuery = (handle, { handle.searchQuery(q: q, limit: 2000, fuzzy: false).hits.map(\.path) })
                // the biggest first, whatever the list is sorted by
                column = .size
                ascending = false
            }
        }
        let (sortColumn, sortAscending) = (column, ascending)
        Task.detached(priority: .userInitiated) {
            // a place inside an archive is listed from the archive (once; then from memory)
            if let place = ArchivePlace.locate(url) {
                let (cached, pw) = await MainActor.run { (ArchiveStore.cached(place.archive), ArchiveStore.password(for: place.archive)) }
                let opened: Result<Archive, Error> = cached.map { .success($0) } ?? Result { try Archive.open(path: place.archive.path, password: pw) }
                await MainActor.run { [weak self] in
                    guard let self, t.loadID == id else { return }
                    self.finishArchiveLoad(t, place: place, opened: opened, triedPassword: pw != nil)
                }
                return
            }
            let began = Date()
            let result: Result<Folder, Error>
            if let q = indexQuery {
                let paths = q.1()
                result = .success(Folder.gathered(label: url.absoluteString, paths: paths, column: sortColumn, ascending: sortAscending, foldersFirst: false, showHidden: hidden))
            } else if let smart = SmartFolder.file(of: url) {
                let paths = SmartFolder.results(smart)
                result = .success(Folder.gathered(label: url.absoluteString, paths: paths, column: sortColumn, ascending: sortAscending, foldersFirst: first, showHidden: hidden))
            } else if let tag = TagStore.name(of: url) {
                let paths = TagStore.files(tagged: tag)
                result = .success(Folder.gathered(label: url.absoluteString, paths: paths, column: sortColumn, ascending: sortAscending, foldersFirst: first, showHidden: hidden))
            } else {
                result = Result { try Folder.open(path: url.path, column: sortColumn, ascending: sortAscending, foldersFirst: first, showHidden: hidden) }
            }
            await MainActor.run { [weak self] in
                guard let self, t.loadID == id else { return }
                t.archive = nil
                switch result {
                case .success(let f):
                    t.folder = f
                    t.error = nil
                    if url.isFileURL { FolderHistory.record(url) }
                case .failure(let e):
                    t.folder = nil
                    t.error = Self.describe(e, at: url)
                }
                guard let l = self.listFor(t) else { return }
                if keepScroll { t.scrollY = l.scrollY }
                self.refreshPane(t)
                // Advanced › Performance in the status bar
                let ms = Date().timeIntervalSince(began) * 1000
                l.status.performance = AppSettings.performanceInfo
                    ? String(localized: "Listed in \(String(format: "%.0f", ms)) ms") : ""
                if self.pendingRename && l === self.list {
                    self.pendingRename = false
                    l.beginRename()
                }
            }
        }
    }

    private var pendingRename = false

    // MARK: search (Location::Search)

    /// What the search field is set up to do (Search options): the remembered engine, scope and
    /// subfolders, and the criteria chosen since the field was opened.
    var searchOptions = SearchOptions.remembered

    // MARK: the file-name index in the window

    private var indexRefreshScheduled = false

    /// The index changed: what a tab shows from it is asked again (at most about once a second; tabs out of sight when shown).
    @objc private func indexChanged() {
        guard !indexRefreshScheduled else { return }
        indexRefreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.indexRefreshScheduled = false
            var live: [BrowserTab] = []
            for t in self.tabs {
                live.append(t)
                if let r = t.right { live.append(r) }
            }
            let ready = IndexService.shared.ready
            for t in live where BrowserTab.reloadsOnIndexChange(live: t.liveIndex, waits: t.waitsForIndex, indexReady: ready) || ((t.isRecents || t.isLarge) && t.error != nil) {
                if t === self.tab || t === self.tab.right { self.load(t, keepScroll: true) } else { t.needsListing = true }
            }
            // the results under the field follow the change too
            if self.navBar.omnibar.mode == .filter { self.updateDropdown(self.navBar.omnibar.field.stringValue) }
        }
    }

    /// Folders for the location being typed: inside the typed path or the folder shown, the ones visited most, and (with the index
    /// on) any folder of that name.
    func updatePathSuggestions(_ text: String) {
        let typed = text.trimmingCharacters(in: .whitespaces)
        guard navBar.omnibar.mode == .path, !typed.isEmpty, typed != navBar.omnibar.currentPath, let window else {
            pathDropdown.close()
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let current = tab.isPage || !tab.url.isFileURL ? home : tab.url
        let visited = pathVisited ?? FolderHistory.folders.prefix(200).map { URL(fileURLWithPath: $0.path) }
        pathVisited = visited
        let hidden = list.showHidden
        pathSequence += 1
        let mine = pathSequence
        let hint = String(localized: "↑↓ choose · ⇥ complete · ↩ go")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let local = PathSuggest.local(typed, current: current, visited: visited, showHidden: hidden)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, mine == self.pathSequence, self.navBar.omnibar.mode == .path else { return }
                    let place = { (urls: [URL]) in
                        guard !urls.isEmpty else { return self.pathDropdown.close() }
                        let r = self.navBar.omnibar.convert(self.navBar.omnibar.bounds, to: nil)
                        self.pathDropdown.show(folders: urls, hint: hint)
                        self.pathDropdown.place(under: window.convertToScreen(r), in: window)
                    }
                    place(PathSuggest.merge(local, indexed: [], typed: typed))
                    // a name alone: folders of that name anywhere, from the index
                    if !typed.hasPrefix("/"), !typed.hasPrefix("~"), !typed.contains("/"), typed.count >= 2, IndexService.shared.ready {
                        let o = IndexService.shared.searchOptions(scope: nil, subfolders: true, hidden: hidden, limit: 20, fuzzy: false)
                        IndexService.shared.search("kind:folder " + typed, channel: "path", options: o) { a in
                            guard mine == self.pathSequence, self.navBar.omnibar.mode == .path else { return }
                            place(PathSuggest.merge(local, indexed: a.hits.map(\.path), typed: typed))
                        }
                    }
                }
            }
        }
    }

    /// Development aid (RF_DEMO_INDEX_TYPE): the search field typed into once the index is ready.
    func demoIndexType(_ text: String, pick: Bool) {
        guard IndexService.shared.ready else {
            IndexService.shared.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.demoIndexType(text, pick: pick) }
            return
        }
        navBar.omnibar.begin(.filter)
        navBar.omnibar.field.stringValue = text
        updateDropdown(text)
        if pick { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.dropdown.demoPick() } }
    }

    /// Development aid (RF_DEMO_INDEX_PATH): the address bar typed into.
    func demoIndexPath(_ text: String) {
        guard IndexService.shared.ready else {
            IndexService.shared.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.demoIndexPath(text) }
            return
        }
        navBar.omnibar.begin(.path)
        navBar.omnibar.field.stringValue = text
        updatePathSuggestions(text)
    }

    /// The index's best matches under the search field while it is typed in.
    func updateDropdown(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard navBar.omnibar.mode == .filter, !q.isEmpty || searchOptions.hasCriteria, searchOptions.engine == .index, IndexService.shared.enabled, let window else {
            dropdown.close()
            return
        }
        guard IndexService.shared.ready else {
            IndexService.shared.start()
            dropdown.close()
            return
        }
        // inside the folder shown when the index holds it, else everywhere
        let scope: URL? = !tab.isPage && tab.url.isFileURL && IndexService.shared.canServe(tab.url) ? tab.url : nil
        let o = IndexService.shared.searchOptions(
            scope: scope, subfolders: searchOptions.subfolders, hidden: list.showHidden, matchCase: searchOptions.matchCase, limit: 40, fuzzy: true,
            kind: searchOptions.kind?.rawValue, exts: searchOptions.exts)
        let name = scope.map { FileManager.default.displayName(atPath: $0.path) } ?? ""
        IndexService.shared.search(NameTerms.splitTags(q)?.rest ?? q, channel: "dropdown", options: o) { [weak self] answer in
            guard let self, self.navBar.omnibar.mode == .filter else { return }
            let r = self.navBar.omnibar.convert(self.navBar.omnibar.bounds, to: nil)
            self.dropdown.show(answer, scopeName: name.isEmpty ? "" : String(localized: "in \(name)"))
            self.dropdown.place(under: window.convertToScreen(r), in: window)
        }
    }

    /// Searches from the filter box: Enter looks through the folder and every folder under it
    /// (or the folder only, by the search options); a text is not needed when criteria are set.
    func runSearch(_ query: String) {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty || searchOptions.hasCriteria else { return }
        let root = tab.searchSpec?.root ?? (tab.url.isFileURL ? tab.url : FileManager.default.homeDirectoryForCurrentUser)
        navigate(to: BrowserTab.searchURL(root: root, query: q, options: searchOptions.normalized))
    }

    /// Starts the search and shows what it finds as it finds it (four times a second).
    private func startSearch(_ t: BrowserTab, _ spec: (root: URL, query: String, options: SearchOptions), id: Int, live: Bool = false) {
        t.search?.cancel()
        t.liveIndex = false
        t.waitsForIndex = false
        t.searchHits = []
        t.searchDone = false
        t.searchWalkDone = false
        t.searchChecking = 0
        t.searchTruncated = false
        let pl = listFor(t) ?? list
        // "tag:red AND work", "tag:red OR blue NOT done" (Windows' tag query): Spotlight's tags.
        // A plain "tag:red report" (one term, no AND / OR / NOT) stays with the search below.
        if let expr = TagQuery.expression(spec.query), TagQuery.parse(expr).count > 1 || TagQuery.parse(expr).first?.0 == .not {
            t.searchPlan = nil
            t.search = nil
            let (column, ascending, first, hidden) = (pl.sortKey.sort, pl.ascending, pl.foldersFirst, pl.showHidden)
            let names = TagStore.all.map(\.name)
            let label = t.url.absoluteString
            Task.detached(priority: .userInitiated) {
                let paths = TagQuery.run(expr, under: spec.root.path, known: names)
                let f = Folder.gathered(label: label, paths: paths, column: column, ascending: ascending, foldersFirst: first, showHidden: hidden)
                await MainActor.run { [weak self] in
                    guard let self, t.loadID == id else { return }
                    t.folder = f
                    t.error = nil
                    t.searchWalkDone = true
                    t.searchDone = true
                    self.refreshPane(t)
                }
            }
            return
        }
        let plan = SearchPlan(text: spec.query, options: spec.options)
        t.searchPlan = plan
        let job: SearchRunning
        if plan.options.engine == .spotlight {
            guard let query = plan.spotlightQuery else {
                t.search = nil
                t.folder = nil
                t.error = (String(localized: "Type what to look for, or choose a kind, an extension or a tag in the search options."), false)
                refreshPane(t)
                return
            }
            job = SpotlightJob(root: spec.root, query: query, subfolders: plan.options.subfolders, includeHidden: pl.showHidden)
        } else if plan.options.engine == .index, IndexService.shared.canServe(spec.root), let handle = IndexService.shared.handle {
            // tags are checked on the hits, as for the walk
            let text = NameTerms.splitTags(spec.query)?.rest ?? spec.query
            let o = IndexService.shared.searchOptions(
                scope: spec.root, subfolders: plan.options.subfolders, hidden: pl.showHidden, matchCase: plan.options.matchCase, limit: IndexSearchJob.maxHits, fuzzy: false,
                kind: plan.options.kind?.rawValue, exts: plan.options.exts)
            job = IndexSearchJob(handle: handle, text: text, ctx: IndexService.shared.parseContext(), options: o)
            t.liveIndex = true
        } else {
            // the index is chosen but is still being built, or does not hold this folder: the folders are walked
            if plan.options.engine == .index {
                IndexService.shared.start()
                // asked again when the index is there (not when it is ready and just does not hold this folder)
                t.waitsForIndex = BrowserTab.waitsForIndex(engineIsIndex: true, served: false, indexReady: IndexService.shared.ready)
            }
            job = SearchJob.start(root: spec.root.path, query: plan.terms.rustText, includeHidden: pl.showHidden, subfolders: plan.options.subfolders)
        }
        t.search = job
        if !live, t.folder == nil || t.searchHits.isEmpty {
            t.folder = Folder.gathered(label: t.url.absoluteString, paths: [], column: pl.sortKey.sort, ascending: pl.ascending, foldersFirst: pl.foldersFirst, showHidden: pl.showHidden)
            t.error = nil
            refreshPane(t)
        }
        pollSearch(t, id: id)
    }

    /// The most hits a search keeps (counted after the tag and folder checks).
    private static let maxSearchHits = 50_000

    /// Hits are checked one batch after another, in the order they came.
    private static let hitCheckQueue = DispatchQueue(label: "rf-search-check", qos: .userInitiated)

    /// Takes what the walk found since the last look, four times a second until it is done. Tags and
    /// folders the Rust walk can't tell are checked on the disk in the background, so the walk is
    /// never held up by them and the main thread never waits for them.
    private func pollSearch(_ t: BrowserTab, id: Int) {
        guard t.loadID == id, let job = t.search else { return }
        // done first: what the walk adds before it says so is then in what `take` returns
        let done = job.isDone()
        let fresh = job.take()
        if done { t.searchWalkDone = true }
        if let plan = t.searchPlan, plan.needsHitCheck, plan.options.engine != .spotlight, !fresh.isEmpty {
            t.searchChecking += 1
            Self.hitCheckQueue.async { [weak self] in
                let kept = plan.checked(fresh)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        // a batch of an earlier search is not counted in this one
                        if t.loadID == id { t.searchChecking -= 1 }
                        self?.absorbSearch(t, id: id, fresh: kept)
                    }
                }
            }
        } else {
            absorbSearch(t, id: id, fresh: fresh)
        }
        guard !done else { return }
        // the index answers in milliseconds: look again soon
        DispatchQueue.main.asyncAfter(deadline: .now() + (job is IndexSearchJob ? 0.03 : 0.25)) { [weak self] in self?.pollSearch(t, id: id) }
    }

    /// Adds checked hits to the results and shows them; the search is finished when the walk is
    /// done and no batch is left to check.
    private func absorbSearch(_ t: BrowserTab, id: Int, fresh: [String]) {
        guard t.loadID == id, let job = t.search else { return }
        t.searchHits += fresh
        if t.searchHits.count >= Self.maxSearchHits {
            t.searchHits.removeLast(t.searchHits.count - Self.maxSearchHits)
            t.searchTruncated = true
            job.cancel()
        }
        let done = t.searchWalkDone && t.searchChecking == 0
        let count = t.searchHits.count
        if done, count == 0, let spotlight = job as? SpotlightJob, spotlight.notIndexed {
            t.folder = nil
            t.error = (String(localized: "Spotlight doesn’t index “\(spotlight.root)”, so it can’t search there. Choose the rustyfiles engine in the search options to look through it."), false)
            listFor(t)?.status.performance = ""
            t.searchDone = true
            refreshPane(t)
            return
        }
        let spotlight = job is SpotlightJob
        let walkedForIndex = t.searchPlan?.options.engine == .index && !(job is IndexSearchJob)
        if let l = listFor(t) {
            l.status.performance = done && t.searchTruncated
                ? String(localized: "Search stopped at \(count.formatted()) hits · narrow it to see the rest")
                : done
                ? (spotlight ? String(localized: "Spotlight search finished · \(count.formatted()) found") : Self.finishedText(job, count: count, walkedForIndex: walkedForIndex))
                : (spotlight
                    ? String(localized: "Searching with Spotlight… \(count.formatted()) found")
                    : job is IndexSearchJob
                    ? String(localized: "Searching the index…")
                    : String(localized: "Searching… \(count.formatted()) found in \(Int(job.foldersSeen()).formatted()) folders"))
        }
        // nothing new and nothing changed: the list stays as it is
        guard !fresh.isEmpty || (done && !t.searchDone) else { return }
        let paths = t.searchHits, label = t.url.absoluteString
        let pl = listFor(t) ?? list
        let (column, ascending, first, hidden) = (pl.sortKey.sort, pl.ascending, pl.foldersFirst, pl.showHidden)
        Task.detached(priority: .userInitiated) {
            let f = Folder.gathered(label: label, paths: paths, column: column, ascending: ascending, foldersFirst: first, showHidden: hidden)
            await MainActor.run { [weak self] in
                guard let self, t.loadID == id else { return }
                if let l = self.listFor(t), l.url == t.url {
                    t.selection = l.selectedNames
                    t.scrollY = l.scrollY
                }
                t.folder = f
                t.searchDone = done
                self.listFor(t)?.show(f, at: t.url, selecting: t.selection, scrollTo: t.scrollY, archive: nil)
            }
        }
    }

    /// The status line of a finished search by the index (with how the text was read) or by the walk.
    private static func finishedText(_ job: SearchRunning, count: Int, walkedForIndex: Bool) -> String {
        if let ij = job as? IndexSearchJob, let r = ij.result {
            if r.error == "regex" { return String(localized: "The regular expression is not valid") }
            // how the text was read goes right after the count, where a narrow window still shows it
            return QueryChips.isStructured(r.query)
                ? String(localized: "\(count.formatted()) found") + " · " + QueryChips.line(r.query)
                : String(localized: "Index search finished · \(count.formatted()) found")
        }
        if walkedForIndex { return String(localized: "The index is not ready for this folder, so the folders were searched · \(count.formatted()) found") }
        return String(localized: "Search finished · \(count.formatted()) found")
    }

    /// The archive is listed (or not): show the folder in it, or ask for its password.
    private func finishArchiveLoad(_ t: BrowserTab, place: ArchivePlace, opened: Result<Archive, Error>, triedPassword: Bool) {
        switch opened {
        case .success(let archive):
            ArchiveStore.store(archive, for: place.archive)
            if archive.hasFolder(inner: place.inner),
                let f = archive.folder(inner: place.inner, column: (listFor(t) ?? list).sortKey.sort, ascending: (listFor(t) ?? list).ascending, foldersFirst: (listFor(t) ?? list).foldersFirst, showHidden: (listFor(t) ?? list).showHidden)
            {
                t.folder = f
                t.error = nil
                t.archive = ArchiveView(place: place, archive: archive)
            } else {
                t.folder = nil
                t.archive = nil
                t.error = (String(localized: "“\(place.inner)” is not in “\(place.archive.lastPathComponent)”."), false)
            }
        case .failure(ArchiveError.PasswordNeeded):
            guard listFor(t) != nil else {
                t.needsListing = true
                return
            }
            if let pw = ArchiveStore.askPassword(for: place.archive, in: window, wrong: triedPassword) {
                ArchiveStore.setPassword(pw, for: place.archive)
                return load(t)
            }
            t.folder = nil
            t.archive = nil
            t.error = (String(localized: "“\(place.archive.lastPathComponent)” needs a password."), false)
        case .failure(let e):
            t.folder = nil
            t.archive = nil
            t.error = (String(localized: "“\(place.archive.lastPathComponent)” can’t be opened: \(e.localizedDescription)"), false)
        }
        refreshPane(t)
    }

    /// Move views of an unmounted volume to Home, including inactive tabs and the other pane.
    func volumeDidUnmount(_ volume: URL) {
        guard volume.isFileURL else { return }
        let mount = volume.standardizedFileURL.path
        guard mount != "/" else { return }
        func isOnVolume(_ url: URL) -> Bool {
            guard url.isFileURL else { return false }
            let path = url.standardizedFileURL.path
            return path == mount || path.hasPrefix(mount + "/")
        }
        func isAffected(_ t: BrowserTab) -> Bool {
            isOnVolume(t.diskRoot ?? t.searchSpec?.root ?? ArchivePlace.locate(t.url)?.archive ?? t.url)
        }
        var changed = false
        for t in tabs.flatMap({ [$0] + ($0.right.map { [$0] } ?? []) }) where isAffected(t) {
            t.search?.cancel()
            t.search = nil
            t.url = BrowserTab.homeURL
            t.folder = nil
            t.archive = nil
            t.error = nil
            t.selection = []
            t.scrollY = nil
            t.forward.removeAll()
            t.back.removeAll(where: isOnVolume)
            if t === tab { navBar.omnibar.end() }
            load(t)
            changed = true
        }
        if changed { refreshTabs() }
    }

    /// Failed ejects don't change the current location; successful unmounts notify all windows.
    func eject(_ volume: URL) {
        guard SidebarView.beginEject(volume) else { return }
        // The directory watcher holds an open descriptor that can prevent ejecting.
        watcher = nil
        Task.detached(priority: .userInitiated) {
            let result = Result { try NSWorkspace.shared.unmountAndEjectDevice(at: volume) }
            await MainActor.run { [weak self] in
                SidebarView.endEject(volume)
                switch result {
                case .success:
                    for controller in AppDelegate.shared.controllers { controller.volumeDidUnmount(volume) }
                    self?.watch()
                case .failure(let error):
                    self?.watch()
                    self?.showError(error.localizedDescription)
                }
            }
        }
    }

    /// Mounts a disk image and shows the disk (it also appears under Drives).
    func openDiskImage(_ url: URL) {
        Task.detached(priority: .userInitiated) {
            let result = Result { try DiskImages.attach(url) }
            await MainActor.run { [weak self] in
                switch result {
                case .success(let mount): self?.navigate(to: mount)
                case .failure(let e): self?.showError(e.localizedDescription)
                }
            }
        }
    }

    /// Lists the folder again in place: selection and scroll kept, or `names` selected.
    private func reload(selecting names: [String]? = nil, rename: Bool = false) {
        if let names, !names.isEmpty {
            tab.selection = names
            tab.scrollY = nil
        } else {
            tab.selection = list.selectedNames
        }
        pendingRename = rename
        load(tab, keepScroll: names?.isEmpty ?? true)
    }

    private func watch() {
        watcher = tab.isPage || !tab.url.isFileURL ? nil : DirectoryWatcher(url: tab.url) { [weak self] in self?.reload() }
    }

    private static func describe(_ error: Error, at url: URL) -> (text: String, needsAccess: Bool) {
        let name = FileManager.default.displayName(atPath: url.path)
        switch error as? FsError {
        case .NotFound:
            return (String(localized: "“\(name)” can’t be found."), false)
        case .PermissionDenied:
            return (String(localized: "rustyfiles can’t open “\(name)” because it doesn’t have permission. You can give it access in System Settings › Privacy & Security › Full Disk Access."), true)
        default:
            return (String(localized: "“\(name)” can’t be opened: \(error.localizedDescription)"), false)
        }
    }

    private func updateChrome() {
        if dual && AppSettings.dualPanePaths { root.needsLayout = true }
        navBar.back.isEnabled = !tab.back.isEmpty
        navBar.forward.isEnabled = !tab.forward.isEmpty
        navBar.up.isEnabled = !tab.isHome && (tab.isSettings || tab.isRecents || tab.isLarge || tab.isDuplicates || tab.tagName != nil || tab.smartFolder != nil || tab.searchSpec != nil || tab.diskRoot != nil || tab.url.path != "/")
        if tab.isSettings {
            navBar.omnibar.breadcrumb.segments = [BreadcrumbView.Segment(title: String(localized: "Settings"), url: BrowserTab.settingsURL)]
        } else if tab.isHome {
            navBar.omnibar.breadcrumb.segments = [BreadcrumbView.Segment(title: String(localized: "Home"), url: BrowserTab.homeURL)]
        } else if tab.isRecents || tab.isLarge || tab.isDuplicates {
            navBar.omnibar.breadcrumb.segments = [BreadcrumbView.Segment(title: String(localized: "Home"), url: BrowserTab.homeURL), BreadcrumbView.Segment(title: tab.info.title, url: tab.url)]
        } else if let tag = tab.tagName {
            navBar.omnibar.breadcrumb.segments = [BreadcrumbView.Segment(title: String(localized: "Tags"), url: BrowserTab.homeURL), BreadcrumbView.Segment(title: tag, url: tab.url)]
        } else if let s = tab.smartFolder {
            navBar.omnibar.breadcrumb.segments = BreadcrumbView.segments(for: s.deletingLastPathComponent()) + [BreadcrumbView.Segment(title: s.deletingPathExtension().lastPathComponent, url: tab.url)]
        } else if let r = tab.diskRoot {
            navBar.omnibar.breadcrumb.segments = BreadcrumbView.segments(for: r) + [BreadcrumbView.Segment(title: String(localized: "Disk usage"), url: tab.url)]
        } else if let s = tab.searchSpec {
            // the folder searched, then the search
            navBar.omnibar.breadcrumb.segments = BreadcrumbView.segments(for: s.root) + [BreadcrumbView.Segment(title: String(localized: "Search: “\(BrowserTab.searchLabel(s))”"), url: tab.url)]
        } else {
            navBar.omnibar.breadcrumb.segments = BreadcrumbView.segments(for: tab.url)
        }
        navBar.omnibar.currentPath = tab.isPage || !tab.url.isFileURL ? "" : tab.url.path
        sidebar.selectedURL = tab.url
        refreshSyncUI()
    }

    private func submitPath(_ text: String) {
        // "home" is the Home page, as on Windows
        if text.trimmingCharacters(in: .whitespaces).lowercased() == "home" { return goHome(nil) }
        // "@name": a folder alias (Files › Folder aliases), "@name/sub" goes inside it
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("@") {
            let parts = trimmed.dropFirst().split(separator: "/", maxSplits: 1).map(String.init)
            if let first = parts.first, let target = AppSettings.folderAliases[first] ?? AppSettings.folderAliases.first(where: { $0.key.lowercased() == first.lowercased() })?.value {
                return submitPath(parts.count > 1 ? target + "/" + parts[1] : target)
            }
        }
        let path = (text.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : tab.url.appendingPathComponent(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            // Files › Run programs from the address bar
            if AppSettings.addressCommands, !tab.isPage, AddressCommand.run(text, in: tab.url) { return }
            showError(String(localized: "“\(text)” can’t be found."))
            return
        }
        if isDir.boolValue {
            navigate(to: url)
        } else {
            navigate(to: url.deletingLastPathComponent(), selecting: url.lastPathComponent)
        }
    }

    func showError(_ text: String) {
        Log.write(text)
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = text
        alert.alertStyle = .warning
        alert.beginSheetModal(for: window)
    }

    // MARK: actions (menus, buttons, keys)

    @objc func goBack(_ sender: Any?) {
        guard let url = tab.back.popLast() else { return }
        let old = tab.url
        saveTabState()
        tab.forward.append(tab.url)
        tab.url = url
        tab.selection = []
        tab.scrollY = nil
        load(tab)
        refreshTabs()
        syncFollow(from: old)
    }

    @objc func goForward(_ sender: Any?) {
        guard let url = tab.forward.popLast() else { return }
        let old = tab.url
        saveTabState()
        tab.back.append(tab.url)
        tab.url = url
        tab.selection = []
        tab.scrollY = nil
        load(tab)
        refreshTabs()
        syncFollow(from: old)
    }

    @objc func goUp(_ sender: Any?) { goUp(sender, alwaysSelecting: false) }

    func goUp(_ sender: Any?, alwaysSelecting: Bool) {
        // Settings goes up to Home, as on Windows
        if tab.isSettings { return goHome(sender) }
        if tab.isHome { return }
        if tab.tagName != nil || tab.isRecents || tab.isLarge || tab.isDuplicates { return goHome(sender) }
        if let s = tab.smartFolder { return navigate(to: s.deletingLastPathComponent(), selecting: s.lastPathComponent) }
        // a search goes up to the folder it searched
        if let s = tab.searchSpec { return navigate(to: s.root) }
        if let r = tab.diskRoot { return navigate(to: r) }
        let parent = tab.url.deletingLastPathComponent()
        guard parent.path != tab.url.path else { return }
        navigate(to: parent, selecting: alwaysSelecting || AppSettings.upSelectsPrevious ? tab.url.lastPathComponent : nil)
    }

    @objc func goHome(_ sender: Any?) { navigate(to: BrowserTab.homeURL) }
    @objc func goHomeFolder(_ sender: Any?) { navigate(to: FileManager.default.homeDirectoryForCurrentUser) }
    @objc func goDocuments(_ sender: Any?) { go(.documentDirectory) }
    @objc func goDesktop(_ sender: Any?) { go(.desktopDirectory) }
    /// Go › Connect to Server…: a network share mounted and opened here.
    @objc func connectToServer(_ sender: Any?) {
        ConnectServer.ask(in: window) { [weak self] url in self?.navigate(to: url) }
    }
    @objc func goDownloads(_ sender: Any?) { go(.downloadsDirectory) }
    @objc func goApplications(_ sender: Any?) { navigate(to: URL(fileURLWithPath: "/Applications")) }

    private func go(_ dir: FileManager.SearchPathDirectory) {
        if let url = FileManager.default.urls(for: dir, in: .userDomainMask).first { navigate(to: url) }
    }

    @objc func refresh(_ sender: Any?) {
        if tab.isHome { return list.reloadHome() }
        reload()
    }
    @objc func openSelection(_ sender: Any?) { list.openSelected() }
    @objc func showPackageContents(_ sender: Any?) {
        if let url = list.selectedPackageURL { navigate(to: url) }
    }
    @objc func toggleHidden(_ sender: Any?) { AppSettings.showHidden.toggle() }
    @objc func toggleAllGroups(_ sender: Any?) { list.toggleAllGroups() }
    @objc func zoomIn(_ sender: Any?) { list.zoom(1) }
    /// Settings › Appearance › Interface scale, a step at a time (⌥⌘+, ⌥⌘−, ⌥⌘0).
    @objc func interfaceBigger(_ sender: Any?) { stepScale(1) }
    @objc func interfaceSmaller(_ sender: Any?) { stepScale(-1) }
    @objc func interfaceActual(_ sender: Any?) { AppSettings.interfacePercent = 100 }
    private func stepScale(_ d: Int) {
        let all = AppSettings.interfaceScales
        let i = all.firstIndex(of: AppSettings.interfacePercent) ?? all.firstIndex(of: 100)!
        AppSettings.interfacePercent = all[min(max(i + d, 0), all.count - 1)]
    }
    @objc func zoomOut(_ sender: Any?) { list.zoom(-1) }
    @objc func openSettings(_ sender: Any?) { navigate(to: BrowserTab.settingsURL) }
    func showSettingsPage(_ page: SettingsPage) { list.showSettings(page: page) }

    /// Development and self-test: the folders of the two panes, and whether Sync Browsing lost the other one.
    var paneFolders: (left: URL, right: URL?) { (tabs[active].url, tabs[active].right?.url) }
    var syncIsLost: Bool { tabs[active].syncLost }

    /// Development aid (RF_DEMO_DUAL=[vertical][,sync][,other=<folder>][,into=<name>]): a dual pane, one above
    /// the other with `vertical`; with `other` the right pane goes to that folder first; with `sync` Sync
    /// Browsing is on and the left pane then goes into its folder `into`, to show whether the right one follows.
    func demoDual(_ spec: String) {
        let parts = spec.split(separator: ",").map(String.init)
        AppSettings.paneArrangement = parts.contains("vertical") ? .stacked : .sideBySide
        AppSettings.syncBrowsing = false
        if !dual { toggleDualPane(nil) }
        if let other = parts.first(where: { $0.hasPrefix("other=") }) {
            navigate(to: URL(fileURLWithPath: String(other.dropFirst(6))))
        }
        guard parts.contains("sync") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
            AppSettings.syncBrowsing = true
            leftList.focus()
            focusPane(right: false)
            if let into = parts.first(where: { $0.hasPrefix("into=") }) {
                navigate(to: tab.url.appendingPathComponent(String(into.dropFirst(5))))
            }
        }
    }

    /// Development aid (RF_DEMO_SELECT=1,3): those rows selected, nothing else changed.
    func demoSelect(rows: [Int]) { list.table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false) }

    /// Development aid (RF_DEMO_VOLUMES): the pop-up of the icon at the start of the path.
    func demoVolumes() { navBar.omnibar.breadcrumb.popVolumes(at: NSRect(x: 0, y: 5, width: 22, height: 26)) }

    /// Development aid (RF_DEMO_PREVIEW): the pane open on `row`, the setting left as it was.
    func demoPreview(row: Int) {
        let was = UserDefaults.standard.bool(forKey: "previewShown")
        list.previewShown = true
        UserDefaults.standard.set(was, forKey: "previewShown")
        list.table.selectRowIndexes([row], byExtendingSelection: false)
    }

    /// Development aid (RF_DEMO_EDIT): the pane open on `row`, then its text file in the editor.
    func demoEdit(row: Int) {
        demoPreview(row: row)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.list.previewPane.demoEdit() }
        // RF_DEMO_EDIT_LEAVE=row: then another item is selected, which asks about the unsaved changes
        if let other = ProcessInfo.processInfo.environment["RF_DEMO_EDIT_LEAVE"].flatMap(Int.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                self?.list.table.selectRowIndexes([other], byExtendingSelection: false)
            }
        }
    }

    /// Development aid (RF_DEMO_RICH): presses things in the rich preview, in the pane or on Space's panel.
    func demoRich(_ spec: String) {
        if QuickLookPanel.shared.isVisible { QuickLookPanel.shared.stage.demo(spec) } else { list.previewPane.demoRich(spec) }
    }

    /// Development aid (RF_DEMO_QUICKLOOK=1 or 1,3): those rows selected and Space's panel open on them.
    func demoQuickLook(rows: [Int]) {
        list.table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
        QuickLookPanel.shared.present(owner: list)
    }

    /// Development aid (RF_DEMO_MENU): opens the list's menu as a right-click would.
    func demoMenu(item: Bool, rows: Int = 1) {
        if item { list.table.selectRowIndexes(IndexSet(0..<rows), byExtendingSelection: false) } else { list.table.deselectAll(nil) }
        let menu = list.contextMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 300, y: item ? 20 : 200), in: list.table)
    }

    /// Development aid (RF_DEMO_MENU=tools): the Tools menu of the menu bar, opened like a context menu.
    func demoToolsMenu() {
        guard let tools = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == String(localized: "Tools") })?.submenu,
            let copy = tools.copy() as? NSMenu
        else { return }
        // in a dual pane: the first item of each pane
        if isDualPane {
            leftList.table.selectRowIndexes([0], byExtendingSelection: false)
            rightList.table.selectRowIndexes([1], byExtendingSelection: false)
        } else {
            list.table.selectRowIndexes([0, 1], byExtendingSelection: false)
        }
        copy.popUp(positioning: nil, at: NSPoint(x: 300, y: 20), in: list.table)
    }

    /// Development aid (RF_DEMO_SIDEBAR_MENU): opens a sidebar menu.
    func demoSidebarMenu(_ which: String) { sidebar.demoMenu(which) }

    func openSettings(page: SettingsPage) {
        openSettings(nil)
        showSettingsPage(page)
    }

    // MARK: Status Center

    private lazy var statusPopover: NSPopover = {
        let p = NSPopover()
        p.behavior = .transient
        let v = StatusCenterView()
        let vc = NSViewController()
        vc.view = v
        v.onResize = { [weak p] size in p?.contentSize = size }
        p.contentViewController = vc
        p.contentSize = v.frame.size
        return p
    }()

    func toggleStatusCenter() {
        if statusPopover.isShown { return statusPopover.performClose(nil) }
        StatusCenter.shared.unseenFailure = false
        statusChanged()
        statusPopover.show(relativeTo: navBar.statusCenter.bounds, of: navBar.statusCenter, preferredEdge: .maxY)
    }

    /// The ☑ button: accent while something runs, ⚠ after a failure nobody has seen.
    @objc private func statusChanged() {
        let sc = StatusCenter.shared
        navBar.statusCenter.icon = sc.unseenFailure ? "circle-alert" : "list-checks"
        navBar.statusCenter.tint = { p in sc.unseenFailure ? p.danger : (sc.isBusy ? p.accent : p.text) }
        // a ring fills round the button while something runs
        navBar.statusCenter.ring = sc.isBusy ? (sc.overallProgress ?? 0) : nil
        navBar.statusCenter.iconSize = sc.isBusy ? 14 : 16
        navBar.statusCenter.needsDisplay = true
    }
    @objc func focusSearch(_ sender: Any?) { navBar.omnibar.mode == .filter ? navBar.omnibar.end() : navBar.omnibar.begin(.filter) }
    @objc func focusAddress(_ sender: Any?) { navBar.omnibar.begin(.path) }
    @objc func newFolder(_ sender: Any?) { list.newFolder() }
    @objc func cut(_ sender: Any?) { list.cutItems() }
    @objc func copy(_ sender: Any?) { list.copyItems() }
    @objc func paste(_ sender: Any?) { list.pasteItems() }
    @objc func duplicate(_ sender: Any?) { list.duplicateSelected() }

    /// The folder shown in the pane without the keyboard (dual pane), if it is a folder.
    var otherPaneURL: URL? {
        guard dual else { return nil }
        let other = rightActive ? leftList : rightList
        return other.url?.isFileURL == true && other.archiveIsNil ? other.url : nil
    }

    /// ⇧F5 / ⇧F6: the selection copied or moved into the other pane's folder.
    @objc func copyToOtherPane(_ sender: Any?) { toOtherPane(.copy) }
    @objc func moveToOtherPane(_ sender: Any?) { toOtherPane(.move) }
    private func toOtherPane(_ kind: Transfer.Kind) {
        guard let dest = otherPaneURL else { return }
        list.transfer(list.selectedURLs, into: dest, kind: kind, selectHere: false)
    }

    /// View › Sync Browsing: the other pane follows where this one goes (`SyncBrowsing`).
    @objc func toggleSyncBrowsing(_ sender: Any?) { AppSettings.syncBrowsing.toggle() }

    /// View › Panes One Above the Other: the dual pane's arrangement.
    @objc func togglePaneArrangement(_ sender: Any?) {
        AppSettings.paneArrangement = AppSettings.paneArrangement == .stacked ? .sideBySide : .stacked
    }

    /// F6: the keyboard goes to the other pane.
    @objc func switchPane(_ sender: Any?) {
        guard dual else { return }
        (rightActive ? leftList : rightList).focus()
    }
    @objc func rename(_ sender: Any?) { list.beginRename() }
    @objc func moveToTrash(_ sender: Any?) { list.trashSelected() }
    @objc func toggleQuickLook(_ sender: Any?) { list.toggleQuickLook() }
    @objc func showDetails(_ sender: Any?) { list.setViewMode(.details) }
    @objc func showTiles(_ sender: Any?) { list.setViewMode(.tiles) }
    @objc func showCards(_ sender: Any?) { list.setViewMode(.cards) }
    @objc func showListStyle(_ sender: Any?) { list.setViewMode(.list) }
    @objc func showColumns(_ sender: Any?) { list.setViewMode(.columns) }
    @objc func showGallery(_ sender: Any?) { list.setViewMode(.gallery) }

    /// Properties of the selection, or of the folder shown when nothing is selected (⌘I).
    @objc func showProperties(_ sender: Any?) { list.showProperties() }

    @objc func togglePreviewPane(_ sender: Any?) {
        list.togglePreviewPane(nil)
        // every window follows
        for c in AppDelegate.shared.controllers where c !== self { c.list.previewShown = list.previewShown }
    }

    @objc func toggleSidebar(_ sender: Any?) {
        sidebarShown.toggle()
        UserDefaults.standard.set(!sidebarShown, forKey: "sidebarHidden")
        root.needsLayout = true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let selected = !list.selectedNames.isEmpty
        switch item.action {
        case #selector(goBack(_:)): return !tab.back.isEmpty
        case #selector(goForward(_:)): return !tab.forward.isEmpty
        case #selector(goUp(_:)): return tab.url.path != "/"
        case #selector(showPackageContents(_:)): return list.selectedPackageURL != nil
        case #selector(openSelection(_:)), #selector(cut(_:)), #selector(BrowserWindowController.copy(_:) as (BrowserWindowController) -> (Any?) -> Void), #selector(moveToTrash(_:)),
            #selector(toggleQuickLook(_:)):
            return selected
        case #selector(rename(_:)): return !list.selectedNames.isEmpty && (list.archiveIsNil || list.archiveEditable)
        case #selector(addToShelf(_:)): return selected && list.archiveIsNil
        case #selector(toggleDualPane(_:)):
            item.state = dual ? .on : .off
            return true
        case #selector(toggleBookmarksBar(_:)):
            item.title = AppSettings.bookmarksBar ? String(localized: "Hide Bookmarks Bar") : String(localized: "Show Bookmarks Bar")
            return true
        case #selector(bookmarkThisFolder(_:)):
            return !tab.isPage && tab.url.isFileURL && !Bookmarks.contains(tab.url)
        case #selector(toggleShelf(_:)):
            item.title = list.shelfShown ? String(localized: "Hide Shelf") : String(localized: "Show Shelf")
            return true
        case #selector(paste(_:)): return list.folder != nil && (list.archiveIsNil ? FileListController.canPaste : list.archiveEditable && Clipboard.hasFiles)
        case #selector(duplicate(_:)): return selected && list.archiveIsNil && list.url?.isFileURL == true
        case #selector(copyToOtherPane(_:)), #selector(moveToOtherPane(_:)): return dual && selected && list.archiveIsNil && otherPaneURL != nil
        case #selector(switchPane(_:)): return dual
        case #selector(toggleSyncBrowsing(_:)):
            item.state = AppSettings.syncBrowsing ? .on : .off
            return true
        case #selector(togglePaneArrangement(_:)):
            item.state = AppSettings.paneArrangement == .stacked ? .on : .off
            return true
        case #selector(newFolder(_:)): return list.folder != nil
        case #selector(quickSelect(_:)): return list.folder != nil
        case #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)): return tabs.count > 1
        case #selector(reopenClosedTab(_:)): return !closedTabs.isEmpty
        case #selector(showDetails(_:)):
            item.state = list.viewMode == .details ? .on : .off
            return true
        case #selector(showTiles(_:)):
            item.state = list.viewMode == .tiles ? .on : .off
            return true
        case #selector(showCards(_:)):
            item.state = list.viewMode == .cards ? .on : .off
            return true
        case #selector(showListStyle(_:)):
            item.state = list.viewMode == .list ? .on : .off
            return true
        case #selector(showColumns(_:)):
            item.state = list.viewMode == .columns ? .on : .off
            return true
        case #selector(showGallery(_:)):
            item.state = list.viewMode == .gallery ? .on : .off
            return true
        case #selector(zoomIn(_:)), #selector(zoomOut(_:)): return !tab.isPage
        case #selector(toggleAllGroups(_:)): return list.groupsApply && !list.groupCounts.isEmpty
        case #selector(toggleHidden(_:)):
            item.state = AppSettings.showHidden ? .on : .off
            return true
        case #selector(showProperties(_:)): return list.archiveIsNil && list.url != nil
        case #selector(togglePreviewPane(_:)):
            item.title = list.previewShown ? String(localized: "Hide Preview") : String(localized: "Show Preview")
            return true
        case #selector(toggleSidebar(_:)):
            item.title = sidebarShown ? String(localized: "Hide Sidebar") : String(localized: "Show Sidebar")
            return true
        default: return devValidate(item) ?? macDevValidate(item) ?? true
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
