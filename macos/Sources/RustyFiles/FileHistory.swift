import AppKit
import Darwin

extension Notification.Name {
    static let rfHistoryChanged = Notification.Name("rustyfiles.historyChanged")
}

// MARK: - what is stored

/// Which item a path was when an operation was recorded: its disk, inode and the time it was made. A name that is
/// reused (the Trash gives a new item an old one's name once that is gone) is told apart from the item it once was.
struct ItemID: Hashable, Sendable {
    let dev: Int32
    let ino: UInt64
    let sec: Int
    let nsec: Int

    /// Nothing was at the path when it was recorded.
    static let absent = ItemID(dev: 0, ino: 0, sec: 0, nsec: 0)

    /// The item itself at `path` (a link is not followed); nil when there is none.
    nonisolated static func of(_ path: String) -> ItemID? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return ItemID(dev: st.st_dev, ino: UInt64(st.st_ino), sec: Int(st.st_birthtimespec.tv_sec), nsec: Int(st.st_birthtimespec.tv_nsec))
    }

    var json: [Int] { [Int(dev), Int(bitPattern: UInt(ino)), sec, nsec] }

    init(dev: Int32, ino: UInt64, sec: Int, nsec: Int) {
        self.dev = dev; self.ino = ino; self.sec = sec; self.nsec = nsec
    }

    init?(json: Any?) {
        guard let a = json as? [Int], a.count == 4, let dev = Int32(exactly: a[0]) else { return nil }
        self.init(dev: dev, ino: UInt64(UInt(bitPattern: a[1])), sec: a[2], nsec: a[3])
    }
}

/// One operation the app recorded for undo: renames, moves, copies, merges, App Deleter trashing, bulk
/// renames, partial moves, anything that goes through `FileUndo.record`. Kept in a file so it can be undone
/// days later and after a restart, as long as the items are still where the operation left them.
struct HistoryEntry: Identifiable, Sendable {
    let id: UUID
    let date: Date
    /// "Rename", "Copy", "Move to Trash"…
    let title: String
    /// What it did to which items, short and made when it was recorded ("a.txt → b.txt", "3 items → Trash").
    let detail: String
    /// What the next Undo (or, once undone, Redo) does.
    var op: FileOp
    var undone: Bool
    /// Bumps each time the entry is done or undone, so the undo manager's older registration of the same
    /// operation (⌘Z) knows History already did it and doesn't do it twice. Not stored: nothing is registered after a restart.
    var generation = 0
    /// The items the next run would move or trash, as they were when it was recorded (or last run): path → item.
    /// History refuses an item that has become another one under the same name.
    var ids: [String: ItemID] = [:]
}

/// How a History undo ended.
enum HistoryOutcome {
    /// Done; the items left alone because their place was taken meanwhile (App Deleter style moves only).
    case done(skipped: [URL])
    /// Not attempted: the items aren't where they were left, or something is in their way. Says what.
    case refused(String)
    case failed(String)
}

// MARK: - the store

/// The History file (~/Library/Application Support/rustyfiles/history.json; RF_HISTORY puts it elsewhere):
/// the newest `maxEntries` operations, newest first. It holds paths and names of items the user moved, nothing
/// else (no contents, no keys), and is readable by the owner only. Bounded by count and by size; a file that
/// can't be read is set aside and a fresh one started, a single damaged entry is skipped and the rest kept.
@MainActor
final class HistoryStore {
    static let shared = HistoryStore(url: HistoryStore.defaultURL)

    nonisolated static let maxEntries = 300
    nonisolated static let maxBytes = 4 << 20
    /// Larger files are never read: they are not ours, or damaged.
    static let maxFileBytes = 16 << 20

    /// nil: kept in memory only. A development copy (RF_NOFERRY) that wasn't given its own file (RF_HISTORY) must neither
    /// read nor write the owner's.
    nonisolated static var defaultURL: URL? {
        let env = ProcessInfo.processInfo.environment
        if let path = env["RF_HISTORY"] { return URL(fileURLWithPath: path) }
        if env["RF_NOFERRY"] != nil { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("rustyfiles", isDirectory: true).appendingPathComponent("history.json")
    }

    let url: URL?
    /// Newest first.
    private(set) var entries: [HistoryEntry] = []
    /// How many stored entries the last load had to leave out because they were damaged.
    private(set) var skippedWhenLoading = 0
    /// One queue for every store, so `flush` waits for all of them.
    private static let writer = DispatchQueue(label: "rustyfiles.history")

    init(url: URL?) {
        self.url = url
        load()
    }

    func entry(_ id: UUID) -> HistoryEntry? { entries.first { $0.id == id } }

    // MARK: recording

    /// Remembers an operation that `undo` takes back.
    @discardableResult
    func add(_ undo: FileOp, title: String, date: Date = Date()) -> UUID {
        let e = HistoryEntry(id: UUID(), date: date, title: title, detail: undo.historyDetail(), op: undo, undone: false, ids: undo.captureIDs())
        entries.insert(e, at: 0)
        save()
        return e.id
    }

    /// After an undo or a redo: what the entry does next, and whether the operation stands undone.
    func didRun(_ id: UUID, next: FileOp, undone: Bool) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].op = next
        entries[i].undone = undone
        entries[i].generation += 1
        entries[i].ids = next.captureIDs()
        save()
    }

    func clear() {
        entries = []
        save()
    }

    // MARK: undoing from the window

    /// Undoes (or, once undone, redoes) the entry, if its items are still where they were left.
    func perform(_ id: UUID) -> HistoryOutcome {
        guard let e = entry(id) else { return .failed(String(localized: "This entry is no longer in the History.")) }
        if let why = e.op.historyRefusal(ids: e.ids) { return .refused(why) }
        do {
            let (inverse, skipped) = try e.op.performReporting()
            didRun(id, next: inverse, undone: !e.undone)
            Log.record(.move, e.undone ? String(localized: "Redid “\(e.title)”: \(e.detail)") : String(localized: "Undid “\(e.title)”: \(e.detail)"))
            return .done(skipped: skipped)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: file

    /// The file's bytes for `entries`, newest first: over the size bound the oldest entries go, never the newest, and an
    /// entry that alone is over it isn't written at all (it stays in memory, so the file is never one `load` would refuse).
    nonisolated static func encodeBounded(_ entries: [HistoryEntry]) -> (data: Data, kept: Int) {
        let frame = 40
        var pieces: [Data] = []
        var total = frame
        for e in entries {
            guard let piece = encode(e), piece.count + frame <= maxBytes else { continue }
            if total + piece.count + 1 > maxBytes { break }
            pieces.append(piece)
            total += piece.count + 1
        }
        var data = Data(#"{"entries":["#.utf8)
        for (i, piece) in pieces.enumerated() {
            if i > 0 { data.append(UInt8(ascii: ",")) }
            data.append(piece)
        }
        data.append(Data(#"],"version":1}"#.utf8))
        return (data, pieces.count)
    }

    /// Counts the saves asked for, so a write that a newer one has overtaken is skipped.
    private final class Latest: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() -> Int { lock.withLock { value += 1; return value } }
        var current: Int { lock.withLock { value } }
    }
    private let latest = Latest()

    /// Writes the file on a queue of its own (the entries are encoded there, not on the main thread).
    private func save() {
        if entries.count > Self.maxEntries { entries.removeLast(entries.count - Self.maxEntries) }
        let snapshot = entries, latest = latest
        guard let url else {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .rfHistoryChanged, object: nil) }
            return
        }
        let generation = latest.bump()
        Self.writer.async {
            guard latest.current == generation else { return }
            let data = Self.encodeBounded(snapshot).data
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // written whole and renamed into place: a crash never leaves half a file; owner only
            let temp = url.deletingLastPathComponent().appendingPathComponent(".history-\(UUID().uuidString).tmp")
            guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
            if rename(temp.path, url.path) != 0 { try? fm.removeItem(at: temp) }
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: .rfHistoryChanged, object: nil) }
    }

    /// Waits for the writes started so far (self-test).
    func flush() { Self.writer.sync {} }

    private func load() {
        let fm = FileManager.default
        guard let url, fm.fileExists(atPath: url.path) else { return }
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size <= Self.maxFileBytes, let data = try? Data(contentsOf: url), let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["version"] as? Int == 1, let list = root["entries"] as? [Any] else {
            // not a History file we can read: kept next to it for a look, and a fresh one starts
            let aside = url.appendingPathExtension("damaged")
            try? fm.removeItem(at: aside)
            try? fm.moveItem(at: url, to: aside)
            Log.write("History file could not be read; set aside as \(aside.lastPathComponent)")
            return
        }
        var out: [HistoryEntry] = []
        for item in list {
            if let e = Self.decode(item) { out.append(e) } else { skippedWhenLoading += 1 }
        }
        entries = Array(out.prefix(Self.maxEntries))
    }

    nonisolated private static func encode(_ e: HistoryEntry) -> Data? {
        var ids: [String: [Int]] = [:]
        for (path, id) in e.ids { ids[path] = id.json }
        let d: [String: Any] = ["id": e.id.uuidString, "date": e.date.timeIntervalSince1970, "title": e.title, "detail": e.detail,
                                "undone": e.undone, "op": e.op.json(), "ids": ids]
        return try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
    }

    private static func decode(_ item: Any) -> HistoryEntry? {
        guard let d = item as? [String: Any], let id = (d["id"] as? String).flatMap(UUID.init(uuidString:)), let t = d["date"] as? Double,
              let title = d["title"] as? String, let detail = d["detail"] as? String, let undone = d["undone"] as? Bool,
              let op = FileOp.decode(d["op"], depth: 0) else { return nil }
        // an entry with no identities (or damaged ones) is kept, but History can't tell its items and refuses them
        var ids: [String: ItemID] = [:]
        for (path, value) in (d["ids"] as? [String: Any]) ?? [:] { if let id = ItemID(json: value) { ids[path] = id } }
        return HistoryEntry(id: id, date: Date(timeIntervalSince1970: t), title: title, detail: detail, op: op, undone: undone, ids: ids)
    }
}

// MARK: - FileOp in a file, and its checks

extension FileOp {
    func json() -> [String: Any] {
        func pairs(_ p: [(from: URL, to: URL)]) -> [[String]] { p.map { [$0.from.path, $0.to.path] } }
        switch self {
        case .moves(let p): return ["k": "moves", "p": pairs(p)]
        case .movesSkippingTaken(let p): return ["k": "skipping", "p": pairs(p)]
        case .trash(let urls): return ["k": "trash", "u": urls.map(\.path)]
        case .tags(let list): return ["k": "tags", "t": list.map { ["u": $0.url.path, "t": $0.tags] as [String: Any] }]
        case .removeEmpty(let urls): return ["k": "removeEmpty", "u": urls.map(\.path)]
        case .makeFolders(let urls): return ["k": "makeFolders", "u": urls.map(\.path)]
        case .group(let ops): return ["k": "group", "o": ops.map { $0.json() }]
        }
    }

    /// nil for anything that isn't a well formed operation (absolute paths only; groups nest a few levels at most).
    static func decode(_ value: Any?, depth: Int) -> FileOp? {
        guard depth < 8, let d = value as? [String: Any], let kind = d["k"] as? String else { return nil }
        func path(_ v: Any?) -> URL? {
            guard let s = v as? String, s.hasPrefix("/"), !s.contains("\0") else { return nil }
            return URL(fileURLWithPath: s)
        }
        func pairs() -> [(from: URL, to: URL)]? {
            guard let list = d["p"] as? [[Any]] else { return nil }
            var out: [(from: URL, to: URL)] = []
            for p in list {
                guard p.count == 2, let f = path(p[0]), let t = path(p[1]), f != t else { return nil }
                out.append((from: f, to: t))
            }
            return out
        }
        switch kind {
        case "moves": return pairs().map { .moves($0) }
        case "skipping": return pairs().map { .movesSkippingTaken($0) }
        case "trash":
            guard let list = d["u"] as? [Any] else { return nil }
            let urls = list.compactMap(path)
            return urls.count == list.count ? .trash(urls) : nil
        case "tags":
            guard let list = d["t"] as? [[String: Any]] else { return nil }
            var out: [(url: URL, tags: [String])] = []
            for t in list {
                guard let u = path(t["u"]), let names = t["t"] as? [String] else { return nil }
                out.append((url: u, tags: names))
            }
            return .tags(out)
        case "removeEmpty", "makeFolders":
            guard let list = d["u"] as? [Any] else { return nil }
            let urls = list.compactMap(path)
            guard urls.count == list.count else { return nil }
            return kind == "removeEmpty" ? .removeEmpty(urls) : .makeFolders(urls)
        case "group":
            guard let list = d["o"] as? [Any] else { return nil }
            let ops = list.compactMap { decode($0, depth: depth + 1) }
            return ops.count == list.count ? .group(ops) : nil
        default: return nil
        }
    }

    /// The paths of the items this operation takes: where moves start from, what is trashed.
    var sourcePaths: [String] {
        switch self {
        case .moves(let p), .movesSkippingTaken(let p): return p.map(\.from.path)
        case .trash(let urls): return urls.map(\.path)
        case .tags(let list): return list.map(\.url.path)
        case .removeEmpty(let urls): return urls.map(\.path)
        case .makeFolders: return []
        case .group(let ops): return ops.flatMap(\.sourcePaths)
        }
    }

    /// Who is at each of those paths now.
    func captureIDs() -> [String: ItemID] {
        var out: [String: ItemID] = [:]
        for p in sourcePaths where out[p] == nil { out[p] = ItemID.of(p) ?? .absent }
        return out
    }

    /// Why this can't be done now, or nil when every item is where the operation left it and nothing is in the way.
    /// With `ids` (who was at each path when it was recorded) an item that has become another one under the same name
    /// is refused too. A group is walked in order on a picture of the disk that its own earlier steps have changed.
    /// Only the first `limit` items are looked at (the window checks cheaply; the undo itself checks them all).
    func historyRefusal(ids: [String: ItemID]? = nil, limit: Int = .max) -> String? {
        var disk = DiskPicture(ids: ids, budget: limit)
        return refusal(&disk)
    }

    private func refusal(_ disk: inout DiskPicture) -> String? {
        switch self {
        case .moves(let pairs):
            for p in pairs {
                if let why = disk.problem(p) { return why }
                disk.move(p)
            }
            return nil
        case .movesSkippingTaken(let pairs):
            // the operation itself leaves what is taken or gone alone and reports it: refused only when nothing can move
            var first: String?
            var movable = 0
            for p in pairs {
                if let why = disk.problem(p) { first = first ?? why } else { disk.move(p); movable += 1 }
            }
            return movable == 0 ? first : nil
        case .trash(let urls):
            for u in urls {
                if let why = disk.problem(source: u) { return why }
                disk.over[u.path] = false
            }
            return nil
        case .tags(let list):
            // the items must still be there (and the same ones)
            for t in list { if let why = disk.problem(source: t.url) { return why } }
            return nil
        case .removeEmpty, .makeFolders:
            // each folder is looked at when it is removed or made: one that is not empty simply stays
            return nil
        case .group(let ops):
            for op in ops { if let why = op.refusal(&disk) { return why } }
            return nil
        }
    }

    /// Every (item, place) this operation touches, for the History list.
    private var pairsForDetail: [(from: URL, to: URL)] {
        switch self {
        case .moves(let p), .movesSkippingTaken(let p): return p
        case .trash(let urls): return urls.map { (from: $0, to: $0) }
        case .tags(let list): return list.map { (from: $0.url, to: $0.url) }
        case .removeEmpty(let urls), .makeFolders(let urls): return urls.map { (from: $0, to: $0) }
        case .group(let ops): return ops.flatMap(\.pairsForDetail)
        }
    }

    /// What the operation did, from the operation that takes it back: `moves(from: b, to: a)` is the undo of a → b.
    func historyDetail() -> String {
        var parts: [String] = []
        func inTrash(_ u: URL) -> Bool { u.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" } }
        func collect(_ op: FileOp) {
            switch op {
            case .moves(let p), .movesSkippingTaken(let p):
                for pair in p {
                    let (before, after) = (pair.to, pair.from)
                    if inTrash(after) {
                        parts.append(String(localized: "\(before.lastPathComponent) → Trash"))
                    } else if before.deletingLastPathComponent().path == after.deletingLastPathComponent().path {
                        parts.append("\(before.lastPathComponent) → \(after.lastPathComponent)")
                    } else {
                        let folder = after.deletingLastPathComponent().lastPathComponent
                        parts.append("\(before.lastPathComponent) → \(folder.isEmpty ? "/" : folder)")
                    }
                }
            case .trash(let urls):
                for u in urls { parts.append(String(localized: "New: \(u.lastPathComponent)")) }
            case .tags(let list):
                for t in list { parts.append(String(localized: "Tags of \(t.url.lastPathComponent)")) }
            case .removeEmpty(let urls), .makeFolders(let urls):
                for u in urls { parts.append(String(localized: "New: \(u.lastPathComponent)")) }
            case .group(let ops): ops.forEach(collect)
            }
        }
        collect(self)
        guard let first = parts.first else { return "" }
        if parts.count == 1 { return first }
        let shown = parts.prefix(2).joined(separator: ", ")
        let count = parts.count - 2
        return count > 0 ? String(localized: "\(shown) + \(count) more") : shown
    }
}

/// The disk as an operation would find it, with what earlier steps of the same operation have moved applied.
private struct DiskPicture {
    var over: [String: Bool] = [:]
    /// Who was at each path when it was recorded; nil: not checked.
    let ids: [String: ItemID]?
    /// How many more items are looked at.
    var budget: Int

    func exists(_ u: URL) -> Bool { over[u.path] ?? FileManager.default.fileExists(atPath: u.path) }

    static func folder(_ u: URL) -> String { u.deletingLastPathComponent().lastPathComponent.nonEmpty ?? "/" }

    static func gone(_ u: URL) -> String { String(localized: "“\(u.lastPathComponent)” is no longer in “\(folder(u))”.") }

    /// A case-only rename on a disk that ignores case has the same item at both names.
    private func sameItem(_ a: URL, _ b: URL) -> Bool {
        var x = stat(), y = stat()
        return stat(a.path, &x) == 0 && stat(b.path, &y) == 0 && x.st_dev == y.st_dev && x.st_ino == y.st_ino
    }

    /// The item to take is there, and is the one that was recorded (what an earlier step of the group put there is its own).
    mutating func problem(source u: URL) -> String? {
        guard budget > 0 else { return nil }
        budget -= 1
        guard exists(u) else { return Self.gone(u) }
        guard over[u.path] == nil, let ids else { return nil }
        // the same name is not the same item: the Trash hands an old name to something new once that is gone
        if let recorded = ids[u.path], recorded != .absent, ItemID.of(u.path) == recorded { return nil }
        return String(localized: "“\(u.lastPathComponent)” in “\(Self.folder(u))” is not the item that was moved: something else has that name now.")
    }

    mutating func problem(_ p: (from: URL, to: URL)) -> String? {
        guard budget > 0 else { return nil }
        if let why = problem(source: p.from) { return why }
        if exists(p.to), !sameItem(p.from, p.to) {
            return String(localized: "“\(p.to.lastPathComponent)” can’t go back: “\(Self.folder(p.to))” already has an item with that name.")
        }
        return nil
    }

    mutating func move(_ p: (from: URL, to: URL)) {
        over[p.from.path] = false
        over[p.to.path] = true
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - the window

/// Window › History: the operations that can be undone, newest first, each with when it happened and what it
/// did and an Undo button. Undo checks that the items are still where the operation left them and says why not
/// when they aren't. Entries stay after a restart.
@MainActor
final class HistoryWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = HistoryWindow(store: .shared)

    static func show() {
        shared.showWindow(nil)
        shared.window?.makeKeyAndOrderFront(nil)
        shared.reload()
    }

    private let store: HistoryStore
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let empty = NSTextField(wrappingLabelWithString: String(localized: "Nothing to undo yet. Renames, moves, copies and deletions are recorded here, and can be undone later, even after a restart, as long as the items are still where they were left."))
    private let clear = NSButton(title: String(localized: "Clear History…"), target: nil, action: nil)
    private let note = NSTextField(labelWithString: "")
    /// Why an entry can't be undone now, found off the main thread after the list was shown.
    private var refusals: [UUID: String] = [:]
    /// Which check is the latest; an older one that finishes late is dropped.
    private var checkToken = 0
    /// How many of an entry's items the window looks at; the undo itself looks at all of them.
    private static let itemsChecked = 40
    private var reloadScheduled = false

    init(store: HistoryStore) {
        self.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = String(localized: "History")
        window.minSize = NSSize(width: 520, height: 300)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("rustyfiles.window.history")
        super.init(window: window)
        build(in: window)
        NotificationCenter.default.addObserver(forName: .rfHistoryChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReload() }
        }
        // items may have moved while another app was in front
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func build(in window: NSWindow) {
        let root = NSView()
        window.contentView = root
        for (id, title, width) in [("when", String(localized: "When"), 130.0), ("what", String(localized: "What"), 440.0), ("undo", "", 96.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            if id == "what" { c.resizingMask = .autoresizingMask } else { c.minWidth = width; c.maxWidth = width }
            table.addTableColumn(c)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 46
        table.usesAlternatingRowBackgroundColors = true
        table.allowsEmptySelection = true
        table.style = .fullWidth
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        empty.alignment = .center
        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 13)
        clear.target = self
        clear.action = #selector(clearClicked)
        clear.bezelStyle = .rounded
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        note.lineBreakMode = .byTruncatingTail
        let bar = NSStackView(views: [note, NSView(), clear])
        bar.orientation = .horizontal
        bar.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        let sep = NSBox()
        sep.boxType = .separator
        let stack = NSStackView(views: [scroll, sep, bar])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        empty.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        root.addSubview(empty)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor), bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor),
            empty.centerXAnchor.constraint(equalTo: root.centerXAnchor), empty.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -20),
            empty.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])
    }

    private func scheduleReload() {
        guard window?.isVisible == true, !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            MainActor.assumeIsolated {
                self?.reloadScheduled = false
                self?.reload()
            }
        }
    }

    func reload() {
        let live = Set(store.entries.map(\.id))
        refusals = refusals.filter { live.contains($0.key) }
        table.reloadData()
        let n = store.entries.count
        empty.isHidden = n > 0
        scroll.isHidden = n == 0
        clear.isEnabled = n > 0
        if note.stringValue.isEmpty || n == 0 { note.stringValue = n == 0 ? "" : String(localized: "\(n) operations") }
        checkRefusals()
    }

    private struct Seen: Equatable { let id: UUID; let generation: Int }

    /// Looks at the disk for the first 200 entries on a snapshot, away from the main thread (a slow disk must not freeze
    /// the window), and shows the result only if the list is still the one that was looked at.
    private func checkRefusals() {
        checkToken += 1
        let token = checkToken
        let snapshot = Array(store.entries.prefix(200))
        let seen = snapshot.map { Seen(id: $0.id, generation: $0.generation) }
        let limit = Self.itemsChecked
        Task.detached(priority: .utility) {
            var found: [UUID: String] = [:]
            for e in snapshot { if let why = e.op.historyRefusal(ids: e.ids, limit: limit) { found[e.id] = why } }
            let result = found
            await MainActor.run { [weak self] in
                guard let self, token == self.checkToken, self.store.entries.prefix(200).map({ Seen(id: $0.id, generation: $0.generation) }) == seen else { return }
                self.refusals = result
                self.table.reloadData()
            }
        }
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { store.entries.count }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard store.entries.indices.contains(row) else { return nil }
        let e = store.entries[row]
        switch tableColumn?.identifier.rawValue {
        case "when":
            let age = Date().timeIntervalSince(e.date)
            let t = NSTextField(labelWithString: age < 60 ? String(localized: "Just now") : Self.relative.localizedString(for: e.date, relativeTo: Date()))
            t.font = .systemFont(ofSize: 12)
            t.textColor = .secondaryLabelColor
            t.toolTip = e.date.formatted(date: .complete, time: .standard)
            return centered(t)
        case "what":
            let title = NSTextField(labelWithString: e.title + (e.undone ? " · " + String(localized: "Undone") : ""))
            title.font = .systemFont(ofSize: 13, weight: .semibold)
            title.textColor = e.undone ? .secondaryLabelColor : .labelColor
            let why = refusals[e.id]
            let detail = NSTextField(labelWithString: why.map { String(localized: "Can’t be done now: \($0)") } ?? e.detail)
            detail.font = .systemFont(ofSize: 12)
            detail.textColor = why == nil ? .secondaryLabelColor : .systemOrange
            detail.toolTip = why ?? e.detail
            for t in [title, detail] { t.lineBreakMode = .byTruncatingTail }
            let stack = NSStackView(views: [title, detail])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 1
            return centered(stack)
        default:
            let b = NSButton(title: e.undone ? String(localized: "Redo") : String(localized: "Undo"), target: self, action: #selector(undoClicked(_:)))
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.identifier = NSUserInterfaceItemIdentifier(e.id.uuidString)
            return centered(b, leading: false)
        }
    }

    private func centered(_ v: NSView, leading: Bool = true) -> NSView {
        let cell = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(v)
        var c = [v.centerYAnchor.constraint(equalTo: cell.centerYAnchor)]
        if leading {
            c += [v.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), v.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4)]
        } else {
            c += [v.centerXAnchor.constraint(equalTo: cell.centerXAnchor)]
        }
        NSLayoutConstraint.activate(c)
        return cell
    }

    // MARK: actions

    @objc private func undoClicked(_ sender: NSButton) {
        // the row may have moved since the button was made: the entry is found by its id
        guard let id = sender.identifier.flatMap({ UUID(uuidString: $0.rawValue) }), let e = store.entry(id) else { return }
        let outcome = store.perform(e.id)
        switch outcome {
        case .done(let skipped):
            note.stringValue = e.undone ? String(localized: "Redone: \(e.title)") : String(localized: "Undone: \(e.title)")
            let n = skipped.count
            if n > 0 { Self.alert(String(localized: "\(n) items could not be put back because something is already in their place."), skipped.prefix(6).map { ($0.path as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n"), over: window) }
        case .refused(let why):
            Self.alert(e.undone ? String(localized: "“\(e.title)” can’t be redone") : String(localized: "“\(e.title)” can’t be undone"), why, over: window)
        case .failed(let message):
            Self.alert(String(localized: "The operation failed"), message, over: window)
        }
        reload()
    }

    private static func alert(_ message: String, _ info: String, over window: NSWindow?) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = message
        a.informativeText = info
        a.addButton(withTitle: String(localized: "OK"))
        if let window { a.beginSheetModal(for: window) } else { a.runModal() }
    }

    @objc private func clearClicked() {
        guard let window else { return }
        let a = NSAlert()
        a.messageText = String(localized: "Clear the History?")
        a.informativeText = String(localized: "The operations listed here can no longer be undone from the History. Your files are not touched.")
        a.addButton(withTitle: String(localized: "Clear History"))
        a.addButton(withTitle: String(localized: "Cancel"))
        a.buttons[0].hasDestructiveAction = true
        a.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated {
                self?.store.clear()
                self?.note.stringValue = ""
                self?.reload()
            }
        }
    }
}

// MARK: - development aid

/// RF_DEMO_HISTORY=<scratch folder> (development; needs RF_HISTORY, so the owner's History is never written): real
/// operations on scratch files recorded as if they had happened over the last days, then the History window. One of
/// them has had its file moved away since, one is undone.
@MainActor
enum HistoryDemo {
    static func show(in dir: URL) {
        guard ProcessInfo.processInfo.environment["RF_HISTORY"] != nil else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        func make(_ rel: String, folder: Bool = false) -> URL {
            let u = dir.appendingPathComponent(rel)
            try? fm.createDirectory(at: folder ? u : u.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !folder { try? Data("demo".utf8).write(to: u) }
            return u
        }
        let history = FileUndo.shared.history
        history.clear()
        let now = Date()
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        // oldest first: each is recorded in turn, so the newest ends on top
        history.add(.moves([(from: make("Documents/Meeting notes.txt"), to: dir.appendingPathComponent("Documents/Notes.txt"))]), title: String(localized: "Rename"), date: ago(5 * 1440))
        try? fm.removeItem(at: dir.appendingPathComponent("Documents/Meeting notes.txt"))
        let undoneID = history.add(.moves([(from: dir.appendingPathComponent("Archive/IMG_0412.jpg"), to: make("Photos/IMG_0412.jpg"))]), title: String(localized: "Move"), date: ago(4 * 1440))
        history.didRun(undoneID, next: .moves([(from: dir.appendingPathComponent("Photos/IMG_0412.jpg"), to: dir.appendingPathComponent("Archive/IMG_0412.jpg"))]), undone: true)
        let made = make("Documents/Contract (copy).pdf")
        history.add(.group([.moves([(from: make("Photos/Holiday/IMG_0001.jpg"), to: dir.appendingPathComponent("Photos/IMG_0001.jpg"))]), .trash([make("Photos/Holiday", folder: true)])]),
                    title: String(localized: "New Folder with Selection"), date: ago(2 * 1440))
        history.add(.moves((1...6).map { (from: make("Trip/Trip \($0).jpg"), to: dir.appendingPathComponent("Trip/IMG_041\($0).jpg")) }), title: String(localized: "Bulk Rename"), date: ago(1440 + 20))
        history.add(.moves([(from: make(".Trash/old drafts", folder: true), to: dir.appendingPathComponent("Documents/old drafts"))]), title: String(localized: "Move to Trash"), date: ago(200))
        history.add(.trash([made]), title: String(localized: "Copy"), date: ago(35))
        history.add(.moves([(from: make("Documents/Budget 2026.xlsx"), to: dir.appendingPathComponent("Documents/Budget 2026 draft.xlsx"))]), title: String(localized: "Rename"), date: ago(2))
        HistoryWindow.show()
    }
}
