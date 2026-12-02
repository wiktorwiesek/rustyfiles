import AppKit
import Darwin

// MARK: - undo

/// What undoing (or redoing) an operation does: every file operation is undone by moving
/// things back or by sending what it made to the Trash, so each step has an exact inverse.
/// Nothing is ever deleted for good: replaced items went to the Trash too.
enum FileOp: Sendable {
    case moves([(from: URL, to: URL)])
    case trash([URL])
    /// Like `moves`, but an item whose destination is taken stays where it is and is reported,
    /// instead of stopping the rest (a batch of many items, such as an app and its files).
    case movesSkippingTaken([(from: URL, to: URL)])
    /// Finder tags: each item gets exactly these (its inverse puts back what it had).
    case tags([(url: URL, tags: [String])])
    /// Folders made by an operation: undone by removing each one, but only if it is empty by then (what was put
    /// in it has been moved out first). Never sent to the Trash with its contents.
    case removeEmpty([URL])
    /// Makes the folders (parents first); the redo of `removeEmpty`.
    case makeFolders([URL])
    indirect case group([FileOp])

    /// Does it, and returns what undoes it with the items left alone because their place was taken.
    func performReporting() throws -> (inverse: FileOp, skipped: [URL]) {
        guard case .movesSkippingTaken(let pairs) = self else { return (try perform(), []) }
        let fm = FileManager.default
        var done: [(from: URL, to: URL)] = []
        var skipped: [URL] = []
        for p in pairs where fm.fileExists(atPath: p.from.path) {
            do {
                guard !fm.fileExists(atPath: p.to.path) else { throw CocoaError(.fileWriteFileExists) }
                try fm.createDirectory(at: p.to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: p.from, to: p.to)
                done.append((from: p.to, to: p.from))
            } catch {
                skipped.append(p.to)
            }
        }
        return (.movesSkippingTaken(done.reversed()), skipped)
    }

    /// Does it, and returns what undoes it.
    func perform() throws -> FileOp {
        let fm = FileManager.default
        switch self {
        case .movesSkippingTaken: return try performReporting().inverse
        case .moves(let pairs):
            var done: [(from: URL, to: URL)] = []
            for p in pairs where fm.fileExists(atPath: p.from.path) {
                try fm.createDirectory(at: p.to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: p.from, to: p.to)
                done.append((from: p.to, to: p.from))
            }
            return .moves(done.reversed())
        case .trash(let urls):
            var back: [(from: URL, to: URL)] = []
            for u in urls where fm.fileExists(atPath: u.path) {
                var out: NSURL?
                TrashBin.willTrash(u)
                try fm.trashItem(at: u, resultingItemURL: &out)
                if let t = out as URL? { back.append((from: t, to: u)) }
            }
            TrashBin.remember(back)
            return .moves(back)
        case .tags(let list):
            var back: [(url: URL, tags: [String])] = []
            do {
                for t in list where fm.fileExists(atPath: t.url.path) {
                    let before = (try? t.url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
                    try (t.url as NSURL).setResourceValue(t.tags, forKey: .tagNamesKey)
                    back.append((url: t.url, tags: before))
                }
            } catch {
                // the ones already changed get their tags back before the failure is reported
                for b in back.reversed() { try? (b.url as NSURL).setResourceValue(b.tags, forKey: .tagNamesKey) }
                if !back.isEmpty { TagStore.edited() }
                throw error
            }
            if !back.isEmpty { TagStore.edited() }
            return .tags(back)
        case .removeEmpty(let urls):
            var removed: [URL] = []
            for u in urls {
                // only a real folder with nothing in it (a .DS_Store does not count); anything else stays
                guard let kids = try? fm.contentsOfDirectory(atPath: u.path), kids.allSatisfy({ $0 == ".DS_Store" }),
                    (try? u.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
                else { continue }
                try fm.removeItem(at: u)
                removed.append(u)
            }
            return .makeFolders(removed.reversed())
        case .makeFolders(let urls):
            var made: [URL] = []
            for u in urls where !fm.fileExists(atPath: u.path) {
                try fm.createDirectory(at: u, withIntermediateDirectories: false)
                made.append(u)
            }
            return .removeEmpty(made.reversed())
        case .group(let ops):
            var inverses: [FileOp] = []
            for op in ops { inverses.append(try op.perform()) }
            return .group(inverses.reversed())
        }
    }
}

/// Undo and redo for the file operations of every window (⌘Z / ⇧⌘Z; the Windows app's
/// Ctrl+Z / Ctrl+Y), through the system's undo manager so Edit says "Undo Rename" and the like.
@MainActor
final class FileUndo: NSObject {
    static let shared = FileUndo()
    let manager: UndoManager = {
        let m = UndoManager()
        m.levelsOfUndo = 50
        m.groupsByEvent = false
        return m
    }()

    /// The operations recorded for undo, kept in a file (History window).
    var history: HistoryStore = .shared

    /// Records an operation that `undo` takes back; `title` names it ("Rename", "Copy"…). It is also
    /// kept in the History, which can undo it later, even after a restart.
    func record(_ undo: FileOp, title: String) {
        let id = history.add(undo, title: title)
        register(undo, title: title, id: id, generation: 0)
    }

    private func register(_ undo: FileOp, title: String, id: UUID?, generation: Int) {
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: self) { me in me.run(undo, title: title, id: id, generation: generation) }
        manager.setActionName(title)
        manager.endUndoGrouping()
    }

    /// Told which items an undo or redo had to leave alone (their place was taken); by default
    /// an alert, the self-test listens instead.
    var onSkipped: (([URL]) -> Void)?

    private func run(_ op: FileOp, title: String, id: UUID?, generation: Int) {
        // History did this one meanwhile (undone or redone there): ⌘Z must not do it twice
        let entry = id.flatMap { history.entry($0) }
        if let entry, entry.generation != generation { return }
        do {
            let (inverse, skipped) = try op.performReporting()
            var next = generation
            if let id, let entry {
                history.didRun(id, next: inverse, undone: !entry.undone)
                next = generation + 1
            }
            // registered while undoing, this becomes the redo (and the other way round)
            manager.registerUndo(withTarget: self) { me in me.run(inverse, title: title, id: entry == nil ? nil : id, generation: next) }
            manager.setActionName(title)
            if !skipped.isEmpty { reportSkipped(skipped) }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

extension FileUndo {
    fileprivate func reportSkipped(_ skipped: [URL]) {
        if let onSkipped { return onSkipped(skipped) }
        let n = skipped.count
        let alert = NSAlert()
        alert.messageText = String(localized: "\(n) items could not be put back because something is already in their place.")
        alert.informativeText = skipped.prefix(6).map { ($0.path as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n")
            + (skipped.count > 6 ? "\n…" : "") + "\n" + String(localized: "They stay in the Trash.")
        alert.runModal()
    }
}

// MARK: - the queue

/// Settings › Advanced › Copying › "Run transfers one at a time": while one runs, the next ones wait
/// as cards in the Status Center, which can move them up and down or cancel them; they start in the
/// order the cards are in, each when the one before it is done.
@MainActor
enum TransferQueue {
    private struct Waiting {
        let begin: () -> Void
        let abort: () -> Void
    }

    /// Transfers running now.
    private(set) static var active = 0
    private static var waiting: [UUID: Waiting] = [:]
    /// Development (RF_DEMO_QUEUE): queue whatever the setting says.
    static var forced = false

    private static var queueing: Bool { AppSettings.queueTransfers || forced }

    /// Whether a transfer that starts now has to wait its turn.
    static var mustWait: Bool { queueing && active > 0 }

    static func enqueue(_ card: StatusCenter.Card, begin: @escaping () -> Void, abort: @escaping () -> Void) {
        waiting[card.id] = Waiting(begin: begin, abort: abort)
    }

    static func started() { active += 1 }

    static func ended() {
        active -= 1
        next()
    }

    /// Cancel before the start: the card ends as stopped and the transfer never runs.
    static func cancel(_ card: StatusCenter.Card) {
        guard let w = waiting.removeValue(forKey: card.id) else { return }
        card.cancelled()
        w.abort()
    }

    private static func next() {
        let order = StatusCenter.shared.cards.filter { $0.state == .waiting }
        // the setting turned off while they waited: everything goes at once
        if !queueing {
            for c in order { waiting.removeValue(forKey: c.id)?.begin() }
        } else if active == 0, let c = order.first(where: { waiting[$0.id] != nil }) {
            waiting.removeValue(forKey: c.id)?.begin()
        }
    }
}

// MARK: - copy and move

/// A copy or a move with its Status Center card: progress by the byte, speed, time left and
/// Stop. Same-volume moves are renames; copies on APFS are clones where they can be (as
/// Finder does them: instant, no extra space). Runs off the main thread.
///
/// A name that is taken is settled item by item (Replace, Replace Older, Keep Both, Merge for
/// two folders, Skip, Stop), and an item that fails asks what to do (Skip, Retry, Stop): both
/// once, with "Apply to all". A move deletes a source only after its copy is whole at the
/// destination, so an item that was skipped or failed stays where it was.
final class Transfer: @unchecked Sendable {
    /// The items being written by a copy or a move right now (their paths): they are not
    /// renamed meanwhile, or the copy would go on under the old name (Windows issue 297).
    private static let arrivingLock = NSLock()
    nonisolated(unsafe) private static var arriving: Set<String> = []

    static func stillArriving(_ url: URL) -> Bool {
        arrivingLock.lock()
        defer { arrivingLock.unlock() }
        return arriving.contains(url.standardizedFileURL.path)
    }

    private static func arrive(_ url: URL, _ on: Bool) {
        arrivingLock.lock()
        if on { arriving.insert(url.standardizedFileURL.path) } else { arriving.remove(url.standardizedFileURL.path) }
        arrivingLock.unlock()
    }

    /// Who answers the questions: the dialogs, or (self-test) a script.
    nonisolated(unsafe) static var prompts: TransferPrompts = DialogPrompts()

    enum Kind: Sendable { case copy, move }

    /// An item that was not copied or moved, and why.
    struct Skipped: Sendable {
        let url: URL
        let reason: String
    }

    /// How a transfer ended.
    struct Summary: Sendable {
        /// The new items (to select them).
        var made: [URL] = []
        /// Items that failed and were skipped: a move left them where they were.
        var skipped: [Skipped] = []
        /// Why it was stopped by an error (nil: it ended, or the user stopped it).
        var failure: String?
        var cancelled = false
    }

    let kind: Kind
    let sources: [URL]
    let dest: URL
    private let lock = NSLock()
    private var _paused = false
    /// Card › Pause: the copy waits at its next step until resumed (issue 322).
    var paused: Bool {
        get { lock.withLock { _paused } }
        set { lock.withLock { _paused = newValue } }
    }

    private var _cancelled = false
    var cancelled: Bool {
        get { lock.withLock { _cancelled } }
        set { lock.withLock { _cancelled = newValue } }
    }
    private var done: UInt64 = 0
    private var total: UInt64 = 0
    private var lastReport = Date.distantPast
    /// The Status Center card, to move up and down or cancel while the transfer waits for its turn.
    @MainActor private weak var card: StatusCenter.Card?

    init(_ kind: Kind, _ sources: [URL], into dest: URL) {
        self.kind = kind
        self.sources = sources
        self.dest = dest
    }

    /// The usual operation for a drop from `sources` into `dest`: a move within one volume, a
    /// copy across volumes, as Finder decides.
    static func defaultKind(_ sources: [URL], into dest: URL) -> Kind {
        func volume(_ u: URL) -> URL? { try? u.resourceValues(forKeys: [.volumeURLKey]).volume }
        let target = volume(dest)
        return sources.allSatisfy { volume($0) == target } ? .move : .copy
    }

    /// Starts it (or queues it); `finished` gets the new items on the main thread (to select them),
    /// `ended` gets how it went, whatever it was.
    @MainActor
    func start(window: NSWindow?, finished: @escaping ([URL]) -> Void, ended: ((Summary) -> Void)? = nil) {
        let count = sources.count
        // the first name and how many more (Windows issue 296: "3 items" said nothing of what they were)
        let first = sources[0].lastPathComponent
        let what = count == 1 ? first : String(localized: "\(first) + \(count - 1) more")
        let title = kind == .copy
            ? String(localized: "Copying \(what) to \(dest.lastPathComponent)")
            : String(localized: "Moving \(what) to \(dest.lastPathComponent)")
        operation = title
        let wait = TransferQueue.mustWait
        let card = StatusCenter.shared.add(title: title, folder: dest, waiting: wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let c = self.card, c.state == .waiting { TransferQueue.cancel(c) } else { self.cancelled = true }
            }
        }
        self.card = card
        card.pause = { [weak self] on in self?.paused = on }
        let begin: () -> Void = {
            card.begin()
            TransferQueue.started()
            // Settings › Advanced › Copying, read once for the whole run
            self.limit = Double(AppSettings.copyLimit) * 1_000_000
            self.verify = AppSettings.verifyCopies
            DispatchQueue.global(qos: .userInitiated).async {
                let (summary, undo) = self.run(card: card)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        TransferQueue.ended()
                        self.conclude(summary, undo: undo, card: card, title: title, what: what)
                        if summary.failure == nil { finished(summary.made) }
                        ended?(summary)
                    }
                }
            }
        }
        if wait {
            // cancelled before it started: nothing happened, so nothing is selected or cleared
            TransferQueue.enqueue(card, begin: begin) { ended?(Summary(cancelled: true)) }
        } else {
            begin()
        }
    }

    /// The end of a run, on the main thread: the card, the undo, the notification, the log.
    @MainActor
    private func conclude(_ summary: Summary, undo: FileOp?, card: StatusCenter.Card, title: String, what: String) {
        let seconds = Date().timeIntervalSince(card.started)
        if let undo { FileUndo.shared.record(undo, title: kind == .copy ? String(localized: "Copy") : String(localized: "Move")) }
        let logKind: Log.Kind = kind == .copy ? .copy : .move
        if let failure = summary.failure {
            card.fail(failure)
            Log.record(.error, title + ": " + failure)
            LongWork.finished(title, seconds: seconds, failed: failure)
            return
        }
        if summary.cancelled {
            card.cancelled()
            Log.record(logKind, String(localized: "Stopped: \(title)"))
        } else {
            let n = summary.skipped.count
            if n == 0 {
                card.succeed()
            } else {
                // what was skipped, and (a move) that it is still where it was
                let names = summary.skipped.prefix(3).map { "“\($0.url.lastPathComponent)”" }.joined(separator: ", ") + (n > 3 ? "…" : "")
                card.succeed(warning: (
                    n == 1 ? String(localized: "Done · 1 item skipped") : String(localized: "Done · \(n) items skipped"),
                    kind == .move ? String(localized: "Still where they were: \(names)") : String(localized: "Not copied: \(names)")))
            }
            Log.record(logKind, kind == .copy ? String(localized: "Copied \(what) to \(dest.lastPathComponent)") : String(localized: "Moved \(what) to \(dest.lastPathComponent)"))
        }
        LongWork.finished(title, seconds: seconds)
    }

    // MARK: running

    private struct Step {
        let source: URL
        var target: URL
    }

    /// Halts the run from deep inside: the user stopped it, or an error was answered with Stop.
    private enum Halt: Error {
        case cancel
        case failure(String)
    }

    /// Why one item failed.
    private struct ItemFailure: Error {
        let url: URL
        let message: String
    }

    private var operation = ""
    private var sameVolume = false
    private var made: [URL] = []
    private var skipped: [Skipped] = []
    /// What undoes it, in the order things were done (undone last first).
    private var undo: [FileOp] = []
    // "Apply to all", once ticked
    private var fileAnswer: ConflictAnswer?
    private var folderAnswer: ConflictAnswer?
    private var failureAnswer: FailureAnswer?

    private func run(card: StatusCenter.Card) -> (Summary, FileOp?) {
        currentCard = card
        var summary = Summary()
        do {
            var steps: [Step] = []
            for src in sources {
                let s = src.standardizedFileURL, d = dest.standardizedFileURL
                if d.path == s.path || d.path.hasPrefix(s.path + "/") {
                    throw FileOps.Failure(message: String(localized: "“\(src.lastPathComponent)” can’t be put inside itself."))
                }
                // moving an item into the folder it is already in does nothing
                if kind == .move && s.deletingLastPathComponent() == d { continue }
                var target = d.appendingPathComponent(s.lastPathComponent)
                // a copy into its own folder is "name - Copy", as on Windows
                if kind == .copy && s.deletingLastPathComponent() == d {
                    let ext = s.pathExtension
                    target = FileOps.unique(s.deletingPathExtension().lastPathComponent + " - " + String(localized: "Copy"), ext: ext, in: d)
                }
                steps.append(Step(source: s, target: target))
            }
            // how much there is to do, for the progress
            sameVolume = kind == .move && Self.defaultKind(steps.map(\.source), into: dest) == .move
            total = sameVolume ? UInt64(steps.count) : steps.reduce(0) { $0 + Self.size(of: $1.source) }
            report(card)
            for step in steps { try transfer(step.source, to: step.target, top: true, covered: false) }
        } catch Halt.cancel {
            cancelled = true
        } catch Halt.failure(let message) {
            summary.failure = message
        } catch {
            summary.failure = error.localizedDescription
        }
        summary.made = made
        summary.skipped = skipped
        summary.cancelled = cancelled
        // undone last-first: the copies go, then what they replaced comes back
        return (summary, undo.isEmpty ? nil : .group(undo.reversed()))
    }

    private static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    private static func isFolder(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Brings `src` to `target`, the name it has in the destination. A name that is taken is settled
    /// first. `top`: one of the items the user chose (not something inside a folder); `covered`:
    /// the folder it goes into was made by this transfer, so undoing that folder undoes this too.
    private func transfer(_ src: URL, to target: URL, top: Bool, covered: Bool) throws {
        waitWhilePaused()
        if cancelled { throw Halt.cancel }
        let fm = FileManager.default
        var target = target
        var replacing = false
        if Self.exists(target) {
            switch try settle(src, target) {
            case .skip:
                // a move leaves it where it is, and says so
                if kind == .move {
                    let name = src.lastPathComponent
                    skipped.append(Skipped(url: src, reason: String(localized: "“\(name)” was not moved: the name is already taken")))
                }
                skipWork(src, top: top)
                return
            case .keepBoth:
                // (a folder's name has no extension, even with a dot in it)
                let folder = Self.isFolder(src)
                target = FileOps.unique(folder ? target.lastPathComponent : target.deletingPathExtension().lastPathComponent,
                                        ext: folder ? "" : target.pathExtension, in: target.deletingLastPathComponent())
            case .merge:
                Self.arrive(target, top)
                defer { Self.arrive(target, false) }
                _ = try walk(src, into: target, created: false, covered: false)
                if top { made.append(target) }
                return
            default:
                replacing = true
            }
        }
        if top { Self.arrive(target, true) }
        defer { if top { Self.arrive(target, false) } }

        // What is replaced goes to the Trash first, so the undo can bring it back; if the new one
        // then fails, it is put back where it was.
        var trashed: URL?
        if replacing {
            let old = target
            guard try attempt(old, {
                var out: NSURL?
                TrashBin.willTrash(old)
                try fm.trashItem(at: old, resultingItemURL: &out)
                trashed = out as URL?
            }) else {
                skipWork(src, top: top)
                return
            }
        }
        let mark = undo.count
        let arrived: Bool
        do {
            arrived = try bring(src, to: target, top: top, covered: covered)
        } catch {
            if let trashed { restoreReplaced(trashed, to: target, at: mark) }
            throw error
        }
        if !arrived {
            if let trashed { restoreReplaced(trashed, to: target, at: mark) }
            skipWork(src, top: top)
            return
        }
        if let trashed { undo.insert(.moves([(from: trashed, to: target)]), at: mark) }
        if top {
            made.append(target)
            if sameVolume {
                done += 1
                if let card = currentCard { report(card) }
            }
        }
    }

    /// The new item did not arrive: what it replaced goes back from the Trash. When that is not possible (its place is
    /// taken, or the move failed) it says so, and the undo brings it back (taking away what is in the way first).
    private func restoreReplaced(_ trashed: URL, to target: URL, at mark: Int) {
        if !Self.exists(target) {
            do {
                try FileManager.default.moveItem(at: trashed, to: target)
                return
            } catch {
                Log.record(.error, String(localized: "“\(target.lastPathComponent)” could not be put back from the Trash: \(error.localizedDescription)"))
            }
        } else {
            Log.record(.error, String(localized: "“\(target.lastPathComponent)” could not be put back from the Trash: something is in its place"))
        }
        undo.insert(contentsOf: [.moves([(from: trashed, to: target)]), .trash([target])], at: mark)
    }

    /// What a taken name turns into once the user (or an earlier "Apply to all") has answered.
    private func settle(_ src: URL, _ target: URL) throws -> ConflictAnswer {
        let both = Self.isFolder(src) && Self.isFolder(target)
        var answer = both ? folderAnswer : fileAnswer
        if answer == nil {
            let info = ConflictInfo(incoming: .read(src), existing: .read(target), into: target.deletingLastPathComponent(), move: kind == .move)
            let decision = Self.prompts.conflict(info)
            answer = decision.answer
            if decision.all { if both { folderAnswer = decision.answer } else { fileAnswer = decision.answer } }
        }
        switch answer ?? .stop {
        case .stop: throw Halt.cancel
        case .replaceOlder:
            // two folders are merged, and their files decide one by one; otherwise the newer one stays
            if both { return .merge }
            let a = ItemInfo.read(src).modified, b = ItemInfo.read(target).modified
            guard let a, let b else { return .replace }
            return a.timeIntervalSince(b) > 2 ? .replace : .skip
        case .merge: return both ? .merge : .replace
        case let other: return other
        }
    }

    /// Does the work of `src` arriving at `target` (which is free): false when it was skipped.
    private func bring(_ src: URL, to target: URL, top: Bool, covered: Bool) throws -> Bool {
        let fm = FileManager.default
        if sameVolume {
            guard try attempt(src, { try fm.moveItem(at: src, to: target) }) else { return false }
            undo.append(.moves([(from: target, to: src)]))
            return true
        }
        if Self.isFolder(src) { return try copyFolder(src, to: target, covered: covered) }
        let before = done
        let copied: Bool
        do {
            copied = try attempt(src, {
                // (a retry starts from nothing: what an earlier try left is gone)
                self.removeCopy(target)
                do {
                    try self.copyOne(src, to: target, tree: false)
                    Self.afterCopy?(self, target)
                    // (whatever "Check copies" says: the source goes only when its copy is there, its size the same)
                    if self.kind == .move, !Self.same(src, target, full: false) {
                        throw ItemFailure(url: src, message: String(localized: "The copy of “\(src.lastPathComponent)” does not match the original."))
                    }
                } catch {
                    self.done = before
                    throw error
                }
            })
        } catch {
            // stopped: the source is whole and no half-made copy stays
            removeCopy(target)
            throw error
        }
        guard copied else {
            removeCopy(target)
            return false
        }
        return try finish(src, target, before: before, covered: covered)
    }

    /// A copy that is whole: a copy stays (and is undone by trashing it), a move now deletes its source.
    /// False when that failed and the item was skipped.
    private func finish(_ src: URL, _ target: URL, before: UInt64, covered: Bool) throws -> Bool {
        guard kind == .move else {
            if !covered { undo.append(.trash([target])) }
            return true
        }
        let removed: Bool
        do {
            removed = try attempt(src) { try FileManager.default.removeItem(at: src) }
        } catch {
            // stopped before the source went (a file goes whole or not at all): it stays, and so does nothing of it at the destination
            removeCopy(target)
            throw error
        }
        if !removed {
            removeCopy(target)
            done = before
            return false
        }
        undo.append(.moves([(from: target, to: src)]))
        return true
    }

    /// Takes away a copy this transfer made (or an earlier try left) at `url`. A copy of a locked or read-only item is
    /// unlocked first. If it still can't go, that is logged and the undo trashes it, so it is never left unaccounted for.
    private func removeCopy(_ url: URL) {
        guard Self.exists(url) else { return }
        let fm = FileManager.default
        if (try? fm.removeItem(at: url)) != nil { return }
        Self.unlock(url)
        do {
            try fm.removeItem(at: url)
        } catch {
            Log.record(.error, String(localized: "“\(url.lastPathComponent)” could not be removed: \(error.localizedDescription)"))
            undo.append(.trash([url]))
        }
    }

    /// Everything inside `url`, as paths relative to it (links are listed, not followed).
    private static func relativePaths(_ url: URL) -> [String] {
        (FileManager.default.enumerator(atPath: url.path)?.allObjects as? [String]) ?? []
    }

    /// Makes `url` and everything in it deletable: folders writable, immutable flags off (a copy's own, never the source's).
    private static func unlock(_ url: URL) {
        func open(_ path: String) {
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return }
            if (st.st_mode & S_IFMT) == S_IFDIR { chmod(path, st.st_mode | 0o700) }
            if st.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 { lchflags(path, st.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)) }
        }
        open(url.path)
        for rel in relativePaths(url) { open(url.appendingPathComponent(rel).path) }
    }

    /// Development aid (self-test): called after a whole folder is copied and checked, before its source is removed.
    nonisolated(unsafe) static var afterVerify: ((Transfer, URL) -> Void)?

    /// Development aid (self-test): called after a file or folder is copied, before it is checked and its source removed.
    nonisolated(unsafe) static var afterCopy: ((Transfer, URL) -> Void)?

    /// A folder to another disk: copied whole in one go (a clone on APFS) when that works. When anything in it
    /// fails, what was written is removed and the folder goes in item by item, where each failure is asked.
    private func copyFolder(_ src: URL, to target: URL, covered: Bool) throws -> Bool {
        let before = done
        var whole = false
        do {
            try copyOne(src, to: target, tree: true)
            Self.afterCopy?(self, target)
            whole = kind == .copy || Self.same(src, target, full: false)
            if whole { Self.afterVerify?(self, target) }
        } catch is ItemFailure {
            whole = false
        }
        if whole {
            if kind == .copy {
                if !covered { undo.append(.trash([target])) }
                return true
            }
            try removeSource(src, target: target)
            return true
        }
        removeCopy(target)
        done = before
        return try walk(src, into: target, created: true, covered: covered)
    }

    /// The source of a moved folder, once its whole copy is checked: its files go one by one, each failure asked
    /// (Skip keeps that file in the source). The copy at the destination is never removed from here on, so whatever
    /// the source has lost is there; only when nothing of the source has gone yet is the copy taken away on a stop.
    private func removeSource(_ src: URL, target: URL) throws {
        let fm = FileManager.default
        var files: [String] = [], folders: [String] = []
        for rel in Self.relativePaths(src) {
            if Self.isFolder(src.appendingPathComponent(rel)) { folders.append(rel) } else { files.append(rel) }
        }
        var gone: [String] = []
        var kept = 0
        func movedBack() -> [(from: URL, to: URL)] {
            gone.map { (from: target.appendingPathComponent($0), to: src.appendingPathComponent($0)) }
        }
        do {
            for rel in files {
                let file = src.appendingPathComponent(rel)
                // only a file whose own verified copy is at the destination goes: one that appeared in the source
                // since the copy (or whose copy is not there) stays
                guard Self.same(file, target.appendingPathComponent(rel), full: false) else {
                    skipped.append(Skipped(url: file, reason: String(localized: "“\(file.lastPathComponent)” was not moved: it has no checked copy at the destination")))
                    kept += 1
                    continue
                }
                if try attempt(file, { try fm.removeItem(at: file) }) { gone.append(rel) } else { kept += 1 }
            }
        } catch {
            if gone.isEmpty {
                removeCopy(target)
            } else {
                undo.append(.trash([target]))
                undo.append(.moves(movedBack()))
            }
            throw error
        }
        for rel in folders.sorted(by: { $0.count > $1.count }) { rmdir(src.appendingPathComponent(rel).path) }
        rmdir(src.path)
        // the folder itself would not go (something new in it, a locked empty subfolder): it stays, so this is a partial move too
        if kept == 0, Self.exists(src) {
            skipped.append(Skipped(url: src, reason: String(localized: "“\(src.lastPathComponent)” could not be removed after its contents were moved")))
            kept += 1
        }
        if kept == 0 {
            undo.append(.moves([(from: target, to: src)]))
        } else {
            // what stayed is in both places: undone, the files go back and the destination folder, now holding only copies, goes to the Trash
            undo.append(.trash([target]))
            if !gone.isEmpty { undo.append(.moves(movedBack())) }
        }
    }

    /// A folder item by item: made in the destination when it is new, then everything in it brought over
    /// (clashes inside are settled like any other). A moved folder's source goes once it is empty.
    private func walk(_ src: URL, into target: URL, created: Bool, covered: Bool) throws -> Bool {
        let fm = FileManager.default
        if created {
            guard try attempt(src, { try fm.createDirectory(at: target, withIntermediateDirectories: false) }) else { return false }
            if !covered { undo.append(.trash([target])) }
        }
        var names: [String] = []
        guard try attempt(src, { names = try fm.contentsOfDirectory(atPath: src.path) }) else {
            if created { rmdir(target.path) }
            return false
        }
        for name in names.sorted() {
            try transfer(src.appendingPathComponent(name), to: target.appendingPathComponent(name), top: false, covered: created || covered)
        }
        if created {
            // the folder's own dates, permissions and attributes, once it is full (a read-only one could not take the files)
            copyfile(src.path, target.path, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR | COPYFILE_ACL | COPYFILE_NOFOLLOW))
        }
        // not empty: something in it was skipped, and stays
        if kind == .move { rmdir(src.path) }
        return true
    }

    /// Runs one step of an item. When it fails, asks: Retry runs it again, Skip gives up on the item (false),
    /// Stop ends the whole transfer.
    private func attempt(_ item: URL, _ step: () throws -> Void) throws -> Bool {
        while true {
            waitWhilePaused()
            if cancelled { throw Halt.cancel }
            do {
                try step()
                return true
            } catch let halt as Halt {
                throw halt
            } catch {
                let failure = error as? ItemFailure ?? ItemFailure(url: item, message: error.localizedDescription)
                var decision = failureAnswer.map { FailureDecision(answer: $0, all: true) }
                if decision == nil {
                    decision = Self.prompts.failure(FailureInfo(item: failure.url, message: failure.message, operation: operation, move: kind == .move))
                    if decision?.all == true, decision?.answer != .retry { failureAnswer = decision?.answer }
                }
                switch decision?.answer ?? .stop {
                case .retry: continue
                case .skip:
                    skipped.append(Skipped(url: failure.url, reason: failure.message))
                    Log.record(.error, String(localized: "Skipped: \(failure.message)"))
                    return false
                case .stop: throw Halt.failure(failure.message)
                }
            }
        }
    }

    /// What a skipped item takes off the progress.
    private func skipWork(_ src: URL, top: Bool) {
        if sameVolume {
            if top, total > 0 { total -= 1 }
        } else {
            total -= min(total, Self.size(of: src))
        }
        if let card = currentCard { report(card) }
    }

    // MARK: copying with progress

    private static func size(of url: URL) -> UInt64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: nil) else {
            return UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var total = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        for case let u as URL in walker {
            total += UInt64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    /// Bytes of the file being copied, as copyfile last reported them.
    fileprivate var fileDone: UInt64 = 0
    fileprivate weak var currentCard: StatusCenter.Card?

    /// Advanced › Copy speed limit (bytes a second, 0 none) and Check copies.
    private var limit: Double = 0
    private var verify = "off"
    private var began = Date()
    private var copied: UInt64 = 0

    /// While paused, the copy waits here (the speed limit's clock waits with it).
    private func waitWhilePaused() {
        guard paused else { return }
        let from = Date()
        while paused && !cancelled { usleep(100_000) }
        began = began.addingTimeInterval(Date().timeIntervalSince(from))
    }

    fileprivate func progressed(_ bytes: UInt64) -> Bool {
        waitWhilePaused()
        if bytes >= fileDone {
            done += bytes - fileDone
            copied += bytes - fileDone
        }
        fileDone = bytes
        if limit > 0 {
            // ahead of the limit: wait until the clock catches up with the bytes
            let due = Double(copied) / limit, now = Date().timeIntervalSince(began)
            if due > now { usleep(useconds_t(min(due - now, 1) * 1_000_000)) }
        }
        if let card = currentCard { report(card) }
        return !cancelled
    }

    fileprivate func nextFile() { fileDone = 0 }

    /// The first item copyfile could not copy (its path and why), set from the status callback (issue 712).
    fileprivate var failure: (path: String, code: Int32)?

    fileprivate func failed(_ path: String, _ code: Int32) {
        if failure == nil { failure = (path, code) }
    }

    /// One copyfile: a file or link, or (`tree`) a folder with everything in it. Throws `ItemFailure` for what could
    /// not be copied, and `Halt.cancel` (after removing what it wrote) when the user stopped it.
    private func copyOne(_ src: URL, to dst: URL, tree: Bool) throws {
        nextFile()
        failure = nil
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(transferCallback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), ctx)
        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_NOFOLLOW_SRC)
        if tree { flags |= copyfile_flags_t(COPYFILE_RECURSIVE) }
        // a limit means bytes are really written: no clone
        let rc = copyfile(src.path, dst.path, state, limit > 0 ? flags & ~copyfile_flags_t(COPYFILE_CLONE) : flags)
        let code = errno
        if cancelled {
            removeCopy(dst)
            throw Halt.cancel
        }
        // An item copyfile could not copy ends this copy (the callback says COPYFILE_QUIT): a move must never go on to remove a
        // source that has no whole copy (issue 712: a file it could not read was skipped, the move was "Done" and the file was gone).
        if let f = failure {
            let item = URL(fileURLWithPath: f.path)
            throw ItemFailure(url: item, message: String(localized: "“\(item.lastPathComponent)” could not be copied: \(String(cString: strerror(f.code)))"))
        }
        if rc != 0 {
            throw ItemFailure(url: src, message: String(localized: "“\(src.lastPathComponent)” could not be copied: \(String(cString: strerror(code)))"))
        }
        if verify != "off", !Self.same(src, dst, full: verify == "full") {
            throw ItemFailure(url: src, message: String(localized: "The copy of “\(src.lastPathComponent)” does not match the original."))
        }
    }

    /// Check copies: every file's size (and date: fast) or content (full) against the original.
    private static func same(_ a: URL, _ b: URL, full: Bool) -> Bool {
        let fm = FileManager.default
        // a link is compared as a link, by where it points: reading through it fails for a link to nothing
        func sameLink(_ x: URL, _ y: URL) -> Bool? {
            guard let tx = try? fm.destinationOfSymbolicLink(atPath: x.path) else { return nil }
            return (try? fm.destinationOfSymbolicLink(atPath: y.path)) == tx
        }
        if let link = sameLink(a, b) { return link }
        var pairs: [(URL, URL)] = [(a, b)]
        if (try? a.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            // the walk's own relative paths: the URLs it gives start /private/var where `a` may say /var, and a link to
            // nothing can't be standardized back, so its counterpart in `b` was looked for in the wrong place
            guard let walker = fm.enumerator(atPath: a.path) else { return false }
            pairs = []
            for case let rel as String in walker {
                let x = a.appendingPathComponent(rel)
                if (try? x.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                pairs.append((x, b.appendingPathComponent(rel)))
            }
        }
        for (x, y) in pairs {
            if let link = sameLink(x, y) {
                guard link else { return false }
                continue
            }
            // (read fresh: a URL remembers the size it was first asked for, and a copy checked against that proves nothing)
            let vx = ItemInfo.read(x), vy = ItemInfo.read(y)
            guard vx.size != nil, vx.size == vy.size else { return false }
            if full {
                guard let hx = try? FileHandle(forReadingFrom: x), let hy = try? FileHandle(forReadingFrom: y) else { return false }
                defer { try? hx.close(); try? hy.close() }
                while true {
                    let dx = (try? hx.read(upToCount: 1 << 20)) ?? Data(), dy = (try? hy.read(upToCount: 1 << 20)) ?? Data()
                    if dx != dy { return false }
                    if dx.isEmpty { break }
                }
            } else if let mx = vx.modified, let my = vy.modified, abs(mx.timeIntervalSince(my)) > 2 {
                return false
            }
        }
        return true
    }

    /// At most ten updates a second reach the card.
    private func report(_ card: StatusCenter.Card) {
        let now = Date()
        guard now.timeIntervalSince(lastReport) >= 0.1 || done >= total else { return }
        lastReport = now
        let (d, t) = (done, total)
        DispatchQueue.main.async { MainActor.assumeIsolated { card.update(done: d, total: t) } }
    }
}

/// copyfile's status callback: progress inside a file, and the start of the next one.
private let transferCallback: @convention(c) (Int32, Int32, copyfile_state_t?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Int32 = {
    what, stage, state, src, _, ctx in
    guard let ctx else { return COPYFILE_CONTINUE }
    let transfer = Unmanaged<Transfer>.fromOpaque(ctx).takeUnretainedValue()
    // an item that could not be copied stops the copy: COPYFILE_CONTINUE here meant "skip it" to copytree, which then returned success.
    // (Not for extended attributes: a disk that keeps none, such as exFAT, must still take the file itself.)
    if stage == COPYFILE_ERR && what != COPYFILE_COPY_XATTR {
        transfer.failed(src.map { String(cString: $0) } ?? "", errno)
        return COPYFILE_QUIT
    }
    if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_START { transfer.nextFile() }
    if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS, let state {
        var copied: off_t = 0
        copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
        return transfer.progressed(UInt64(max(copied, 0))) ? COPYFILE_CONTINUE : COPYFILE_QUIT
    }
    return COPYFILE_CONTINUE
}
