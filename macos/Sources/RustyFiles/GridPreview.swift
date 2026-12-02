import AppKit

enum PreviewFormat {
    nonisolated(unsafe) private static let formatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    static func int(_ n: Int) -> String { formatter.string(from: NSNumber(value: n)) ?? String(n) }
}

/// A table whose cells can be selected as a rectangle (click, shift-click, drag, arrow keys) and copied as
/// tab-separated text, which pastes into a spreadsheet as it is. Column 0 holds row numbers: clicking one
/// selects the row.
@MainActor
final class GridTableView: NSTableView {
    var cellText: (Int, Int) -> String = { _, _ in "" }
    var headerText: (Int) -> String = { _ in "" }
    private(set) var anchor: (row: Int, col: Int)?
    private(set) var focus: (row: Int, col: Int)?

    override var acceptsFirstResponder: Bool { true }

    /// The selected rectangle, in table columns (1 is the first data column).
    var selection: (rows: ClosedRange<Int>, cols: ClosedRange<Int>)? {
        guard let a = anchor, let f = focus else { return nil }
        return (min(a.row, f.row)...max(a.row, f.row), min(a.col, f.col)...max(a.col, f.col))
    }

    func select(anchor a: (Int, Int)?, focus f: (Int, Int)?) {
        anchor = a.map { (row: $0.0, col: $0.1) }
        focus = f.map { (row: $0.0, col: $0.1) }
        needsDisplay = true
    }

    func clearSelection() { select(anchor: nil, focus: nil) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let s = selection, s.rows.upperBound < numberOfRows, s.cols.upperBound < numberOfColumns else { return }
        let r = rect(ofRow: s.rows.lowerBound).union(rect(ofRow: s.rows.upperBound))
        let c = rect(ofColumn: s.cols.lowerBound).union(rect(ofColumn: s.cols.upperBound))
        let box = NSRect(x: c.minX, y: r.minY, width: c.width, height: r.height)
        NSColor.controlAccentColor.withAlphaComponent(0.22).setFill()
        box.fill()
        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5))
        path.lineWidth = 1
        path.stroke()
    }

    private func cell(at event: NSEvent) -> (row: Int, col: Int)? {
        let p = convert(event.locationInWindow, from: nil)
        let r = row(at: p), c = column(at: p)
        guard r >= 0, c >= 0 else { return nil }
        return (r, c)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let hit = cell(at: event) else { return clearSelection() }
        let last = numberOfColumns - 1
        if hit.col == 0 {
            // the row number: the whole row
            select(anchor: (hit.row, 1), focus: (hit.row, last))
        } else if event.modifierFlags.contains(.shift), let a = anchor {
            select(anchor: (a.row, a.col), focus: (hit.row, hit.col))
        } else {
            select(anchor: (hit.row, hit.col), focus: (hit.row, hit.col))
        }
        // follow the drag, scrolling when it leaves the view
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            autoscroll(with: next)
            if let over = cell(at: next), let a = anchor {
                let c = max(over.col, 1)
                if hit.col == 0 {
                    select(anchor: (a.row, 1), focus: (over.row, last))
                } else {
                    select(anchor: (a.row, a.col), focus: (over.row, c))
                }
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        let key = event.specialKey
        let extend = event.modifierFlags.contains(.shift)
        func move(_ dr: Int, _ dc: Int) {
            guard numberOfRows > 0, numberOfColumns > 1 else { return }
            let from = focus ?? (row: 0, col: 1)
            let to = (row: min(max(from.row + dr, 0), numberOfRows - 1), col: min(max(from.col + dc, 1), numberOfColumns - 1))
            if extend, let a = anchor { select(anchor: (a.row, a.col), focus: (to.row, to.col)) } else { select(anchor: (to.row, to.col), focus: (to.row, to.col)) }
            scrollRowToVisible(to.row)
            scrollColumnToVisible(to.col)
        }
        switch key {
        case .upArrow: move(-1, 0)
        case .downArrow: move(1, 0)
        case .leftArrow: move(0, -1)
        case .rightArrow: move(0, 1)
        case .pageUp: move(-20, 0)
        case .pageDown: move(20, 0)
        case .home: move(-numberOfRows, 0)
        case .end: move(numberOfRows, 0)
        default: super.keyDown(with: event)
        }
    }

    override func selectAll(_ sender: Any?) {
        guard numberOfRows > 0, numberOfColumns > 1 else { return }
        select(anchor: (0, 1), focus: (numberOfRows - 1, numberOfColumns - 1))
    }

    /// The selection as text: tab between cells, a line break between rows.
    func selectedText(withHeaders: Bool = false) -> String? {
        guard let s = selection, s.rows.upperBound < numberOfRows else { return nil }
        var lines: [String] = []
        if withHeaders { lines.append(s.cols.map { headerText($0) }.joined(separator: "\t")) }
        for r in s.rows { lines.append(s.cols.map { cellText(r, $0).replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\t")) }
        return lines.joined(separator: "\n")
    }

    @objc func copy(_ sender: Any?) { copyToPasteboard(withHeaders: false) }

    func copyToPasteboard(withHeaders: Bool) {
        guard let text = selectedText(withHeaders: withHeaders) else { return NSSound.beep() }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func copyWithHeaders(_ sender: Any?) { copyToPasteboard(withHeaders: true) }

    @objc func copyRow(_ sender: Any?) {
        guard let f = focus, numberOfColumns > 1 else { return }
        select(anchor: (f.row, 1), focus: (f.row, numberOfColumns - 1))
        copyToPasteboard(withHeaders: false)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let hit = cell(at: event), hit.col > 0 {
            // a right click inside the selection keeps it; elsewhere it selects the cell under the pointer
            if let s = selection, s.rows.contains(hit.row), s.cols.contains(hit.col) {} else { select(anchor: (hit.row, hit.col), focus: (hit.row, hit.col)) }
        }
        let menu = NSMenu()
        for (title, action) in [
            (String(localized: "Copy"), #selector(copy(_:))),
            (String(localized: "Copy with Column Names"), #selector(copyWithHeaders(_:))),
            (String(localized: "Copy Row"), #selector(copyRow(_:))),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = selection != nil
            menu.addItem(item)
        }
        return menu
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selection != nil }
        return super.validateUserInterfaceItem(item)
    }
}

/// A source's rows as a table with a find field, sorting by clicking a header, paging, and copying cells.
/// Pages are read on a background queue; a newer request makes an older answer be dropped.
@MainActor
final class GridPreviewView: FlippedView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let top = FlippedView()
    private let bottom = FlippedView()
    private let choice = NSPopUpButton(frame: .zero, pullsDown: false)
    private let search = NSSearchField()
    private let table = GridTableView()
    private let scroll = NSScrollView()
    private let previous = NSButton()
    private let next = NSButton()
    private let status = NSTextField(labelWithString: "")
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let message = NSTextField(wrappingLabelWithString: "")

    private var source: GridSource?
    private var query = GridQuery()
    private var rows: [[String]] = []
    private var numbers: [Int] = []
    private var total: Int?
    private var generation = 0
    private var countGeneration = 0
    private let queue = DispatchQueue(label: "rustyfiles.grid", qos: .userInitiated)
    private let countQueue = DispatchQueue(label: "rustyfiles.grid.count", qos: .utility)
    private let makeSource: @Sendable (Int) throws -> GridSource
    private let titles: [String]
    /// Called when the source can't be made (the file is not what its name says), so the pane can fall back.
    var onUnsupported: (() -> Void)?

    init(titles: [String], makeSource: @escaping @Sendable (Int) throws -> GridSource) {
        self.titles = titles
        self.makeSource = makeSource
        super.init(frame: .zero)
        choice.removeAllItems()
        choice.addItems(withTitles: titles)
        choice.controlSize = .small
        choice.font = Metrics.textXs
        choice.target = self
        choice.action = #selector(choiceChanged)
        search.placeholderString = String(localized: "Find")
        search.controlSize = .small
        search.font = Metrics.textXs
        search.delegate = self
        search.target = self
        search.action = #selector(findChanged)
        for (b, symbol, label, action) in [
            (previous, "chevron.left", String(localized: "Previous page"), #selector(goPrevious)),
            (next, "chevron.right", String(localized: "Next page"), #selector(goNext)),
        ] {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            b.bezelStyle = .accessoryBarAction
            b.isBordered = false
            b.target = self
            b.action = action
            b.toolTip = label
            b.setAccessibilityLabel(label)
            bottom.addSubview(b)
        }
        status.font = Metrics.textXs
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        noteLabel.font = NSFont.systemFont(ofSize: 10)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.maximumNumberOfLines = 3
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        message.font = Metrics.textXs
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.isHidden = true
        if titles.count > 1 { top.addSubview(choice) }
        top.addSubview(search)
        [status, spinner, noteLabel].forEach(bottom.addSubview)

        table.dataSource = self
        table.delegate = self
        table.headerView = NSTableHeaderView()
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.allowsColumnResizing = true
        table.selectionHighlightStyle = .none
        table.rowHeight = 18
        table.intercellSpacing = NSSize(width: 6, height: 1)
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.gridColor = NSColor.separatorColor.withAlphaComponent(0.4)
        table.cellText = { [weak self] r, c in self?.cellString(r, c) ?? "" }
        table.headerText = { [weak self] c in c > 0 ? self?.source?.columns[c - 1] ?? "" : "" }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        [top, scroll, bottom, message].forEach(addSubview)
        setAccessibilityLabel(String(localized: "Table preview"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: layout

    override func layout() {
        super.layout()
        let w = bounds.width
        let topH: CGFloat = 30
        top.frame = NSRect(x: 0, y: 0, width: w, height: topH)
        var x: CGFloat = 6
        if titles.count > 1 {
            let cw = min(max(choice.intrinsicContentSize.width, 80), w * 0.5)
            choice.frame = NSRect(x: x, y: 4, width: cw, height: 22)
            x += cw + 6
        }
        search.frame = NSRect(x: x, y: 4, width: max(w - x - 6, 60), height: 22)
        let noteH: CGFloat = noteLabel.stringValue.isEmpty ? 0 : min(noteLabel.sizeThatFits(NSSize(width: w - 16, height: 100)).height + 4, 44)
        let bottomH: CGFloat = 26 + noteH
        bottom.frame = NSRect(x: 0, y: bounds.height - bottomH, width: w, height: bottomH)
        noteLabel.preferredMaxLayoutWidth = w - 16
        noteLabel.frame = NSRect(x: 8, y: 2, width: w - 16, height: noteH)
        let by = noteH
        previous.frame = NSRect(x: 4, y: by + 2, width: 22, height: 22)
        next.frame = NSRect(x: 28, y: by + 2, width: 22, height: 22)
        spinner.frame = NSRect(x: 54, y: by + 6, width: 14, height: 14)
        status.frame = NSRect(x: spinner.isHidden ? 56 : 72, y: by + 5, width: max(w - 80, 20), height: 16)
        scroll.frame = NSRect(x: 0, y: topH, width: w, height: max(bounds.height - topH - bottomH, 20))
        message.frame = NSRect(x: 16, y: scroll.frame.midY - 20, width: max(w - 32, 20), height: 40)
    }

    override func updateLayer() {}

    // MARK: loading

    /// Makes source number `index` (a sheet, a table) and shows its first page.
    func load(_ index: Int = 0) {
        generation += 1
        let gen = generation
        stopCounting()
        showMessage(nil)
        spinner.isHidden = false
        spinner.startAnimation(nil)
        let make = makeSource
        queue.async { [weak self] in
            let result = Result { () -> (GridSource, GridPage) in
                let source = try make(index)
                return (source, try source.page(GridQuery()))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(let (source, page)):
                        self.source = source
                        self.query = GridQuery()
                        self.search.stringValue = ""
                        self.buildColumns(source, firstRows: page.rows)
                        self.apply(page)
                    case .failure(let error):
                        self.spinner.stopAnimation(nil)
                        if case PreviewReadError.unsupported = error, let f = self.onUnsupported { return f() }
                        self.showMessage(error.localizedDescription)
                    }
                }
            }
        }
    }

    private func fetch() {
        guard let source else { return }
        generation += 1
        let gen = generation
        let q = query
        stopCounting()
        (source as? SQLiteGrid)?.cancelPage()
        spinner.isHidden = false
        spinner.startAnimation(nil)
        needsLayout = true
        queue.async { [weak self] in
            let result = Result { try source.page(q) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(let page): self.apply(page)
                    case .failure(let error):
                        self.spinner.stopAnimation(nil)
                        self.showMessage(error.localizedDescription)
                    }
                }
            }
        }
    }

    /// The file shown changed: whatever is running (a page, a count) is told to stop, and its answer is dropped.
    func teardown() {
        generation += 1
        stopCounting()
        (source as? SQLiteGrid)?.cancelPage()
        source = nil
    }

    private func stopCounting() {
        countGeneration += 1
        (source as? SQLiteGrid)?.stopCounting()
    }

    private func apply(_ page: GridPage) {
        spinner.stopAnimation(nil)
        rows = page.rows
        numbers = page.numbers
        total = page.total
        table.clearSelection()
        table.reloadData()
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: -scroll.contentView.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
        previous.isEnabled = query.page > 0
        next.isEnabled = page.hasMore
        if let source { noteLabel.stringValue = source.note ?? "" }
        showMessage(rows.isEmpty ? (query.find.isEmpty ? String(localized: "No rows.") : String(localized: "Nothing found.")) : nil)
        updateStatus(estimate: page.estimate)
        // a source that can't count with each page does it in the background
        if page.total == nil, page.estimate == nil, let source {
            countGeneration += 1
            let cg = countGeneration, find = query.find
            countQueue.async { [weak self] in
                let n = source.count(find: find, cancelled: { false })
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, cg == self.countGeneration, let n else { return }
                        self.total = n
                        self.updateStatus(estimate: nil)
                    }
                }
            }
        }
        needsLayout = true
    }

    private func updateStatus(estimate: Int?) {
        guard !rows.isEmpty else { status.stringValue = ""; return }
        let from = PreviewFormat.int(query.page * query.size + 1), to = PreviewFormat.int(query.page * query.size + rows.count)
        if let t = total {
            let all = PreviewFormat.int(t)
            status.stringValue = String(localized: "Rows \(from)–\(to) of \(all)")
        } else if let e = estimate {
            let all = PreviewFormat.int(e)
            status.stringValue = String(localized: "Rows \(from)–\(to) of about \(all)")
        } else {
            status.stringValue = String(localized: "Rows \(from)–\(to)")
        }
    }

    private func showMessage(_ text: String?) {
        message.stringValue = text ?? ""
        message.isHidden = text == nil
        needsLayout = true
    }

    // MARK: columns

    private func buildColumns(_ source: GridSource, firstRows: [[String]]) {
        for c in table.tableColumns { table.removeTableColumn(c) }
        let number = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("#"))
        number.title = "#"
        number.width = 52
        number.minWidth = 30
        number.headerCell.alignment = .right
        table.addTableColumn(number)
        for (i, name) in source.columns.enumerated() {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(i)"))
            c.title = name
            var longest = name.count + 3
            for r in firstRows.prefix(60) where i < r.count { longest = max(longest, min(r[i].count, 60)) }
            c.width = min(max(CGFloat(longest) * 6.6 + 14, 54), 320)
            c.minWidth = 30
            table.addTableColumn(c)
        }
    }

    private func updateHeaders() {
        guard let source else { return }
        for (i, name) in source.columns.enumerated() {
            let arrow = query.sortColumn == i ? (query.ascending ? " ▲" : " ▼") : ""
            table.tableColumns[i + 1].title = name + arrow
        }
        table.headerView?.needsDisplay = true
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard let source, let i = table.tableColumns.firstIndex(of: tableColumn), i > 0 else { return }
        let c = i - 1
        // ascending, then descending, then the file's own order
        if query.sortColumn == c {
            if query.ascending { query.ascending = false } else { query.sortColumn = nil; query.ascending = true }
        } else {
            query.sortColumn = c
            query.ascending = true
        }
        _ = source
        query.page = 0
        updateHeaders()
        fetch()
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    private func cellString(_ row: Int, _ column: Int) -> String {
        guard row < rows.count else { return "" }
        if column == 0 { return String(numbers[row]) }
        let r = rows[row]
        return column - 1 < r.count ? r[column - 1] : ""
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let col = table.tableColumns.firstIndex(of: tableColumn) else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let field: NSTextField
        if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField { field = reused } else {
            field = NSTextField(labelWithString: "")
            field.identifier = id
            field.lineBreakMode = .byTruncatingTail
            field.cell?.truncatesLastVisibleLine = true
        }
        field.stringValue = cellString(row, col)
        if col == 0 {
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            field.textColor = .tertiaryLabelColor
            field.alignment = .right
        } else {
            field.font = NSFont.systemFont(ofSize: 11)
            field.textColor = field.stringValue == "NULL" ? .tertiaryLabelColor : .labelColor
            field.alignment = .left
        }
        return field
    }

    // MARK: controls

    @objc private func choiceChanged() { load(choice.indexOfSelectedItem) }

    @objc private func findChanged() {
        guard source != nil else { return }
        query.find = search.stringValue
        query.page = 0
        fetch()
    }

    @objc private func goPrevious() {
        guard query.page > 0 else { return }
        query.page -= 1
        fetch()
    }

    @objc private func goNext() {
        query.page += 1
        fetch()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘F puts the cursor in the find field
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "f" {
            window?.makeFirstResponder(search)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: for tests and the demo

    var shownRows: [[String]] { rows }
    var shownNumbers: [Int] { numbers }
    var columnTitles: [String] { table.tableColumns.dropFirst().map(\.title) }
    func demoChoose(_ i: Int) {
        choice.selectItem(at: i)
        load(i)
    }
    func demoSort(column: Int) {
        guard column < (source?.columns.count ?? 0) else { return }
        query.sortColumn = column
        query.ascending = true
        updateHeaders()
        fetch()
    }
    func demoFind(_ text: String) {
        search.stringValue = text
        findChanged()
    }
    func demoSelect(_ a: (Int, Int), _ b: (Int, Int)) { table.select(anchor: a, focus: b) }
    var selectedTextForTest: String? { table.selectedText() }
}
