import AppKit

// MARK: - Settings › Themes

/// Settings › Themes (ForkLift's Themes pane): the app's own look and the themes that come with it
/// and the ones in the themes folder, each to use or to customise, a simple editor for your own, and
/// the folder itself (theme.toml files, the same format as the Windows app's, docs/themes.md).
@MainActor
enum ThemesPage {
    static func rows() -> [SettingsRow] {
        let entries = ThemeStore.all()
        let active = AppSettings.themeFolder
        let own = String(localized: "The app’s own colours")
        func looks(_ f: ThemeFile) -> String {
            f.dark.isEmpty ? String(localized: "light only") : f.light.isEmpty ? String(localized: "dark only") : String(localized: "dark and light")
        }
        var table: [(String, String?, NSColor?)] = [
            (String(localized: "Default"), own + (active.isEmpty ? " · " + String(localized: "In use") : ""), nil)
        ]
        for e in entries {
            let kind = e.builtin ? String(localized: "Predefined") : String(localized: "Yours")
            let accent = (e.file.dark[.accent] ?? e.file.light[.accent])?.nsColor
            table.append((e.title, kind + " · " + looks(e.file) + (e.id == active ? " · " + String(localized: "In use") : ""), accent))
        }
        let ids = [""] + entries.map(\.id)
        return [
            .card(
                title: String(localized: "Color theme"),
                detail: String(localized: "Colours for the window, the sidebar, the file list and the text. A theme with only a dark or a light look switches the window to it."),
                icon: "paintbrush",
                control: .choice(
                    options: [("", String(localized: "Default"))] + entries.map { ($0.id, $0.title) },
                    get: { AppSettings.themeFolder }, set: { AppSettings.themeFolder = $0 })),
            .card(
                title: String(localized: "Tint the window"),
                detail: String(localized: "A colour theme colours the window, the sidebar and the file list. Off, only the accent and the selection take its colour. Applies to the predefined colour themes."),
                icon: "paintbrush",
                control: .toggle(get: { AppSettings.themeTint }, set: { AppSettings.themeTint = $0 })),
            .table(
                title: String(localized: "All themes"),
                detail: String(localized: "Customise makes a copy of a predefined theme to change; your own themes are changed where they are."),
                icon: "palette", entries: table, empty: "",
                rowActions: [
                    (String(localized: "Use"), { i in AppSettings.themeFolder = ids[i] }),
                    (String(localized: "Customise…"), { i in ThemeEditor.show(entries.first { $0.id == ids[i] }) }),
                ],
                buttons: [
                    (String(localized: "New theme…"), { ThemeEditor.show(nil) }),
                    (String(localized: "Open the themes folder"), { ThemeStore.openFolder() }),
                ]),
        ]
    }
}

// MARK: - the editor

/// The theme editor: a window of its own, the theme's colours one by one (a colour well and its
/// hex), with the whole app showing them live while it is open. Save writes
/// `<themes folder>/<name>/theme.toml` and switches to it; closing without saving puts everything back.
@MainActor
final class ThemeEditor: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private static var current: ThemeEditor?

    static func show(_ entry: ThemeStore.Entry?) {
        if let open = current {
            open.window.makeKeyAndOrderFront(nil)
            return
        }
        let e = ThemeEditor(entry)
        current = e
        e.window.center()
        e.window.makeKeyAndOrderFront(nil)
        e.applyPreview()
    }

    /// Development aid (RF_DEMO_THEME_SAVE=<name>,<#accent>): the open editor gets that name and accent and Save is pressed.
    static func demoSave(name: String, accent: String, dark: Bool = true) {
        guard let e = current, let c = RGBA(hex: accent) else { return }
        e.dark = dark
        e.nameField.stringValue = name
        e.set(.accent, c)
        e.saveTapped()
    }

    /// Self-test: the hex field of `key` is left with nothing typed (a Tab through it).
    static func demoLeaveField(_ key: ThemeKey) {
        guard let e = current, let field = e.wells[key]?.hex else { return }
        e.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
    }

    private let window: NSWindow
    /// Every colour of both looks, as shown in the wells: the theme's own and, for the rest, the app's.
    private var file: ThemeFile
    /// What is saved and previewed: only the colours the theme had or that were changed, so a minimal
    /// theme stays minimal and a one-look theme stays one-look.
    private var kept: ThemeFile
    private var dark: Bool
    /// The custom theme being changed in place (its folder name); nil for a new one or a copy.
    private var editing: String?
    private var saved = false

    private let nameField = NSTextField()
    private let looks = NSSegmentedControl(labels: [String(localized: "Dark"), String(localized: "Light")], trackingMode: .selectOne, target: nil, action: nil)
    private let startFrom = NSPopUpButton()
    private let sample = ThemeSampleView()
    private let contrast = NSTextField(labelWithString: "")
    private var wells: [ThemeKey: (well: NSColorWell, hex: NSTextField)] = [:]
    private var starts: [ThemeStore.Entry] = []

    private init(_ entry: ThemeStore.Entry?) {
        // a new theme starts as a copy of the app's own colours
        var own = entry?.file ?? ThemeStore.appColours()
        // a copy of a colour preset is a theme of its own: it applies in full, whatever Tint the window says
        own.tintable = false
        kept = own
        var f = own
        // every colour is there to change; what the theme left out starts as the app's own
        for isDark in [true, false] {
            let base = ThemeStore.baseColours(dark: isDark)
            for k in ThemeKey.allCases where f[dark: isDark][k] == nil { f[dark: isDark][k] = base[k] }
        }
        file = f
        editing = entry.flatMap { $0.builtin ? nil : $0.id }
        dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 760), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = String(localized: "Theme editor")
        window.isReleasedWhenClosed = false
        window.delegate = self
        build(name: entry.map { $0.builtin ? ThemeStore.freeName(String(localized: "\($0.title) copy")) : $0.name } ?? ThemeStore.freeName(String(localized: "My theme")))
    }

    private func label(_ s: String, bold: Bool = false) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = bold ? NSFont.systemFont(ofSize: 12, weight: .semibold) : NSFont.systemFont(ofSize: 12)
        l.textColor = bold ? .labelColor : .secondaryLabelColor
        return l
    }

    private func build(name: String) {
        let content = FlippedView(frame: NSRect(x: 0, y: 0, width: 580, height: 760))
        window.contentView = content
        let margin: CGFloat = 20, width: CGFloat = 540

        let nameLabel = label(String(localized: "Name"))
        nameLabel.frame = NSRect(x: margin, y: 20, width: 60, height: 20)
        nameField.stringValue = name
        nameField.frame = NSRect(x: margin + 64, y: 16, width: width - 64, height: 24)
        content.addSubview(nameLabel)
        content.addSubview(nameField)

        looks.selectedSegment = dark ? 0 : 1
        looks.target = self
        looks.action = #selector(lookChanged)
        looks.frame = NSRect(x: margin, y: 52, width: 150, height: 24)
        content.addSubview(looks)

        starts = ThemeStore.all()
        startFrom.addItem(withTitle: String(localized: "Start from…"))
        startFrom.addItem(withTitle: String(localized: "The app’s own colours"))
        starts.forEach { startFrom.addItem(withTitle: $0.title) }
        startFrom.target = self
        startFrom.action = #selector(startFromPicked)
        startFrom.frame = NSRect(x: margin + width - 220, y: 50, width: 220, height: 26)
        content.addSubview(startFrom)

        sample.frame = NSRect(x: margin, y: 90, width: width, height: 150)
        content.addSubview(sample)
        contrast.frame = NSRect(x: margin, y: 248, width: width, height: 18)
        contrast.font = NSFont.systemFont(ofSize: 12)
        content.addSubview(contrast)

        let rowH: CGFloat = 32
        let scroll = NSScrollView(frame: NSRect(x: margin, y: 274, width: width, height: 424))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let list = FlippedView(frame: NSRect(x: 0, y: 0, width: width - 16, height: rowH * CGFloat(ThemeKey.allCases.count)))
        for (i, k) in ThemeKey.allCases.enumerated() {
            let y = CGFloat(i) * rowH
            let l = label(k.title)
            l.textColor = .labelColor
            l.frame = NSRect(x: 4, y: y + 6, width: 200, height: 20)
            let well = NSColorWell(style: .minimal)
            well.frame = NSRect(x: 214, y: y + 4, width: 48, height: 24)
            well.target = self
            well.action = #selector(wellChanged(_:))
            well.tag = i
            well.isContinuous = true
            let hex = NSTextField()
            hex.frame = NSRect(x: 274, y: y + 4, width: 110, height: 24)
            hex.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            hex.delegate = self
            hex.tag = i
            [l, well, hex].forEach(list.addSubview)
            wells[k] = (well, hex)
        }
        scroll.documentView = list
        content.addSubview(scroll)

        let save = NSButton(title: String(localized: "Save"), target: self, action: #selector(saveTapped))
        save.keyEquivalent = "\r"
        save.bezelStyle = .rounded
        save.frame = NSRect(x: margin + width - 90, y: 718, width: 90, height: 30)
        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancelTapped))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: margin + width - 90 - 8 - 90, y: 718, width: 90, height: 30)
        content.addSubview(save)
        content.addSubview(cancel)
        if editing != nil {
            let delete = NSButton(title: String(localized: "Delete theme…"), target: self, action: #selector(deleteTapped))
            delete.bezelStyle = .rounded
            delete.frame = NSRect(x: margin, y: 718, width: 130, height: 30)
            content.addSubview(delete)
        }
        NSColorPanel.shared.showsAlpha = true
        refresh()
    }

    // MARK: state

    private var table: [ThemeKey: RGBA] { file[dark: dark] }

    /// The wells, the hex fields, the sample and the contrast line show the table being edited.
    private func refresh() {
        for k in ThemeKey.allCases {
            guard let c = table[k], let (well, hex) = wells[k] else { continue }
            well.color = c.nsColor
            hex.stringValue = c.hex
        }
        refreshSample()
    }

    /// The sample and the contrast line (a colour being dragged in the panel leaves the wells alone).
    private func refreshSample() {
        sample.colours = table
        let window = table[.windowBg] ?? RGBA(r: 0, g: 0, b: 0)
        let content = (table[.contentBg] ?? window).over(window.over(RGBA(r: 128, g: 128, b: 128)))
        let text = NSMutableAttributedString()
        text.append(NSAttributedString(string: String(localized: "Contrast on the file list:") + "  ", attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
        for (k, name, minimum) in [(ThemeKey.text, String(localized: "text"), 4.5), (.textSecondary, String(localized: "secondary"), 4.5), (.textTertiary, String(localized: "faint"), 3.0)] {
            guard let c = table[k] else { continue }
            let ratio = RGBA.contrast(c.over(content), content)
            let low = ratio < minimum
            text.append(NSAttributedString(
                string: "\(name) \(String(format: "%.1f", ratio))" + (low ? " ⚠︎" : "") + "     ",
                attributes: [.foregroundColor: low ? NSColor.systemOrange : NSColor.secondaryLabelColor]))
        }
        contrast.attributedStringValue = text
    }

    /// Every window shows the work in progress, in the look being edited.
    func applyPreview() {
        ThemeStore.previewLook = dark
        ThemeStore.preview = kept
    }

    private func set(_ k: ThemeKey, _ c: RGBA) {
        file[dark: dark][k] = c
        kept[dark: dark][k] = c
        refresh()
        applyPreview()
    }

    // MARK: actions

    @objc private func lookChanged() {
        dark = looks.selectedSegment == 0
        refresh()
        applyPreview()
    }

    @objc private func wellChanged(_ sender: NSColorWell) {
        let k = ThemeKey.allCases[sender.tag]
        let c = RGBA(sender.color)
        file[dark: dark][k] = c
        kept[dark: dark][k] = c
        wells[k]?.hex.stringValue = c.hex
        refreshSample()
        applyPreview()
    }

    func controlTextDidEndEditing(_ note: Notification) {
        guard let field = note.object as? NSTextField, ThemeKey.allCases.indices.contains(field.tag) else { return }
        let k = ThemeKey.allCases[field.tag]
        // leaving a field with nothing typed must not make the colour the theme's own
        if let c = RGBA(hex: field.stringValue), c != table[k] {
            set(k, c)
        } else if let c = table[k] {
            field.stringValue = c.hex
        }
    }

    @objc private func startFromPicked() {
        let i = startFrom.indexOfSelectedItem
        defer { startFrom.selectItem(at: 0) }
        guard i >= 1 else { return }
        kept = i >= 2 ? { var f = starts[i - 2].file; f.tintable = false; return f }() : ThemeStore.appColours()
        for isDark in [true, false] {
            var t = ThemeStore.baseColours(dark: isDark)
            for (k, c) in kept[dark: isDark] { t[k] = c }
            file[dark: isDark] = t
        }
        refresh()
        applyPreview()
    }

    @objc private func saveTapped() {
        let name = ThemeStore.folderName(nameField.stringValue)
        guard !name.isEmpty else { return NSSound.beep() }
        // a theme keeps its folder when only the letter case of its name changes
        let target = editing?.lowercased() == name.lowercased() ? name : ThemeStore.freeName(name)
        do {
            if let old = editing, old != target {
                try ThemeStore.rename(old, to: target)
                // from now on it is the renamed folder, and the chosen theme follows it
                editing = target
                if AppSettings.themeFolder == old { AppSettings.themeFolder = target }
            }
            let id = try ThemeStore.save(kept, name: target)
            saved = true
            finish()
            AppSettings.themeFolder = id
        } catch {
            let alert = NSAlert(error: error)
            alert.beginSheetModal(for: window)
        }
    }

    @objc private func cancelTapped() { finish() }

    @objc private func deleteTapped() {
        guard let editing else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete “\(editing)”?")
        alert.informativeText = String(localized: "Its folder moves to the Trash.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn, let self else { return }
                ThemeStore.delete(editing)
                self.finish()
                // the themes list on the Settings page is made again
                NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "themeFolder"])
            }
        }
    }

    /// The window closes and the preview ends.
    private func finish() {
        window.delegate = nil
        window.close()
        cleanup()
    }

    private func cleanup() {
        ThemeStore.previewLook = nil
        ThemeStore.preview = nil
        if ThemeEditor.current === self { ThemeEditor.current = nil }
        AppSettings.apply()
        NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "themePreview"])
    }

    func windowWillClose(_ notification: Notification) { cleanup() }
}

// MARK: - the editor's sample

/// A small window of the app drawn in the colours being edited: title bar, sidebar, the file list
/// with a selected row, the accent, text in its three strengths and a warning.
@MainActor
final class ThemeSampleView: FlippedView {
    var colours: [ThemeKey: RGBA] = [:] { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        func c(_ k: ThemeKey) -> NSColor { (colours[k] ?? RGBA(r: 128, g: 128, b: 128)).nsColor }
        let outer = bounds.insetBy(dx: 0.5, dy: 0.5)
        let clip = NSBezierPath(roundedRect: outer, xRadius: 10, yRadius: 10)
        NSGraphicsContext.saveGraphicsState()
        clip.addClip()
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        c(.windowBg).setFill()
        bounds.fill(using: .sourceOver)
        let title = NSRect(x: 0, y: 0, width: bounds.width, height: 24)
        c(.titlebarBg).setFill()
        title.fill(using: .sourceOver)
        let tab = NSRect(x: 64, y: 4, width: 110, height: 20)
        Draw.roundedRect(tab, radius: 6, fill: c(.tabActive))
        Draw.text(ThemeKey.tabActive.title, in: tab.insetBy(dx: 10, dy: 0), font: Metrics.textXs, color: c(.text))
        for (i, dot) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            dot.setFill()
            NSBezierPath(ovalIn: NSRect(x: 10 + CGFloat(i) * 17, y: 7, width: 10, height: 10)).fill()
        }
        let side = NSRect(x: 0, y: 24, width: 140, height: bounds.height - 24)
        c(.sidebarBg).setFill()
        side.fill(using: .sourceOver)
        Draw.text(ThemeKey.sidebarBg.title, in: NSRect(x: 12, y: 32, width: 122, height: 16), font: Metrics.textXsSemibold, color: c(.textTertiary))
        Draw.text(ThemeKey.textSecondary.title, in: NSRect(x: 12, y: 52, width: 122, height: 18), font: Metrics.textXs, color: c(.textSecondary))
        let pick = NSRect(x: 6, y: 74, width: 128, height: 22)
        Draw.roundedRect(pick, radius: 5, fill: c(.selection))
        Draw.roundedRect(NSRect(x: pick.minX, y: pick.minY + 5, width: 3, height: 12), radius: 1.5, fill: c(.accent))
        Draw.text(ThemeKey.selection.title, in: NSRect(x: 14, y: pick.minY, width: 118, height: 22), font: Metrics.textXs, color: c(.text))

        let card = NSRect(x: 146, y: 30, width: bounds.width - 154, height: bounds.height - 38)
        let cardPath = NSBezierPath(roundedRect: card, xRadius: 8, yRadius: 8)
        c(.contentBg).setFill()
        cardPath.fill()
        NSGraphicsContext.saveGraphicsState()
        cardPath.addClip()
        let bar = NSRect(x: card.minX, y: card.minY, width: card.width, height: 24)
        c(.barBg).setFill()
        bar.fill(using: .sourceOver)
        c(.divider).setFill()
        NSRect(x: card.minX, y: bar.maxY, width: card.width, height: 1).fill(using: .sourceOver)
        let chip = NSRect(x: card.minX + 8, y: card.minY + 4, width: 52, height: 16)
        Draw.roundedRect(chip, radius: 5, fill: c(.accent))
        Draw.text(ThemeKey.accent.title, in: chip, font: Metrics.textXs, color: c(.accentText), align: .center)
        Draw.text(ThemeKey.danger.title, in: NSRect(x: card.maxX - 110, y: card.minY + 4, width: 100, height: 16), font: Metrics.textXs, color: c(.danger), align: .right)
        let rows = [
            (ThemeKey.text.title, ThemeKey.textSecondary.title, false), (ThemeKey.selection.title, ThemeKey.selectionBorder.title, true),
            (ThemeKey.hover.title, ThemeKey.textTertiary.title, false),
        ]
        for (i, row) in rows.enumerated() {
            let r = NSRect(x: card.minX + 4, y: bar.maxY + 4 + CGFloat(i) * 24, width: card.width - 8, height: 22)
            if row.2 {
                Draw.roundedRect(r, radius: 5, fill: c(.selection))
                c(.selectionBorder).setStroke()
                let edge = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
                edge.stroke()
            } else if i == 2 {
                Draw.roundedRect(r, radius: 5, fill: c(.hover))
            }
            Draw.text(row.0, in: NSRect(x: r.minX + 10, y: r.minY, width: 170, height: r.height), font: Metrics.textXs, color: c(.text))
            Draw.text(row.1, in: NSRect(x: r.minX + 190, y: r.minY, width: 170, height: r.height), font: Metrics.textXs, color: i == 2 ? c(.textTertiary) : c(.textSecondary))
        }
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.restoreGraphicsState()
        c(.border).setStroke()
        clip.lineWidth = 1
        clip.stroke()
    }
}
