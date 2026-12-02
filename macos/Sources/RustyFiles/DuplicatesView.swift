import AppKit

/// Duplicates (a page, from the sidebar's Search section): files of the same content, found with the index (only files that
/// share a size are read, in the background). Each group says how much trashing the copies would free; click a copy to keep it,
/// then "Trash the others" moves the rest to the Trash (⌘Z brings them back). A copy is compared with the one kept before it
/// is trashed.
@MainActor
final class DuplicatesView: FlippedView, NSTableViewDataSource, NSTableViewDelegate {
    enum Row {
        case group(Int)
        case file(Int, Int)
    }

    var onShowInFolder: ((URL) -> Void)?

    private var scan: IndexDuplicateScan?
    private var groups: [IndexDupGroup] = []
    private var keep: [String: Int] = [:]
    private var rows: [Row] = []
    private var timer: Timer?
    private var minMB: Int = 1
    private var status = ""
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let sizeButton = PlainButton(String(localized: "Files from 1 MB"), action: nil)
    private let rescan = PlainButton(String(localized: "Scan again"), action: nil)
    private let trashAll = PlainButton(String(localized: "Trash all but one of each"), action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        let col = NSTableColumn(identifier: .init("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        sizeButton.action = { [weak self] in self?.pickSize() }
        rescan.action = { [weak self] in self?.start() }
        trashAll.action = { [weak self] in self?.trash(Array(self?.groups.indices ?? 0..<0)) }
        [scroll, sizeButton, rescan, trashAll].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: scanning

    /// Looks for duplicates among files of at least `minMB` MB.
    func start() {
        timer?.invalidate()
        scan?.cancel()
        scan = nil
        groups = []
        keep = [:]
        rebuildRows()
        guard IndexService.shared.enabled else {
            status = String(localized: "Duplicates need the search index, which is off. Turn it on in Settings › Search and index.")
            needsDisplay = true
            return
        }
        guard IndexService.shared.ready, let handle = IndexService.shared.handle else {
            IndexService.shared.start()
            status = String(localized: "The index is being built. Duplicates are looked for when it is ready.")
            needsDisplay = true
            // asked again when the index is there
            var token: NSObjectProtocol?
            token = NotificationCenter.default.addObserver(forName: .rfIndexChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, IndexService.shared.ready else { return }
                    if let token { NotificationCenter.default.removeObserver(token) }
                    self.start()
                }
            }
            return
        }
        status = String(localized: "Looking for files of the same content…")
        let s = handle.findDuplicates(minSize: UInt64(minMB) * 1_000_000)
        scan = s
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        needsDisplay = true
    }

    private func poll() {
        guard let scan else { return }
        groups = scan.groups()
        let p = scan.progress()
        if scan.isDone() {
            timer?.invalidate()
            let free = groups.reduce(UInt64(0)) { $0 + $1.size * UInt64($1.paths.count - 1) }
            status = groups.isEmpty ? String(localized: "No duplicates found") : String(localized: "\(groups.count.formatted()) groups · \(formatSize(bytes: free)) can be freed")
        } else if p.count == 2 {
            status = String(localized: "Looking at \(p[0].formatted()) of \(p[1].formatted()) files · \(groups.count.formatted()) groups so far")
        }
        rebuildRows()
        trashAll.isHidden = groups.isEmpty
        needsDisplay = true
    }

    private func defaultKeep(_ g: IndexDupGroup) -> Int {
        // the shortest path stays unless one was chosen
        g.paths.indices.min { g.paths[$0].count != g.paths[$1].count ? g.paths[$0].count < g.paths[$1].count : g.paths[$0] < g.paths[$1] } ?? 0
    }

    private func kept(_ gi: Int) -> Int { keep[groups[gi].paths.first ?? ""] ?? defaultKeep(groups[gi]) }

    private func rebuildRows() {
        rows = []
        for (gi, g) in groups.enumerated() {
            rows.append(.group(gi))
            for fi in g.paths.indices { rows.append(.file(gi, fi)) }
        }
        table.reloadData()
    }

    private func pickSize() {
        let menu = NSMenu()
        for mb in [1, 10, 100, 500] {
            let item = ClosureMenuItem(title: mb >= 1000 ? "1 GB" : "\(mb) MB") { [weak self] in
                self?.minMB = mb
                self?.sizeButton.title = String(localized: "Files from \(mb) MB")
                self?.layout()
                self?.start()
            }
            item.state = mb == minMB ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: sizeButton.frame.minX, y: sizeButton.frame.maxY + 2), in: self)
    }

    // MARK: trashing

    private func trash(_ indices: [Int]) {
        var plan: [(kept: String, others: [String])] = []
        for gi in indices where groups.indices.contains(gi) {
            let k = kept(gi)
            let others = groups[gi].paths.enumerated().filter { $0.offset != k }.map(\.element)
            if !others.isEmpty { plan.append((groups[gi].paths[k], others)) }
        }
        let count = plan.reduce(0) { $0 + $1.others.count }
        guard count > 0 else { return }
        let bytes = indices.filter { groups.indices.contains($0) }.reduce(UInt64(0)) { $0 + groups[$1].size * UInt64(groups[$1].paths.count - 1) }
        let alert = NSAlert()
        alert.messageText = String(localized: "Move \(count.formatted()) copies to the Trash?")
        alert.informativeText = String(localized: "\(formatSize(bytes: bytes)) is freed. One copy of each file stays. ⌘Z brings them back.")
        alert.addButton(withTitle: String(localized: "Move to Trash"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task.detached(priority: .userInitiated) {
            let (result, trashed, different) = Self.trashCopies(plan)
            let urls = trashed.map { URL(fileURLWithPath: $0) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch result {
                case .success(let pairs):
                    FileUndo.shared.record(.moves(pairs), title: String(localized: "Move to Trash"))
                    let gone = Set(urls.map(\.path))
                    self.groups = self.groups.compactMap { g in
                        let left = g.paths.filter { !gone.contains($0) }
                        return left.count > 1 ? IndexDupGroup(size: g.size, paths: left) : nil
                    }
                    let free = self.groups.reduce(UInt64(0)) { $0 + $1.size * UInt64($1.paths.count - 1) }
                    self.status = self.groups.isEmpty ? String(localized: "No duplicates found") : String(localized: "\(self.groups.count.formatted()) groups · \(formatSize(bytes: free)) can be freed")
                    if different > 0 { self.status += " · " + String(localized: "\(different.formatted()) changed since the scan and stayed") }
                    self.rebuildRows()
                    self.trashAll.isHidden = self.groups.isEmpty
                    self.needsDisplay = true
                case .failure(let e):
                    let a = NSAlert()
                    a.messageText = e.localizedDescription
                    a.runModal()
                }
            }
        }
    }

    /// Moves the copies to the Trash, each only if it has the same content as the one that stays (a copy that changed since the
    /// scan stays where it is). Returns the moves, the paths that went and how many were left alone.
    nonisolated static func trashCopies(_ plan: [(kept: String, others: [String])]) -> (Result<[(from: URL, to: URL)], Error>, [String], Int) {
        var urls: [URL] = []
        var different = 0
        for step in plan {
            for p in step.others {
                if FileManager.default.contentsEqual(atPath: step.kept, andPath: p) { urls.append(URL(fileURLWithPath: p)) } else { different += 1 }
            }
        }
        return (Result { try FileOps.trash(urls) }, urls.map(\.path), different)
    }

    /// Development: picks the second copy of the first group to keep.
    func demoKeepSecond() {
        guard let g = groups.first, g.paths.count > 1 else { return }
        keep[g.paths[0]] = 1
        table.reloadData()
    }

    // MARK: table

    @objc private func clicked() {
        let r = table.clickedRow
        guard rows.indices.contains(r), let ev = NSApp.currentEvent else { return }
        let x = table.convert(ev.locationInWindow, from: nil).x
        switch rows[r] {
        case .group(let gi):
            if x > table.bounds.width - 248 { trash([gi]) }
        case .file(let gi, let fi):
            if x > table.bounds.width - 44 {
                onShowInFolder?(URL(fileURLWithPath: groups[gi].paths[fi]))
            } else {
                keep[groups[gi].paths[0]] = fi
                table.reloadData()
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .group = rows[row] { return 40 }
        return 38
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: DupRow.id, owner: nil) as? DupRow) ?? DupRow()
        switch rows[row] {
        case .group(let gi):
            let g = groups[gi]
            cell.set(group: String(localized: "\(g.paths.count.formatted()) copies · \(formatSize(bytes: g.size)) each"), free: String(localized: "Trash the others · frees \(formatSize(bytes: g.size * UInt64(g.paths.count - 1)))"))
        case .file(let gi, let fi):
            cell.set(path: groups[gi].paths[fi], kept: kept(gi) == fi)
        }
        return cell
    }

    override func layout() {
        super.layout()
        let top: CGFloat = 76
        rescan.frame = NSRect(x: bounds.width - 20 - rescan.intrinsicContentSize.width, y: 20, width: rescan.intrinsicContentSize.width, height: 32)
        sizeButton.frame = NSRect(x: rescan.frame.minX - 8 - sizeButton.intrinsicContentSize.width, y: 20, width: sizeButton.intrinsicContentSize.width, height: 32)
        trashAll.frame = NSRect(x: sizeButton.frame.minX - 8 - trashAll.intrinsicContentSize.width, y: 20, width: trashAll.intrinsicContentSize.width, height: 32)
        scroll.frame = NSRect(x: 12, y: top, width: bounds.width - 24, height: max(bounds.height - top - 8, 0))
        table.tableColumns.first?.width = scroll.frame.width
    }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        Draw.text(String(localized: "Duplicates"), in: NSRect(x: 24, y: 18, width: 300, height: 26), font: NSFont.systemFont(ofSize: 20, weight: .semibold), color: p.text)
        Draw.text(status, in: NSRect(x: 24, y: 46, width: max(bounds.width - 48, 0), height: 18), font: Metrics.textSm, color: p.textSecondary)
    }
}

/// A group's header or one copy.
final class DupRow: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("dupRow")
    private var title = ""
    private var free = ""
    private var path = ""
    private var isKept = false
    private var isGroup = false

    init() {
        super.init(frame: .zero)
        identifier = Self.id
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(group: String, free: String) {
        isGroup = true
        title = group
        self.free = free
        needsDisplay = true
    }

    func set(path: String, kept: Bool) {
        isGroup = false
        self.path = path
        isKept = kept
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        let h = bounds.height
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        if isGroup {
            (title as NSString).draw(in: NSRect(x: 12, y: h - 28, width: bounds.width - 280, height: 18), withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: p.text, .paragraphStyle: para])
            let w: CGFloat = 236
            let r = NSRect(x: bounds.width - w - 8, y: (h - 26) / 2 + 2, width: w, height: 26)
            p.accent.withAlphaComponent(p.dark ? 0.28 : 0.14).setFill()
            NSBezierPath(roundedRect: r, xRadius: 13, yRadius: 13).fill()
            let c = NSMutableParagraphStyle()
            c.alignment = .center
            c.lineBreakMode = .byTruncatingTail
            (free as NSString).draw(in: NSRect(x: r.minX + 6, y: r.minY + 5, width: r.width - 12, height: 16), withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: p.text, .paragraphStyle: c])
            p.divider.setFill()
            NSRect(x: 8, y: h - 1, width: bounds.width - 16, height: 1).fill()
            return
        }
        // a radio: filled for the copy that stays
        let dot = NSRect(x: 18, y: (h - 14) / 2, width: 14, height: 14)
        (isKept ? p.accent : p.textTertiary).setStroke()
        let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 0.5, dy: 0.5))
        ring.lineWidth = 1.2
        ring.stroke()
        if isKept {
            p.accent.setFill()
            NSBezierPath(ovalIn: dot.insetBy(dx: 3.5, dy: 3.5)).fill()
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 20, height: 20)
        icon.draw(in: NSRect(x: 42, y: (h - 20) / 2, width: 20, height: 20), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        let textW = bounds.width - 72 - 48
        ((path as NSString).lastPathComponent as NSString).draw(in: NSRect(x: 70, y: h / 2 - 1, width: textW, height: 17), withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: p.text, .paragraphStyle: para])
        (HitRow.shortPath(path) as NSString).draw(in: NSRect(x: 70, y: h / 2 - 16, width: textW, height: 15), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: p.textSecondary, .paragraphStyle: para])
        if isKept {
            let keepText = String(localized: "Stays")
            let w = (keepText as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]).width
            (keepText as NSString).draw(at: NSPoint(x: bounds.width - 44 - w - 8, y: (h - 14) / 2), withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: p.accent])
        }
        Draw.icon("folder-search", in: NSRect(x: bounds.width - 40, y: 0, width: 28, height: h), size: 15, color: p.textTertiary)
    }
}
