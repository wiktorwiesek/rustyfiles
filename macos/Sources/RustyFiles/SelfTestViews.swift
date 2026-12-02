import AppKit

/// Development aid (RF_SELFTEST): the Gallery's stepping, the spring loader's timer logic, the clipboard
/// indicator's pasteboard reading, the Tags sort, the shortcuts listing with a changed shortcut, the colour presets
/// (both looks, tint on and off), the sessions' back / forward stacks, the cloud states and the book covers.
@MainActor
enum ViewsSelfTest {
    typealias Check = (Bool, String) -> Void

    private static func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }

    static func run(root: URL, _ check: Check) {
        let fm = FileManager.default
        let work = root.appendingPathComponent("views", isDirectory: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        gallery(work, check)
        spring(check)
        clipboard(work, check)
        tagSort(work, check)
        shortcuts(check)
        presets(check)
        history(work, check)
        cloud(work, check)
        books(work, check)
    }

    // MARK: Gallery

    private static func gallery(_ work: URL, _ check: Check) {
        let fm = FileManager.default
        let dir = work.appendingPathComponent("gallery", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"] { fm.createFile(atPath: dir.appendingPathComponent(n).path, contents: Data(n.utf8)) }
        let up = NSUpArrowFunctionKey, down = NSDownArrowFunctionKey, left = NSLeftArrowFunctionKey, right = NSRightArrowFunctionKey
        check(GalleryStep.target(from: 2, key: right, count: 5) == 3 && GalleryStep.target(from: 2, key: left, count: 5) == 1, "Gallery: right and left step one item")
        check(GalleryStep.target(from: 2, key: down, count: 5) == 3 && GalleryStep.target(from: 2, key: up, count: 5) == 1, "Gallery: down and up step too")
        check(GalleryStep.target(from: 4, key: right, count: 5) == 4 && GalleryStep.target(from: 0, key: left, count: 5) == 0, "Gallery: the ends stop the steps")
        check(GalleryStep.target(from: nil, key: right, count: 5) == 0 && GalleryStep.target(from: nil, key: left, count: 5) == 4, "Gallery: with nothing selected the first key picks an end")
        check(GalleryStep.target(from: 2, key: NSHomeFunctionKey, count: 5) == 0 && GalleryStep.target(from: 2, key: NSEndFunctionKey, count: 5) == 4, "Gallery: Home and End")
        check(GalleryStep.target(from: 2, key: Int(("x" as UnicodeScalar).value), count: 5) == nil && GalleryStep.target(from: nil, key: right, count: 0) == nil, "Gallery: other keys and an empty folder are not steps")

        guard let folder = try? Folder.open(path: dir.path, column: .name, ascending: true, foldersFirst: true, showHidden: false) else {
            return check(false, "a scratch folder opens for the Gallery test")
        }
        let list = FileListController()
        list.show(folder, at: dir, selecting: [])
        list.setViewMode(.gallery)
        check(list.viewMode == .gallery && list.viewMode.isGrid && ViewMode.allCases.last == .gallery, "Gallery is the sixth layout, after Columns")
        check(list.selectedNames == ["a.txt"], "Gallery: entering it selects the first item (\(list.selectedNames))")
        check(list.galleryPreview.url?.lastPathComponent == "a.txt", "Gallery: the big picture shows the selected item")
        check(list.galleryMove(key: right) && list.selectedNames == ["b.txt"], "Gallery: → moves to the next item (\(list.selectedNames))")
        check(list.galleryMove(key: NSEndFunctionKey) && list.selectedNames == ["e.txt"] && list.galleryPreview.url?.lastPathComponent == "e.txt", "Gallery: End goes to the last item and the picture follows")
        check(list.galleryMove(key: right) && list.selectedNames == ["e.txt"], "Gallery: → at the end stays")
        check(list.galleryMove(key: left) && list.galleryMove(key: up) && list.selectedNames == ["c.txt"], "Gallery: ← and ↑ step back")
        check(!list.galleryMove(key: Int(("q" as UnicodeScalar).value)), "Gallery: a letter is not a Gallery key")
        // keys as the keyboard sends them: arrows carry .numericPad and .function, Home / End .function
        func press(_ key: Int, _ flags: NSEvent.ModifierFlags) -> Bool {
            let chars = String(Character(UnicodeScalar(key)!))
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                           characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 0)
            else { return false }
            return list.handleKey(e)
        }
        let arrow: NSEvent.ModifierFlags = [.numericPad, .function]
        _ = list.galleryMove(key: NSHomeFunctionKey)
        check(press(down, arrow) && list.selectedNames == ["b.txt"], "Gallery: a real ↓ key event (with .numericPad and .function) steps (\(list.selectedNames))")
        check(press(NSEndFunctionKey, [.function]) && list.selectedNames == ["e.txt"], "Gallery: a real End key event goes to the last item")
        check(press(up, arrow.union(.capsLock)) && list.selectedNames == ["d.txt"], "Gallery: caps lock does not stop the arrows")
        check(!press(right, arrow.union(.command)) && list.selectedNames == ["d.txt"], "Gallery: ⌘→ is not a step")
        // the strip along the bottom, the big picture above it
        list.card.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        list.card.layoutSubtreeIfNeeded()
        let strip = list.tiles.enclosingScrollView?.frame ?? .zero
        check(!list.galleryPreview.isHidden && list.galleryPreview.frame.maxY <= strip.minY + 0.5 && strip.height > 100 && strip.height < 200 && list.galleryPreview.frame.height > 200,
              "Gallery: the picture lies above a strip of thumbnails (strip \(Int(strip.height)) high, picture \(Int(list.galleryPreview.frame.height)))")
        list.setViewMode(.tiles)
        list.card.layoutSubtreeIfNeeded()
        check(list.galleryPreview.isHidden && list.selectedNames == ["d.txt"], "Gallery: leaving it hides the picture and keeps the selection")
    }

    // MARK: spring-loaded folders

    private static func spring(_ check: Check) {
        var opened: [Int] = []
        var point = NSPoint(x: 100, y: 100)
        var over = true, held = true, on = true
        let s = SpringLoader<Int>(open: { opened.append($0) }, stillOver: { _ in over })
        s.delay = { 0.05 }
        s.enabled = { on }
        s.pointer = { point }
        s.dragging = { held }
        func move() { point.x += 20 }

        s.hover(1)
        check(s.target == 1 && opened.isEmpty, "spring: resting on a folder starts the countdown, nothing opens at once")
        spin(0.3) { opened == [1] }
        check(opened == [1], "spring: a folder the drag rests on opens after the delay (\(opened))")
        s.hover(2)
        spin(0.2)
        check(opened == [1] && s.target == nil, "spring: a pointer that has not moved does not dive into the next folder")
        move()
        s.hover(2)
        spin(0.3) { opened == [1, 2] }
        check(opened == [1, 2], "spring: once the pointer has moved, the next folder springs (\(opened))")
        move()
        s.hover(3)
        s.hover(nil)
        spin(0.2)
        check(opened == [1, 2] && s.target == nil, "spring: leaving the folder before the delay cancels it")
        s.hover(4)
        s.cancel()
        spin(0.2)
        check(opened == [1, 2], "spring: cancel (Escape, the drag leaving) stops the countdown")
        s.hover(5)
        s.hover(6)
        spin(0.3) { opened.count == 3 }
        check(opened == [1, 2, 6], "spring: moving to another folder starts the count again (\(opened))")
        move()
        held = false
        s.hover(7)
        spin(0.2)
        check(opened == [1, 2, 6], "spring: the button let go (the drag ended unnoticed) opens nothing")
        held = true
        over = false
        move()
        s.hover(8)
        spin(0.2)
        check(opened == [1, 2, 6], "spring: a pointer that left the folder opens nothing")
        over = true
        on = false
        move()
        s.hover(9)
        spin(0.2)
        check(opened == [1, 2, 6] && s.target == nil, "spring: turned off in Settings, nothing springs")
    }

    // MARK: clipboard indicator

    private static func clipboard(_ work: URL, _ check: Check) {
        let fm = FileManager.default
        let pb = NSPasteboard(name: NSPasteboard.Name("rustyfiles.selftest.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        var urls: [URL] = []
        for n in ["x1.txt", "x2.txt", "x3.txt"] {
            let u = work.appendingPathComponent(n)
            fm.createFile(atPath: u.path, contents: Data("x".utf8))
            urls.append(u)
        }
        pb.clearContents()
        check(ClipboardInfo.read(from: pb, cutChangeCount: nil) == nil, "clipboard indicator: nothing on the pasteboard, no indicator")
        pb.writeObjects(urls as [NSURL])
        check(ClipboardInfo.read(from: pb, cutChangeCount: nil) == ClipboardInfo(count: 3, isCut: false), "clipboard indicator: three copied files are counted")
        check(ClipboardInfo.read(from: pb, cutChangeCount: pb.changeCount) == ClipboardInfo(count: 3, isCut: true), "clipboard indicator: a pasteboard still at the cut's change count is a cut")
        let cutCount = pb.changeCount
        pb.clearContents()
        pb.writeObjects([urls[0]] as [NSURL])
        check(ClipboardInfo.read(from: pb, cutChangeCount: cutCount) == ClipboardInfo(count: 1, isCut: false), "clipboard indicator: something else put there since is a plain copy")
        pb.clearContents()
        pb.setString("just text", forType: .string)
        check(ClipboardInfo.read(from: pb, cutChangeCount: nil) == nil, "clipboard indicator: text is not files")
        check(ClipboardInfo(count: 1, isCut: true).title == "Cut: 1 item" && ClipboardInfo(count: 3, isCut: false).title == "Copied: 3 items", "clipboard indicator: its words")
    }

    // MARK: Tags sort

    private static func tagSort(_ work: URL, _ check: Check) {
        let rows = [
            TagSort.Row(isDir: false, tags: []), TagSort.Row(isDir: false, tags: ["Zeta"]),
            TagSort.Row(isDir: false, tags: ["Alpha"]), TagSort.Row(isDir: false, tags: ["Beta", "Alpha"]),
            TagSort.Row(isDir: false, tags: []), TagSort.Row(isDir: true, tags: ["Zeta"]),
        ]
        let rowNames = ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "dir"]
        func names(_ order: [Int]) -> [String] { order.map { rowNames[$0] } }
        check(names(TagSort.order(rows, ascending: true, foldersFirst: true)) == ["dir", "a.txt", "e.txt", "c.txt", "d.txt", "b.txt"],
              "Tags sort: untagged first, then tag lists alphabetically, ties by name, folders first (\(names(TagSort.order(rows, ascending: true, foldersFirst: true))))")
        check(names(TagSort.order(rows, ascending: false, foldersFirst: true)) == ["dir", "b.txt", "d.txt", "c.txt", "a.txt", "e.txt"], "Tags sort: descending reverses the tags, not the name tie-break")
        check(names(TagSort.order(rows, ascending: true, foldersFirst: false)) == ["a.txt", "e.txt", "c.txt", "d.txt", "b.txt", "dir"], "Tags sort: folders mixed in when Folders first is off")
        check(names(TagSort.order(rows, ascending: true, foldersFirst: true)).contains("d.txt") && TagSort.order(rows, ascending: true, foldersFirst: true).count == rows.count,
              "Tags sort: the order lists every row once")

        // on real files: the header's Tags column sorts the list
        let fm = FileManager.default
        let dir = work.appendingPathComponent("tagsort", isDirectory: true)
        try? fm.createDirectory(at: dir.appendingPathComponent("folder1"), withIntermediateDirectories: true)
        for n in ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"] { fm.createFile(atPath: dir.appendingPathComponent(n).path, contents: Data("x".utf8)) }
        for (n, tags) in ["b.txt": ["Zeta"], "c.txt": ["Alpha"], "d.txt": ["Beta", "Alpha"]] {
            var u = dir.appendingPathComponent(n)
            try? (u as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
            u.removeAllCachedResourceValues()
        }
        guard let folder = try? Folder.open(path: dir.path, column: .name, ascending: true, foldersFirst: true, showHidden: false) else {
            return check(false, "a scratch folder opens for the Tags sort test")
        }
        check(ListColumn.tags.sortable && ListColumn.tags.startsAscending, "Tags sort: the Tags column can be sorted by, untagged first")
        let list = FileListController()
        list.show(folder, at: dir, selecting: [])
        func order() -> [String] { (0..<Int(list.folder?.count() ?? 0)).compactMap { list.folder?.item(row: UInt32($0))?.name } }
        list.sort(by: .tags, ascending: true)
        let want = ["folder1", "a.txt", "e.txt", "c.txt", "d.txt", "b.txt"]
        spin(10) { order() == want }
        check(order() == want, "Tags sort: the list is in tag order once the tags are read (\(order()))")
        list.sort(by: .tags, ascending: false)
        let down = ["folder1", "b.txt", "d.txt", "c.txt", "a.txt", "e.txt"]
        spin(5) { order() == down }
        check(order() == down, "Tags sort: clicking again reverses it (\(order()))")
        list.sort(by: .name, ascending: true)
        check(order() == ["folder1", "a.txt", "b.txt", "c.txt", "d.txt", "e.txt"], "Tags sort: back to the name order")
        // the tag dots: the tagged files' tags are read; untagged ones (no extended attribute at all) are passed over
        if AppSettings.tagDots {
            spin(5) { list.tagNames(of: "d.txt") == ["Beta", "Alpha"] }
            check(list.tagNames(of: "b.txt") == ["Zeta"] && list.tagNames(of: "d.txt") == ["Beta", "Alpha"] && list.tagNames(of: "a.txt").isEmpty,
                  "Tag dots: the tags of the tagged files are read, the untagged ones have none (\(list.tagNames(of: "b.txt")), \(list.tagNames(of: "d.txt")))")
        }
        // a row order that is not a permutation is ignored
        folder.reorder(rows: [0, 0, 1])
        folder.reorder(rows: [0, 1, 2, 3, 4, 99])
        check(order() == ["folder1", "a.txt", "b.txt", "c.txt", "d.txt", "e.txt"], "Tags sort: a row order that is not a permutation changes nothing")
        let n = UInt32(folder.count())
        folder.reorder(rows: Array((0..<n).reversed()))
        check(order().first == "e.txt" && order().last == "folder1", "Tags sort: a permutation reorders the rows")
    }

    // MARK: shortcuts window

    private static func shortcuts(_ check: Check) {
        let key = "shortcuts"
        let saved = UserDefaults.standard.data(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            NSApp.mainMenu = MainMenu.make()
        }
        UserDefaults.standard.removeObject(forKey: key)
        let plain = ShortcutsListing.entries()
        func entry(_ title: String, in entries: [ShortcutsListing.Entry]) -> ShortcutsListing.Entry? { entries.first { $0.title == title } }
        check(entry("Details", in: plain)?.keys == "⌘1" && entry("Gallery", in: plain)?.keys == "⌘6" && entry("Gallery", in: plain)?.menu == "View",
              "shortcuts window: the View menu's Gallery has ⌘6, Details ⌘1 (\(entry("Gallery", in: plain)?.keys ?? "-"))")
        check(plain.map(\.menu).contains("File") && plain.map(\.menu).contains("Help") && entry("Keyboard Shortcuts", in: plain)?.keys == "⌘/", "shortcuts window: every menu is listed, Help's ⌘/ among them")
        check(entry("Quit rustyfiles", in: plain) != nil && entry("Hide rustyfiles", in: plain) != nil, "shortcuts window: the system's own commands are listed too")
        check(plain.filter { $0.title == "Zoom In" }.count == 1, "shortcuts window: the hidden ⌘= twin of Zoom In is not listed twice")
        check(!plain.contains { $0.changed }, "shortcuts window: nothing is marked changed to begin with")
        // a customised shortcut shows
        Shortcuts.overrides = ["showDetails:": Shortcuts.Combo(key: "9", mods: NSEvent.ModifierFlags([.command, .option]).rawValue)]
        let custom = ShortcutsListing.entries()
        check(entry("Details", in: custom)?.keys == "⌥⌘9" && entry("Details", in: custom)?.changed == true, "shortcuts window: a shortcut changed in Settings shows its new keys, marked (\(entry("Details", in: custom)?.keys ?? "-"))")
        check(entry("Tiles", in: custom)?.keys == "⌘2" && entry("Tiles", in: custom)?.changed == false, "shortcuts window: the others keep theirs")
        Shortcuts.overrides = ["showDetails:": Shortcuts.Combo(key: "", mods: 0)]
        check(entry("Details", in: ShortcutsListing.entries())?.keys == "", "shortcuts window: a shortcut taken away shows no keys")
        Shortcuts.overrides = ["showDetails:": Shortcuts.Combo(key: "9", mods: NSEvent.ModifierFlags([.command, .option]).rawValue)]
        // search
        let rows = ShortcutsListing.rows(custom, matching: "galler")
        check(rows == [.header("View"), .entry(entry("Gallery", in: custom)!)], "shortcuts window: a search narrows the list under its menu's header (\(rows.count) rows)")
        check(ShortcutsListing.rows(custom, matching: "⌥⌘9").contains(.entry(entry("Details", in: custom)!)), "shortcuts window: the keys can be searched for, the customised ones")
        check(ShortcutsListing.rows(custom, matching: "view tiles").contains(.entry(entry("Tiles", in: custom)!)) && ShortcutsListing.rows(custom, matching: "nosuchcommand").isEmpty, "shortcuts window: every word must match, no match no rows")
        let all = ShortcutsListing.rows(custom, matching: "")
        check(all.filter { if case .header = $0 { true } else { false } }.count >= 7, "shortcuts window: no search lists every menu under its header")
    }

    // MARK: colour presets

    private static func presets(_ check: Check) {
        let names = ["Graphite", "Blue", "Green", "Purple", "Sand", "Teal", "Rose", "Amber", "Slate", "Sage", "Coral", "Plum", "Ice", "Midnight", "Catppuccin", "Dracula", "Tokyo Night"]
        check(ColorPresets.all.map(\.name) == names, "colour presets: Strata's seventeen themes, in its order")
        let builtins = ThemeStore.builtins()
        check(names.allSatisfy { n in builtins.contains { $0.name == n && $0.builtin } } && builtins.count == 4 + names.count, "colour presets: they are predefined themes next to the four that were (\(builtins.count))")
        for p in ColorPresets.all {
            let f = ColorPresets.file(p)
            check(f.dark.count == ThemeKey.allCases.count && f.light.count == ThemeKey.allCases.count && f.tintable, "preset \(p.name): both looks set all \(ThemeKey.allCases.count) colours")
        }
        // the published schemes keep their own surfaces
        let dracula = ThemeStore.entry("builtin:Dracula")?.file
        check(dracula?.dark[.contentBg] == RGBA(hex: "#282a36") && dracula?.light[.contentBg] == RGBA(hex: "#fffbeb") && dracula?.dark[.accent] == RGBA(hex: "#ff79c6"), "preset Dracula: its published colours (Dracula dark, Alucard light)")
        let tokyo = ThemeStore.entry("builtin:Tokyo Night")?.file
        check(tokyo?.dark[.sidebarBg] == RGBA(hex: "#16161e") && tokyo?.light[.selection] == RGBA(hex: "#b7c1e3"), "preset Tokyo Night: its published colours")
        // a seed theme: surfaces light in light, dark in dark, tinted by the seed
        let blue = ThemeStore.entry("builtin:Blue")?.file
        check((blue?.light[.contentBg]?.luminance ?? 0) > 0.6 && (blue?.dark[.contentBg]?.luminance ?? 1) < 0.15, "preset Blue: light surfaces in the light look, dark ones in the dark look")
        check(RGBA.contrast(blue!.dark[.text]!, blue!.dark[.contentBg]!) >= 7 && RGBA.contrast(blue!.light[.text]!, blue!.light[.contentBg]!) >= 7, "preset Blue: text reads on the file list in both looks")
        let graphite = ThemeStore.entry("builtin:Graphite")?.file
        let g = graphite!.light[.contentBg]!
        check(g.r == g.g && g.g == g.b, "preset Graphite: neutral grey surfaces")
        check(ThemeStore.entry("builtin:Blue")?.title == "Blue" && ThemeStore.entry("builtin:Tokyo Night")?.title == "Tokyo Night", "colour presets: their names in the list")

        // applying one: palette colours in both looks; Tint the window off keeps only the accent and the selection
        let keptTint = UserDefaults.standard.object(forKey: "themeTint")
        let keptFolder = UserDefaults.standard.object(forKey: "themeFolder")
        defer {
            if let keptTint { UserDefaults.standard.set(keptTint, forKey: "themeTint") } else { UserDefaults.standard.removeObject(forKey: "themeTint") }
            if let keptFolder { UserDefaults.standard.set(keptFolder, forKey: "themeFolder") } else { UserDefaults.standard.removeObject(forKey: "themeFolder") }
            ThemeStore.preview = nil
            Palette.invalidate()
        }
        func palette(dark: Bool) -> Palette {
            let v = NSView()
            v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            return Palette.of(v)
        }
        AppSettings.themeTint = true
        AppSettings.themeFolder = "builtin:Dracula"
        Palette.invalidate()
        check(RGBA(palette(dark: true).contentBg) == RGBA(hex: "#282a36") && RGBA(palette(dark: false).contentBg) == RGBA(hex: "#fffbeb"), "applying Dracula: the file list takes its dark and its light colour")
        check(RGBA(palette(dark: true).accent) == RGBA(hex: "#ff79c6") && palette(dark: true).sidebarBg != nil, "applying Dracula: the accent and the sidebar band too")
        AppSettings.themeTint = false
        Palette.invalidate()
        let plainDark = Palette.standard(dark: true), plainLight = Palette.standard(dark: false)
        check(RGBA(palette(dark: true).contentBg) == RGBA(plainDark.contentBg) && RGBA(palette(dark: false).contentBg) == RGBA(plainLight.contentBg) && palette(dark: true).sidebarBg == nil,
              "Tint the window off: the surfaces stay the app's own in both looks")
        check(RGBA(palette(dark: true).accent) == RGBA(hex: "#ff79c6") && RGBA(palette(dark: true).selection) == RGBA(hex: "#734668") && RGBA(palette(dark: false).selection) == RGBA(hex: "#ebc8c8"),
              "Tint the window off: the accent and the selection still take the theme's colour")
        // a custom theme is not affected by the switch
        var custom = ThemeFile(dark: [.contentBg: RGBA(hex: "#112233")!], light: [.contentBg: RGBA(hex: "#EEDDCC")!])
        ThemeStore.preview = custom
        Palette.invalidate()
        check(RGBA(palette(dark: true).contentBg) == RGBA(hex: "#112233"), "Tint the window off: a theme of your own still applies in full")
        custom.tintable = true
        check(custom == ThemeFile(dark: [.contentBg: RGBA(hex: "#112233")!], light: [.contentBg: RGBA(hex: "#EEDDCC")!]), "a preset flag is not part of what makes two themes equal")
    }

    // MARK: back / forward stacks in sessions

    private static func history(_ work: URL, _ check: Check) {
        let fm = FileManager.default
        var dirs: [URL] = []
        for n in ["h1", "h2", "h3", "h4", "h5"] {
            let d = work.appendingPathComponent(n, isDirectory: true)
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            dirs.append(d)
        }
        let gone = work.appendingPathComponent("gone-folder").path
        let wc = BrowserWindowController(url: dirs[0])
        let h0 = PaneHistory(back: [dirs[1].path, gone, dirs[2].path], forward: [dirs[3].path])
        let hr = PaneHistory(back: [dirs[4].path], forward: [])
        wc.restore([dirs[0].path, dirs[1].path], active: 0, rights: [dirs[2].path, ""], histories: [h0, PaneHistory()], rightHistories: [hr, PaneHistory()])
        check(wc.tabHistories[0] == h0 && wc.tabHistories[1].isEmpty,
              "session history: a tab's Back and Forward stacks come back as saved, with no look at the disk for each step (\(wc.tabHistories[0].back.count) back)")
        check(wc.tabRightHistories[0] == hr && wc.tabRightHistories[1].isEmpty, "session history: so does the right pane's, and a tab with one pane has none")
        // the stacks keep working: a move goes on from them
        wc.navigate(to: dirs[4])
        check(wc.tabHistories[0].back == h0.back + [dirs[0].path] && wc.tabHistories[0].forward.isEmpty, "session history: a restored stack takes the next move, the forward stack ends")
        wc.goBack(nil)
        spin(0.3)
        check(wc.tabHistories[0].forward == [dirs[4].path] && wc.tabHistories[0].back == h0.back, "session history: Back leads on through restored folders")
        wc.close()

        // what is saved is bounded, and reads back
        let many = (0..<150).map { _ in dirs[1].path }
        let tab = BrowserTab(url: dirs[0])
        PaneHistory(back: many, forward: many).apply(to: tab)
        check(tab.back.count == PaneHistory.limit && tab.forward.count == PaneHistory.limit, "session history: at most \(PaneHistory.limit) steps each way")
        tab.back = (0..<150).map { dirs[$0 % dirs.count] }
        let saved = PaneHistory(of: tab)
        check(saved.back.count == PaneHistory.limit && saved.back.last == dirs[149 % dirs.count].path && saved.back.first == dirs[50 % dirs.count].path, "session history: the newest steps are the ones kept")
        let window = Sessions.Window(tabs: [dirs[0].path], active: 0, histories: [h0], rightHistories: nil)
        let again = try? JSONDecoder().decode(Sessions.Window.self, from: JSONEncoder().encode(window))
        check(again?.histories == [h0] && again?.rightHistories == nil, "session history: it round-trips through the saved session")
        let old = try? JSONDecoder().decode(Sessions.Window.self, from: Data(#"{"tabs":["/tmp"],"active":0}"#.utf8))
        check(old?.histories == nil && old?.tabs == ["/tmp"], "session history: a session saved before histories still reads")
    }

    // MARK: cloud states

    private static func cloud(_ work: URL, _ check: Check) {
        check(CloudStatus.ubiquitous(downloading: true, uploading: false, status: .notDownloaded, uploaded: true) == .downloading, "cloud: downloading wins")
        check(CloudStatus.ubiquitous(downloading: false, uploading: true, status: .current, uploaded: false) == .uploading, "cloud: uploading next")
        check(CloudStatus.ubiquitous(downloading: false, uploading: false, status: .notDownloaded, uploaded: true) == .cloudOnly, "cloud: not downloaded is only in the cloud")
        check(CloudStatus.ubiquitous(downloading: false, uploading: false, status: .current, uploaded: false) == .waitingToUpload, "cloud: here, not uploaded yet, waits to upload")
        check(CloudStatus.ubiquitous(downloading: false, uploading: false, status: .current, uploaded: true) == .downloaded, "cloud: here and uploaded is downloaded")
        check(CloudStatus.provider(flags: UInt32(SF_DATALESS)) == .providerOnly && CloudStatus.provider(flags: 0) == .local, "cloud: a File Provider file without content (dataless) is a placeholder")
        check(CloudStatus.cloudOnly.showsBadge && CloudStatus.downloading.showsBadge && !CloudStatus.downloaded.showsBadge && !CloudStatus.local.showsBadge, "cloud: only items that are not here carry the badge")
        check(CloudStatus.cloudOnly.label == "Only in the cloud" && CloudStatus.providerOnly.isPlaceholder && CloudStatus.uploading.isActive && !CloudStatus.cloudOnly.isActive, "cloud: labels and kinds")
        let urls = ["a", "b", "c", "d"].map { URL(fileURLWithPath: "/x/\($0)") }
        let states: [String: CloudStatus] = ["a": .cloudOnly, "b": .providerOnly, "c": .downloaded, "d": .uploading]
        let lookup: (URL) -> CloudStatus? = { states[$0.lastPathComponent] }
        check(CloudActions.downloadable(urls, status: lookup).map(\.lastPathComponent) == ["a", "b"], "cloud: Download Now is offered for the placeholders")
        check(CloudActions.removable(urls, status: lookup).map(\.lastPathComponent) == ["c"], "cloud: Remove Download only for what is here and in the cloud (not one still uploading)")
        check(CloudStatus.read(folder: work, names: ["gallery"]).isEmpty && !CloudStatus.isCloudFolder(work), "cloud: an ordinary folder costs one check and shows no badges")
        check(CloudStatus.read(work.appendingPathComponent("gallery")) == nil, "cloud: an ordinary file is not a cloud item")
    }

    // MARK: book covers

    private static func books(_ work: URL, _ check: Check) {
        check(BookCover.firstPage(["pages/10.jpg", "pages/2.jpg", "__MACOSX/pages/1.jpg", "pages/notes.txt", "pages/9.png"]) == "pages/2.jpg", "covers: a comic's first page is the first image, page 2 before page 10, macOS junk left out")
        check(BookCover.firstPage(["a.txt", "b/"]) == nil, "covers: no image, no cover")
        let container = #"<?xml version="1.0"?><container><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#
        check(BookCover.opfPath(inContainer: container) == "OEBPS/content.opf", "covers: the package file is named in container.xml")
        let opf = #"""
            <package><metadata><meta name="cover" content="cov"/></metadata><manifest>
            <item id="c1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="cov" href="images/the%20cover.jpg" media-type="image/jpeg"/></manifest></package>
            """#
        check(BookCover.coverPath(inPackage: opf, at: "OEBPS/content.opf") == "OEBPS/images/the cover.jpg", "covers: the manifest item the cover meta names (\(BookCover.coverPath(inPackage: opf, at: "OEBPS/content.opf") ?? "-"))")
        let opf3 = #"<package><manifest><item id="x" href="a.png" media-type="image/png"/><item id="y" properties="cover-image" href="../c.png" media-type="image/png"/></manifest></package>"#
        check(BookCover.coverPath(inPackage: opf3, at: "OEBPS/content.opf") == "c.png", "covers: the item marked cover-image, a path with .. made plain")
        let opfByName = #"<package><manifest><item id="x" href="a.png" media-type="image/png"/><item id="book-cover" href="cover1.jpg" media-type="image/jpeg"/></manifest></package>"#
        check(BookCover.coverPath(inPackage: opfByName, at: "content.opf") == "cover1.jpg", "covers: failing that, an image with cover in its name")

        // real zips (made with the system's zip): a comic and an epub
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: "/usr/bin/zip") else { return }
        func png(_ shade: CGFloat, _ size: Int) -> Data {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor(white: shade, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: size, height: size).fill()
            NSGraphicsContext.restoreGraphicsState()
            return rep.representation(using: .png, properties: [:])!
        }
        let dir = work.appendingPathComponent("books", isDirectory: true)
        try? fm.createDirectory(at: dir.appendingPathComponent("cbz"), withIntermediateDirectories: true)
        let first = png(0.2, 64), second = png(0.8, 64)
        try? second.write(to: dir.appendingPathComponent("cbz/page10.png"))
        try? first.write(to: dir.appendingPathComponent("cbz/page2.png"))
        func zip(_ out: String, _ args: [String], in cwd: URL) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            p.arguments = ["-q", "-X", "-r", dir.appendingPathComponent(out).path] + args
            p.currentDirectoryURL = cwd
            try? p.run()
            p.waitUntilExit()
        }
        zip("comic.cbz", ["page10.png", "page2.png"], in: dir.appendingPathComponent("cbz"))
        check(BookCover.imageData(for: dir.appendingPathComponent("comic.cbz")) == first, "covers: a CBZ gives its first page (deflated or stored, byte for byte)")
        // an epub: the mimetype stored first, the package file naming the cover
        let book = dir.appendingPathComponent("epub", isDirectory: true)
        try? fm.createDirectory(at: book.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: book.appendingPathComponent("OEBPS/images"), withIntermediateDirectories: true)
        try? "application/epub+zip".write(to: book.appendingPathComponent("mimetype"), atomically: true, encoding: .utf8)
        try? container.write(to: book.appendingPathComponent("META-INF/container.xml"), atomically: true, encoding: .utf8)
        try? opf.write(to: book.appendingPathComponent("OEBPS/content.opf"), atomically: true, encoding: .utf8)
        let cover = png(0.5, 96)
        try? cover.write(to: book.appendingPathComponent("OEBPS/images/the cover.jpg"))
        zip("book.epub", ["mimetype", "META-INF", "OEBPS"], in: book)
        check(BookCover.imageData(for: dir.appendingPathComponent("book.epub")) == cover, "covers: an EPUB gives the image its package file names")
        if let z = try? ZipArchive(url: dir.appendingPathComponent("comic.cbz")), let e = z.entry(named: "page2.png") {
            check((try? z.read(e, limit: BookCover.imageLimit).data) == first && (try? z.read(e, limit: 100)) == nil, "covers: an entry bigger than the limit is not unpacked")
        } else {
            check(false, "covers: the scratch comic opens as a zip")
        }
        check(!BookCover.isDataless(dir.appendingPathComponent("comic.cbz")) && BookCover.isDataless(dir.appendingPathComponent("no-such-book.cbz")), "covers: a file with its content here is read, one without is left to Quick Look")
        check(BookCover.imageData(for: dir.appendingPathComponent("cbz/page2.png")) == nil && (try? ZipArchive(url: dir.appendingPathComponent("cbz/page2.png"))) == nil, "covers: a file that is not a zip has none")
    }
}
