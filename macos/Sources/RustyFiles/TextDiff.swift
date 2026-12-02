import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A line diff of two text files, laid out side by side for the conflict dialog: the lines both have, what only
/// one has, and lines that changed (a removed line and an added one facing each other).
nonisolated enum TextDiff {
    enum Kind: Sendable { case same, changed, removed, added }

    struct Row: Sendable, Equatable {
        let kind: Kind
        /// The line in the existing file and its number (1 based); nil on the side that has no line here.
        let left: String?
        let leftNumber: Int?
        let right: String?
        let rightNumber: Int?
    }

    /// Past these the comparison isn't tried: the dialog says the files are too big to compare line by line.
    static let maxLines = 20_000
    private static let maxCells = 6_000_000

    /// `old` is the file already there, `new` the incoming one. nil when they are too large to compare.
    static func rows(old: [String], new: [String]) -> [Row]? {
        guard old.count <= maxLines, new.count <= maxLines else { return nil }
        // what the files share at the start and at the end needs no table
        var head = 0
        while head < old.count, head < new.count, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < old.count - head, tail < new.count - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        let a = Array(old[head..<(old.count - tail)]), b = Array(new[head..<(new.count - tail)])
        guard (a.count + 1) * (b.count + 1) <= maxCells else { return nil }

        var rows: [Row] = []
        for i in 0..<head { rows.append(Row(kind: .same, left: old[i], leftNumber: i + 1, right: new[i], rightNumber: i + 1)) }

        // longest common subsequence of the middle, from the end so that the walk runs forwards
        let w = b.count + 1
        var table = [UInt32](repeating: 0, count: (a.count + 1) * w)
        if !a.isEmpty, !b.isEmpty {
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                for j in stride(from: b.count - 1, through: 0, by: -1) {
                    table[i * w + j] = a[i] == b[j] ? table[(i + 1) * w + j + 1] + 1 : max(table[(i + 1) * w + j], table[i * w + j + 1])
                }
            }
        }
        var i = 0, j = 0
        var removed: [(String, Int)] = [], added: [(String, Int)] = []
        // a run of removed and added lines is shown facing each other, as changed lines, then what is left over
        func flush() {
            let pairs = min(removed.count, added.count)
            for k in 0..<pairs {
                rows.append(Row(kind: .changed, left: removed[k].0, leftNumber: removed[k].1, right: added[k].0, rightNumber: added[k].1))
            }
            for r in removed.dropFirst(pairs) { rows.append(Row(kind: .removed, left: r.0, leftNumber: r.1, right: nil, rightNumber: nil)) }
            for r in added.dropFirst(pairs) { rows.append(Row(kind: .added, left: nil, leftNumber: nil, right: r.0, rightNumber: r.1)) }
            removed = []
            added = []
        }
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] {
                flush()
                rows.append(Row(kind: .same, left: a[i], leftNumber: head + i + 1, right: b[j], rightNumber: head + j + 1))
                i += 1
                j += 1
            } else if j >= b.count || (i < a.count && table[(i + 1) * w + j] >= table[i * w + j + 1]) {
                removed.append((a[i], head + i + 1))
                i += 1
            } else {
                added.append((b[j], head + j + 1))
                j += 1
            }
        }
        flush()
        for k in 0..<tail {
            let li = old.count - tail + k, ri = new.count - tail + k
            rows.append(Row(kind: .same, left: old[li], leftNumber: li + 1, right: new[ri], rightNumber: ri + 1))
        }
        return rows
    }

    /// Lines of text a file holds, or nil when it isn't text (not UTF-8, or bytes that no text has) or is too big to show.
    static func lines(of url: URL, maxBytes: Int = 1 << 20) -> [String]? {
        // only a regular file, never through a link, and without waiting on a pipe or a device
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { close(fd); return nil }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? h.close() }
        guard let data = try? h.read(upToCount: maxBytes + 1), data.count <= maxBytes, !data.contains(0),
              let text = String(data: data, encoding: .utf8) else { return nil }
        // (Swift reads "\r\n" as one character, so the line breaks are made plain first)
        var out = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // a final newline ends the last line, it doesn't start another
        if out.last == "" { out.removeLast() }
        return out
    }

    /// (lines changed, lines only in the existing file, lines only in the incoming one)
    static func summary(_ rows: [Row]) -> (changed: Int, removed: Int, added: Int) {
        var c = 0, r = 0, a = 0
        for row in rows {
            switch row.kind {
            case .changed: c += 1
            case .removed: r += 1
            case .added: a += 1
            case .same: break
            }
        }
        return (c, r, a)
    }
}

/// What the conflict dialog shows besides the sizes and dates: the differences of two text files, or both images.
enum ConflictPreview {
    case text([TextDiff.Row])
    /// Both files are text but too big (or too many lines) to compare here.
    case textTooBig
    case images(NSImage, NSImage)

    /// nil for folders and anything else.
    static func make(existing: ItemInfo, incoming: ItemInfo) -> ConflictPreview? {
        // a link, a pipe or a device is never opened for a preview
        guard !existing.isFolder, !incoming.isFolder, isRegularFile(existing.url), isRegularFile(incoming.url) else { return nil }
        if let a = thumbnail(existing.url), let b = thumbnail(incoming.url) { return .images(a, b) }
        guard let a = TextDiff.lines(of: existing.url), let b = TextDiff.lines(of: incoming.url) else {
            return nil
        }
        return TextDiff.rows(old: a, new: b).map { .text($0) } ?? .textTooBig
    }

    nonisolated static func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// A thumbnail of an image file, nil for anything else.
    static func thumbnail(_ url: URL, size: CGFloat = 280) -> NSImage? {
        guard isRegularFile(url), let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: size]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }

    /// "4032 × 3024" for an image file.
    static func dimensions(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return "\(w) × \(h)"
    }
}

// MARK: - the side-by-side view

/// Two columns of numbered lines, the lines that differ coloured: red on the left (what is there), green on the right
/// (what comes in), amber where a line changed.
@MainActor
final class DiffView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private let rows: [TextDiff.Row]
    private let table = NSTableView()
    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    init(rows: [TextDiff.Row], frame: NSRect) {
        self.rows = rows
        super.init(frame: frame)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        borderType = .bezelBorder
        autohidesScrollers = true
        let charWidth = ("0" as NSString).size(withAttributes: [.font: Self.font]).width
        let numberWidth = CGFloat(String(max(rows.compactMap { max($0.leftNumber ?? 0, $0.rightNumber ?? 0) }.max() ?? 0, 99)).count) * charWidth + 14
        // the two sides share what is left of the width; a longer line is cut at the end (its tooltip has the whole line)
        let textWidth = max((frame.width - 2 * numberWidth - 20) / 2, 100)
        for (id, width) in [("ln", numberWidth), ("l", textWidth), ("rn", numberWidth), ("r", textWidth)] {
            let c = NSTableColumn(identifier: .init(id))
            c.width = width
            if id.hasSuffix("n") { c.minWidth = width; c.maxWidth = width } else { c.minWidth = 100; c.resizingMask = .autoresizingMask }
            table.addTableColumn(c)
        }
        table.headerView = nil
        // (the automatic style insets the rows and clips the first column)
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = 15
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.gridStyleMask = []
        table.usesAlternatingRowBackgroundColors = false
        table.allowsColumnSelection = false
        table.dataSource = self
        table.delegate = self
        documentView = table
    }

    /// The first difference, with two lines before it, once the table has its size.
    private var scrolledToFirst = false

    override func layout() {
        super.layout()
        guard !scrolledToFirst, bounds.width > 0 else { return }
        scrolledToFirst = true
        if let first = rows.firstIndex(where: { $0.kind != .same }) {
            contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: max(0, first - 2)).minY))
            reflectScrolledClipView(contentView)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let id = tableColumn?.identifier.rawValue ?? ""
        let left = id == "ln" || id == "l"
        let number = id == "ln" || id == "rn"
        let text: String? = number ? (left ? r.leftNumber : r.rightNumber).map(String.init) : (left ? r.left : r.right)
        let cell = DiffCell(frame: .zero)
        cell.configure(text: text ?? "", number: number, tint: Self.tint(r.kind, left: left, hasLine: text != nil))
        return cell
    }

    /// The background of one side of a row; a side with no line at that place is shaded grey.
    static func tint(_ kind: TextDiff.Kind, left: Bool, hasLine: Bool) -> NSColor? {
        guard hasLine else { return kind == .same ? nil : NSColor.secondaryLabelColor.withAlphaComponent(0.10) }
        switch kind {
        case .same: return nil
        case .changed: return NSColor.systemOrange.withAlphaComponent(0.22)
        case .removed: return NSColor.systemRed.withAlphaComponent(0.22)
        case .added: return NSColor.systemGreen.withAlphaComponent(0.22)
        }
    }

    final class DiffCell: NSView {
        private let label = NSTextField(labelWithString: "")
        private var tint: NSColor?

        override init(frame: NSRect) {
            super.init(frame: frame)
            label.font = DiffView.font
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func configure(text: String, number: Bool, tint: NSColor?) {
            label.stringValue = text
            toolTip = number || text.count < 60 ? nil : text
            label.textColor = number ? .tertiaryLabelColor : .labelColor
            label.alignment = number ? .right : .left
            self.tint = tint
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let tint else { return }
            tint.setFill()
            bounds.fill()
        }
    }
}
