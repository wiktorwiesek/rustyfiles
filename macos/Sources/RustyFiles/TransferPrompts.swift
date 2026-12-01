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
        // two text files: their differences side by side; two images: both pictures
        alert.accessoryView = accessory(info, preview: ConflictPreview.make(existing: info.existing, incoming: info.incoming))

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

    /// The comparison of the two items, and under it what `preview` has to show.
    static func accessory(_ info: ConflictInfo, preview: ConflictPreview?) -> NSView {
        switch preview {
        case nil:
            return comparison(info)
        case .images(let a, let b):
            return comparison(info, images: (a, b))
        case .textTooBig:
            let top = comparison(info, width: 560)
            return stacked(top, note(String(localized: "These files are too big to compare line by line.")), nil)
        case .text(let rows):
            let top = comparison(info, width: 640)
            let (changed, removed, added) = TextDiff.summary(rows)
            guard changed + removed + added > 0 else {
                return stacked(top, note(String(localized: "The two files hold the same text.")), nil)
            }
            var parts: [String] = []
            if changed > 0 { let n = changed; parts.append(String(localized: "\(n) lines changed")) }
            if removed > 0 { let n = removed; parts.append(String(localized: "\(n) only in the file there now")) }
            if added > 0 { let n = added; parts.append(String(localized: "\(n) only in the incoming file")) }
            let summary = String(localized: "Differences") + ": " + parts.joined(separator: ", ")
            let diff = DiffView(rows: rows, frame: NSRect(x: 0, y: 0, width: 640, height: 230))
            return stacked(top, note(summary), diff)
        }
    }

    private static func note(_ text: String) -> NSTextField {
        let t = NSTextField(labelWithString: text)
        t.font = .systemFont(ofSize: 11, weight: .medium)
        t.textColor = .secondaryLabelColor
        t.lineBreakMode = .byTruncatingTail
        return t
    }

    private static func stacked(_ top: NSView, _ label: NSView, _ diff: NSView?) -> NSView {
        let views = [top, label] + (diff.map { [$0] } ?? [])
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        let width = top.frame.width
        for v in views where v !== label { v.translatesAutoresizingMaskIntoConstraints = false; v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        top.heightAnchor.constraint(equalToConstant: top.frame.height).isActive = true
        if let diff { diff.heightAnchor.constraint(equalToConstant: diff.frame.height).isActive = true }
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
        let height = top.frame.height + 8 + 16 + (diff.map { 8 + $0.frame.height } ?? 0)
        stack.frame = NSRect(x: 0, y: 0, width: width, height: height)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.heightAnchor.constraint(equalToConstant: height).isActive = true
        return stack
    }

    /// The existing item and the incoming one, each with its icon (or, for images, a picture), size and date.
    private static func comparison(_ info: ConflictInfo, images: (NSImage, NSImage)? = nil, width: CGFloat = 400) -> NSView {
        func newer(_ a: Date?, _ b: Date?) -> Bool? {
            guard let a, let b, abs(a.timeIntervalSince(b)) > 2 else { return nil }
            return a > b
        }
        func column(_ title: String, _ item: ItemInfo, newer: Bool?, picture: NSImage? = nil) -> NSView {
            let icon = NSImageView(image: picture ?? NSWorkspace.shared.icon(forFile: item.url.path))
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: picture == nil ? 40 : 140).isActive = true
            icon.heightAnchor.constraint(equalToConstant: picture == nil ? 40 : 105).isActive = true
            if picture != nil {
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.imageAlignment = .alignTop
            }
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
            if picture != nil, let dims = ConflictPreview.dimensions(item.url) { lines.append(label(dims)) }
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
        let there = column(String(localized: "Already there"), info.existing, newer: newer(info.existing.modified, info.incoming.modified), picture: images?.0)
        let coming = column(String(localized: "Incoming"), info.incoming, newer: newer(info.incoming.modified, info.existing.modified), picture: images?.1)
        let both = NSStackView(views: [there, coming])
        both.orientation = .horizontal
        both.alignment = .top
        both.distribution = .fillEqually
        both.spacing = 16
        both.frame = NSRect(x: 0, y: 0, width: images == nil ? width : 600, height: images == nil ? 84 : 130)
        // the alert sizes its accessory by what it fits, not by its frame: a bigger comparison says how big it is
        if images != nil || width != 400 {
            both.translatesAutoresizingMaskIntoConstraints = false
            both.widthAnchor.constraint(equalToConstant: both.frame.width).isActive = true
            both.heightAnchor.constraint(equalToConstant: both.frame.height).isActive = true
        }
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

    private static func textFile(_ url: URL, _ text: String, date: Date) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// A picture of a sky and a hill, in the given colours and size (a PNG).
    private static func imageFile(_ url: URL, width: Int, height: Int, sky: NSColor, hill: NSColor, date: Date) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { r in
            NSGradient(starting: sky, ending: sky.blended(withFraction: 0.6, of: .white) ?? sky)?.draw(in: r, angle: 90)
            hill.setFill()
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 0, y: 0))
            path.curve(to: NSPoint(x: r.width, y: 0), controlPoint1: NSPoint(x: r.width * 0.3, y: r.height * 0.7), controlPoint2: NSPoint(x: r.width * 0.7, y: r.height * 0.1))
            path.fill()
            NSColor.systemYellow.setFill()
            NSBezierPath(ovalIn: NSRect(x: r.width * 0.72, y: r.height * 0.68, width: r.height * 0.18, height: r.height * 0.18)).fill()
            return true
        }
        if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// RF_DEMO_CONFLICT=file|folder|text|image: copies an item whose name is taken, so the question appears
    /// (text: two versions of a text file, shown side by side; image: two pictures).
    static func conflict(_ which: String) {
        let root = fresh("conflict"), src = root.appendingPathComponent("From"), dst = root.appendingPathComponent("To")
        let day: TimeInterval = 86400
        let item = which == "folder" ? "Holiday photos" : which == "text" ? "Meeting notes.txt" : which == "image" ? "Lisbon harbour.png" : "Quarterly report.txt"
        if which == "text" {
            let before = ["Meeting notes", "", "Date: 12 March", "Present: Anna, Piotr, Marek", "", "Agenda", "1. Budget for the spring campaign",
                          "2. New supplier for packaging", "3. Warehouse inventory", "", "Decisions", "- Budget stays as it is", "- Piotr asks two suppliers for a quote",
                          "- Inventory on the last Friday of the month", "", "Next meeting: 26 March"]
            let after = ["Meeting notes", "", "Date: 12 March", "Present: Anna, Piotr, Marek, Zofia", "", "Agenda", "1. Budget for the spring campaign",
                         "2. New supplier for packaging", "3. Warehouse inventory", "4. Holiday rota", "", "Decisions", "- Budget goes up by 10%",
                         "- Piotr asks three suppliers for a quote", "- Inventory on the last Friday of the month", "- Zofia prepares the rota", "", "Next meeting: 26 March"]
            textFile(dst.appendingPathComponent(item), before.joined(separator: "\n") + "\n", date: Date().addingTimeInterval(-9 * day))
            textFile(src.appendingPathComponent(item), after.joined(separator: "\n") + "\n", date: Date().addingTimeInterval(-1 * day))
        } else if which == "image" {
            imageFile(dst.appendingPathComponent(item), width: 1600, height: 1000, sky: .systemTeal, hill: .systemGreen, date: Date().addingTimeInterval(-60 * day))
            imageFile(src.appendingPathComponent(item), width: 3200, height: 1800, sky: .systemOrange, hill: .systemIndigo, date: Date().addingTimeInterval(-2 * day))
        } else if which == "folder" {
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
