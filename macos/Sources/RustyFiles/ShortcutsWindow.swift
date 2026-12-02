import AppKit

/// What the Keyboard Shortcuts window lists: every command of the menu bar with the keys it has now (the ones
/// changed in Settings › Keyboard shortcuts included), grouped by menu. Idea from Strata Files' shortcuts window (MIT).
@MainActor
enum ShortcutsListing {
    struct Entry: Equatable {
        let menu: String
        let title: String
        /// "⇧⌘N"; empty when the command has no shortcut.
        let keys: String
        /// The keys were changed (or taken away) in Settings.
        let changed: Bool
    }

    enum Row: Equatable {
        case header(String)
        case entry(Entry)
    }

    /// The menu bar's commands, menu by menu, in the menu's order. The shortcuts the user set (by the command's
    /// selector) are already on a menu made with `Shortcuts.apply`; they are only read here to mark what changed.
    static func entries() -> [Entry] {
        let bar = MainMenu.make(install: false)
        let overrides = Shortcuts.overrides
        var out: [Entry] = []
        for top in bar.items {
            guard let sub = top.submenu else { continue }
            for item in Shortcuts.allItems(sub) where item.action != nil && !item.isSeparatorItem && item.submenu == nil && !item.isHidden {
                let keys = item.keyEquivalent.isEmpty ? "" : Shortcuts.Combo(key: item.keyEquivalent, mods: item.keyEquivalentModifierMask.rawValue).label
                let changed = item.tag != ToolStore.menuTag && item.action.map { overrides[NSStringFromSelector($0)] != nil } == true
                out.append(Entry(menu: top.title, title: item.title, keys: keys, changed: changed))
            }
        }
        return out
    }

    /// The rows for a search text: the entries that have every word of it in their menu, name or keys, each menu's
    /// under a header of its own (menus left with nothing are not shown).
    static func rows(_ entries: [Entry], matching query: String) -> [Row] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        func matches(_ e: Entry) -> Bool {
            let hay = [e.menu, e.title, e.keys].joined(separator: " ")
            return words.allSatisfy { hay.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        var rows: [Row] = []
        var last: String?
        for e in entries where matches(e) {
            if e.menu != last {
                rows.append(.header(e.menu))
                last = e.menu
            }
            rows.append(.entry(e))
        }
        return rows
    }
}

/// ⌘/ and Help › Keyboard Shortcuts: a window with the list, and a field that narrows it.
@MainActor
final class ShortcutsWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    static let shared = ShortcutsWindow()

    static func show() {
        shared.reload()
        shared.showWindow(nil)
        shared.window?.makeKeyAndOrderFront(nil)
        shared.window?.makeFirstResponder(shared.search)
    }

    /// Development aid (RF_DEMO_SHORTCUTS=<text>): the window with that typed into its field.
    static func demo(_ text: String) {
        show()
        shared.search.stringValue = text
        shared.reload()
    }

    private let search = NSSearchField()
    private let table = NSTableView()
    private let customise = NSButton(title: String(localized: "Customise…"), target: nil, action: nil)
    private var entries: [ShortcutsListing.Entry] = []
    /// The rows shown now (the self-test reads them).
    private(set) var rows: [ShortcutsListing.Row] = []

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = String(localized: "Keyboard Shortcuts")
        window.minSize = NSSize(width: 380, height: 320)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("rustyfiles.window.shortcuts")
        super.init(window: window)

        search.placeholderString = String(localized: "Search commands and keys")
        search.delegate = self
        let command = NSTableColumn(identifier: .init("command"))
        command.resizingMask = .autoresizingMask
        let keys = NSTableColumn(identifier: .init("keys"))
        keys.width = 120
        keys.minWidth = 80
        keys.resizingMask = .userResizingMask
        table.addTableColumn(command)
        table.addTableColumn(keys)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 26
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        customise.bezelStyle = .rounded
        customise.target = self
        customise.action = #selector(openSettings)
        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        [search, scroll, customise].forEach { v in
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: customise.topAnchor, constant: -10),
            customise.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            customise.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        window.contentView = content
        NotificationCenter.default.addObserver(self, selector: #selector(settingChanged(_:)), name: .rfSettingsChanged, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Reads the menu bar again and shows the rows for the text in the field.
    func reload() {
        entries = ShortcutsListing.entries()
        rows = ShortcutsListing.rows(entries, matching: search.stringValue)
        table.reloadData()
    }

    /// A shortcut changed in Settings (or a tool was added): the list is made again.
    @objc private func settingChanged(_ note: Notification) {
        guard window?.isVisible == true, ["shortcuts", "tools"].contains(AppSettings.changedKey(note)) else { return }
        reload()
    }

    func controlTextDidChange(_ obj: Notification) { reload() }

    @objc private func openSettings() {
        guard let wc = AppDelegate.shared.frontController else { return }
        wc.openSettings(page: .actions)
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        func label(_ s: String, font: NSFont, color: NSColor, align: NSTextAlignment = .left) -> NSTextField {
            let f = NSTextField(labelWithString: s)
            f.font = font
            f.textColor = color
            f.alignment = align
            f.lineBreakMode = .byTruncatingTail
            return f
        }
        switch rows[row] {
        case .header(let menu):
            // a group row spans the columns: the delegate is asked once, for no column
            return label(menu, font: .systemFont(ofSize: 12, weight: .semibold), color: .secondaryLabelColor)
        case .entry(let e):
            if tableColumn?.identifier.rawValue == "keys" {
                if e.keys.isEmpty {
                    return label("—", font: .systemFont(ofSize: 13), color: .tertiaryLabelColor, align: .right)
                }
                let text = e.changed ? e.keys + " · " + String(localized: "changed") : e.keys
                return label(text, font: .monospacedSystemFont(ofSize: 13, weight: .regular), color: e.changed ? .controlAccentColor : .labelColor, align: .right)
            }
            return label(e.title, font: .systemFont(ofSize: 13), color: .labelColor)
        }
    }
}

extension AppDelegate {
    /// Help › Keyboard Shortcuts (⌘/).
    @objc func showShortcuts(_ sender: Any?) { ShortcutsWindow.show() }
}
