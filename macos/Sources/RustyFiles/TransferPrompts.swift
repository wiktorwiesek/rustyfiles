import AppKit

// MARK: - what a transfer asks

/// How a name that is already taken is settled (ForkLift's "Conflict Handling").
enum ConflictAnswer: Sendable {
    /// The existing item goes to the Trash and the new one takes its place.
    case replace
    /// Replaces only when the existing item is older; a newer (or equally old) one is kept and the incoming one skipped.
    case replaceOlder
    case keepBoth
    /// Folders only: the two are combined, and what clashes inside is asked again.
    case merge
    case skip
    /// Ends the whole operation; what already arrived stays.
    case stop
}

struct ConflictDecision: Sendable {
    var answer: ConflictAnswer
    /// "Apply to all": the same answer for every other clash of this kind (files, folders) in the operation.
    var all = false
}

/// What the conflict dialog shows about one of the two items.
struct ItemInfo: Sendable {
    let url: URL
    let isFolder: Bool
    /// Bytes of a file (nil for a folder).
    let size: UInt64?
    /// Entries directly inside a folder.
    let entries: Int?
    let modified: Date?

    static func read(_ url: URL) -> ItemInfo {
        var st = stat()
        let ok = lstat(url.path, &st) == 0
        let folder = ok && (st.st_mode & S_IFMT) == S_IFDIR
        let date = ok ? Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9) : nil
        return ItemInfo(
            url: url, isFolder: folder, size: ok && !folder ? UInt64(max(st.st_size, 0)) : nil,
            entries: folder ? (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.count : nil, modified: date)
    }
}

struct ConflictInfo: Sendable {
    let incoming: ItemInfo
    let existing: ItemInfo
    /// The folder the clash is in, and what the operation is.
    let into: URL
    let move: Bool

    /// Two folders can be merged; a file and a folder can only replace each other.
    var bothFolders: Bool { incoming.isFolder && existing.isFolder }
}

enum FailureAnswer: Sendable { case skip, retry, stop }

struct FailureDecision: Sendable {
    var answer: FailureAnswer
    /// "Apply to all": skip (or stop at) every further error the same way. Retry is asked each time.
    var all = false
}

struct FailureInfo: Sendable {
    let item: URL
    let message: String
    /// "Copying a to b", for the line under the message.
    let operation: String
    let move: Bool
}

/// Who answers a transfer's questions. The dialogs below, asked on the main thread while the
/// copy thread waits; the self-test puts a scripted one here so it never opens a dialog.
protocol TransferPrompts: Sendable {
    func conflict(_ info: ConflictInfo) -> ConflictDecision
    func failure(_ info: FailureInfo) -> FailureDecision
}

struct DialogPrompts: TransferPrompts {
    func conflict(_ info: ConflictInfo) -> ConflictDecision {
        DispatchQueue.main.sync { MainActor.assumeIsolated { ConflictDialog.ask(info) } }
    }

    func failure(_ info: FailureInfo) -> FailureDecision {
        DispatchQueue.main.sync { MainActor.assumeIsolated { FailureDialog.ask(info) } }
    }
}

// MARK: - the dialogs

/// "“x” already exists in “folder”": the two items side by side (size and date, which is newer),
/// and Replace, Replace Older, Keep Both, Skip, Stop for files; Merge instead of Replace Older
/// for two folders. "Apply to all" is the alert's own tick box.
@MainActor
enum ConflictDialog {
    static func ask(_ info: ConflictInfo) -> ConflictDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let name = info.incoming.url.lastPathComponent
        alert.messageText = info.bothFolders
            ? String(localized: "A folder named “\(name)” already exists in “\(info.into.lastPathComponent)”")
            : String(localized: "“\(name)” already exists in “\(info.into.lastPathComponent)”")
        alert.informativeText = info.bothFolders
            ? String(localized: "Merge puts what is inside both in one folder; what clashes is asked again. What replaced goes to the Trash.")
            : String(localized: "What is there now goes to the Trash if you replace it. ⌘Z brings it back.")
        alert.accessoryView = comparison(info)

        var answers: [ConflictAnswer] = []
        func button(_ title: String, _ answer: ConflictAnswer, tip: String? = nil) {
            let b = alert.addButton(withTitle: title)
            b.toolTip = tip
            answers.append(answer)
        }
        if info.bothFolders {
            button(String(localized: "Merge"), .merge, tip: String(localized: "Combine the two folders"))
            button(String(localized: "Replace"), .replace, tip: String(localized: "The folder that is there goes to the Trash"))
        } else {
            button(String(localized: "Replace"), .replace, tip: String(localized: "What is there goes to the Trash"))
            button(String(localized: "Replace Older"), .replaceOlder, tip: String(localized: "Replace it only if it is older than the new one"))
        }
        button(String(localized: "Keep both"), .keepBoth)
        button(String(localized: "Skip"), .skip)
        button(String(localized: "Stop"), .stop)
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Apply to all")
        let r = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let answer = answers.indices.contains(r) ? answers[r] : .stop
        return ConflictDecision(answer: answer, all: alert.suppressionButton?.state == .on)
    }

    /// The existing item and the incoming one, each with its icon, size and date.
    private static func comparison(_ info: ConflictInfo) -> NSView {
        func newer(_ a: Date?, _ b: Date?) -> Bool? {
            guard let a, let b, abs(a.timeIntervalSince(b)) > 2 else { return nil }
            return a > b
        }
        func column(_ title: String, _ item: ItemInfo, newer: Bool?) -> NSView {
            let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: item.url.path))
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: 40).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 40).isActive = true
            func label(_ s: String, bold: Bool = false, color: NSColor = .secondaryLabelColor) -> NSTextField {
                let t = NSTextField(labelWithString: s)
                t.font = NSFont.systemFont(ofSize: 12, weight: bold ? .semibold : .regular)
                t.textColor = color
                t.lineBreakMode = .byTruncatingMiddle
                return t
            }
            var lines = [label(title, bold: true, color: .labelColor)]
            if let size = item.size {
                lines.append(label(formatSize(bytes: size)))
            } else if let n = item.entries {
                lines.append(label(String(localized: "Folder · \(n) items")))
            }
            if let date = item.modified {
                lines.append(label(date.formatted(date: .abbreviated, time: .shortened)))
            }
            if let newer {
                lines.append(label(newer ? String(localized: "Newer") : String(localized: "Older"), bold: true, color: newer ? .systemGreen : .systemOrange))
            }
            let text = NSStackView(views: lines)
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 1
            let row = NSStackView(views: [icon, text])
            row.orientation = .horizontal
            row.alignment = .top
            row.spacing = 10
            return row
        }
        let there = column(String(localized: "Already there"), info.existing, newer: newer(info.existing.modified, info.incoming.modified))
        let coming = column(String(localized: "Incoming"), info.incoming, newer: newer(info.incoming.modified, info.existing.modified))
        let both = NSStackView(views: [there, coming])
        both.orientation = .horizontal
        both.alignment = .top
        both.distribution = .fillEqually
        both.spacing = 16
        both.frame = NSRect(x: 0, y: 0, width: 400, height: 84)
        return both
    }
}

/// "“x” could not be copied: Permission denied": Skip this item, Retry or Stop.
@MainActor
enum FailureDialog {
    static func ask(_ info: FailureInfo) -> FailureDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = info.message
        alert.informativeText = info.operation
            + (info.move ? " " + String(localized: "A skipped item stays where it is.") : "")
        alert.addButton(withTitle: String(localized: "Skip"))
        alert.addButton(withTitle: String(localized: "Retry"))
        let stop = alert.addButton(withTitle: String(localized: "Stop"))
        stop.keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Apply to all")
        let all = { alert.suppressionButton?.state == .on }
        switch alert.runModal() {
        case .alertFirstButtonReturn: return FailureDecision(answer: .skip, all: all())
        case .alertSecondButtonReturn: return FailureDecision(answer: .retry)
        default: return FailureDecision(answer: .stop, all: all())
        }
    }
}

// MARK: - development aids

/// Development aids (RF_DEMO_CONFLICT, RF_DEMO_ERROR, RF_DEMO_QUEUE, RF_DEMO_LOG): real transfers on scratch
/// files in RF_DEMO_DIR (default /tmp/rf-dev-transfers/demo), so the dialogs, the queue and the Log window
/// can be looked at. Nothing else of the user's is touched.
@MainActor
enum TransferDemo {
    private static var base: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["RF_DEMO_DIR"] ?? "/tmp/rf-dev-transfers/demo")
    }

    private static func fresh(_ name: String) -> URL {
        let dir = base.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func file(_ url: URL, bytes: Int, date: Date, mode: Int = 0o644) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0x61, count: bytes))
        try? FileManager.default.setAttributes([.modificationDate: date, .posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// RF_DEMO_CONFLICT=file|folder: copies an item whose name is taken, so the question appears.
    static func conflict(_ which: String) {
        let root = fresh("conflict"), src = root.appendingPathComponent("From"), dst = root.appendingPathComponent("To")
        let day: TimeInterval = 86400
        let item = which == "folder" ? "Holiday photos" : "Quarterly report.txt"
        if which == "folder" {
            for n in ["IMG_0412.jpg", "IMG_0413.jpg", "IMG_0414.jpg"] { file(src.appendingPathComponent(item + "/" + n), bytes: 4000, date: Date()) }
            for n in ["IMG_0412.jpg", "notes.txt"] { file(dst.appendingPathComponent(item + "/" + n), bytes: 2500, date: Date().addingTimeInterval(-40 * day)) }
            // (a folder's own date is the last change inside it: set after the files)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * day)], ofItemAtPath: dst.appendingPathComponent(item).path)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * day)], ofItemAtPath: src.appendingPathComponent(item).path)
        } else {
            file(src.appendingPathComponent(item), bytes: 48_000, date: Date().addingTimeInterval(-2 * day))
            file(dst.appendingPathComponent(item), bytes: 31_000, date: Date().addingTimeInterval(-30 * day))
        }
        Transfer(.copy, [src.appendingPathComponent(item)], into: dst).start(window: nil) { _ in }
    }

    /// RF_DEMO_ERROR=1: a folder with a file nobody may read, so the error question appears.
    static func failure() {
        let root = fresh("failure"), src = root.appendingPathComponent("From/Archive"), dst = root.appendingPathComponent("To")
        try? FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        file(src.appendingPathComponent("notes.txt"), bytes: 1200, date: Date())
        file(src.appendingPathComponent("accounts.xlsx"), bytes: 9000, date: Date(), mode: 0)
        Transfer(.copy, [src], into: dst).start(window: nil) { _ in }
    }

    /// RF_DEMO_QUEUE=1: four copies queued behind a paused one; the last moves up a place.
    static func queue() {
        TransferQueue.forced = true
        let root = fresh("queue"), dst = root.appendingPathComponent("To")
        try? FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        let names = ["Wedding video.mov", "Backup 2026.zip", "Design assets", "Tax returns.pdf"]
        var transfers: [Transfer] = []
        for n in names {
            file(root.appendingPathComponent("From/" + n), bytes: 40_000_000, date: Date())
            let t = Transfer(.copy, [root.appendingPathComponent("From/" + n)], into: dst)
            if transfers.isEmpty { t.paused = true }
            t.start(window: nil) { _ in }
            transfers.append(t)
        }
        // a move that ended with two items skipped (the sentences are the ones Transfer writes)
        let n = 2, skipped = "“accounts.xlsx”, “passwords.kdbx”"
        let ended = StatusCenter.shared.add(title: String(localized: "Moving \("Holiday photos") to \("Backup disk")"), folder: dst, cancel: nil)
        ended.update(done: 0, total: 52_000_000)
        ended.succeed(warning: (String(localized: "Done · \(n) items skipped"), String(localized: "Still where they were: \(skipped)")))
        if let last = StatusCenter.shared.cards.first(where: { $0.title.contains(names[3]) }) {
            StatusCenter.shared.moveWaiting(last, by: -1)
        }
    }

    /// RF_DEMO_LOG=1 (needs RF_LOG, so the owner's log is never written): a log with a bit of everything.
    static func log() {
        guard ProcessInfo.processInfo.environment["RF_LOG"] != nil else { return }
        let now = Date()
        // the same sentences the app writes itself, so they are in the interface language
        func notCopied(_ name: String, _ reason: String) -> String { String(localized: "“\(name)” could not be copied: \(reason)") }
        let report = "Quarterly report.txt", photos = "Holiday photos + 2 more", archive = "Archive", n = 14
        let lines: [(TimeInterval, Log.Kind, String)] = [
            (14, .error, String(localized: "Skipped: \(notCopied("accounts.xlsx", "Permission denied"))")),
            (95, .copy, String(localized: "Copied \(report) to \(archive)")),
            (180, .move, String(localized: "Moved \(photos) to \(archive)")),
            (900, .rename, String(localized: "Renamed “\("IMG_0412.jpg")” to “\("Lisbon harbour.jpg")”")),
            (2400, .trash, String(localized: "Moved “\("old drafts")” to the Trash")),
            (7300, .delete, String(localized: "Deleted \(n) items for good")),
            (26000, .error, String(localized: "Copying \("Backup 2026.zip") to \("Backup disk")") + ": " + notCopied("Backup 2026.zip", "No space left on device")),
        ]
        let f = ISO8601DateFormatter()
        let text = lines.reversed().map { "\(f.string(from: now.addingTimeInterval(-$0.0)))  [\($0.1.rawValue)] \($0.2)\n" }.joined()
        try? FileManager.default.createDirectory(at: Log.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: Log.url)
        LogWindow.show()
    }
}
