import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shared: AppDelegate { NSApp.delegate as! AppDelegate }

    /// Every open browser window. AppKit does not keep window controllers alive by itself.
    private(set) var controllers: [BrowserWindowController] = []

    /// New windows open the Home page, as on Windows.
    private var home: URL { BrowserTab.homeURL }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setShowSystemFiles(show: AppSettings.showSystemFiles)
        Updater.start()
        GlobalHotKey.apply()
        FavoritesSync.shared.launch()
        MountWatcher.start()
        // sizes and dates speak the interface's language ("bayt", decimal comma)
        setEnglish(on: !AppSettings.speaksTurkish)
        // with its own words where it has them: "Przed chwilą", "5 min temu", "1,50 MB"
        setFormatWords(language: Bundle.main.preferredLocalizations.first ?? "en",
                       now: String(localized: "just now"), minute: String(localized: "{n} min ago"),
                       hour: String(localized: "{n} h ago"), day: String(localized: "{n} d ago"))
        AppSettings.apply()
        // RF_NOFERRY (development): a second copy of the app must not join the network as this Mac
        if ProcessInfo.processInfo.environment["RF_NOFERRY"] == nil { FerryService.shared.startIfEnabled() }
        // RF_SELFTEST (development): copies, moves, undoes and redoes in a scratch folder, prints, quits
        if ProcessInfo.processInfo.environment["RF_SELFTEST"] != nil { return SelfTest.run() }
        // RF_PREVIEW_BENCH=csv=<file>;sqlite=<file> (development): times and memory of the big-file previews, prints, quits
        if let spec = ProcessInfo.processInfo.environment["RF_PREVIEW_BENCH"] { return PreviewBench.run(spec) }
        // RF_DEMO_FAVORITES=<folder> (development): the favorites become a demo set made in that folder
        // (groups, colours, one folder this Mac doesn't have); RF_DEMO_COLOUR colours the sidebar's icons
        if let dir = ProcessInfo.processInfo.environment["RF_DEMO_FAVORITES"] { FavoritesStore.shared.demo(in: URL(fileURLWithPath: dir)) }
        if ProcessInfo.processInfo.environment["RF_DEMO_COLOUR"] != nil { UserDefaults.standard.set(true, forKey: "sidebarColorIcons") }
        // RF_DEMO_SESSION=<name> (development): the first window's tabs, panes and layout saved as that session
        if let name = ProcessInfo.processInfo.environment["RF_DEMO_SESSION"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.controllers.first?.storeSession(named: name) }
        }
        // RF_DEMO_OPEN_SESSION=<name>[:<n>] (development): that saved session opened in a new window, then n
        // times the next tab
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_OPEN_SESSION"] {
            let parts = spec.split(separator: ":").map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let c = self?.controllers.first, let s = NamedSessions.all.first(where: { $0.name == parts[0] }) else { return }
                c.openNamedSession(s, inNewWindow: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    for _ in 0..<(parts.count > 1 ? Int(parts[1]) ?? 0 : 0) { self?.controllers.last?.selectNextTab(nil) }
                }
            }
        }
        // RF_DEMO_SIDEBAR_MENU=favorite|group|header|session (development): that sidebar menu opens by itself
        if let which = ProcessInfo.processInfo.environment["RF_DEMO_SIDEBAR_MENU"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.controllers.first?.demoSidebarMenu(which) }
        }
        // RF_DEMO_MENU=item|background (development): the list's menu opens by itself, to be looked at
        // RF_DEMO_PREVIEW=row (development): the preview pane open on that row, not remembered
        if let row = ProcessInfo.processInfo.environment["RF_DEMO_PREVIEW"].flatMap(Int.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.controllers.first?.demoPreview(row: row) }
        }
        // RF_DEMO_RICH=sort=2;find=x;choose=1;select=0:1-1:2;source;glyphs;chapter=1;page=2 (development): presses things in the
        // rich preview of the pane (after RF_DEMO_PREVIEW) or of Space's panel (after RF_DEMO_QUICKLOOK), 4 seconds in
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_RICH"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.controllers.first?.demoRich(spec) }
        }
        // RF_DEMO_QUICKLOOK=1 or 1,3 (development): those rows selected and Space's panel open on them
        if let rows = ProcessInfo.processInfo.environment["RF_DEMO_QUICKLOOK"] {
            let list = rows.split(separator: ",").compactMap { Int($0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.controllers.first?.demoQuickLook(rows: list) }
        }
        // RF_DEMO_THEN=row (development): 5 seconds in, that row is selected (the pane is already open by then)
        if let row = ProcessInfo.processInfo.environment["RF_DEMO_THEN"].flatMap(Int.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.controllers.first?.demoSelect(rows: [row]) }
        }
        // RF_DEMO_EDIT=row (development): the preview pane open on that row, and its text file in the editor;
        // RF_DEMO_COMMENT=text also writes that Finder comment on the row's item first
        if let row = ProcessInfo.processInfo.environment["RF_DEMO_EDIT"].flatMap(Int.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.controllers.first?.demoEdit(row: row) }
        }
        // RF_DEMO_PROPS=path[:page] (development): a Properties window on that path
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_PROPS"] {
            let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                PropertiesWindow.show([URL(fileURLWithPath: parts[0])], page: parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
            }
        }
        // (RF_DEMO_MENU=pair: two items selected, for the Compare entry; =tools: the Tools menu of the menu bar)
        if let which = ProcessInfo.processInfo.environment["RF_DEMO_MENU"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                if which == "tools" { return self?.controllers.first?.demoToolsMenu() ?? () }
                self?.controllers.first?.demoMenu(item: which == "item" || which == "pair", rows: which == "pair" ? 2 : 1)
            }
        }
        // RF_DEMO_COMMIT=<message> (development): the Commit sheet over the first window, which is in a Git repository
        if let message = ProcessInfo.processInfo.environment["RF_DEMO_COMMIT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.controllers.first?.list.showCommitSheet(message: message) }
        }
        // RF_DEMO_TOOLS=1|run|output (development): the example command-line tools added if there are none;
        // run: the first one runs on the first two items of the folder and the Status Center opens;
        // output: the same, with the output window
        if let mode = ProcessInfo.processInfo.environment["RF_DEMO_TOOLS"] {
            if ToolStore.tools.isEmpty { ToolStore.tools = ToolEditor.examples }
            if mode == "run" || mode == "output" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let c = self?.controllers.first, let tool = ToolStore.tools.first else { return }
                    c.list.table.selectRowIndexes([0, 1], byExtendingSelection: false)
                    c.list.runTool(tool)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if mode == "output", let card = StatusCenter.shared.cards.first { ToolOutputWindow.show(card) } else { c.toggleStatusCenter() }
                    }
                }
            }
        }
        // RF_DEMO_QSELECT=<text>[|select|add|deselect][;<text>|…] (development): Quick Select open with that text
        // typed; with an action it is applied too, and the next step follows
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_QSELECT"] {
            let steps = spec.split(separator: ";").map { $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init) }
            for (i, step) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8 + Double(i) * 0.8) { [weak self] in
                    guard let c = self?.controllers.first else { return }
                    QuickSelectPanel.show(over: c)
                    QuickSelectPanel.demoType(step[0])
                    if step.count > 1 { QuickSelectPanel.demoApply(step[1]) }
                }
            }
        }
        // RF_DEMO_SEARCH_MENU (development): the search field open with its options menu
        if ProcessInfo.processInfo.environment["RF_DEMO_SEARCH_MENU"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in self?.controllers.first?.demoSearchMenu() }
        }
        // RF_DEMO_LAYOUT (development): the Layout flyout open
        if ProcessInfo.processInfo.environment["RF_DEMO_LAYOUT"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let list = self?.controllers.first?.list else { return }
                LayoutFlyout.show(from: list.commandBar.view, list: list)
            }
        }
        // RF_DEMO_SHORTCUTS=<text> (development): the Keyboard Shortcuts window, with that typed into its search field ("-": nothing)
        if let text = ProcessInfo.processInfo.environment["RF_DEMO_SHORTCUTS"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { ShortcutsWindow.demo(text == "-" ? "" : text) }
        }
        // RF_DEMO_CLIPBOARD=<count>[,cut] (development): the status bars say that many files are on the clipboard
        // (the real clipboard is left alone)
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_CLIPBOARD"] {
            let parts = spec.split(separator: ",").map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                ClipboardMonitor.shared.demo(ClipboardInfo(count: Int(parts[0]) ?? 3, isCut: parts.contains("cut")))
            }
        }
        // RF_DEMO_CLOUD=<name>:<cloud|down|up>[,…] (development): those items of the first window's folder carry a cloud
        // badge (nothing is read from or written to any cloud)
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_CLOUD"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                var states: [String: CloudStatus] = [:]
                for pair in spec.split(separator: ",") {
                    let kv = pair.split(separator: ":", maxSplits: 1).map(String.init)
                    guard kv.count == 2 else { continue }
                    states[kv[0]] = ["down": .downloading, "up": .uploading, "ok": .downloaded][kv[1]] ?? .cloudOnly
                }
                self?.controllers.first?.list.demoCloud(states)
            }
        }
        // RF_DEMO_HD=<link> (development): installs the first add-on of RF_ADDONS_MANIFEST, downloads
        // the link into RF_DEMO_HD_DIR with HyperDownload, prints how it ended and quits
        if let link = ProcessInfo.processInfo.environment["RF_DEMO_HD"], let dir = ProcessInfo.processInfo.environment["RF_DEMO_HD_DIR"] {
            Task.detached {
                do {
                    let info = try Addons.list()[0]
                    try Addons.install(info) { _, _ in }
                    print("installed:", Addons.installed(info.id).map { "\($0.version) \($0.program.path)" } ?? "no")
                } catch { print("install failed:", error.localizedDescription); exit(1) }
                await MainActor.run {
                    HyperDownload.download(.link(link), into: URL(fileURLWithPath: dir))
                    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                        MainActor.assumeIsolated {
                            guard let c = StatusCenter.shared.cards.last, c.state != .running else { return }
                            print("download:", c.state, c.done, "of", c.total)
                            exit(c.state == .done ? 0 : 1)
                        }
                    }
                }
            }
        }
        // RF_DEMO_FOLD=all|<group title> (development): every group folded, or that one
        if let fold = ProcessInfo.processInfo.environment["RF_DEMO_FOLD"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let list = self?.controllers.first?.list else { return }
                if fold == "all" { list.toggleAllGroups() } else { list.toggleGroup(fold) }
            }
        }
        // RF_DEMO_GO=<path> (development): the list scrolled to its end, then that place opened
        if let go = ProcessInfo.processInfo.environment["RF_DEMO_GO"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let c = self?.controllers.first else { return }
                let rows = c.list.table.numberOfRows
                if rows > 0 { c.list.table.scrollRowToVisible(rows - 1) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { c.navigate(to: URL(fileURLWithPath: go)) }
            }
        }
        // RF_DEMO_DUAL=[vertical][,sync][,other=<folder>][,into=<name>] (development): the window in dual pane (with
        // the panes one above the other, Sync Browsing on and the left pane going into a folder; see demoDual)
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_DUAL"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.controllers.first?.demoDual(spec) }
        }
        // RF_DEMO_SELECT=1,3 (development): those rows of the list selected
        if let rows = ProcessInfo.processInfo.environment["RF_DEMO_SELECT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.controllers.first?.demoSelect(rows: rows.split(separator: ",").compactMap { Int($0) })
            }
        }
        // RF_DEMO_VOLUMES (development): the pop-up of the icon at the start of the path, open
        if ProcessInfo.processInfo.environment["RF_DEMO_VOLUMES"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.controllers.first?.demoVolumes() }
        }
        // RF_DEMO_THEME=<theme name>[:dark|:light] (development): the windows in that predefined theme, not remembered
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_THEME"] {
            let parts = spec.split(separator: ":").map(String.init)
            if let entry = ThemeStore.builtins().first(where: { $0.name == parts[0] }) {
                ThemeStore.previewLook = parts.count > 1 ? parts[1] == "dark" : nil
                ThemeStore.preview = entry.file
            }
        }
        // RF_DEMO_THEME_EDITOR=new|<theme name>[:dark|:light] (development): the theme editor, open
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_THEME_EDITOR"] {
            let parts = spec.split(separator: ":").map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                ThemeEditor.show(ThemeStore.all().first { $0.name == parts[0] })
            }
            // RF_DEMO_THEME_SAVE=<name>,<#accent> (development): then the editor saves the theme under that name
            if let save = ProcessInfo.processInfo.environment["RF_DEMO_THEME_SAVE"]?.split(separator: ",").map(String.init), save.count == 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { ThemeEditor.demoSave(name: save[0], accent: save[1]) }
            }
        }
        // RF_DEMO_SHELF (development): the shelf pane open
        if ProcessInfo.processInfo.environment["RF_DEMO_SHELF"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.controllers.first?.toggleShelf(nil) }
        }
        // RF_DEMO_BULK=folder (development): bulk rename for the files in that folder
        if let dir = ProcessInfo.processInfo.environment["RF_DEMO_BULK"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                let urls = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().map { URL(fileURLWithPath: dir).appendingPathComponent($0) }
                BulkRenameSheet.show(urls, over: self?.controllers.first?.window) { _ in }
            }
        }
        // RF_DEMO_APPDELETER=<path to .app> (development): the App Deleter sheet for that app, over the first
        // window; RF_DEMO_APPDELETER_LIBRARY=<folder> looks in that folder as ~/Library (and its "System" folder as
        // /Library), RF_DEMO_APPDELETER_TEAM=<id> stands in for the app's team. Nothing is moved unless the sheet is used
        if let app = ProcessInfo.processInfo.environment["RF_DEMO_APPDELETER"] {
            let env = ProcessInfo.processInfo.environment
            let roots = env["RF_DEMO_APPDELETER_LIBRARY"].map {
                AppFinder.Roots(user: URL(fileURLWithPath: $0), system: URL(fileURLWithPath: $0).appendingPathComponent("System"))
            } ?? .real
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                AppDeleter.review([URL(fileURLWithPath: app)], over: self?.controllers.first?.window, roots: roots, team: env["RF_DEMO_APPDELETER_TEAM"]) { _ in }
            }
        }
        // RF_DEMO_RENAME=folder[:conflict] (development): the bulk rename for the files in that
        // folder with several rules filled in (a replacement, a case, a date taken, a sequence
        // number, text); with ":conflict" rules that make two names the same, a name with a
        // forbidden character and a metadata field the files do not have
        if var dir = ProcessInfo.processInfo.environment["RF_DEMO_RENAME"] {
            let conflict = dir.hasSuffix(":conflict")
            if conflict { dir.removeLast(":conflict".count) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                let urls = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().map { URL(fileURLWithPath: dir).appendingPathComponent($0) }
                var replace = RenameRule(.replace)
                replace.find = "IMG_"
                replace.replacement = "Trip "
                var date = RenameRule(.addDate)
                date.dateSource = .taken
                date.position = .start
                var sequence = RenameRule(.addSequence)
                sequence.position = .end
                sequence.digits = 3
                var text = RenameRule(.addText)
                text.text = "-web"
                text.position = .end
                var upper = RenameRule(.changeCase)
                upper.caseStyle = .sentence
                var rules = [replace, upper, date, sequence, text]
                if conflict {
                    var colon = RenameRule(.replace)
                    colon.find = "2490"
                    colon.replacement = "a:b"
                    var digits = RenameRule(.replace)
                    digits.find = "_(\\d+)"
                    digits.replacement = ""
                    digits.regex = true
                    var album = RenameRule(.metadata)
                    album.meta = .album
                    rules = [album, colon, digits]
                }
                BulkRenameSheet.show(urls, over: self?.controllers.first?.window, preset: RenamePreset(name: "Demo", rules: rules)) { _ in }
            }
        }
        // RF_INDEX_ROOTS=<folder>[:<folder>…] and RF_INDEX_DIR=<folder> (development): the file-name index scans those folders and
        // keeps itself there, and starts at launch; the index otherwise starts at first use
        if ProcessInfo.processInfo.environment["RF_INDEX_ROOTS"] != nil { IndexService.shared.start() } else { IndexService.shared.startIfBuilt() }
        // RF_DEMO_SAVED=<name>|<text>|<folder>[;…] (development): these searches are the saved searches of the sidebar
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_SAVED"] {
            SavedSearches.all = []
            for item in spec.split(separator: ";") {
                let p = item.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard p.count == 3 else { continue }
                var o = SearchOptions()
                o.engine = .index
                SavedSearches.add(name: p[0], url: BrowserTab.searchURL(root: URL(fileURLWithPath: p[2]), query: p[1], options: o))
            }
        }
        // RF_DEMO_INDEX_TYPE=<text>[|pick] (development): the search field typed into, with the index's results under it
        // (one picked with |pick); RF_DEMO_INDEX_PATH=<text>: the address bar typed into, with the folders offered for it
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_INDEX_TYPE"] {
            let parts = spec.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.controllers.first?.demoIndexType(parts[0], pick: parts.count > 1) }
        }
        if let text = ProcessInfo.processInfo.environment["RF_DEMO_INDEX_PATH"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.controllers.first?.demoIndexPath(text) }
        }
        // RF_DEMO_DUPES=1 (development): the second copy of the first group is the one that stays
        if ProcessInfo.processInfo.environment["RF_DEMO_DUPES"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.controllers.first?.list.demoDuplicates() }
        }
        // RF_DEMO_PALETTE=all|folders|tabs[:query] (development): the command palette, typed into
        if let spec = ProcessInfo.processInfo.environment["RF_DEMO_PALETTE"] {
            let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let c = self?.controllers.first else { return }
                CommandPalette.show(parts[0] == "tabs" ? .tabs : parts[0] == "folders" ? .folders : .all, over: c)
                if parts.count > 1 { CommandPalette.demoType(parts[1]) }
            }
        }
        if ProcessInfo.processInfo.environment["RF_DEMO_STATUS"] != nil {
            StatusCenter.demo()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.controllers.first?.toggleStatusCenter()
            }
        }
        // RF_DEMO_CONFLICT=file|folder, RF_DEMO_ERROR, RF_DEMO_QUEUE, RF_DEMO_LOG (development): a real transfer on
        // scratch files whose question, queue or Log window is there to be looked at (TransferDemo)
        let demo = ProcessInfo.processInfo.environment
        if let which = demo["RF_DEMO_CONFLICT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { TransferDemo.conflict(which) }
        }
        if demo["RF_DEMO_ERROR"] != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { TransferDemo.failure() } }
        if demo["RF_DEMO_QUEUE"] != nil {
            TransferDemo.queue()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.controllers.first?.toggleStatusCenter() }
        }
        if demo["RF_DEMO_LOG"] != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { TransferDemo.log() } }
        // RF_DEMO_HISTORY=<scratch folder> (development, with RF_HISTORY): operations on scratch files recorded over the
        // last days, and the History window over them
        if let dir = demo["RF_DEMO_HISTORY"] { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { HistoryDemo.show(in: URL(fileURLWithPath: dir)) } }
        NotificationCenter.default.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                Palette.invalidate()
                NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "accent"])
            }
        }
        NSApp.mainMenu = MainMenu.make()
        DefaultFileManager.listenForReveal()
        // Settings › File organizer: automatic rules watch their folders
        if ProcessInfo.processInfo.environment["RF_NOFERRY"] == nil { Organizer.watch() }
        if controllers.isEmpty {
            // RF_START (development): a folder to open, or a file to open its folder with it selected
            let env = ProcessInfo.processInfo.environment["RF_START"]
            if let env, env.hasPrefix("settings") {
                let wc = openWindow(at: home)
                wc.openSettings(nil)
                let page = env.split(separator: ":").dropFirst().first.map(String.init) ?? ""
                if let p = SettingsPage.allCases.first(where: { "\($0)" == page }) { wc.showSettingsPage(p) }
                // RF_DEMO_SETTINGS_SEARCH=<text> (development): typed into the settings search
                if let q = ProcessInfo.processInfo.environment["RF_DEMO_SETTINGS_SEARCH"] { wc.list.demoSettingsSearch(q) }
            } else if let env, ["recents", "large", "duplicates"].contains(env) {
                // RF_START=recents|large|duplicates: the index's lists
                openWindow(at: env == "recents" ? BrowserTab.recentsURL : env == "large" ? BrowserTab.largeURL : BrowserTab.duplicatesURL)
            } else if let env, env.hasPrefix("diskusage:") {
                // RF_START=diskusage:<folder>
                openWindow(at: BrowserTab.diskUsageURL(URL(fileURLWithPath: String(env.dropFirst("diskusage:".count)))))
            } else if let env, env.hasPrefix("search:") {
                // RF_START=search:<folder>:<query>
                let parts = env.split(separator: ":", maxSplits: 2).map(String.init)
                // RF_DEMO_SEARCH_OPTS=spotlight,content|both,flat,kind=image,ext=pdf,tag=Red (development): the search's options
                var options = SearchOptions()
                for item in (ProcessInfo.processInfo.environment["RF_DEMO_SEARCH_OPTS"] ?? "").split(separator: ",") {
                    let kv = item.split(separator: "=", maxSplits: 1).map(String.init)
                    switch kv[0] {
                    case "spotlight": options.engine = .spotlight
                    case "index": options.engine = .index
                    case "content": options.scope = .content
                    case "both": options.scope = .both
                    case "flat": options.subfolders = false
                    case "kind": options.kind = kv.count > 1 ? SearchKind(rawValue: kv[1]) : nil
                    case "ext": if kv.count > 1 { options.exts.append(kv[1]) }
                    case "tag": if kv.count > 1 { options.tags.append(kv[1]) }
                    default: break
                    }
                }
                openWindow(at: BrowserTab.searchURL(root: URL(fileURLWithPath: parts[1]), query: parts.count > 2 ? parts[2] : "", options: options.normalized))
            } else if let start = env.map(URL.init(fileURLWithPath:)) {
                application(NSApp, open: [start])
            } else {
                openAtStart()
            }
        }
        NSApp.activate()
        MacDevDemo.schedule(self)
        DemoShot.schedule()
        DemoShot.scheduleInProcess()
        if let path = ProcessInfo.processInfo.environment["RF_SNAPSHOT"] {
            snapshotAndQuit(to: path)
        }
    }

    /// Development aid: `RF_SNAPSHOT=out.png` draws the first window into a PNG after it has
    /// settled, then quits (for checking the layout without screen-recording permission;
    /// glass and vibrancy are not drawn this way).
    private func snapshotAndQuit(to path: String) {
        // RF_SNAPSHOT_DELAY (seconds) waits longer, RF_DEMO_SPEED runs the speed test first
        if ProcessInfo.processInfo.environment["RF_DEMO_SPEED"] != nil { SpeedTest.shared.run() }
        let delay = Double(ProcessInfo.processInfo.environment["RF_SNAPSHOT_DELAY"] ?? "") ?? 2
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // a window over the first one (the command palette) is drawn instead when there is one
            let main = self?.controllers.first?.window
            // RF_SNAPSHOT_POPOVER: the popover open over the window instead
            let popover = ProcessInfo.processInfo.environment["RF_SNAPSHOT_POPOVER"] != nil ? NSApp.windows.first { $0.className.contains("Popover") && $0.isVisible } : nil
            // RF_SNAPSHOT_TITLE: the window whose title holds that text instead (Properties)
            let titled = ProcessInfo.processInfo.environment["RF_SNAPSHOT_TITLE"].flatMap { t in NSApp.windows.first { $0.isVisible && $0.title.contains(t) } }
            let shown = titled ?? popover ?? main?.attachedSheet ?? main?.childWindows?.last ?? main
            guard let view = shown?.contentView?.superview,
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            // a sheet left open would hold the quit back
            if let sheet = main?.attachedSheet { main?.endSheet(sheet) }
            DispatchQueue.main.async { exit(0) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        saveSession()
        FerryService.shared.stop()
    }

    // MARK: sessions (General › When rustyfiles starts)

    private var restoring = false

    /// Remembers the windows and their tabs (for "Continue where you left off"); a window that
    /// closes while others stay leaves the session.
    func saveSession() {
        // development copies (RF_NOFERRY) leave the owner's session alone
        guard !restoring, ProcessInfo.processInfo.environment["RF_NOFERRY"] == nil else { return }
        Sessions.save(controllers.map {
            let rights = $0.tabRights
            let histories = $0.tabHistories, rightHistories = $0.tabRightHistories
            return Sessions.Window(tabs: $0.tabAddresses, active: $0.activeTab, rights: rights.contains { !$0.isEmpty } ? rights : nil,
                                   rightActive: $0.rightPaneActive ? true : nil,
                                   histories: histories.contains { !$0.isEmpty } ? histories : nil,
                                   rightHistories: rightHistories.contains { !$0.isEmpty } ? rightHistories : nil)
        })
    }

    /// The first windows, as General › When rustyfiles starts says.
    private func openAtStart() {
        switch AppSettings.startup {
        case .resume:
            let windows = Sessions.last().filter { !$0.tabs.compactMap(Sessions.url).isEmpty }
            guard !windows.isEmpty else { openWindow(at: home); return }
            restoring = true
            for w in windows {
                openWindow(at: home).restore(
                    w.tabs, active: w.active, rights: w.rights, rightActive: w.rightActive ?? false,
                    histories: w.histories, rightHistories: w.rightHistories)
            }
            restoring = false
            saveSession()
        case .pages:
            let pages = AppSettings.startupPages
            if pages.compactMap(Sessions.url).isEmpty { openWindow(at: home) } else { openWindow(at: home).restore(pages, active: 0) }
        case .home:
            openWindow(at: home)
        }
    }

    /// The window in front (or the first one).
    var frontController: BrowserWindowController? {
        (NSApp.keyWindow?.windowController as? BrowserWindowController) ?? (NSApp.mainWindow?.windowController as? BrowserWindowController)
            ?? controllers.first
    }

    /// Unsaved text edited in a preview pane: asks before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // comments being typed are written (ending the edit does that)
        NSApp.windows.forEach { _ = $0.makeFirstResponder(nil) }
        return PreviewPane.confirmDiscardingEdits() ? .terminateNow : .terminateCancel
    }

    /// Advanced › Keep running when the last window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !AppSettings.keepRunning }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openWindow(at: home) }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// Folders dropped on the Dock icon or opened with `open -a rustyfiles <folder>`.
    func application(_ application: NSApplication, open urls: [URL]) {
        // several folders at once (a selection opened from Finder, `open -a rustyfiles a b`)
        // open as tabs of one window, as the Windows app does with its command line (125);
        // ones that are gone are passed over
        var target: BrowserWindowController?
        for url in urls {
            // the rustyfiles command's links (rustyfiles://search?…)
            if !url.isFileURL {
                _ = handleLink(url)
                continue
            }
            if SmartFolder.isSmartFolder(url) {
                openWindow(at: SmartFolder.url(url))
                continue
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let asFolder = isDir.boolValue || (isArchive(path: url.path) && AppSettings.archivesAsFolders)
            guard asFolder else {
                openWindow(at: url.deletingLastPathComponent(), selecting: url.lastPathComponent)
                continue
            }
            if let t = target {
                t.openTab(url, activate: true)
            } else if !AppSettings.externalInNewWindow, let front = frontController {
                // General › Folders opened from other apps open in a new window; off: a tab
                front.openTab(url, activate: true)
                front.window?.makeKeyAndOrderFront(nil)
                target = front
            } else {
                target = openWindow(at: url)
            }
        }
    }

    // MARK: windows

    @discardableResult
    func openWindow(at url: URL, selecting name: String? = nil) -> BrowserWindowController {
        let wc = makeController(at: url, selecting: name)
        wc.showWindow(nil)
        return wc
    }

    /// A controller kept alive until its window closes; the caller shows it.
    func makeController(at url: URL, selecting name: String? = nil) -> BrowserWindowController {
        let wc = BrowserWindowController(url: url, selecting: name)
        wc.onClose = { [weak self] closed in
            guard let self else { return }
            self.controllers.removeAll { $0 === closed }
            // the last window closing keeps its tabs for the next start
            if !self.controllers.isEmpty { self.saveSession() }
        }
        controllers.append(wc)
        return wc
    }

    @objc func newWindow(_ sender: Any?) {
        let key = NSApp.keyWindow?.windowController as? BrowserWindowController
        openWindow(at: key?.current ?? home)
    }

    /// Window › Log: what rustyfiles did and what failed.
    @objc func showLog(_ sender: Any?) { LogWindow.show() }
    @objc func showHistory(_ sender: Any?) { HistoryWindow.show() }

    /// rustyfiles › Check for Updates…: a look now, its answer shown; a downloaded version
    /// offers the restart at once.
    @objc func checkForUpdates(_ sender: Any?) {
        if Updater.ready != nil { Updater.restart() } else { Updater.check(manual: true) }
    }
}
