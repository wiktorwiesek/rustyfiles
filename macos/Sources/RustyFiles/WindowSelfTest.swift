import AppKit

/// Self-test (RF_SELFTEST) of the window features: theme files, themes and their contrast, Sync
/// Browsing's folder mapping, the dual pane's geometry and its remembered arrangement, the mouse's
/// side buttons, and a dual pane window driven the way the menus and buttons drive it.
extension SelfTest {
    private static func rgba(_ hex: String) -> RGBA { RGBA(hex: hex)! }

    static func windowChecks(_ root: URL, then done: @escaping () -> Void) {
        // a self-test never writes the user's folder history, themes or recent places
        setenv("RF_NOFERRY", "1", 1)
        let fm = FileManager.default
        let themes = root.appendingPathComponent("themes")
        setenv("RF_THEMES_DIR", themes.path, 1)

        themeChecks(themes)
        syncMappingChecks()
        paneChecks()

        // 20. the mouse's side buttons: 4 is Back, 5 is Forward, nothing else is ours
        check(MouseNav.isBack(button: 3) == true && MouseNav.isBack(button: 4) == false, "mouse buttons 4 and 5 are Back and Forward")
        check(MouseNav.isBack(button: 0) == nil && MouseNav.isBack(button: 1) == nil && MouseNav.isBack(button: 2) == nil,
              "the left, right and middle buttons are not Back or Forward")

        // a dual pane window: L has sub1/inner and sub2, R has sub1 and other (no inner)
        let l = root.appendingPathComponent("win/L"), r = root.appendingPathComponent("win/R")
        for d in ["L/sub1/inner", "L/sub2", "R/sub1", "R/other/inner"] {
            try? fm.createDirectory(at: root.appendingPathComponent("win/" + d), withIntermediateDirectories: true)
        }
        let c = BrowserWindowController(url: l)
        // a new window takes the last closed one's frame (issue 966), which earlier tests leave small;
        // the split checks below need room for a 0.3 share above the panes' minimum width
        c.window?.setContentSize(NSSize(width: 1280, height: 800))
        c.window?.contentView?.layoutSubtreeIfNeeded()
        let was = (AppSettings.syncBrowsing, AppSettings.paneArrangement)
        AppSettings.syncBrowsing = false
        AppSettings.paneArrangement = .sideBySide
        c.toggleDualPane(nil)
        c.window?.contentView?.layoutSubtreeIfNeeded()
        func centre(_ list: FileListController) -> NSPoint { NSPoint(x: list.card.frame.midX, y: list.card.frame.midY) }
        func at(_ left: URL, _ right: URL) -> Bool { c.paneFolders.left.path == left.standardizedFileURL.path && c.paneFolders.right?.path == right.standardizedFileURL.path }
        check(c.isDualPane && at(l, l), "a dual pane opens on the same folder")
        check(centre(c.rightList).x > centre(c.leftList).x && abs(centre(c.rightList).y - centre(c.leftList).y) < 1, "panes lie side by side")

        // 21. Back and Forward go to the pane under the pointer, in the sidebar to the pane with the keyboard
        c.navigate(to: r)
        c.navigate(to: r.appendingPathComponent("other"))
        c.sideButton(back: true, at: centre(c.rightList))
        check(at(l, r), "button 4 over the right pane goes Back there and leaves the left pane")
        c.sideButton(back: false, at: centre(c.rightList))
        check(at(l, r.appendingPathComponent("other")), "button 5 over the right pane goes Forward there")
        c.focusPane(at: centre(c.leftList))
        c.navigate(to: l.appendingPathComponent("sub1"))
        check(at(l.appendingPathComponent("sub1"), r.appendingPathComponent("other")), "a pane that is clicked takes the keyboard")
        c.sideButton(back: true, at: centre(c.leftList))
        check(at(l, r.appendingPathComponent("other")), "button 4 over the left pane goes Back there and leaves the right pane")
        c.navigate(to: l.appendingPathComponent("sub2"))
        c.sideButton(back: true, at: NSPoint(x: 10, y: 400))
        check(at(l, r.appendingPathComponent("other")), "button 4 over the sidebar acts on the pane that has the keyboard")

        // 22. Sync Browsing: the right pane follows the left one while it has the folder, and says when it can't
        c.focusPane(at: centre(c.rightList))
        c.navigate(to: r)
        c.focusPane(at: centre(c.leftList))
        check(at(l, r), "panes put at L and R for Sync Browsing")
        AppSettings.syncBrowsing = true
        c.navigate(to: l.appendingPathComponent("sub1"))
        check(at(l.appendingPathComponent("sub1"), r.appendingPathComponent("sub1")) && !c.syncIsLost, "sync: going into sub1 takes the other pane into its sub1")
        c.navigate(to: l.appendingPathComponent("sub1/inner"))
        check(at(l.appendingPathComponent("sub1/inner"), r.appendingPathComponent("sub1")) && c.syncIsLost, "sync: a folder the other pane lacks leaves it where it is, out of step")
        c.goUp(nil)
        check(at(l.appendingPathComponent("sub1"), r.appendingPathComponent("sub1")) && !c.syncIsLost, "sync: coming back to where they were puts the panes in step again")
        c.goUp(nil)
        check(at(l, r) && !c.syncIsLost, "sync: going up takes the other pane up")
        c.goBack(nil)
        check(at(l.appendingPathComponent("sub1"), r.appendingPathComponent("sub1")), "sync: Back takes the other pane along")
        // the right pane drives as well
        c.focusPane(at: centre(c.rightList))
        c.navigate(to: r.appendingPathComponent("other"))
        check(at(l.appendingPathComponent("sub1"), r.appendingPathComponent("other")) && c.syncIsLost, "sync: moves in the right pane are followed the same way (here the left pane has no “other”)")
        // a trip through Home ends the pairing: the next folder move starts a new one where the panes are
        c.focusPane(at: centre(c.rightList))
        c.navigate(to: BrowserTab.homeURL)
        c.navigate(to: r.appendingPathComponent("other"))
        c.focusPane(at: centre(c.leftList))
        c.navigate(to: l.appendingPathComponent("sub1/inner"))
        check(at(l.appendingPathComponent("sub1/inner"), r.appendingPathComponent("other/inner")) && !c.syncIsLost, "sync: after a trip through Home the panes are paired where they are, not by the old pairing")

        // a window's own split: set without touching the kept one, taken again when the arrangement changes
        AppSettings.syncBrowsing = false
        c.window?.contentView?.layoutSubtreeIfNeeded()
        let keptShare = AppSettings.paneShare(.sideBySide)
        c.paneShare = 0.3
        c.window?.contentView?.layoutSubtreeIfNeeded()
        let total = c.leftList.card.frame.width + c.rightList.card.frame.width + PaneGeometry.gap
        check(abs(c.leftList.card.frame.width / (total - PaneGeometry.gap) - 0.3) < 0.01 && AppSettings.paneShare(.sideBySide) == keptShare, "a window's split is its own: set to 0.3, the kept one stays \(keptShare)")
        AppSettings.paneArrangement = .stacked
        check(c.paneShare == AppSettings.paneShare(.stacked), "a window takes the kept split again when the arrangement changes")
        (AppSettings.syncBrowsing, AppSettings.paneArrangement) = was
        c.window?.close()
        done()
    }

    // MARK: themes

    private static func themeChecks(_ themes: URL) {
        // 14. a theme file is read and written back the same
        var file = ThemeFile()
        for (i, k) in ThemeKey.allCases.enumerated() {
            file.dark[k] = RGBA(r: UInt8(i * 11), g: UInt8(255 - i * 7), b: UInt8(i * 3), a: i % 3 == 0 ? 255 : UInt8(100 + i))
            if i % 2 == 0 { file.light[k] = RGBA(r: UInt8(i * 5), g: UInt8(i * 9), b: 200, a: 255) }
        }
        check(ThemeFile.parse(file.serialised(title: "Round trip")) == file, "a theme.toml is written and read back the same (\(ThemeKey.allCases.count) keys, two looks)")
        let windows = ThemeFile.parse("""
            # a theme from the Windows app
            [dark]
            accent = "#88C0D0"   # the accent
            content_bg = "#3B4252CC"
            unknown_key = "#123456"
            text = "not a colour"
            [Light]  # the light look
            accent = '#5E81AC'
            window_bg = "#FFF"
            [other]
            accent = "#000000"
            """)
        check(windows.dark[.accent] == rgba("#88C0D0") && windows.dark[.contentBg] == RGBA(r: 0x3B, g: 0x42, b: 0x52, a: 0xCC), "theme.toml: colours with and without alpha, trailing comments")
        check(windows.dark.count == 2 && windows.light == [.accent: rgba("#5E81AC")], "theme.toml: a comment after a header, single-quoted strings; unknown keys, bad values and other tables are skipped (\(windows.dark.count) dark, \(windows.light.count) light)")
        let dotted = ThemeFile.parse("dark.accent = \"#88C0D0\"\nlight . text = '#111111'\n[dark]\nborder = \"#222222\" # trailing\n")
        check(dotted.dark == [.accent: rgba("#88C0D0"), .border: rgba("#222222")] && dotted.light == [.text: rgba("#111111")], "theme.toml: dotted keys outside a table, comments after values")
        check(RGBA(hex: "#5E81AC40")?.hex == "#5E81AC40" && RGBA(hex: "5e81ac")?.hex == "#5E81AC" && RGBA(hex: "#12345") == nil, "hex colours: with and without alpha and #")

        // 15. every key reaches its own palette colour, and what a theme leaves out stays
        for dark in [true, false] {
            let base = Palette.standard(dark: dark)
            var t: [ThemeKey: RGBA] = [:]
            for (i, k) in ThemeKey.allCases.enumerated() { t[k] = RGBA(r: UInt8(10 + i * 10), g: UInt8(200 - i * 5), b: UInt8(i * 9), a: 255) }
            let p = base.themed(t)
            check(ThemeKey.allCases.allSatisfy { RGBA(p.colour($0)) == t[$0] }, "every theme key sets its own palette colour (\(dark ? "dark" : "light"))")
            let part = base.themed([.accent: rgba("#88C0D0")])
            check(RGBA(part.text) == RGBA(base.text) && RGBA(part.windowBg) == RGBA(base.windowBg) && part.titlebarBg == nil, "a theme that sets one colour leaves the others (\(dark ? "dark" : "light"))")
            check(abs(part.selectionBorder.alphaComponent - 0.55) < 0.01 && RGBA(part.selectionBorder.withAlphaComponent(1)) == rgba("#88C0D0"), "the selection edge follows a theme's accent")
        }
        check(ThemeStore.active == nil && Palette.standard(dark: true).titlebarBg == nil && Palette.standard(dark: false).barBg == nil, "no theme: the app's own palette, no bands")

        // 16. the predefined themes: both looks complete, and readable
        let builtins = ThemeStore.builtins()
        check(Array(builtins.map(\.name).prefix(4)) == ["Solarized", "Nord", "High contrast", "Polar Night"] && builtins.count == 4 + ColorPresets.all.count, "four predefined themes of the app's own, then the colour presets")
        for e in builtins {
            for dark in [true, false] {
                let t = e.file[dark: dark]
                if t.isEmpty {
                    check(e.name == "Polar Night" && !dark, "\(e.name) has a \(dark ? "dark" : "light") look")
                    continue
                }
                check(t.count == ThemeKey.allCases.count, "\(e.name) \(dark ? "dark" : "light") sets all \(ThemeKey.allCases.count) colours")
                var worst = (ratio: 99.0, what: "")
                func note(_ r: Double, _ s: String) { if r < worst.ratio { worst = (r, s) } }
                let hc = e.name == "High contrast"
                let window = t[.windowBg]!
                for bgKey in [ThemeKey.windowBg, .titlebarBg, .sidebarBg, .contentBg, .cardBg, .barBg, .tileBg] {
                    let bg = t[bgKey]!.over(window)
                    for (k, minimum) in [(ThemeKey.text, hc ? 7.0 : 4.5), (.textSecondary, hc ? 7.0 : 4.5), (.textTertiary, hc ? 4.5 : 3.0), (.accent, 3.0), (.danger, 3.0)] {
                        let ratio = RGBA.contrast(t[k]!.over(bg), bg)
                        note(ratio / minimum, "\(k.rawValue) on \(bgKey.rawValue)")
                    }
                }
                let content = t[.contentBg]!.over(window)
                for over in [ThemeKey.selection, .tabActive, .hover, .pressed, .tileHover] {
                    let bg = t[over]!.over(content)
                    for k in [ThemeKey.text, .textSecondary] { note(RGBA.contrast(t[k]!.over(bg), bg) / 4.5, "\(k.rawValue) on \(over.rawValue)") }
                }
                note(RGBA.contrast(t[.accentText]!, t[.accent]!) / 4.5, "accent_text on accent")
                check(worst.ratio >= 1, "\(e.name) \(dark ? "dark" : "light"): text stays readable (tightest: \(worst.what), \(String(format: "%.2f", worst.ratio))× the minimum)")
            }
        }
        let polar = builtins.first { $0.name == "Polar Night" }!.file
        ThemeStore.preview = polar
        check(ThemeStore.forcedAppearance?.name == .darkAqua, "a dark-only theme asks for the dark look")
        let keptLook = AppSettings.theme
        AppSettings.theme = .light
        ThemeStore.preview = nil
        ThemeStore.preview = polar
        check(NSApp.appearance?.name == .darkAqua, "a dark-only theme shows the dark look even where Appearance › Theme says Light")
        ThemeStore.preview = nil
        AppSettings.theme = keptLook
        ThemeStore.preview = builtins.first { $0.name == "Nord" }!.file
        check(ThemeStore.forcedAppearance == nil, "a theme with both looks leaves the look alone")
        ThemeStore.preview = nil

        // 17. your own themes live in the themes folder as <name>/theme.toml
        check(ThemeStore.custom().isEmpty, "the themes folder starts empty")
        let saved = (try? ThemeStore.save(file, name: "My: theme/1")) ?? ""
        let found = ThemeStore.custom()
        check(saved == "My- theme-1" && found.count == 1 && found[0].file == file && found[0].id == saved, "a theme is saved as a folder with a theme.toml and found again (\(saved))")
        check(ThemeStore.freeName(saved) == saved + " 2" && ThemeStore.freeName("Other") == "Other", "a name taken in the themes folder gets a number")
        check(ThemeStore.entry(saved)?.file == file && ThemeStore.entry("builtin:Nord")?.builtin == true && ThemeStore.entry("") == nil, "a theme is found by its id")
        // saving a theme that is on disk changes its colours and leaves comments, unknown keys and tables
        let original = """
            # my theme
            [dark] # dark look
            accent = "#111111"   # keep this comment
            mystery = 5
            border = "#222222"

            [extra]
            x = 1

            [light]
            text = '#000000'

            """
        let parsed = ThemeFile.parse(original)
        check(parsed.rewriting(original) == original, "rewriting a theme with nothing changed gives the text back")
        var changed = parsed
        changed.dark[.accent] = rgba("#999999")
        changed.dark[.border] = nil
        changed.dark[.windowBg] = rgba("#010203")
        changed.light[.accent] = rgba("#0000FF")
        let rewritten = changed.rewriting(original)
        check(ThemeFile.parse(rewritten) == changed, "rewriting a theme gives the new colours (changed, dropped and added ones)")
        check(["# my theme", "[dark] # dark look", "accent = \"#999999\"   # keep this comment", "mystery = 5", "[extra]", "x = 1", "text = '#000000'"].allSatisfy { rewritten.contains($0) }
            && !rewritten.contains("border"), "rewriting keeps comments, unknown keys and tables, and a comment after a changed colour")
        let dottedOriginal = "dark.accent = \"#111111\"\n"
        var dottedNew = ThemeFile.parse(dottedOriginal)
        dottedNew.dark[.text] = rgba("#FFFFFF")
        dottedNew.light[.text] = rgba("#000000")
        check(ThemeFile.parse(dottedNew.rewriting(dottedOriginal)) == dottedNew, "rewriting a theme written with dotted keys adds to it validly")

        // names that differ only in case, and what the editor saves
        let fm = FileManager.default
        try? fm.removeItem(at: themes)
        _ = try? ThemeStore.save(ThemeFile(dark: [.accent: rgba("#112233")]), name: "Mini")
        let folded = fm.fileExists(atPath: themes.appendingPathComponent("MINI").path)
        check(!folded || ThemeStore.freeName("mini") == "mini 2", "a name that differs only in case from a theme folder on disk is taken")
        let keptTheme = AppSettings.themeFolder
        ThemeEditor.show(ThemeStore.entry("Mini"))
        ThemeEditor.demoLeaveField(.windowBg)
        ThemeEditor.demoSave(name: "mini", accent: "#445566")
        let renamed = ThemeStore.custom()
        check(renamed.count == 1 && renamed[0].id == "mini" && renamed[0].file == ThemeFile(dark: [.accent: rgba("#445566")]),
              "the editor renames a theme by letter case without losing it, and a minimal theme stays minimal after a Tab through a field (\(renamed.map(\.id)): \(renamed.first?.file.dark.count ?? -1) keys)")
        ThemeEditor.show(builtins.first { $0.name == "Polar Night" })
        ThemeEditor.demoSave(name: "Polar copy", accent: "#FF8800")
        let copy = ThemeStore.entry("Polar copy")?.file
        check(copy != nil && copy!.light.isEmpty && copy!.dark.count == ThemeKey.allCases.count && copy!.dark[.accent] == rgba("#FF8800"), "customising a dark-only theme keeps it dark-only")
        check(ThemeStore.preview == nil && ThemeStore.previewLook == nil, "the editor's preview ends with Save")
        AppSettings.themeFolder = keptTheme
        try? fm.removeItem(at: themes)
        check(ThemeStore.custom().isEmpty, "a theme folder that is gone is not listed")
    }

    // MARK: sync browsing and panes

    private static func syncMappingChecks() {
        func url(_ s: String) -> URL { URL(fileURLWithPath: s) }
        let present: Set<String> = [
            "/b", "/b/docs", "/b/docs/sub", "/b/docs/one", "/b/docs/two", "/b/x", "/b/x/y", "/b/Mein Ordner/Übung", "/",
        ]
        func isFolder(_ u: URL) -> Bool { present.contains(u.path) }
        func target(_ a: String, _ n: String, _ o: String) -> String? { SyncBrowsing.target(from: url(a), to: url(n), otherAnchor: url(o), isFolder: isFolder)?.path }
        check(target("/a/docs", "/a/docs/sub", "/b/docs") == "/b/docs/sub", "sync mapping: into a subfolder the other has")
        check(target("/a/docs", "/a/docs/missing", "/b/docs") == nil, "sync mapping: a subfolder the other lacks has no counterpart")
        check(target("/a/docs/sub", "/a/docs", "/b/docs/sub") == "/b/docs", "sync mapping: up one level")
        check(target("/a/docs/sub", "/a", "/b/docs/sub") == "/b", "sync mapping: up two levels")
        check(target("/a/docs", "/a", "/b/x/y") == "/b/x", "sync mapping: up takes the other pane up even where the names differ")
        check(target("/a/docs/one", "/a/docs/two", "/b/docs/one") == "/b/docs/two", "sync mapping: a sibling (Back or Forward) when the other is in a folder of the same name")
        check(target("/a/docs/one", "/a/docs/two", "/b/x/y") == nil, "sync mapping: a sibling needs the other pane in a folder of the same name")
        check(target("/a/docs", "/a/docs", "/b/docs") == "/b/docs", "sync mapping: no move, no change")
        check(target("/a/docs", "/a/docs/sub", "/") == nil, "sync mapping: nothing below the root's missing folders")
        check(target("/a/docs/sub", "/a/docs", "/") == nil, "sync mapping: the other pane cannot go above the root")
        check(target("/a/Mein Ordner", "/a/Mein Ordner/Übung", "/b/Mein Ordner") == "/b/Mein Ordner/Übung", "sync mapping: names with spaces and umlauts")
        let tmp = FileManager.default.temporaryDirectory
        check(SyncBrowsing.isFolderOnDisk(tmp) && !SyncBrowsing.isFolderOnDisk(tmp.appendingPathComponent("rf-no-such-\(UUID().uuidString)")), "sync mapping: folders are told from missing ones on disk")
    }

    private static func paneChecks() {
        let area = NSRect(x: 10, y: 20, width: 1000, height: 600)
        for a in PaneArrangement.allCases {
            let g = PaneGeometry.split(area, a, share: 0.5)
            let whole = a == .sideBySide ? g.first.width + g.divider.width + g.second.width : g.first.height + g.divider.height + g.second.height
            check(abs(whole - (a == .sideBySide ? area.width : area.height)) < 0.5 && g.first.intersection(g.second).isEmpty, "panes \(a.rawValue): two panes and the gap fill the area")
            check(a == .sideBySide ? g.second.minX > g.first.maxX && g.first.height == area.height : g.second.minY > g.first.maxY && g.first.width == area.width, "panes \(a.rawValue): \(a == .sideBySide ? "left and right" : "top and bottom")")
            let pointer = a == .sideBySide ? area.minX + 300 : area.minY + 150
            let share = PaneGeometry.share(at: pointer, in: area, a)
            let moved = PaneGeometry.split(area, a, share: share)
            let edge = a == .sideBySide ? moved.divider.midX : moved.divider.midY
            check(abs(edge - pointer) <= 3.5, "panes \(a.rawValue): dragging the gap to \(Int(pointer)) puts it there (\(Int(edge)))")
            check(PaneGeometry.share(at: -500, in: area, a) == 0.15 && PaneGeometry.share(at: 5000, in: area, a) == 0.85, "panes \(a.rawValue): the split stays between 15 % and 85 %")
            let tight = PaneGeometry.split(area, a, share: 0.15)
            check((a == .sideBySide ? tight.first.width : tight.first.height) >= a.minimumExtent, "panes \(a.rawValue): a pane keeps its least size")
            check(PaneGeometry.pane(at: NSPoint(x: g.first.midX, y: g.first.midY), first: g.first, second: g.second) == 0
                && PaneGeometry.pane(at: NSPoint(x: g.second.midX, y: g.second.midY), first: g.first, second: g.second) == 1
                && PaneGeometry.pane(at: NSPoint(x: g.divider.midX, y: g.divider.midY), first: g.first, second: g.second) == nil, "panes \(a.rawValue): the pane under a point")
        }
        // 19. the arrangement and each one's split are kept
        let d = UserDefaults.standard
        let kept = (d.object(forKey: "paneArrangement"), d.object(forKey: "paneShare"), d.object(forKey: "paneShareStacked"))
        AppSettings.paneArrangement = .stacked
        AppSettings.setPaneShare(0.3, .stacked)
        AppSettings.setPaneShare(0.7, .sideBySide)
        check(d.string(forKey: "paneArrangement") == "stacked" && AppSettings.paneArrangement == .stacked, "the arrangement of the panes is kept")
        check(abs(AppSettings.paneShare(.stacked) - 0.3) < 0.001 && abs(AppSettings.paneShare(.sideBySide) - 0.7) < 0.001, "each arrangement keeps its own split")
        AppSettings.paneArrangement = .sideBySide
        check(d.string(forKey: "paneArrangement") == "side" && AppSettings.paneShare(.stacked) == 0.3, "going back to side by side keeps the stacked split")
        for (key, value) in [("paneArrangement", kept.0), ("paneShare", kept.1), ("paneShareStacked", kept.2)] {
            if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
        }
    }
}
