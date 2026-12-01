import AppKit

extension Notification.Name {
    static let rfLogChanged = Notification.Name("rustyfiles.logChanged")
}

/// The log file (~/Library/Logs/rustyfiles/rustyfiles.log): what rustyfiles did and what went
/// wrong, one line each with the time and a tag (`[copy]`, `[error]`…). The Log window reads
/// it back; the file is cut to its newest half when it passes `maxBytes`, so it never grows
/// without end. RF_LOG (development) puts it somewhere else.
enum Log {
    enum Kind: String, CaseIterable, Sendable {
        case copy, move, rename, trash, delete, error

        var title: String {
            switch self {
            case .copy: String(localized: "Copy")
            case .move: String(localized: "Move")
            case .rename: String(localized: "Rename")
            case .trash: String(localized: "Trash")
            case .delete: String(localized: "Delete")
            case .error: String(localized: "Error")
            }
        }
    }

    struct Entry: Sendable {
        let date: Date
        let kind: Kind
        let text: String
    }

    nonisolated(unsafe) static var url: URL = {
        if let path = ProcessInfo.processInfo.environment["RF_LOG"] { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/rustyfiles/rustyfiles.log")
    }()

    static let maxBytes = 512 * 1024

    private static let queue = DispatchQueue(label: "rustyfiles.log")

    /// Something that went wrong (the lines older versions wrote have no tag and are read as errors too).
    static func write(_ text: String) { record(.error, text) }

    /// One line: what was done, or what failed.
    static func record(_ kind: Kind, _ text: String) {
        let line = ISO8601DateFormatter().string(from: Date()) + "  [\(kind.rawValue)] "
            + text.replacingOccurrences(of: "\n", with: " ") + "\n"
        queue.async {
            append(Data(line.utf8))
            changed()
        }
    }

    private static func append(_ data: Data) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            let size = h.seekToEndOfFile()
            h.write(data)
            try? h.close()
            if size > UInt64(maxBytes) { trim() }
        } else {
            try? data.write(to: url)
        }
    }

    /// Keeps the newest half, from the start of a whole line.
    private static func trim() {
        guard let all = try? Data(contentsOf: url) else { return }
        var tail = all.suffix(maxBytes / 2)
        if let newline = tail.firstIndex(of: 10) { tail = tail[tail.index(after: newline)...] }
        try? Data(tail).write(to: url)
    }

    private static func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .rfLogChanged, object: nil) }
    }

    /// Every entry, newest first.
    static func entries() -> [Entry] {
        let data = queue.sync { try? Data(contentsOf: url) }
        guard let data, let text = String(data: data, encoding: .utf8) else { return [] }
        let parser = ISO8601DateFormatter()
        var out: [Entry] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard let gap = line.range(of: "  "), let date = parser.date(from: String(line[..<gap.lowerBound])) else { continue }
            var rest = line[gap.upperBound...]
            var kind = Kind.error
            if rest.hasPrefix("["), let close = rest.firstIndex(of: "]"), let k = Kind(rawValue: String(rest[rest.index(after: rest.startIndex)..<close])) {
                kind = k
                rest = rest[rest.index(after: close)...].drop { $0 == " " }
            }
            out.append(Entry(date: date, kind: kind, text: String(rest)))
        }
        return out
    }

    static func clear() {
        queue.async {
            try? Data().write(to: url)
            changed()
        }
    }

    /// Entries as lines of text, for the clipboard.
    static func text(_ entries: [Entry]) -> String {
        let f = ISO8601DateFormatter()
        return entries.map { "\(f.string(from: $0.date))  [\($0.kind.rawValue)] \($0.text)" }.joined(separator: "\n")
    }
}

// MARK: - the Log window

/// Window › Log: what rustyfiles did and what failed, newest first, with the time. Copies,
/// moves, renames, Trash, deletes and every error; "Errors" shows only what went wrong.
@MainActor
final class LogWindow: NSWindowController {
    static let shared = LogWindow()

    static func show() {
        shared.showWindow(nil)
        shared.window?.makeKeyAndOrderFront(nil)
        shared.content.reload()
    }

    private let content = LogContent(frame: NSRect(x: 0, y: 0, width: 760, height: 480))

    private init() {
        let window = NSWindow(
            contentRect: content.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.title = String(localized: "Log")
        window.minSize = NSSize(width: 480, height: 300)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("rustyfiles.window.log")
        content.autoresizingMask = [.width, .height]
        window.contentView = content
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor
final class LogContent: FlippedView {
    private let filter = NSSegmentedControl(labels: [String(localized: "All"), String(localized: "Errors")], trackingMode: .selectOne, target: nil, action: nil)
    private let copyButton = NSButton(title: String(localized: "Copy"), target: nil, action: nil)
    private let clearButton = NSButton(title: String(localized: "Clear"), target: nil, action: nil)
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private var shown: [Log.Entry] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        filter.selectedSegment = 0
        filter.target = self
        filter.action = #selector(reload)
        copyButton.target = self
        copyButton.action = #selector(copyAll)
        copyButton.bezelStyle = .rounded
        clearButton.target = self
        clearButton.action = #selector(clearAll)
        clearButton.bezelStyle = .rounded
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 12, height: 8)
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        [filter, copyButton, clearButton, scroll].forEach(addSubview)
        NotificationCenter.default.addObserver(self, selector: #selector(logChanged), name: .rfLogChanged, object: nil)
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        reload()
    }

    /// A burst of entries (thousands of skipped files) reloads the list once in a while, not once each.
    private var reloadScheduled = false

    @objc private func logChanged() {
        guard window?.isVisible == true, !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                self?.reloadScheduled = false
                self?.reload()
            }
        }
    }

    override func layout() {
        super.layout()
        let top: CGFloat = 40
        filter.sizeToFit()
        filter.frame.origin = NSPoint(x: 16, y: top)
        clearButton.sizeToFit()
        copyButton.sizeToFit()
        clearButton.frame.origin = NSPoint(x: bounds.width - 16 - clearButton.frame.width, y: top - 1)
        copyButton.frame.origin = NSPoint(x: clearButton.frame.minX - 8 - copyButton.frame.width, y: top - 1)
        scroll.frame = NSRect(x: 0, y: top + 36, width: bounds.width, height: max(bounds.height - top - 36, 0))
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.of(self).contentBg.setFill()
        dirtyRect.fill()
    }

    @objc func reload() {
        let all = Log.entries()
        shown = filter.selectedSegment == 1 ? all.filter { $0.kind == .error } : all
        let p = Palette.of(self)
        let font = Metrics.textSm
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: 172), NSTextTab(textAlignment: .left, location: 282)]
        style.defaultTabInterval = 282
        style.headIndent = 282
        style.paragraphSpacing = 5
        let out = NSMutableAttributedString()
        if shown.isEmpty {
            out.append(NSAttributedString(
                string: filter.selectedSegment == 1 ? String(localized: "No errors.") : String(localized: "Nothing has been logged yet."),
                attributes: [.font: font, .foregroundColor: p.textSecondary]))
        }
        for e in shown {
            let time = e.date.formatted(date: .abbreviated, time: .standard)
            func part(_ s: String, _ color: NSColor, bold: Bool = false) -> NSAttributedString {
                NSAttributedString(string: s, attributes: [
                    .font: bold ? NSFont.systemFont(ofSize: font.pointSize, weight: .semibold) : font,
                    .foregroundColor: color, .paragraphStyle: style,
                ])
            }
            out.append(part(time + "\t", p.textTertiary))
            out.append(part(e.kind.title + "\t", e.kind == .error ? p.danger : p.textSecondary, bold: true))
            out.append(part(e.text + "\n", p.text))
        }
        text.textStorage?.setAttributedString(out)
        text.scrollToBeginningOfDocument(nil)
        copyButton.isEnabled = !shown.isEmpty
        clearButton.isEnabled = !all.isEmpty
    }

    @objc private func copyAll() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(Log.text(shown), forType: .string)
    }

    @objc private func clearAll() { Log.clear() }
}
