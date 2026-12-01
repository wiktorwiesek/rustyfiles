import AppKit

/// Quick Select (Edit › Quick Select…): one field over the window where a name, a pattern
/// (`*.jpg`, `IMG_*`), an extension (`.jpg`) or `tag:Red` is typed, and the items of the
/// active pane that match are selected, added to the selection or taken out of it. The count
/// of matches follows the typing. Works in every view, since it only picks rows.
@MainActor
final class QuickSelectPanel: NSObject, NSTextFieldDelegate {
    private static var current: QuickSelectPanel?
    /// The text of the last use, offered again (selected, so typing replaces it).
    private static var last = ""

    static func show(over controller: BrowserWindowController) {
        current?.close()
        guard let parent = controller.window, controller.list.folder != nil else { return }
        let p = QuickSelectPanel(controller: controller)
        current = p
        p.present(over: parent)
    }

    /// Development: types `text` into the open panel.
    static func demoType(_ text: String) {
        guard let p = current else { return }
        p.field.stringValue = text
        p.refresh()
    }

    /// Development: applies the typed text as "select", "add" or "deselect".
    static func demoApply(_ action: String) {
        guard let p = current else { return }
        p.apply(action == "add" ? .add : action == "deselect" ? .remove : .replace)
    }

    private weak var controller: BrowserWindowController?
    private let list: FileListController
    private let panel: PalettePanel
    private let field = NSTextField()
    private let count = NSTextField(labelWithString: "")
    private let selectButton = NSButton(title: "", target: nil, action: nil)
    private let addButton = NSButton(title: "", target: nil, action: nil)
    private let removeButton = NSButton(title: "", target: nil, action: nil)
    private let width: CGFloat = 540
    private let height: CGFloat = 108
    private var terms = NameTerms()

    private init(controller: BrowserWindowController) {
        self.controller = controller
        list = controller.list
        panel = PalettePanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        list.forgetTags()
        build()
    }

    private func build() {
        let root = PaletteBackground()
        panel.contentView = root
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.onResign = { [weak self] in self?.close() }

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 17)
        field.placeholderString = String(localized: "Name, *.jpg, .png or tag:name")
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.stringValue = Self.last
        field.frame = NSRect(x: 18, y: height - 44, width: width - 36, height: 26)
        root.addSubview(field)

        count.font = .systemFont(ofSize: 12.5)
        count.textColor = .secondaryLabelColor
        count.lineBreakMode = .byTruncatingTail
        root.addSubview(count)

        for (b, title, tip, action) in [
            (removeButton, String(localized: "Deselect"), "⌥↩", #selector(removeClicked)),
            (addButton, String(localized: "Add"), "⇧↩", #selector(addClicked)),
            (selectButton, String(localized: "Select"), "↩", #selector(selectClicked)),
        ] {
            b.title = title
            b.toolTip = tip
            b.bezelStyle = .rounded
            b.controlSize = .regular
            b.target = self
            b.action = action
            root.addSubview(b)
        }
        selectButton.keyEquivalent = "\r"

        var x = width - 14
        for b in [selectButton, addButton, removeButton] {
            b.sizeToFit()
            let w = b.frame.width + 8
            x -= w
            b.frame = NSRect(x: x, y: 10, width: w, height: 28)
            x -= 6
        }
        count.frame = NSRect(x: 18, y: 15, width: max(x - 18, 40), height: 18)
    }

    private func present(over parent: NSWindow) {
        refresh()
        let f = parent.frame
        panel.setFrame(NSRect(x: f.midX - width / 2, y: f.maxY - 90 - height, width: width, height: height), display: true)
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Reads the field again: the count, and what the buttons can do.
    private func refresh() {
        terms = NameTerms.parse(field.stringValue)
        let total = Int(list.folder?.count() ?? 0)
        if terms.isEmpty {
            count.stringValue = String(localized: "Type a name, a pattern, an extension or tag:name")
            [selectButton, addButton, removeButton].forEach { $0.isEnabled = false }
            return
        }
        // tags are read off the main thread: the count waits for them
        if !terms.tagGroups.isEmpty && !list.tagsLoaded {
            count.stringValue = String(localized: "Reading tags…")
            [selectButton, addButton, removeButton].forEach { $0.isEnabled = false }
            list.loadTags { [weak self] in self?.refresh() }
            return
        }
        let n = list.rows(matching: terms).count
        count.stringValue = String(localized: "\(n.formatted()) of \(total.formatted()) items match")
        selectButton.isEnabled = n > 0
        addButton.isEnabled = n > 0
        removeButton.isEnabled = n > 0
    }

    func close() {
        guard Self.current === self else { return }
        Self.current = nil
        panel.onResign = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func apply(_ change: FileListController.SelectionChange) {
        guard !terms.isEmpty, terms.tagGroups.isEmpty || list.tagsLoaded else { return }
        Self.last = field.stringValue
        let parent = panel.parent
        let (list, terms) = (self.list, self.terms)
        close()
        parent?.makeKeyAndOrderFront(nil)
        list.quickSelect(terms, change)
        list.focus()
    }

    @objc private func selectClicked() { apply(.replace) }
    @objc private func addClicked() { apply(.add) }
    @objc private func removeClicked() { apply(.remove) }

    func controlTextDidChange(_ obj: Notification) { refresh() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)):
            let mods = NSApp.currentEvent?.modifierFlags ?? []
            apply(mods.contains(.shift) ? .add : mods.contains(.option) ? .remove : .replace)
        case #selector(NSResponder.cancelOperation(_:)):
            close()
        default:
            return false
        }
        return true
    }
}
