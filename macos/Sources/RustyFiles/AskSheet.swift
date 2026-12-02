import AppKit

/// The Ask sheet: a request in words, the plan it makes as a table (what each item becomes), and Apply. Nothing
/// is done until Apply; the plan only holds what the validator let through, and what it left out is listed
/// under the table with the reason. The engine is said plainly: the built-in rules, the on-device model, or
/// why the model is not there.
@MainActor
final class AskSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static var open: [AskSheet] = []

    /// Opens the sheet over `window` for `urls` (all in `base`); `request` is filled in and planned at once; `done` gets
    /// the names the items have afterwards.
    @discardableResult
    static func show(_ urls: [URL], base: URL, over window: NSWindow?, request: String? = nil, done: @escaping ([String]) -> Void) -> AskSheet {
        let s = AskSheet(urls: urls, base: base, done: done)
        open.append(s)
        if let window {
            window.beginSheet(s.panel) { _ in open.removeAll { $0 === s } }
        } else {
            s.panel.center()
            s.panel.makeKeyAndOrderFront(nil)
        }
        if let request, !request.isEmpty {
            s.field.stringValue = request
            s.makePlan()
        }
        return s
    }

    private let urls: [URL]
    private let base: URL
    private let done: ([String]) -> Void
    private var items: [AskItem]
    private(set) var plan: AskPlan?
    private var shownRows: [AskRow] = []
    private var working: Task<Void, Never>?
    private var generation = 0

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 620), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    private let field = NSTextField()
    private let planButton = NSButton(title: String(localized: "Make plan"), target: nil, action: nil)
    private let chips = NSStackView()
    private let engine = NSTextField(wrappingLabelWithString: "")
    private let table = NSTableView()
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let notes = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let apply = NSButton(title: String(localized: "Apply"), target: nil, action: nil)

    private init(urls: [URL], base: URL, done: @escaping ([String]) -> Void) {
        self.urls = urls
        self.base = base
        self.done = done
        items = urls.map(AskItem.load)
        super.init()
        build()
        showEngine()
    }

    // MARK: view

    private func build() {
        panel.title = String(localized: "Ask")
        panel.minSize = NSSize(width: 600, height: 480)
        let root = NSView()
        panel.contentView = root

        let count = items.count
        let heading = NSTextField(labelWithString: String(localized: "What should happen to these \(count) items in “\(base.lastPathComponent)”?"))
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.lineBreakMode = .byTruncatingMiddle

        field.placeholderString = String(localized: "For example: rename these photos by date taken")
        field.target = self
        field.action = #selector(makePlanAction)
        field.font = .systemFont(ofSize: 14)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        planButton.target = self
        planButton.action = #selector(makePlanAction)
        planButton.keyEquivalent = "\r"
        planButton.bezelStyle = .rounded
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let input = NSStackView(views: [field, spinner, planButton])
        input.spacing = 8

        chips.orientation = .horizontal
        chips.spacing = 6
        for text in AskRules.suggestions(for: items).prefix(3) {
            let b = NSButton(title: text, target: self, action: #selector(chipClicked(_:)))
            b.bezelStyle = .recessed
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            chips.addArrangedSubview(b)
        }

        engine.font = .systemFont(ofSize: 11)
        engine.textColor = .secondaryLabelColor

        for (id, title, width) in [("item", String(localized: "Item"), 220.0), ("becomes", String(localized: "Becomes"), 330.0), ("tags", String(localized: "Tags"), 80.0), ("note", String(localized: "Note"), 120.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            c.minWidth = 60
            c.resizingMask = .userResizingMask
            table.addTableColumn(c)
        }
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 26
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder

        summary.font = .systemFont(ofSize: 12, weight: .medium)
        notes.font = .systemFont(ofSize: 11)
        notes.textColor = .secondaryLabelColor
        notes.maximumNumberOfLines = 6

        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancelled))
        cancel.keyEquivalent = "\u{1b}"
        apply.target = self
        apply.action = #selector(applied)
        apply.isEnabled = false
        apply.bezelStyle = .rounded
        let buttons = NSStackView(views: [NSView(), cancel, apply])
        buttons.spacing = 8

        let stack = NSStackView(views: [heading, input, chips, engine, scroll, summary, notes, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            input.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32), scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            engine.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32), summary.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            notes.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32), buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
        ])
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
    }

    /// The line under the request: what answers it.
    private func showEngine(note: String? = nil) {
        var text = String(localized: "Built-in requests work without a model: names by date or number, prefix and suffix, letter case, spaces, moving by kind, folders by type or date, tags.") + " "
        switch AskModel.status() {
        case .available: text += String(localized: "Anything else goes to Apple’s on-device model, on this Mac.")
        case .unavailable(let why): text += String(localized: "Apple’s on-device model can’t be used here. \(why)")
        }
        engine.stringValue = note.map { $0 + "\n" + text } ?? text
    }

    // MARK: planning

    @objc private func chipClicked(_ sender: NSButton) {
        field.stringValue = sender.title
        makePlan()
    }

    @objc private func makePlanAction() { makePlan() }

    func makePlan() {
        let request = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { return }
        working?.cancel()
        generation += 1
        let gen = generation
        plan = nil
        summary.stringValue = ""
        refresh()
        spinner.startAnimation(nil)
        planButton.isEnabled = false
        let current = items
        let base = base
        let tags = TagStore.all.map(\.name)
        working = Task { [weak self] in
            let outcome = await Self.makePlan(request, items: current, base: base, tags: tags)
            await MainActor.run {
                guard let self, gen == self.generation else { return }
                self.spinner.stopAnimation(nil)
                self.planButton.isEnabled = true
                switch outcome {
                case .plan(let p, let loaded):
                    self.items = loaded
                    self.plan = p
                    self.showEngine()
                case .nothing(let message):
                    self.showEngine()
                    self.summary.stringValue = message
                }
                self.refresh()
            }
        }
    }

    enum Outcome: Sendable {
        case plan(AskPlan, [AskItem])
        case nothing(String)
    }

    /// The plan for a request: by rule when the rules know it, else by the model. Reads the pictures' dates
    /// first when the request needs them. Off the main thread.
    nonisolated static func makePlan(_ request: String, items: [AskItem], base: URL, tags: [String] = []) async -> Outcome {
        var items = items
        if let first = AskRules.plan(for: request, items: items, tags: tags) {
            if first.needsTaken { items = await withTaken(items) }
            let r = AskRules.plan(for: request, items: items, tags: tags) ?? first
            return .plan(AskValidator.plan(r.proposals, items: items, base: base, summary: r.summary, source: .rules, notes: r.notes), items)
        }
        switch AskModel.status() {
        case .unavailable(let why) where AskModel.stub == nil:
            return .nothing(String(localized: "That isn’t a request the app knows by rule, and the on-device model can’t be used: \(why)"))
        default:
            break
        }
        do {
            items = await withTaken(items)
            let answer = try await AskModel.propose(request, items: items)
            var notes: [String] = []
            if answer.proposals.isEmpty { notes.append(String(localized: "The model made no steps for this request.")) }
            return .plan(AskValidator.plan(answer.proposals, items: items, base: base, summary: answer.summary, source: .model, notes: notes), items)
        } catch {
            return .nothing(error.localizedDescription)
        }
    }

    /// The items with the date each picture was taken, read where there is one.
    nonisolated static func withTaken(_ items: [AskItem]) async -> [AskItem] {
        var out = items
        for i in out.indices where out[i].taken == nil && !out[i].isDir {
            if case .date(let d)? = await RenameMetadata.load(out[i].url)[.dateTaken] { out[i].taken = d }
        }
        return out
    }

    // MARK: table

    private func refresh() {
        guard let plan else {
            shownRows = []
            apply.isEnabled = false
            apply.title = String(localized: "Apply")
            notes.stringValue = ""
            table.reloadData()
            return
        }
        shownRows = plan.rows.filter(\.changes)
        let n = plan.runnable.count, skipped = plan.skipped.count
        apply.isEnabled = n > 0
        apply.title = n == 1 ? String(localized: "Apply 1 change") : String(localized: "Apply \(n) changes")
        var line = plan.summary.isEmpty ? "" : plan.summary
        if shownRows.isEmpty { line = (line.isEmpty ? "" : line + ". ") + String(localized: "Nothing would change.") }
        if plan.unchanged > 0, !shownRows.isEmpty { let n = plan.unchanged; line += (line.isEmpty ? "" : " · ") + String(localized: "\(n) unchanged") }
        if skipped > 0 { let n = skipped; line += " · " + String(localized: "\(n) left out") }
        summary.stringValue = line
        var extra = plan.notes
        if !plan.newFolders.isEmpty { extra.append(String(localized: "New folders: \(plan.newFolders.joined(separator: ", "))")) }
        for r in plan.refused { extra.append(String(localized: "Left out: \(r.text) — \(r.reason)")) }
        notes.stringValue = extra.joined(separator: "\n")
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shownRows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard shownRows.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        let r = shownRows[row]
        let skipped = r.problem != nil
        switch id {
        case "item":
            let cell = NSTableCellView()
            let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: r.item.url.path))
            let t = NSTextField(labelWithString: r.item.name)
            t.lineBreakMode = .byTruncatingMiddle
            t.textColor = skipped ? .tertiaryLabelColor : .labelColor
            let stack = NSStackView(views: [icon, t])
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            ])
            return cell
        case "becomes":
            var text = r.renames ? r.newName : ""
            if let f = r.folder { text = f + "/" + (r.renames ? r.newName : r.item.name) }
            return Self.text(text.isEmpty ? "—" : "→ " + text, color: skipped ? .tertiaryLabelColor : .labelColor)
        case "tags":
            return Self.text(r.addTags.joined(separator: ", "), color: .secondaryLabelColor)
        default:
            return Self.text(r.problem ?? "", color: .systemRed)
        }
    }

    private static func text(_ s: String, color: NSColor) -> NSView {
        let cell = NSTableCellView()
        let t = NSTextField(labelWithString: s)
        t.textColor = color
        t.lineBreakMode = .byTruncatingMiddle
        t.toolTip = s
        t.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(t)
        NSLayoutConstraint.activate([t.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), t.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4), t.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }

    // MARK: finishing

    private func close() {
        working?.cancel()
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
        Self.open.removeAll { $0 === self }
    }

    @objc private func cancelled() { close() }

    @objc private func applied() {
        guard let plan, !plan.runnable.isEmpty else { return }
        let done = self.done
        close()
        Task.detached(priority: .userInitiated) {
            let result = Result { try AskExecutor.run(plan) }
            await MainActor.run {
                switch result {
                case .success(let r):
                    FileUndo.shared.record(r.undo, title: String(localized: "Ask"))
                    // the names the items have now, for the list to select
                    done(plan.runnable.map { $0.newName })
                case .failure(let e):
                    if let undo = (e as? AskExecutor.Failure)?.undo { FileUndo.shared.record(undo, title: String(localized: "Ask")) }
                    NSAlert(error: e).runModal()
                    done([])
                }
            }
        }
    }

    /// For a test: the sheet's table as text, one line per row.
    var tableText: [String] {
        shownRows.map { r in
            var s = r.item.name + " → " + (r.folder.map { $0 + "/" } ?? "") + r.newName
            if !r.addTags.isEmpty { s += " [" + r.addTags.joined(separator: ",") + "]" }
            if let p = r.problem { s += " !" + p }
            return s
        }
    }
}

// MARK: - where it is opened from

extension FileListController {
    /// Ask works on items in the open folder: not in an archive, a search or a gathered list.
    var canAsk: Bool {
        guard archive == nil, let dir = url, dir.isFileURL, !isGathered, !TrashBin.contains(dir) else { return false }
        let urls = selectedURLs
        return !urls.isEmpty && urls.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL }
    }

    func askSelected(request: String? = nil) {
        guard canAsk, let dir = url else { return }
        AskSheet.show(selectedURLs, base: dir, over: card.window, request: request) { [weak self] names in self?.onReload?(names, false) }
    }

    /// Right-click on apps: whether the selection is only applications.
    var selectionIsApps: Bool {
        let urls = selectedURLs
        return archive == nil && !urls.isEmpty && AppDeleter.apps(in: urls).count == urls.count
    }

    func checkSelectedForUpdates() {
        AppUpdatesWindow.show(AppDeleter.apps(in: selectedURLs))
    }
}

extension BrowserWindowController {
    @objc func askSelection(_ sender: Any?) { list.askSelected() }
    @objc func checkApplicationUpdates(_ sender: Any?) { AppUpdatesWindow.checkAll() }

    /// The Tools menu's Ask and update entries: nil for any other command.
    func macDevValidate(_ item: NSMenuItem) -> Bool? {
        switch item.action {
        case #selector(askSelection(_:)): return list.canAsk
        case #selector(checkApplicationUpdates(_:)): return true
        default: return nil
        }
    }
}
