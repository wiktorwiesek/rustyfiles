import AppKit

/// The rich preview of one file, in the preview pane or on Space: the table, the code, the rendered page, the
/// font, the book. It builds the right view for the file's kind, reads the file off the main thread, and drops
/// an answer that arrives after another file was chosen. When the file turns out not to be what its extension
/// says, `onUnsupported` is called so the owner can show Quick Look's preview instead.
@MainActor
final class RichPreviewView: FlippedView {
    var onUnsupported: (() -> Void)?
    private(set) var url: URL?
    private(set) var kind: RichKind?
    private var content: NSView?
    private var stop: (() -> Void)?
    private var generation = 0
    private let message = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        message.font = Metrics.textXs
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.isHidden = true
        addSubview(message)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        content?.frame = bounds
        message.frame = NSRect(x: 16, y: bounds.midY - 20, width: max(bounds.width - 32, 20), height: 40)
    }

    /// The view that holds the content now (for tests and the demo).
    var current: NSView? { content }

    func clear() {
        generation += 1
        stop?()
        stop = nil
        content?.removeFromSuperview()
        content = nil
        url = nil
        kind = nil
        message.isHidden = true
    }

    private func install(_ view: NSView, stop: (() -> Void)? = nil) {
        content?.removeFromSuperview()
        self.stop?()
        content = view
        self.stop = stop
        view.frame = bounds
        addSubview(view, positioned: .below, relativeTo: message)
        message.isHidden = true
    }

    private func fail(_ error: Error) {
        if case PreviewReadError.unsupported = error, let onUnsupported { return onUnsupported() }
        content?.removeFromSuperview()
        content = nil
        message.stringValue = error.localizedDescription
        message.isHidden = false
    }

    /// Reads off the main thread; `done` runs on the main thread if this is still the file shown.
    private func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T, done: @escaping @MainActor (T) -> Void) {
        generation += 1
        let gen = generation
        message.stringValue = String(localized: "Loading…")
        message.isHidden = false
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard gen == self.generation else { return }
                    switch result {
                    case .success(let value): done(value)
                    case .failure(let error): self.fail(error)
                    }
                }
            }
        }
    }

    func show(_ url: URL, kind: RichKind) {
        clear()
        self.url = url
        self.kind = kind
        switch kind {
        case .markdown, .html:
            let view = DocumentPreviewView(frame: bounds)
            view.onUnsupported = onUnsupported
            install(view) { [weak view] in view?.teardown() }
            view.load(url, kind: kind)
        case .code(let language):
            code(url) { text, note in PreparedCode.make(text, language: language, note: note) }
        case .json:
            json(url)
        case .jsonLines:
            grid(titles: [""]) { _ in try JSONLinesGrid.make(url: url) }
        case .delimited(let delimiter):
            grid(titles: [""]) { _ in try DelimitedGrid(url: url, delimiter: delimiter) }
        case .subtitles:
            grid(titles: [""]) { _ in
                let prefix = try PreviewText.readPrefix(url, limit: PreviewLimits.listBytes)
                guard PreviewText.looksLikeText(prefix.data) else { throw PreviewReadError.unsupported }
                let rows = SubtitleParser.parse(PreviewText.decode(prefix.data, truncated: prefix.truncated))
                guard !rows.isEmpty else { throw PreviewReadError.unsupported }
                let note = prefix.truncated ? String(localized: "Only the beginning of the file is shown.") : nil
                return MemoryGrid(columns: [String(localized: "No."), String(localized: "Start"), String(localized: "End"), String(localized: "Text")], rows: rows, note: note)
            }
        case .sqlite:
            sqlite(url)
        case .workbook:
            background({ try Workbook.open(url) }) { [self] book in
                grid(titles: book.sheetNames) { try book.grid($0) }
            }
        case .font:
            let view = FontPreviewView(frame: bounds)
            view.onUnsupported = onUnsupported
            install(view)
            view.load(url)
        case .epub:
            let view = EPUBPreviewView(frame: bounds)
            view.onUnsupported = onUnsupported
            install(view) { [weak view] in view?.teardown() }
            view.load(url)
        case .comic:
            let view = ComicPreviewView(frame: bounds)
            view.onUnsupported = onUnsupported
            install(view)
            view.load(url)
        }
    }

    private func grid(titles: [String], make: @escaping @Sendable (Int) throws -> GridSource) {
        let view = GridPreviewView(titles: titles, makeSource: make)
        view.onUnsupported = onUnsupported
        install(view) { [weak view] in view?.teardown() }
        view.load(0)
    }

    /// Source text, read up to the code limit and coloured.
    private func code(_ url: URL, make: @escaping @Sendable (String, String?) -> PreparedCode) {
        background({
            let prefix = try PreviewText.readPrefix(url, limit: PreviewLimits.codeBytes)
            guard PreviewText.looksLikeText(prefix.data) else { throw PreviewReadError.unsupported }
            let size = PreviewText.bytes(prefix.fileSize)
            let note = prefix.truncated ? String(localized: "Only the beginning of this \(size) file is shown.") : nil
            return make(PreviewText.decode(prefix.data, truncated: prefix.truncated), note)
        }) { [self] prepared in
            let view = CodePreviewView(frame: bounds)
            install(view)
            view.show(prepared)
        }
    }

    private func json(_ url: URL) {
        background({
            let prefix = try PreviewText.readPrefix(url, limit: PreviewLimits.jsonBytes)
            guard PreviewText.looksLikeText(prefix.data) else { throw PreviewReadError.unsupported }
            var data = prefix.data
            if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) }
            let (text, problem) = data.withUnsafeBytes { JSONFormat.format($0.bindMemory(to: UInt8.self), truncated: prefix.truncated) }
            var notes: [String] = []
            if prefix.truncated {
                let size = PreviewText.bytes(prefix.fileSize)
                notes.append(String(localized: "Only the beginning of this \(size) file is shown."))
            }
            if let problem { notes.append(problem) }
            return PreparedCode.make(text, language: .json, note: notes.isEmpty ? nil : notes.joined(separator: " "))
        }) { [self] prepared in
            let view = CodePreviewView(frame: bounds)
            install(view)
            view.show(prepared)
        }
    }

    private func sqlite(_ url: URL) {
        background({ () -> (SQLiteDatabase, SQLiteDatabase, [SQLiteDatabase.Table]) in
            let db = try SQLiteDatabase(url: url)
            let counter = try SQLiteDatabase(url: url)
            let tables = db.tables()
            guard !tables.isEmpty else { throw PreviewReadError.corrupt(String(localized: "The database has no tables.")) }
            return (db, counter, tables)
        }) { [self] (db, counter, tables) in
            let titles = tables.map { $0.isView ? $0.name + " (" + String(localized: "view") + ")" : $0.name }
            grid(titles: titles) { SQLiteGrid(db: db, counter: counter, table: tables[$0].name) }
        }
    }

    /// Development aid (RF_DEMO_RICH=sort=2;find=text;choose=1;select=0:1-1:2;source;glyphs;chapter=1;page=2): presses
    /// things in the preview, so each can be looked at in a screenshot.
    func demo(_ spec: String) {
        for part in spec.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            let key = kv[0], value = kv.count > 1 ? kv[1] : ""
            if let grid = content as? GridPreviewView {
                switch key {
                case "sort": grid.demoSort(column: Int(value) ?? 0)
                case "find": grid.demoFind(value)
                case "choose": grid.demoChoose(Int(value) ?? 0)
                case "select":
                    let ends = value.split(separator: "-").map { $0.split(separator: ":").compactMap { Int($0) } }
                    if ends.count == 2, ends[0].count == 2, ends[1].count == 2 { grid.demoSelect((ends[0][0], ends[0][1]), (ends[1][0], ends[1][1])) }
                default: break
                }
            } else if let doc = content as? DocumentPreviewView, key == "source" {
                doc.demoSource()
            } else if let font = content as? FontPreviewView, key == "glyphs" {
                font.demoGlyphs()
            } else if let book = content as? EPUBPreviewView, key == "chapter" {
                book.demoChapter(Int(value) ?? 0)
            } else if let comic = content as? ComicPreviewView, key == "page" {
                comic.demoPage(Int(value) ?? 0)
            }
        }
    }
}
