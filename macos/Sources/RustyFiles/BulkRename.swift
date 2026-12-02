import AppKit

/// Bulk rename (Multi-Rename): a list of rules applied one after the other (change case,
/// replace text, add text, a date, a sequence number or file metadata, or a name pattern),
/// each added, removed and moved on its card. The new names are previewed as the rules are
/// typed, conflicts in red, and Rename waits until there are none. A list of rules can be
/// saved as a preset and opened again from the sheet or the context menu. The renames run in
/// a swap-safe order (rf-core's plan) and ⌘Z takes them all back at once. Items from one
/// folder at a time. The rules and what they do: RenameRules.swift.
@MainActor
final class BulkRenameSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSplitViewDelegate {
    private static var open: [BulkRenameSheet] = []

    /// Opens the sheet over `window` for `urls` (all in one folder), with `preset`'s rules in
    /// it to look over; `done` gets the new names.
    static func show(_ urls: [URL], over window: NSWindow?, preset: RenamePreset? = nil, done: @escaping ([String]) -> Void) {
        guard let first = urls.first else { return }
        let dir = first.deletingLastPathComponent()
        let one = urls.filter { $0.deletingLastPathComponent() == dir }
        let s = BulkRenameSheet(urls: one, dir: dir, rules: preset?.rules, done: done)
        open.append(s)
        if let window {
            window.beginSheet(s.panel) { _ in open.removeAll { $0 === s } }
        } else {
            s.panel.center()
            s.panel.makeKeyAndOrderFront(nil)
        }
    }

    nonisolated static func message(_ p: RenameProblem) -> String {
        switch p {
        case .empty: String(localized: "The name would be empty")
        case .invalidChars: String(localized: "Not allowed in a name: < > : \" / \\ | ? *")
        case .trailingDotSpace: String(localized: "A name can’t end with a dot or a space")
        case .reserved: String(localized: "A name the system keeps for itself")
        case .tooLong: String(localized: "The name is too long")
        case .duplicate: String(localized: "Another item gets the same name")
        case .exists: String(localized: "An item with this name is already in the folder")
        }
    }

    private struct Row {
        var name: String
        var problem: RenameProblem?
    }

    private enum MetaState { case idle, loading, loaded }

    private let urls: [URL]
    private let dir: URL
    private let done: ([String]) -> Void
    private var files: [RenameFile]
    private let existing: [String]
    private var rules: [RenameRule]
    private var rows: [Row] = []
    private var errors: [Int: String] = [:]
    private var metaState = MetaState.idle
    private var metaTask: Task<Void, Never>?

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 780, height: 660), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    private let split = NSSplitView()
    private let rulesHost = FlippedView()
    private var cardConstraints: [NSLayoutConstraint] = []
    private let emptyRules = NSTextField(wrappingLabelWithString: String(localized: "No rules: the names stay as they are. Add one with “Add rule”."))
    private var editors: [RenameRuleEditor] = []
    private let presets = NSPopUpButton(frame: .zero, pullsDown: true)
    private let table = NSTableView()
    private let summary = NSTextField(labelWithString: "")
    private let apply = NSButton(title: String(localized: "Rename"), target: nil, action: nil)

    private init(urls: [URL], dir: URL, rules: [RenameRule]?, done: @escaping ([String]) -> Void) {
        self.urls = urls
        self.dir = dir
        self.done = done
        self.rules = rules ?? [RenameRule(.replace)]
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .contentModificationDateKey, .creationDateKey]
        files = urls.map { u in
            let v = try? u.resourceValues(forKeys: keys)
            // a package (an .app) is one file with an extension, not a folder
            return RenameFile(name: u.lastPathComponent, isDir: (v?.isDirectory ?? false) && !(v?.isPackage ?? false), modified: v?.contentModificationDate, created: v?.creationDate)
        }
        let batch = Set(urls.map(\.lastPathComponent))
        existing = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !batch.contains($0) }
        super.init()
        build()
        rebuildCards()
        refresh()
    }

    // MARK: view

    private func build() {
        panel.title = String(localized: "Bulk rename")
        panel.minSize = NSSize(width: 640, height: 480)
        let root = NSView()
        panel.contentView = root

        let heading = NSTextField(labelWithString: String(localized: "Rules, applied in this order"))
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let add = NSButton(title: String(localized: "Add rule"), image: NSImage(systemSymbolName: "plus", accessibilityDescription: nil) ?? NSImage(), target: self, action: #selector(addRule))
        add.bezelStyle = .rounded
        add.imagePosition = .imageLeading
        add.controlSize = .small
        presets.controlSize = .small
        presets.bezelStyle = .rounded
        presets.setContentHuggingPriority(.required, for: .horizontal)
        let header = NSStackView(views: [heading, NSView(), add, presets])
        header.orientation = .horizontal
        header.spacing = 8

        // the cards, in a scroll view of their own above the preview
        rulesHost.translatesAutoresizingMaskIntoConstraints = false
        emptyRules.textColor = .secondaryLabelColor
        emptyRules.alignment = .center
        let rulesScroll = NSScrollView()
        rulesScroll.documentView = rulesHost
        rulesScroll.hasVerticalScroller = true
        rulesScroll.drawsBackground = false
        rulesScroll.borderType = .noBorder
        rulesScroll.autohidesScrollers = true
        let clip = rulesScroll.contentView
        NSLayoutConstraint.activate([
            rulesHost.leadingAnchor.constraint(equalTo: clip.leadingAnchor), rulesHost.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            rulesHost.topAnchor.constraint(equalTo: clip.topAnchor),
        ])

        let oldColumn = NSTableColumn(identifier: .init("old"))
        oldColumn.title = String(localized: "Old name")
        let newColumn = NSTableColumn(identifier: .init("new"))
        newColumn.title = String(localized: "New name")
        for c in [oldColumn, newColumn] {
            c.width = 340
            c.resizingMask = .autoresizingMask
            table.addTableColumn(c)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.allowsMultipleSelection = false
        let previewScroll = NSScrollView()
        previewScroll.documentView = table
        previewScroll.hasVerticalScroller = true
        previewScroll.borderType = .bezelBorder

        split.isVertical = false
        split.dividerStyle = .thin
        split.delegate = self
        split.addArrangedSubview(rulesScroll)
        split.addArrangedSubview(previewScroll)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)

        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancelled))
        cancel.keyEquivalent = "\u{1b}"
        apply.target = self
        apply.action = #selector(applied)
        apply.keyEquivalent = "\r"
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [summary, NSView(), cancel, apply])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        for v in [header, split, buttons] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let m: CGFloat = 16
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: m), header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            split.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10), split.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            buttons.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 12), buttons.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m), buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -m),
        ])
        rebuildPresetsMenu()
        // the divider after the first layout: the cards get room for about three rules
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            panel.layoutIfNeeded()
            split.setPosition(split.bounds.height * 0.58, ofDividerAt: 0)
        }
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { 110 }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { splitView.bounds.height - 120 }

    // MARK: rules

    private func rebuildCards() {
        NSLayoutConstraint.deactivate(cardConstraints)
        cardConstraints = []
        for v in rulesHost.subviews { v.removeFromSuperview() }
        editors = rules.enumerated().map { i, rule in
            let e = RenameRuleEditor(rule: rule, index: i, count: rules.count)
            e.onChange = { [weak self] r in
                guard let self, rules.indices.contains(i) else { return }
                rules[i] = r
                refresh()
            }
            e.onKind = { [weak self] kind in
                guard let self, rules.indices.contains(i) else { return }
                rules[i] = RenameRule(kind)
                changedStructure()
            }
            e.onMove = { [weak self] by in
                guard let self, rules.indices.contains(i + by) else { return }
                rules.swapAt(i, i + by)
                changedStructure()
            }
            e.onRemove = { [weak self] in
                guard let self, rules.indices.contains(i) else { return }
                rules.remove(at: i)
                changedStructure()
            }
            return e
        }
        // one under the other, as wide as the list
        var views: [NSView] = editors.map(\.view)
        if rules.isEmpty { views = [emptyRules] }
        var above: NSView?
        for v in views {
            v.translatesAutoresizingMaskIntoConstraints = false
            rulesHost.addSubview(v)
            cardConstraints += [
                v.leadingAnchor.constraint(equalTo: rulesHost.leadingAnchor), v.trailingAnchor.constraint(equalTo: rulesHost.trailingAnchor),
                v.topAnchor.constraint(equalTo: above?.bottomAnchor ?? rulesHost.topAnchor, constant: above == nil ? 2 : 8),
            ]
            above = v
        }
        if let above { cardConstraints.append(above.bottomAnchor.constraint(equalTo: rulesHost.bottomAnchor, constant: -8)) }
        NSLayoutConstraint.activate(cardConstraints)
    }

    private func changedStructure() {
        rebuildCards()
        refresh()
    }

    @objc private func addRule() {
        // a new rule is a text replacement until its kind is chosen
        rules.append(RenameRule(.replace))
        changedStructure()
        // scrolled to the new card once the layout has it
        DispatchQueue.main.async { [weak self] in
            guard let card = self?.editors.last?.view else { return }
            card.scrollToVisible(card.bounds.insetBy(dx: 0, dy: -8))
        }
    }

    // MARK: presets

    private func rebuildPresetsMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: String(localized: "Presets"), action: nil, keyEquivalent: "")
        let list = RenamePresetStore.shared.all
        if list.isEmpty {
            let none = menu.addItem(withTitle: String(localized: "No saved presets"), action: nil, keyEquivalent: "")
            none.isEnabled = false
        }
        for p in list {
            menu.addItem(ClosureMenuItem(title: p.name) { [weak self] in
                self?.rules = p.rules
                self?.changedStructure()
            })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: String(localized: "Save as Preset…")) { [weak self] in self?.askSave() })
        for (title, act) in [(String(localized: "Rename Preset"), true), (String(localized: "Delete Preset"), false)] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = !list.isEmpty
            let sub = NSMenu()
            for p in list {
                sub.addItem(ClosureMenuItem(title: p.name) { [weak self] in act ? self?.askRename(p) : self?.askDelete(p) })
            }
            item.submenu = sub
            menu.addItem(item)
        }
        presets.menu = menu
    }

    /// An alert with one text field; `then` gets the text when OK was pressed and it is not empty.
    private func askName(_ title: String, _ info: String, _ ok: String, initial: String, then: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.addButton(withTitle: ok)
        alert.addButton(withTitle: String(localized: "Cancel"))
        let f = NSTextField(string: initial)
        f.placeholderString = String(localized: "Preset name")
        f.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        alert.accessoryView = f
        alert.window.initialFirstResponder = f
        alert.beginSheetModal(for: panel) { response in
            let name = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if response == .alertFirstButtonReturn, !name.isEmpty { then(name) }
        }
    }

    private func askSave() {
        askName(String(localized: "Save as Preset"), String(localized: "The rules are kept under this name. A preset with the same name is replaced."), String(localized: "Save"), initial: "") { [weak self] name in
            guard let self else { return }
            RenamePresetStore.shared.save(name: name, rules: rules)
            rebuildPresetsMenu()
            if RenamePresetStore.shared.takeResetNotice() {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "The saved presets could not be read")
                alert.informativeText = String(localized: "A new list was started with this preset. The old data is kept in the settings under “renamePresets.unreadable”.")
                alert.beginSheetModal(for: panel)
            }
        }
    }

    private func askRename(_ p: RenamePreset) {
        askName(String(localized: "Rename Preset"), "", String(localized: "Rename"), initial: p.name) { [weak self] name in
            RenamePresetStore.shared.rename(p.id, to: name)
            self?.rebuildPresetsMenu()
        }
    }

    private func askDelete(_ p: RenamePreset) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete the preset “\(p.name)”?")
        alert.informativeText = String(localized: "The rules in this window stay as they are.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            RenamePresetStore.shared.delete(p.id)
            self?.rebuildPresetsMenu()
        }
    }

    // MARK: computing

    private func context() -> RenameContext {
        var c = RenameContext()
        c.turkish = AppSettings.speaksTurkish
        return c
    }

    /// Reads the files' metadata, once, when a rule first needs it (it can take a while for many files).
    private func loadMetadataIfNeeded() {
        guard metaState == .idle, rules.contains(where: \.needsMetadata) else { return }
        metaState = .loading
        let urls = self.urls
        metaTask = Task { [weak self] in
            var all: [Int: [RenameMeta: RenameMetaValue]] = [:]
            // a few at a time: each is a disk read
            let batch = 12
            for lo in stride(from: 0, to: urls.count, by: batch) {
                if Task.isCancelled { return }
                await withTaskGroup(of: (Int, [RenameMeta: RenameMetaValue]).self) { group in
                    for i in lo..<min(lo + batch, urls.count) { group.addTask { (i, await RenameMetadata.load(urls[i])) } }
                    for await (i, m) in group { all[i] = m }
                }
            }
            guard let self, !Task.isCancelled else { return }
            metaState = .loaded
            for i in files.indices { files[i].meta = all[i] ?? [:] }
            refresh()
        }
    }

    private func refresh() {
        loadMetadataIfNeeded()
        let comp = RenameEngine.compute(files: files, rules: rules, context: context())
        errors = comp.errors
        let problems = renameCheck(old: files.map(\.name), new: comp.names, existing: existing)
        rows = zip(comp.names, problems).map { Row(name: $0, problem: $1) }
        for (i, e) in editors.enumerated() { e.show(error: comp.errors[i], missing: comp.missing[i] ?? 0) }
        table.reloadData()
        let conflicts = rows.filter { $0.problem != nil }.count
        let changes = zip(files, rows).filter { $0.0.name != $0.1.name && $0.1.problem == nil }.count
        let loading = metaState == .loading && rules.contains(where: \.needsMetadata)
        summary.textColor = .secondaryLabelColor
        if !comp.errors.isEmpty {
            summary.stringValue = String(localized: "Fix the rules marked in red to rename")
            summary.textColor = .systemRed
        } else if conflicts > 0 {
            summary.stringValue = String(localized: "\(conflicts) conflicts: fix them to apply")
            summary.textColor = .systemRed
        } else if loading {
            summary.stringValue = String(localized: "Reading the files’ metadata…")
        } else {
            let count = files.count
            summary.stringValue = String(localized: "\(changes) of \(count) will change")
        }
        apply.isEnabled = comp.errors.isEmpty && conflicts == 0 && changes > 0 && !loading
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let isNew = tableColumn?.identifier.rawValue == "new"
        let id = NSUserInterfaceItemIdentifier(isNew ? "new" : "old")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? RenameRowCell) ?? RenameRowCell(identifier: id)
        let file = files[row]
        if isNew {
            let r = rows[row]
            cell.set(icon: nil, name: r.name, changed: r.name != file.name, problem: r.problem.map(Self.message))
        } else {
            cell.set(icon: NSWorkspace.shared.icon(forFile: urls[row].path), name: file.name, changed: true, problem: nil)
        }
        return cell
    }

    // MARK: finishing

    private func close() {
        metaTask?.cancel()
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
        Self.open.removeAll { $0 === self }
    }

    @objc private func cancelled() { close() }

    @objc private func applied() {
        let pairs = zip(files, rows).filter { $0.0.name != $0.1.name }.map { (from: $0.0.name, to: $0.1.name) }
        let names = pairs.map(\.to)
        let done = self.done
        let dir = self.dir
        close()
        Task.detached(priority: .userInitiated) {
            let result = Result { try RenameRunner.run(pairs, in: dir) }
            await MainActor.run {
                switch result {
                case .success(let undo):
                    FileUndo.shared.record(undo, title: String(localized: "Bulk Rename"))
                    done(names)
                case .failure(let e):
                    // what could not be put back after a failure is still undoable
                    if let undo = (e as? RenameFailure)?.undo { FileUndo.shared.record(undo, title: String(localized: "Bulk Rename")) }
                    NSAlert(error: e).runModal()
                    done([])
                }
            }
        }
    }
}

/// A cell of the preview: an optional icon, the name, and what is wrong with it on the right.
@MainActor
private final class RenameRowCell: NSTableCellView {
    private let name = NSTextField(labelWithString: "")
    private let problem = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let warning = NSImageView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        problem.font = .systemFont(ofSize: 11)
        problem.textColor = .systemRed
        problem.lineBreakMode = .byTruncatingTail
        problem.setContentCompressionResistancePriority(.init(260), for: .horizontal)
        warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        warning.contentTintColor = .systemRed
        let stack = NSStackView(views: [icon, warning, name, problem])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            warning.widthAnchor.constraint(equalToConstant: 14),
        ])
        textField = name
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `changed`: false greys the name (the rules left it alone).
    func set(icon image: NSImage?, name text: String, changed: Bool, problem message: String?) {
        icon.image = image
        icon.isHidden = image == nil
        name.stringValue = text
        name.textColor = message != nil ? .systemRed : changed ? .labelColor : .secondaryLabelColor
        warning.isHidden = message == nil
        problem.stringValue = message ?? ""
        problem.isHidden = message == nil
        toolTip = message
    }
}
