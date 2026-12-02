import AppKit

/// A search answered by the file-name index: it hands over everything at once (the index answers in milliseconds),
/// best matches first. It is the search engine "Index" of the search options.
final class IndexSearchJob: SearchRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var hits: [String] = []
    private var finished = false
    private var cancelled = false
    private var total: UInt64 = 0
    private var parsed: IndexQuery?
    private var failure: String?

    /// The most hits a search keeps (as the walk does).
    static let maxHits = 50_000

    init(handle: IndexHandle, text: String, ctx: IndexParseContext, options: IndexSearchOptions) {
        Thread.detachNewThread { [self] in
            let a = handle.searchText(text: text, ctx: ctx, opts: options)
            lock.lock()
            if !cancelled { hits = a.hits.map(\.path) }
            total = a.total
            parsed = a.query
            failure = a.error
            finished = true
            lock.unlock()
        }
    }

    func take() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let out = hits
        hits = []
        return out
    }

    func isDone() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func cancel() {
        lock.lock()
        cancelled = true
        hits = []
        lock.unlock()
    }

    func foldersSeen() -> UInt64 { 0 }

    /// How the text was read, and how many matched (once done).
    var result: (query: IndexQuery, total: UInt64, error: String?)? {
        lock.lock()
        defer { lock.unlock() }
        return parsed.map { ($0, total, failure) }
    }
}

// MARK: how a query was understood

/// The parts of a query as short phrases ("PDF", "Larger than 500 MB", "Last month"): the line under the search field.
enum QueryChips {
    private static func kindTitle(_ k: String) -> String {
        switch k {
        case "spreadsheet": String(localized: "Spreadsheets")
        case "presentation": String(localized: "Presentations")
        default: SearchKind(rawValue: k)?.title ?? k
        }
    }

    private static func day(_ t: Int64) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(t)))
    }

    /// What the date part of a query asks, in words.
    static func dateText(_ q: IndexQuery) -> String? {
        guard q.mtimeFrom != nil || q.mtimeTo != nil else { return nil }
        switch q.dateLabel {
        case "today": return String(localized: "Modified today")
        case "yesterday": return String(localized: "Modified yesterday")
        case "thisweek": return String(localized: "Modified this week")
        case "lastweek": return String(localized: "Modified last week")
        case "thismonth": return String(localized: "Modified this month")
        case "lastmonth": return String(localized: "Modified last month")
        case "thisyear": return String(localized: "Modified this year")
        case "lastyear": return String(localized: "Modified last year")
        default: break
        }
        // a period's end is its next day's start: the last day shown is the day before
        switch (q.mtimeFrom, q.mtimeTo) {
        case (let f?, let t?): return String(localized: "Modified \(day(f)) – \(day(t - 1))")
        case (let f?, nil): return String(localized: "Modified since \(day(f))")
        case (nil, let t?): return String(localized: "Modified before \(day(t))")
        default: return nil
        }
    }

    static func sizeText(_ q: IndexQuery) -> String? {
        switch (q.sizeMin, q.sizeMax) {
        case (let a?, let b?): return String(localized: "Size \(formatSize(bytes: a)) – \(formatSize(bytes: b))")
        case (let a?, nil): return String(localized: "Larger than \(formatSize(bytes: a))")
        case (nil, let b?): return String(localized: "Smaller than \(formatSize(bytes: b))")
        default: return nil
        }
    }

    /// Every part the query asks for, in the order the line shows them.
    static func items(_ q: IndexQuery) -> [String] {
        var out: [String] = []
        if let k = q.kind { out.append(k.split(separator: ",").map { kindTitle(String($0)) }.joined(separator: ", ")) }
        if !q.exts.isEmpty { out.append(q.exts.map { "." + $0 }.joined(separator: " ")) }
        if q.onlyFiles { out.append(String(localized: "Files only")) }
        if !q.words.isEmpty { out.append(String(localized: "Name: \(q.words.joined(separator: " "))")) }
        if let p = q.pattern { out.append(String(localized: "Name like \(p)")) }
        if let r = q.regex { out.append(String(localized: "Regex: \(r)")) }
        if !q.excluded.isEmpty { out.append(String(localized: "Without: \(q.excluded.joined(separator: ", "))")) }
        if let s = sizeText(q) { out.append(s) }
        if let d = dateText(q) { out.append(d) }
        if !q.pathTerms.isEmpty { out.append(String(localized: "Path: \(q.pathTerms.joined(separator: ", "))")) }
        if !q.inNames.isEmpty { out.append(String(localized: "In folder: \(q.inNames.joined(separator: ", "))")) }
        if q.caseSensitive { out.append(String(localized: "Match case")) }
        return out
    }

    /// Whether a line is worth showing: the query asks for more than words.
    static func isStructured(_ q: IndexQuery) -> Bool {
        q.natural || q.kind != nil || !q.exts.isEmpty || q.sizeMin != nil || q.sizeMax != nil || q.mtimeFrom != nil || q.mtimeTo != nil || q.regex != nil || q.pattern != nil
            || !q.pathTerms.isEmpty || !q.inNames.isEmpty || !q.excluded.isEmpty || q.onlyFiles || q.caseSensitive
    }

    /// The line as one text ("Understood as: PDF · Modified last month").
    static func line(_ q: IndexQuery) -> String {
        String(localized: "Understood as: \(items(q).joined(separator: " · "))")
    }
}

/// The chips of a query drawn in a row.
final class ChipsView: FlippedView {
    var chips: [String] = [] { didSet { needsDisplay = true } }
    var trailing = "" { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        var x: CGFloat = 0
        let h = bounds.height
        let trailW = trailing.isEmpty ? 0 : (trailing as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5)]).width + 8
        for c in chips {
            let size = (c as NSString).size(withAttributes: [.font: font])
            let w = min(size.width + 16, max(bounds.width - trailW - x, 0))
            guard w > 24 else { break }
            let r = NSRect(x: x, y: (h - 22) / 2, width: w, height: 22)
            p.accent.withAlphaComponent(p.dark ? 0.28 : 0.14).setFill()
            NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11).fill()
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            (c as NSString).draw(in: NSRect(x: r.minX + 8, y: r.minY + 3, width: r.width - 16, height: 16), withAttributes: [.font: font, .foregroundColor: p.text, .paragraphStyle: para])
            x += w + 6
        }
        if !trailing.isEmpty {
            let right = NSMutableParagraphStyle()
            right.alignment = .right
            (trailing as NSString).draw(
                in: NSRect(x: bounds.width - trailW, y: (h - 15) / 2, width: trailW, height: 15),
                withAttributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: p.textTertiary, .paragraphStyle: right])
        }
    }
}

// MARK: results as you type

/// The results that appear under the search field while typing: the best matches of the index, a line saying how the text was
/// understood, and the number found. ↓ and ↑ pick a result (Enter opens it); Enter with none picked searches as before.
@MainActor
final class SearchDropdown: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let chips = ChipsView()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let foot = ChipsView()
    private weak var parent: NSWindow?
    private var hits: [IndexHit] = []
    private var total: UInt64 = 0
    private var parsed: IndexQuery?
    private var anchor = NSRect.zero
    private var picked = -1
    private let rowHeight: CGFloat = 38
    private let maxRows = 8
    var onOpen: ((URL, Bool) -> Void)?
    private var scopeName = ""
    private var trailing: String?

    override init() {
        super.init()
        let col = NSTableColumn(identifier: .init("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        foot.chips = []
    }

    /// The panel, made the first time results are shown: each window has two of these, and making their panels with the
    /// window held its first appearance back (about 7 ms each).
    private var madePanel: NSPanel?
    private var panel: NSPanel {
        if let madePanel { return madePanel }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 100), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.becomesKeyOnlyIfNeeded = true
        let root = DropdownBackground()
        p.contentView = root
        [chips, scroll, foot].forEach(root.addSubview)
        madePanel = p
        return p
    }

    var isShown: Bool { madePanel?.isVisible ?? false }
    var hasResults: Bool { isShown && !hits.isEmpty }

    /// Shows the panel under `anchor` (screen coordinates), over `window`.
    func place(under anchor: NSRect, in window: NSWindow) {
        self.anchor = anchor
        parent = window
        layoutPanel()
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func close() {
        guard let panel = madePanel, panel.isVisible || panel.parent != nil else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        hits = []
        picked = -1
    }

    func show(_ answer: IndexAnswer, scopeName: String) {
        present(hits: answer.hits, total: answer.total, query: answer.query, trailing: nil, scopeName: scopeName)
    }

    /// Folders offered under the address bar.
    func show(folders: [URL], hint: String) {
        let hits = folders.map { IndexHit(path: $0.path, isDir: true, size: 0, mtime: 0, score: 0) }
        present(hits: hits, total: UInt64(hits.count), query: nil, trailing: hint, scopeName: "")
    }

    /// The pick (for completing what is typed with it).
    var pickedOrFirst: IndexHit? { hits.isEmpty ? nil : hits[max(picked, 0)] }

    private func present(hits: [IndexHit], total: UInt64, query: IndexQuery?, trailing: String?, scopeName: String) {
        self.hits = hits
        self.total = total
        parsed = query
        self.scopeName = scopeName
        self.trailing = trailing
        picked = -1
        table.reloadData()
        table.deselectAll(nil)
        layoutPanel()
    }

    private func layoutPanel() {
        guard let parent else { return }
        let structured = parsed.map(QueryChips.isStructured) ?? false
        chips.chips = structured ? QueryChips.items(parsed!) : []
        chips.trailing = ""
        let topH: CGFloat = structured ? 34 : 6
        let rows = CGFloat(min(max(hits.count, 1), maxRows))
        let bodyH = hits.isEmpty ? 40 : rows * rowHeight
        let footH: CGFloat = 26
        let h = topH + bodyH + footH + 6
        let w = max(anchor.width, 520)
        let x = anchor.minX
        panel.setFrame(NSRect(x: x, y: anchor.minY - 6 - h, width: w, height: h), display: true)
        _ = parent
        chips.frame = NSRect(x: 14, y: 6, width: w - 28, height: topH - 6)
        chips.isHidden = !structured
        scroll.frame = NSRect(x: 6, y: topH, width: w - 12, height: bodyH)
        scroll.isHidden = hits.isEmpty
        table.tableColumns.first?.width = scroll.frame.width
        foot.frame = NSRect(x: 14, y: h - footH - 2, width: w - 28, height: footH)
        let found = total == 0 ? String(localized: "Nothing found") : String(localized: "\(total.formatted()) found")
        foot.chips = []
        foot.trailing = trailing ?? (found + (scopeName.isEmpty ? "" : " · " + scopeName))
        panel.contentView?.needsDisplay = true
    }

    /// ↓ / ↑: moves the pick; returns false when there is nothing to pick.
    func move(_ by: Int) -> Bool {
        guard hasResults else { return false }
        picked = min(max(picked + by, -1), hits.count - 1)
        if picked < 0 { table.deselectAll(nil) } else {
            table.selectRowIndexes([picked], byExtendingSelection: false)
            table.scrollRowToVisible(picked)
        }
        return true
    }

    /// Opens the picked result; false when none is picked.
    func openPicked() -> Bool {
        guard hasResults, picked >= 0, picked < hits.count else { return false }
        open(hits[picked])
        return true
    }

    /// Development: picks the first result.
    func demoPick() { _ = move(1) }

    private func open(_ h: IndexHit) {
        let url = URL(fileURLWithPath: h.path)
        IndexService.shared.recordUse(url)
        close()
        onOpen?(url, h.isDir)
    }

    @objc private func clicked() {
        let r = table.clickedRow
        if hits.indices.contains(r) { open(hits[r]) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { hits.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: HitRow.id, owner: nil) as? HitRow) ?? HitRow()
        cell.hit = hits[row]
        return cell
    }
}

/// One result: the file's own icon, its name, its folder, and its size or date.
final class HitRow: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("hitRow")
    var hit: IndexHit? { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        identifier = Self.id
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A path as the user knows it: the home folder as "~".
    static func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let parent = (path as NSString).deletingLastPathComponent
        return parent.hasPrefix(home) ? "~" + parent.dropFirst(home.count) : parent
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let h = hit else { return }
        let p = Palette.of(self)
        let rowH = bounds.height
        let icon = NSWorkspace.shared.icon(forFile: h.path)
        icon.size = NSSize(width: 22, height: 22)
        icon.draw(in: NSRect(x: 12, y: (rowH - 22) / 2, width: 22, height: 22), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        let right = h.isDir ? "" : formatSize(bytes: h.size)
        let rightW: CGFloat = right.isEmpty ? 0 : 70
        let textW = bounds.width - 46 - rightW - 12
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        let name = (h.path as NSString).lastPathComponent
        (name as NSString).draw(in: NSRect(x: 44, y: rowH / 2 - 1, width: textW, height: 17), withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: p.text, .paragraphStyle: para])
        (Self.shortPath(h.path) as NSString).draw(
            in: NSRect(x: 44, y: rowH / 2 - 16, width: textW, height: 15), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: p.textSecondary, .paragraphStyle: para])
        if !right.isEmpty {
            let r = NSMutableParagraphStyle()
            r.alignment = .right
            (right as NSString).draw(
                in: NSRect(x: bounds.width - rightW - 12, y: (rowH - 15) / 2, width: rightW, height: 15),
                withAttributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: p.textTertiary, .paragraphStyle: r])
        }
    }
}

/// The dropdown's glass card.
final class DropdownBackground: NSView {
    private let glass = NSGlassEffectView()
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        glass.cornerRadius = 14
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        glass.frame = bounds
    }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        let r = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        p.border.setStroke()
        r.stroke()
    }
}
