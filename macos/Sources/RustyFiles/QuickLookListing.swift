import AppKit
import UniformTypeIdentifiers

/// A folder, or the inside of an archive, as a list you can browse on Space: select an entry to see it in the
/// space beside the list, double-click a folder to go in, ‹ to go back up. Nothing is extracted or opened
/// except the one file being looked at (an archive's member is unpacked into a scratch folder first, with the
/// same size limit as the automatic copies for Quick Look).
@MainActor
final class ListingView: FlippedView, NSTableViewDataSource, NSTableViewDelegate {
    struct Entry {
        var name: String
        var isDir: Bool
        var size: Int64
        var modified: Date?
        /// A folder's entry: its path on disk. An archive's: its path inside the archive.
        var path: String
    }

    private static let limit = 5000
    private static let listQueue = DispatchQueue(label: "rustyfiles.listing", qos: .userInitiated)

    private let bar = FlippedView()
    private let up = NSButton()
    private let pathLabel = NSTextField(labelWithString: "")
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let summary = NSTextField(labelWithString: "")
    private let preview = QuickLookStage()
    private let divider = FlippedView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var entries: [Entry] = []
    private var root: URL?
    private var isArchive = false
    private var archive: Archive?
    /// Where the list is: a folder on disk, or "" / "a/b" inside the archive.
    private var place = ""
    private var topPlace = ""
    private var generation = 0
    private var previewGeneration = 0
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        up.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: String(localized: "Up"))
        up.bezelStyle = .accessoryBarAction
        up.isBordered = false
        up.target = self
        up.action = #selector(goUp)
        up.toolTip = String(localized: "Up")
        pathLabel.font = Metrics.textXs
        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.textColor = .secondaryLabelColor
        [up, pathLabel].forEach(bar.addSubview)
        for (id, title, width) in [("name", String(localized: "Name"), 170.0), ("size", String(localized: "Size"), 62.0), ("date", String(localized: "Date Modified"), 150.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = width
            c.minWidth = 40
            if id == "name" { c.resizingMask = .autoresizingMask }
            table.addTableColumn(c)
        }
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 20
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.target = self
        table.doubleAction = #selector(openEntry)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        summary.font = NSFont.systemFont(ofSize: 10)
        summary.textColor = .secondaryLabelColor
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        message.font = Metrics.textXs
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.isHidden = true
        [bar, scroll, summary, divider, preview, message].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let listW = min(max(w * 0.46, 300), w)
        bar.frame = NSRect(x: 0, y: 0, width: listW, height: 28)
        up.frame = NSRect(x: 4, y: 3, width: 22, height: 22)
        pathLabel.frame = NSRect(x: 30, y: 6, width: max(listW - 36, 20), height: 16)
        scroll.frame = NSRect(x: 0, y: 28, width: listW, height: max(h - 28 - 20, 20))
        summary.frame = NSRect(x: 8, y: h - 17, width: max(listW - 16, 20), height: 14)
        divider.frame = NSRect(x: listW, y: 0, width: 1, height: h)
        preview.frame = NSRect(x: listW + 1, y: 0, width: max(w - listW - 1, 0), height: h)
        message.frame = NSRect(x: 16, y: bounds.midY - 20, width: max(listW - 32, 20), height: 40)
    }

    // MARK: loading

    func load(_ url: URL, archive asArchive: Bool) {
        root = url
        isArchive = asArchive
        place = asArchive ? "" : url.path
        topPlace = place
        archive = nil
        list()
    }

    func teardown() {
        generation += 1
        previewGeneration += 1
        preview.clear()
    }

    private func list() {
        generation += 1
        let gen = generation
        let here = place, url = root, asArchive = isArchive
        up.isEnabled = here != topPlace
        pathLabel.stringValue = asArchive ? (url?.lastPathComponent ?? "") + (here.isEmpty ? "" : "/" + here) : here
        // one listing at a time: stepping quickly through archives does not stack their decompression
        Self.listQueue.async { [weak self] in
            let result = Result { () -> ([Entry], Archive?, Bool) in
                if asArchive, let url {
                    // a compressed tar or an image is read whole to be listed: not for a big one
                    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    let streamed = ["gz", "tgz", "xz", "txz", "zst", "bz2", "tbz", "tbz2", "lz", "lzma", "iso"].contains(url.pathExtension.lowercased())
                    if streamed, size > 64 << 20 { throw PreviewReadError.corrupt(String(localized: "This archive is too big to list here: open it in the window.")) }
                    let a = try Archive.open(path: url.path, password: nil)
                    guard !a.needsPassword() else { throw PreviewReadError.corrupt(String(localized: "This archive has a password: open it in the window to look inside.")) }
                    guard let folder = a.folder(inner: here, column: .name, ascending: true, foldersFirst: true, showHidden: false) else { throw PreviewReadError.corrupt(String(localized: "This folder isn’t in the archive.")) }
                    var out: [Entry] = []
                    let count = Int(min(folder.count(), UInt32(Self.limit)))
                    for r in 0..<count {
                        guard let item = folder.item(row: UInt32(r)) else { continue }
                        out.append(Entry(name: item.name, isDir: item.isDir, size: Int64(item.size),
                                         modified: item.modifiedMs > 0 ? Date(timeIntervalSince1970: Double(item.modifiedMs) / 1000) : nil,
                                         path: here.isEmpty ? item.name : here + "/" + item.name))
                    }
                    return (out, a, Int(folder.count()) > count)
                }
                let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isPackageKey]
                let urls = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: here), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
                var out = urls.prefix(Self.limit).map { u -> Entry in
                    let v = try? u.resourceValues(forKeys: Set(keys))
                    let dir = v?.isDirectory == true && v?.isPackage != true
                    return Entry(name: u.lastPathComponent, isDir: dir, size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate, path: u.path)
                }
                out.sort { a, b in a.isDir != b.isDir ? a.isDir : a.name.localizedStandardCompare(b.name) == .orderedAscending }
                return (out, nil, urls.count > Self.limit)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(let (entries, archive, more)):
                        self.entries = entries
                        self.archive = archive ?? self.archive
                        self.message.isHidden = true
                        self.table.reloadData()
                        let n = entries.count
                        let dirs = entries.filter(\.isDir).count
                        let count = Self.limit
                        self.summary.stringValue = String(localized: "\(n) items, \(dirs) folders") + (more ? " · " + String(localized: "only the first \(count) are listed") : "")
                        self.preview.clear()
                        // only a file is chosen by itself: a folder would open another list inside this one, down a chain of folders
                        if let first = entries.firstIndex(where: { !$0.isDir }) { self.table.selectRowIndexes([first], byExtendingSelection: false) }
                    case .failure(let error):
                        self.entries = []
                        self.table.reloadData()
                        self.message.stringValue = error.localizedDescription
                        self.message.isHidden = false
                    }
                }
            }
        }
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue, row < entries.count else { return nil }
        let e = entries[row]
        let ident = NSUserInterfaceItemIdentifier("cell-" + id)
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: ident, owner: nil) as? NSTableCellView { cell = reused } else {
            cell = NSTableCellView()
            cell.identifier = ident
            let text = NSTextField(labelWithString: "")
            text.font = NSFont.systemFont(ofSize: 11)
            text.lineBreakMode = .byTruncatingMiddle
            cell.textField = text
            cell.addSubview(text)
            if id == "name" {
                let icon = NSImageView()
                cell.imageView = icon
                cell.addSubview(icon)
            }
        }
        let iconSize: CGFloat = 16
        switch id {
        case "name":
            cell.textField?.stringValue = e.name
            cell.imageView?.image = isArchive
                ? NSWorkspace.shared.icon(for: e.isDir ? .folder : (UTType(filenameExtension: (e.name as NSString).pathExtension) ?? .data))
                : NSWorkspace.shared.icon(forFile: e.path)
            cell.imageView?.frame = NSRect(x: 2, y: 2, width: iconSize, height: iconSize)
            cell.textField?.frame = NSRect(x: 22, y: 2, width: max(tableColumn!.width - 26, 20), height: 16)
        case "size":
            cell.textField?.stringValue = e.isDir ? "—" : PreviewText.bytes(e.size)
            cell.textField?.textColor = .secondaryLabelColor
            cell.textField?.alignment = .right
            cell.textField?.frame = NSRect(x: 0, y: 2, width: max(tableColumn!.width - 6, 20), height: 16)
        default:
            cell.textField?.stringValue = e.modified.map { formatter.string(from: $0) } ?? ""
            cell.textField?.textColor = .secondaryLabelColor
            cell.textField?.frame = NSRect(x: 0, y: 2, width: max(tableColumn!.width - 4, 20), height: 16)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        previewGeneration += 1
        let gen = previewGeneration
        guard table.selectedRow >= 0, table.selectedRow < entries.count else { return preview.clear() }
        let e = entries[table.selectedRow]
        if !isArchive { return preview.show([URL(fileURLWithPath: e.path)]) }
        guard !e.isDir, let archive else { return preview.clear() }
        // an archive's member: unpacked (up to the preview limit) into a scratch folder, then shown
        let inner = e.path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let dest = ArchiveStore.scratchFolder()
            let ok = (try? archive.extractForPreview(innerPaths: [inner], dest: dest.path)) != nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.previewGeneration else {
                        try? FileManager.default.removeItem(at: dest)
                        return
                    }
                    if ok { self.preview.show([dest.appendingPathComponent(inner)]) } else { self.preview.clear() }
                }
            }
        }
    }

    @objc private func openEntry() {
        guard table.clickedRow >= 0, table.clickedRow < entries.count, entries[table.clickedRow].isDir else { return }
        place = entries[table.clickedRow].path
        list()
    }

    @objc private func goUp() {
        guard place != topPlace else { return }
        if isArchive {
            place = (place as NSString).deletingLastPathComponent
        } else {
            place = URL(fileURLWithPath: place).deletingLastPathComponent().path
        }
        list()
    }

    var entryNames: [String] { entries.map(\.name) }

    func demoSelect(_ name: String) {
        if let i = entries.firstIndex(where: { $0.name == name }) { table.selectRowIndexes([i], byExtendingSelection: false) }
    }
}
