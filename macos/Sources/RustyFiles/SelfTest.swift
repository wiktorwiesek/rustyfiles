import AppKit

/// Development aid (RF_SELFTEST): the file operation engine and its undo, run for real in a
/// scratch folder, each step checked; prints PASS or FAIL lines and quits.
@MainActor
enum SelfTest {
    private static var failures = 0

    private static func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS " : "FAIL ") + what)
        fflush(stdout)
        if !ok { failures += 1 }
    }

    private static func finish(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    static func run() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("rf-selftest-\(UUID().uuidString)")
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        try? fm.createDirectory(at: a.appendingPathComponent("folder/inner"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: b, withIntermediateDirectories: true)
        try? Data(repeating: 7, count: 3_000_000).write(to: a.appendingPathComponent("big.bin"))
        try? "hello".write(to: a.appendingPathComponent("folder/inner/note.txt"), atomically: true, encoding: .utf8)
        let um = FileUndo.shared.manager
        // what the self-test logs goes to its own file, and a transfer that has to ask answers Stop (as it always did)
        Log.url = root.appendingPathComponent("rustyfiles.log")
        Transfer.prompts = ScriptedPrompts()

        let tileItem = TileItem()
        tileItem.tile.hoverPoint = NSPoint(x: 10, y: 10)
        tileItem.tile.hovered = true
        tileItem.prepareForReuse()
        check(!tileItem.tile.hovered && tileItem.tile.hoverPoint == nil, "a reused grid tile forgets the old item's hover")

        // 0. the Git look-up ends at the disk's root and finds a repository from inside it (issue 429)
        check(GitRepo.repoRoot(URL(fileURLWithPath: "/")) == nil, "no repository above the root")
        check(GitRepo.repoRoot(URL(string: "file:///../")!) == nil, "a URL above the root ends too")
        let repo = root.appendingPathComponent("repo")
        try? fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: repo.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        check(GitRepo.repoRoot(repo.appendingPathComponent("src/deep"))?.standardizedFileURL.path == repo.standardizedFileURL.path,
              "a folder in a repository finds its root")

        // 0b. a two-finger swipe as macOS 26 sends it: a .began with no movement, movement on
        // .changed, the end as .cancelled (issue 430); and a vertical scroll that is not one
        func scroll(_ v: SwipeScrollView, _ phase: Int64, dx: Int32, dy: Int32 = 0) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            if let e = NSEvent(cgEvent: cg) { v.scrollWheel(with: e) }
        }
        let sv = SwipeScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        sv.documentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
        var swiped: [Bool] = []
        sv.onSwipe = { swiped.append($0) }
        sv.canSwipe = { _ in true }
        let began: Int64 = 1, changed: Int64 = 2, ended: Int64 = 4, cancelled: Int64 = 8
        scroll(sv, began, dx: 0)
        for _ in 0..<5 { scroll(sv, changed, dx: 30) }
        scroll(sv, cancelled, dx: 0)
        check(swiped.count == 1, "a swipe that starts still and ends cancelled counts (\(swiped))")
        swiped = []
        scroll(sv, began, dx: 0)
        for _ in 0..<5 { scroll(sv, changed, dx: 4, dy: -40) }
        scroll(sv, ended, dx: 0)
        check(swiped.isEmpty, "a vertical scroll is not a swipe")
        scroll(sv, began, dx: 0)
        for _ in 0..<2 { scroll(sv, changed, dx: 20) }
        scroll(sv, ended, dx: 0)
        check(swiped.isEmpty, "a short sideways nudge is not a swipe")

        // 1. copy a file and a folder: both arrive whole
        Transfer(.copy, [a.appendingPathComponent("big.bin"), a.appendingPathComponent("folder")], into: b).start(window: nil) { made in
            check(made.count == 2, "copy reports two new items")
            check((try? Data(contentsOf: b.appendingPathComponent("big.bin")).count) == 3_000_000, "copied file is whole")
            check(fm.fileExists(atPath: b.appendingPathComponent("folder/inner/note.txt").path), "copied folder keeps its inside")
            // 2. undo the copy: the copies go to the Trash, the originals stay
            um.undo()
            check(!fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "undo copy removes the copy")
            check(fm.fileExists(atPath: a.appendingPathComponent("big.bin").path), "undo copy keeps the original")
            // 3. redo: they come back
            um.redo()
            check(fm.fileExists(atPath: b.appendingPathComponent("folder/inner/note.txt").path), "redo copy brings the copies back")
            // 4. a copy into its own folder is "name - Copy"
            Transfer(.copy, [a.appendingPathComponent("big.bin")], into: a).start(window: nil) { made in
                check(made.first?.lastPathComponent == "big - Copy.bin", "copy into its own folder is named “- Copy”")
                // 5. move within the volume, then undo it
                let note = b.appendingPathComponent("folder/inner/note.txt")
                Transfer(.move, [note], into: b).start(window: nil) { made in
                    check(fm.fileExists(atPath: b.appendingPathComponent("note.txt").path) && !fm.fileExists(atPath: note.path), "move puts it in its new place")
                    um.undo()
                    check(fm.fileExists(atPath: note.path) && !fm.fileExists(atPath: b.appendingPathComponent("note.txt").path), "undo move puts it back")
                    // 6. Trash and back
                    let pairs = (try? FileOps.trash([b.appendingPathComponent("big.bin")])) ?? []
                    FileUndo.shared.record(.moves(pairs), title: "Move to Trash")
                    check(!fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "trash takes it away")
                    um.undo()
                    check(fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "undo trash brings it back")
                    // 7. rename and back
                    let renamed = try? FileOps.rename(b.appendingPathComponent("big.bin"), to: "huge.bin")
                    if let renamed { FileUndo.shared.record(.moves([(from: renamed, to: b.appendingPathComponent("big.bin"))]), title: "Rename") }
                    check(um.undoMenuItemTitle.contains("Rename"), "Edit says what undo does (\(um.undoMenuItemTitle))")
                    um.undo()
                    check(fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "undo rename gives the old name back")
                    // 8. the Trash remembers where things came from, and puts them back
                    let pb = (try? FileOps.trash([b.appendingPathComponent("big.bin")])) ?? []
                    check(pb.count == 1 && TrashBin.origin(of: pb[0].from) == b.appendingPathComponent("big.bin"), "Trash remembers the origin")
                    if let t = pb.first { _ = try? TrashBin.putBack([(trashed: t.from, origin: t.to)]) }
                    check(fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "Put Back returns it")
                    // 9. the organizer: pictures into Pictures/, then ⌘Z brings them back
                    let inbox = root.appendingPathComponent("inbox")
                    try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
                    for n in ["one.jpg", "two.png", "note.txt"] { fm.createFile(atPath: inbox.appendingPathComponent(n).path, contents: Data("x".utf8)) }
                    let rule = Organizer.Rule(id: 1, name: "Pictures", enabled: true, folder: inbox.path, subfolders: false, join: "all",
                                              conditions: [.init(type: "kind", kinds: ["image"])], action: .init(type: "move_to", folder: "Pictures"), auto: false)
                    let plan = Organizer.plan(Organizer.json([rule]), only: nil)
                    check(plan?.steps.count == 2, "organizer plans the two pictures (\(plan?.steps.count ?? -1))")
                    if let plan { Organizer.execute(plan, quiet: true) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        check(fm.fileExists(atPath: inbox.appendingPathComponent("Pictures/one.jpg").path), "organizer moved the pictures")
                        check(fm.fileExists(atPath: inbox.appendingPathComponent("note.txt").path), "organizer left the text file")
                        um.undo()
                        check(fm.fileExists(atPath: inbox.appendingPathComponent("one.jpg").path), "undo puts the pictures back")
                        // 10. a paused copy writes nothing until it is resumed (issue 322)
                        let c = root.appendingPathComponent("c")
                        try? fm.createDirectory(at: c, withIntermediateDirectories: true)
                        let paused = Transfer(.copy, [a.appendingPathComponent("big.bin")], into: c)
                        paused.paused = true
                        paused.start(window: nil) { made in
                            check(made.count == 1 && fm.fileExists(atPath: c.appendingPathComponent("big.bin").path), "a resumed copy finishes")
                            // 11. dragged out of an archive: to another app (a promise) and within the app
                            let zip = root.appendingPathComponent("drag.zip")
                            let p = Process()
                            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                            p.arguments = ["-c", "-k", a.appendingPathComponent("folder").path, zip.path]
                            try? p.run()
                            p.waitUntilExit()
                            guard let arc = try? Archive.open(path: zip.path, password: nil) else {
                                check(false, "a test archive opens")
                                return finish(root)
                            }
                            let out = root.appendingPathComponent("out"), d = root.appendingPathComponent("d")
                            try? fm.createDirectory(at: out, withIntermediateDirectories: true)
                            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
                            let promise = ArchiveDrag.provider(arc, inner: "inner/note.txt", isDir: false)
                            var promiseError: Error? = CocoaError(.fileWriteUnknown)
                            ArchivePromises.shared.filePromiseProvider(promise, writePromiseTo: out.appendingPathComponent("note.txt")) { promiseError = $0 }
                            check(promiseError == nil && (try? String(contentsOf: out.appendingPathComponent("note.txt"), encoding: .utf8)) == "hello",
                                  "a member dragged to another app is written there")
                            ArchiveDrag.current = .init(archive: arc, inner: ["inner"])
                            ArchiveDrag.drop(into: d, window: nil)
                            ArchiveDrag.current = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                check(fm.fileExists(atPath: d.appendingPathComponent("inner/note.txt").path), "a folder dragged out of an archive arrives whole")
                                unreadable(root) { links(root) { conflicts(root) { failures(root) { safety(root) { queue(root) { log(root) { finish(root) } } } } } } }
                            }
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            check(!fm.fileExists(atPath: c.appendingPathComponent("big.bin").path), "a paused copy writes nothing")
                            paused.paused = false
                        }
                    }
                }
            }
        }
    }

    /// Runs hdiutil (a test disk image: another volume, so moves copy and then delete).
    private static func hdiutil(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// 12. what can't be copied stops the copy, and a move to another disk keeps its source
    /// (issue 712): a folder holding a file nobody may read, copied, then moved onto an exFAT
    /// disk image; readable again, the move goes through.
    private static func unreadable(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let src = root.appendingPathComponent("locked"), to = root.appendingPathComponent("e")
        let secret = src.appendingPathComponent("sub/secret.txt")
        try? fm.createDirectory(at: secret.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createDirectory(at: to, withIntermediateDirectories: true)
        fm.createFile(atPath: src.appendingPathComponent("a.txt").path, contents: Data("a".utf8))
        fm.createFile(atPath: secret.path, contents: Data("s".utf8), attributes: [.posixPermissions: 0])
        func readable() { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secret.path) }
        var copied = false
        Transfer(.copy, [src], into: to).start(window: nil) { _ in copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            check(!copied, "a copy that can't read a file does not finish as done")
            let image = root.appendingPathComponent("disk.dmg"), volume = root.appendingPathComponent("volume")
            guard hdiutil(["create", "-size", "8m", "-fs", "ExFAT", "-volname", "RFTEST", image.path]),
                  hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path]) else {
                check(false, "a test disk image mounts")
                readable()
                return done()
            }
            var moved = false
            Transfer(.move, [src], into: volume).start(window: nil) { _ in moved = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                check(!moved && fm.fileExists(atPath: secret.path), "a move to another disk that can't copy a file keeps its source")
                readable()
                try? fm.removeItem(at: volume.appendingPathComponent("locked"))
                var made: [URL] = []
                Transfer(.move, [src], into: volume).start(window: nil) { made = $0 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    check(made.count == 1 && !fm.fileExists(atPath: src.path)
                          && (try? String(contentsOf: volume.appendingPathComponent("locked/sub/secret.txt"), encoding: .utf8)) == "s",
                          "a move to another disk that copied everything deletes its source")
                    _ = hdiutil(["detach", volume.path])
                    done()
                }
            }
        }
    }

    /// 13. links are checked as links: a folder holding a link to nothing arrives whole on an
    /// APFS image, so its move removes the source, and a copy of it back passes Check copies.
    private static func links(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let src = root.appendingPathComponent("links")
        try? fm.createDirectory(at: src, withIntermediateDirectories: true)
        fm.createFile(atPath: src.appendingPathComponent("f.txt").path, contents: Data("f".utf8))
        try? fm.createSymbolicLink(atPath: src.appendingPathComponent("to-f").path, withDestinationPath: "f.txt")
        try? fm.createSymbolicLink(atPath: src.appendingPathComponent("to-nothing").path, withDestinationPath: "/nonexistent")
        let image = root.appendingPathComponent("apfs.dmg"), volume = root.appendingPathComponent("apfs")
        guard hdiutil(["create", "-size", "20m", "-fs", "APFS", "-volname", "RFTEST2", image.path]),
              hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path]) else {
            check(false, "a test APFS image mounts")
            return done()
        }
        var made: [URL] = []
        Transfer(.move, [src], into: volume).start(window: nil) { made = $0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            let link = try? fm.destinationOfSymbolicLink(atPath: volume.appendingPathComponent("links/to-nothing").path)
            check(made.count == 1 && !fm.fileExists(atPath: src.path) && link == "/nonexistent",
                  "a move to another disk of a folder holding a link to nothing goes through")
            // Check copies (full) on for this one copy back: the copy is read through, the links compared as links
            let d = UserDefaults.standard, was = d.object(forKey: "verifyCopies")
            d.set("full", forKey: "verifyCopies")
            var back: [URL] = []
            Transfer(.copy, [volume.appendingPathComponent("links")], into: root).start(window: nil) { back = $0 }
            if let was { d.set(was, forKey: "verifyCopies") } else { d.removeObject(forKey: "verifyCopies") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                check(back.count == 1 && fm.fileExists(atPath: src.appendingPathComponent("f.txt").path),
                      "a checked copy of a folder holding a link to nothing goes through")
                _ = hdiutil(["detach", volume.path])
                done()
            }
        }
    }

    // MARK: conflicts, errors, the queue and the log

    /// Answers a transfer's questions from a script (so no dialog opens), and remembers what was asked.
    final class ScriptedPrompts: TransferPrompts, @unchecked Sendable {
        private let lock = NSLock()
        private var _conflicts: [ConflictInfo] = []
        private var _failures: [FailureInfo] = []
        var conflicts: [ConflictInfo] { lock.withLock { _conflicts } }
        var failures: [FailureInfo] { lock.withLock { _failures } }
        private let onConflict: @Sendable (ConflictInfo) -> ConflictDecision
        private let onFailure: @Sendable (FailureInfo) -> FailureDecision

        init(conflict: @escaping @Sendable (ConflictInfo) -> ConflictDecision = { _ in ConflictDecision(answer: .stop) },
             failure: @escaping @Sendable (FailureInfo) -> FailureDecision = { _ in FailureDecision(answer: .stop) }) {
            onConflict = conflict
            onFailure = failure
        }

        func conflict(_ info: ConflictInfo) -> ConflictDecision {
            lock.withLock { _conflicts.append(info) }
            return onConflict(info)
        }

        func failure(_ info: FailureInfo) -> FailureDecision {
            lock.withLock { _failures.append(info) }
            return onFailure(info)
        }
    }

    private static func perform(_ t: Transfer) async -> Transfer.Summary {
        await withCheckedContinuation { c in t.start(window: nil, finished: { _ in }, ended: { c.resume(returning: $0) }) }
    }

    private static func put(_ url: URL, _ text: String, date: Date? = nil, mode: Int = 0o644) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: url.path, contents: Data(text.utf8))
        var attrs: [FileAttributeKey: Any] = [.posixPermissions: mode]
        if let date { attrs[.modificationDate] = date }
        try? fm.setAttributes(attrs, ofItemAtPath: url.path)
    }

    private static func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    private static func scene(_ root: URL, _ name: String) -> (src: URL, dst: URL) {
        let fm = FileManager.default
        let base = root.appendingPathComponent(name)
        try? fm.removeItem(at: base)
        try? fm.createDirectory(at: base.appendingPathComponent("src"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: base.appendingPathComponent("dst"), withIntermediateDirectories: true)
        return (base.appendingPathComponent("src"), base.appendingPathComponent("dst"))
    }

    /// 14. every answer to a taken name, on scratch files: Replace Older both ways (the dates set), Replace, Keep Both,
    /// Skip, Stop, "Apply to all" asking once, Merge of two folders with an inner clash settled by "Apply to all".
    private static func conflicts(_ root: URL, then done: @escaping () -> Void) {
        Task { @MainActor in
            let fm = FileManager.default, um = FileUndo.shared.manager
            let old = Date(timeIntervalSince1970: 1_600_000_000), new = Date(timeIntervalSince1970: 1_700_000_000)
            @MainActor
            func answering(_ a: ConflictAnswer, all: Bool = false) -> ScriptedPrompts {
                let p = ScriptedPrompts(conflict: { _ in ConflictDecision(answer: a, all: all) })
                Transfer.prompts = p
                return p
            }

            // Replace Older: the incoming one is newer, so it replaces; undo brings the old one back from the Trash
            var (s, d) = scene(root, "older")
            put(s.appendingPathComponent("x.txt"), "new", date: new)
            put(d.appendingPathComponent("x.txt"), "old", date: old)
            var p = answering(.replaceOlder)
            var sum = await perform(Transfer(.copy, [s.appendingPathComponent("x.txt")], into: d))
            check(text(d.appendingPathComponent("x.txt")) == "new" && p.conflicts.count == 1 && sum.made.count == 1,
                  "Replace Older replaces an older existing item with the newer one")
            um.undo()
            check(text(d.appendingPathComponent("x.txt")) == "old", "undo of a replace brings the old item back from the Trash")
            // ... and the other way: the existing one is newer, so it stays and the incoming one is skipped
            put(s.appendingPathComponent("x.txt"), "older", date: old)
            put(d.appendingPathComponent("x.txt"), "newer", date: new)
            sum = await perform(Transfer(.copy, [s.appendingPathComponent("x.txt")], into: d))
            check(text(d.appendingPathComponent("x.txt")) == "newer" && sum.made.isEmpty && sum.failure == nil && !sum.cancelled,
                  "Replace Older keeps an existing item that is newer and skips the incoming one")
            // (a skipped copy leaves the original, of course)
            check(text(s.appendingPathComponent("x.txt")) == "older", "a skipped copy leaves its original")

            // Replace, Keep Both, Skip
            (s, d) = scene(root, "plain")
            put(s.appendingPathComponent("x.txt"), "incoming", date: old)
            put(d.appendingPathComponent("x.txt"), "existing", date: new)
            _ = answering(.replace)
            _ = await perform(Transfer(.copy, [s.appendingPathComponent("x.txt")], into: d))
            check(text(d.appendingPathComponent("x.txt")) == "incoming", "Replace puts the incoming item in place whatever the dates")
            um.undo()
            _ = answering(.keepBoth)
            sum = await perform(Transfer(.copy, [s.appendingPathComponent("x.txt")], into: d))
            check(text(d.appendingPathComponent("x.txt")) == "existing" && text(d.appendingPathComponent("x (2).txt")) == "incoming"
                  && sum.made.map(\.lastPathComponent) == ["x (2).txt"], "Keep Both keeps the existing item and adds the incoming one beside it")
            _ = answering(.skip)
            sum = await perform(Transfer(.copy, [s.appendingPathComponent("x.txt")], into: d))
            check(sum.made.isEmpty && text(d.appendingPathComponent("x.txt")) == "existing", "Skip leaves the existing item and copies nothing")

            // Stop ends the whole operation: the item after the clash is not copied, what came before stays
            (s, d) = scene(root, "stop")
            put(s.appendingPathComponent("a.txt"), "a")
            put(s.appendingPathComponent("b.txt"), "b")
            put(s.appendingPathComponent("c.txt"), "c")
            put(d.appendingPathComponent("b.txt"), "old b")
            _ = answering(.stop)
            sum = await perform(Transfer(.copy, [s.appendingPathComponent("a.txt"), s.appendingPathComponent("b.txt"), s.appendingPathComponent("c.txt")], into: d))
            check(sum.cancelled && text(d.appendingPathComponent("a.txt")) == "a" && text(d.appendingPathComponent("b.txt")) == "old b"
                  && !fm.fileExists(atPath: d.appendingPathComponent("c.txt").path), "Stop ends the operation where the clash is")

            // "Apply to all": one question for three clashing files
            (s, d) = scene(root, "all")
            for n in ["1", "2", "3"] {
                put(s.appendingPathComponent(n + ".txt"), "new " + n)
                put(d.appendingPathComponent(n + ".txt"), "old " + n)
            }
            p = answering(.replace, all: true)
            _ = await perform(Transfer(.copy, ["1", "2", "3"].map { s.appendingPathComponent($0 + ".txt") }, into: d))
            check(p.conflicts.count == 1 && ["1", "2", "3"].allSatisfy { text(d.appendingPathComponent($0 + ".txt")) == "new " + $0 },
                  "Apply to all asks once for all the clashing files (asked \(p.conflicts.count))")
            check(p.conflicts.first?.existing.size == 5 && p.conflicts.first?.incoming.size == 5, "the question carries both items' sizes")

            // Merge: two folder trees; the folder is asked (Merge, for all folders), an inner file clash is asked
            // again (Replace, for all files), and the inner folder is merged without asking
            (s, d) = scene(root, "merge")
            put(s.appendingPathComponent("tree/a.txt"), "A new")
            put(s.appendingPathComponent("tree/sub/b.txt"), "B new")
            put(s.appendingPathComponent("tree/sub/c.txt"), "C new")
            put(s.appendingPathComponent("tree/only-src.txt"), "S")
            put(d.appendingPathComponent("tree/a.txt"), "A old")
            put(d.appendingPathComponent("tree/sub/b.txt"), "B old")
            put(d.appendingPathComponent("tree/only-dst.txt"), "D")
            let merging = ScriptedPrompts(conflict: { info in
                info.bothFolders ? ConflictDecision(answer: .merge, all: true) : ConflictDecision(answer: .replace, all: true)
            })
            Transfer.prompts = merging
            sum = await perform(Transfer(.copy, [s.appendingPathComponent("tree")], into: d))
            let t = d.appendingPathComponent("tree")
            check(text(t.appendingPathComponent("a.txt")) == "A new" && text(t.appendingPathComponent("sub/b.txt")) == "B new"
                  && text(t.appendingPathComponent("sub/c.txt")) == "C new" && text(t.appendingPathComponent("only-src.txt")) == "S"
                  && text(t.appendingPathComponent("only-dst.txt")) == "D", "Merge combines two folder trees and replaces what clashes inside")
            check(merging.conflicts.count == 2 && merging.conflicts[0].bothFolders && !merging.conflicts[1].bothFolders,
                  "Merge asks about the folder, then about the file inside it (\(merging.conflicts.count) questions)")
            check(sum.made == [t] && sum.failure == nil, "a merge reports the folder as the new item")
            um.undo()
            check(text(t.appendingPathComponent("a.txt")) == "A old" && text(t.appendingPathComponent("sub/b.txt")) == "B old"
                  && !fm.fileExists(atPath: t.appendingPathComponent("sub/c.txt").path) && !fm.fileExists(atPath: t.appendingPathComponent("only-src.txt").path)
                  && text(t.appendingPathComponent("only-dst.txt")) == "D", "undo of a merge takes back only what it brought and restores what it replaced")

            // a move merges folders on the same disk too, and leaves nothing of the source behind
            _ = answering(.merge, all: true)
            sum = await perform(Transfer(.move, [s.appendingPathComponent("tree")], into: d))
            check(!fm.fileExists(atPath: s.appendingPathComponent("tree").path) && text(t.appendingPathComponent("sub/c.txt")) == "C new"
                  && text(t.appendingPathComponent("a.txt")) == "A new", "a move merges two folders on one disk and removes the emptied source")
            Transfer.prompts = ScriptedPrompts()
            done()
        }
    }

    /// 15. an error asks Skip / Retry / Stop: a move to another disk (an exFAT image) with a file nobody may read.
    /// Skip moves the rest and keeps that one where it was; Retry (after it was made readable) moves it too.
    private static func failures(_ root: URL, then done: @escaping () -> Void) {
        Task { @MainActor in
            let fm = FileManager.default
            let image = root.appendingPathComponent("fail.dmg"), volume = root.appendingPathComponent("failvol")
            try? fm.createDirectory(at: volume, withIntermediateDirectories: true)
            guard hdiutil(["create", "-size", "8m", "-fs", "ExFAT", "-volname", "RFFAIL", image.path]),
                  hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path]) else {
                check(false, "a test disk image mounts")
                return done()
            }
            @MainActor
            func pack(_ name: String) -> URL {
                let p = root.appendingPathComponent(name)
                put(p.appendingPathComponent("a.txt"), "a")
                put(p.appendingPathComponent("locked.txt"), "L", mode: 0)
                put(p.appendingPathComponent("sub/ok.txt"), "ok")
                return p
            }
            // Skip, for all: the readable files arrive and leave, the unreadable one stays
            var src = pack("skipme")
            var prompts = ScriptedPrompts(failure: { _ in FailureDecision(answer: .skip, all: true) })
            Transfer.prompts = prompts
            var sum = await perform(Transfer(.move, [src], into: volume))
            let there = volume.appendingPathComponent("skipme")
            check(text(there.appendingPathComponent("a.txt")) == "a" && text(there.appendingPathComponent("sub/ok.txt")) == "ok"
                  && !fm.fileExists(atPath: there.appendingPathComponent("locked.txt").path), "a move that skips an unreadable file moves the rest")
            check(fm.fileExists(atPath: src.appendingPathComponent("locked.txt").path) && !fm.fileExists(atPath: src.appendingPathComponent("a.txt").path)
                  && !fm.fileExists(atPath: src.appendingPathComponent("sub").path), "... and keeps that source where it was, and only that")
            check(sum.skipped.count == 1 && sum.skipped[0].url.lastPathComponent == "locked.txt" && sum.failure == nil && !sum.cancelled
                  && prompts.failures.count == 1 && prompts.failures[0].move, "the skipped item is reported, and asked about once")
            let card = StatusCenter.shared.cards.first { $0.title.contains("skipme") }
            check(card?.state == .done && card?.warning != nil, "its card says it was done with an item skipped")
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: src.appendingPathComponent("locked.txt").path)

            // a copy skips the same way
            src = pack("copyme")
            Transfer.prompts = ScriptedPrompts(failure: { _ in FailureDecision(answer: .skip) })
            sum = await perform(Transfer(.copy, [src], into: volume))
            check(sum.skipped.count == 1 && text(volume.appendingPathComponent("copyme/sub/ok.txt")) == "ok"
                  && fm.fileExists(atPath: src.appendingPathComponent("locked.txt").path), "a copy that skips an unreadable file copies the rest")
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: src.appendingPathComponent("locked.txt").path)

            // Retry: the file is made readable while the question is open, so the retry moves it
            src = pack("retryme")
            let locked = src.appendingPathComponent("locked.txt")
            prompts = ScriptedPrompts(failure: { _ in
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
                return FailureDecision(answer: .retry)
            })
            Transfer.prompts = prompts
            sum = await perform(Transfer(.move, [src], into: volume))
            check(text(volume.appendingPathComponent("retryme/locked.txt")) == "L" && !fm.fileExists(atPath: src.path) && sum.skipped.isEmpty
                  && prompts.failures.count == 1, "Retry moves the file once it can be read, and the source goes")

            // Stop ends it with the error; the unreadable source stays
            src = pack("stopme")
            Transfer.prompts = ScriptedPrompts(failure: { _ in FailureDecision(answer: .stop) })
            sum = await perform(Transfer(.move, [src], into: volume))
            check(sum.failure?.contains("locked.txt") == true && fm.fileExists(atPath: src.appendingPathComponent("locked.txt").path),
                  "Stop ends the move with the error and keeps the unreadable source")
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: src.appendingPathComponent("locked.txt").path)
            _ = hdiutil(["detach", volume.path])
            Transfer.prompts = ScriptedPrompts()
            done()
        }
    }

    private final class Counter: @unchecked Sendable { var n = 0 }

    /// 15b. a move never loses a file: its source goes file by file, so when removing fails half-way (a locked file,
    /// a read-only subfolder) and the answer is Skip, every file is still somewhere; a stop between the copy and the
    /// removal leaves no orphan copy and puts a replaced item back; Retry after a bad copy copies again.
    private static func safety(_ root: URL, then done: @escaping () -> Void) {
        Task { @MainActor in
            let fm = FileManager.default, um = FileUndo.shared.manager
            um.removeAllActions()
            let image = root.appendingPathComponent("safe.dmg"), volume = root.appendingPathComponent("safevol")
            try? fm.createDirectory(at: volume, withIntermediateDirectories: true)
            guard hdiutil(["create", "-size", "8m", "-fs", "ExFAT", "-volname", "RFSAFE", image.path]),
                  hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path]) else {
                check(false, "a test disk image mounts")
                return done()
            }
            func has(_ u: URL) -> Bool { fm.fileExists(atPath: u.path) }
            let skipAll = ScriptedPrompts(failure: { _ in FailureDecision(answer: .skip, all: true) })

            // a locked file (immutable flag) in the source: it can't be removed
            let locked = root.appendingPathComponent("lockdir")
            put(locked.appendingPathComponent("a.txt"), "a")
            put(locked.appendingPathComponent("c.txt"), "c")
            put(locked.appendingPathComponent("sub/b.txt"), "b")
            put(locked.appendingPathComponent("sub/locked.txt"), "L")
            _ = chflags(locked.appendingPathComponent("sub/locked.txt").path, UInt32(UF_IMMUTABLE))
            Transfer.prompts = skipAll
            var sum = await perform(Transfer(.move, [locked], into: volume))
            var there = volume.appendingPathComponent("lockdir")
            check(["a.txt", "c.txt", "sub/b.txt", "sub/locked.txt"].allSatisfy { has(there.appendingPathComponent($0)) },
                  "a move whose source removal fails half-way keeps the destination copy of every file")
            check(has(locked.appendingPathComponent("sub/locked.txt")) && !has(locked.appendingPathComponent("a.txt"))
                  && !has(locked.appendingPathComponent("sub/b.txt")), "... and only the locked file stays in the source")
            check(sum.skipped.count == 1 && sum.skipped[0].url.lastPathComponent == "locked.txt" && sum.failure == nil, "the file that stayed is reported")
            um.undo()
            check(text(locked.appendingPathComponent("a.txt")) == "a" && text(locked.appendingPathComponent("sub/b.txt")) == "b"
                  && text(locked.appendingPathComponent("sub/locked.txt")) == "L" && !has(there), "undo of that partial move puts the files back and leaves no copy")
            _ = chflags(locked.appendingPathComponent("sub/locked.txt").path, 0)

            // a read-only subfolder in the source: its files can't be removed
            let ro = root.appendingPathComponent("rodir")
            put(ro.appendingPathComponent("x.txt"), "x")
            put(ro.appendingPathComponent("ro/y.txt"), "y")
            try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.appendingPathComponent("ro").path)
            Transfer.prompts = ScriptedPrompts(failure: { _ in FailureDecision(answer: .skip, all: true) })
            sum = await perform(Transfer(.move, [ro], into: volume))
            there = volume.appendingPathComponent("rodir")
            check(text(there.appendingPathComponent("x.txt")) == "x" && text(there.appendingPathComponent("ro/y.txt")) == "y"
                  && text(ro.appendingPathComponent("ro/y.txt")) == "y" && !has(ro.appendingPathComponent("x.txt")) && sum.skipped.count == 1,
                  "a read-only subfolder that can't be emptied keeps its file in the source, and every file is somewhere")
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ro.appendingPathComponent("ro").path)

            // something added to the source after the copy was checked is never deleted (no checked copy of it)
            let late = root.appendingPathComponent("latedir")
            put(late.appendingPathComponent("a.txt"), "a")
            put(late.appendingPathComponent("sub/b.txt"), "b")
            Transfer.afterVerify = { _, _ in
                put(late.appendingPathComponent("late.txt"), "late")
                put(late.appendingPathComponent("sub/.DS_Store"), "ds")
            }
            Transfer.prompts = ScriptedPrompts(failure: { _ in FailureDecision(answer: .skip, all: true) })
            sum = await perform(Transfer(.move, [late], into: volume))
            Transfer.afterVerify = nil
            there = volume.appendingPathComponent("latedir")
            check(text(late.appendingPathComponent("late.txt")) == "late" && text(late.appendingPathComponent("sub/.DS_Store")) == "ds"
                  && !has(late.appendingPathComponent("a.txt")) && !has(late.appendingPathComponent("sub/b.txt"))
                  && text(there.appendingPathComponent("a.txt")) == "a" && text(there.appendingPathComponent("sub/b.txt")) == "b",
                  "files added to the source after the copy was checked are not deleted, and the rest moves")
            check(sum.skipped.map(\.url.lastPathComponent).sorted() == [".DS_Store", "late.txt"] && sum.failure == nil, "they are reported as still in the source")

            // every file went but the folder will not (a locked empty subfolder): reported, and undone as a partial move
            let stuck = root.appendingPathComponent("stuckdir")
            put(stuck.appendingPathComponent("a.txt"), "a")
            try? fm.createDirectory(at: stuck.appendingPathComponent("locked"), withIntermediateDirectories: true)
            _ = chflags(stuck.appendingPathComponent("locked").path, UInt32(UF_IMMUTABLE))
            sum = await perform(Transfer(.move, [stuck], into: volume))
            there = volume.appendingPathComponent("stuckdir")
            check(text(there.appendingPathComponent("a.txt")) == "a" && has(stuck.appendingPathComponent("locked")) && !has(stuck.appendingPathComponent("a.txt"))
                  && sum.skipped.count == 1 && sum.skipped[0].url.lastPathComponent == "stuckdir", "a folder that cannot be removed after its files went is reported as left behind")
            um.undo()
            check(text(stuck.appendingPathComponent("a.txt")) == "a" && !has(there), "undo of that move puts the file back and takes the copy away")
            _ = chflags(stuck.appendingPathComponent("locked").path, 0)

            // (the next ones on an APFS image: an exFAT disk reports a file's size late, and these compare sizes)
            _ = hdiutil(["detach", volume.path])
            let vol2 = root.appendingPathComponent("safeapfs")
            try? fm.createDirectory(at: vol2, withIntermediateDirectories: true)
            guard hdiutil(["create", "-size", "20m", "-fs", "APFS", "-volname", "RFSAFE2", root.appendingPathComponent("safe2.dmg").path]),
                  hdiutil(["attach", "-nobrowse", "-mountpoint", vol2.path, root.appendingPathComponent("safe2.dmg").path]) else {
                check(false, "a test APFS image mounts")
                return done()
            }
            // Stop after the copy checks out, before the source goes: no orphan copy, the replaced item is back
            let one = root.appendingPathComponent("stopv/doc.txt"), existing = vol2.appendingPathComponent("doc.txt")
            put(one, "incoming")
            put(existing, "existing")
            Transfer.prompts = ScriptedPrompts(conflict: { _ in ConflictDecision(answer: .replace) })
            Transfer.afterCopy = { t, _ in t.cancelled = true }
            sum = await perform(Transfer(.move, [one], into: vol2))
            check(sum.cancelled && text(one) == "incoming" && text(existing) == "existing"
                  && (try? fm.contentsOfDirectory(atPath: vol2.path).filter { $0.hasPrefix("doc") }) == ["doc.txt"],
                  "a stop between the copy and the removal keeps the source, leaves no copy, and puts the replaced item back")

            // Stop at "the copy does not match" (the copy is damaged after it is made)
            let damage: (Transfer, URL) -> Void = { _, target in try? Data("x".utf8).write(to: target) }
            Transfer.afterCopy = damage
            Transfer.prompts = ScriptedPrompts(conflict: { _ in ConflictDecision(answer: .replace) }, failure: { _ in FailureDecision(answer: .stop) })
            sum = await perform(Transfer(.move, [one], into: vol2))
            check(sum.failure != nil && text(one) == "incoming" && text(existing) == "existing", "Stop at a copy that does not match leaves no orphan and restores what was replaced (\(String(describing: sum.failure)), \(text(one) ?? "nil"), \(text(existing) ?? "nil"), \(sum.cancelled))")

            // Retry at a copy that does not match copies again (the first copy is damaged, the second is not)
            let tries = Counter()
            Transfer.afterCopy = { t, target in
                tries.n += 1
                if tries.n == 1 { damage(t, target) }
            }
            let retrying = ScriptedPrompts(conflict: { _ in ConflictDecision(answer: .replace) }, failure: { _ in FailureDecision(answer: .retry) })
            Transfer.prompts = retrying
            sum = await perform(Transfer(.move, [one], into: vol2))
            check(text(existing) == "incoming" && !has(one) && tries.n == 2 && retrying.failures.count == 1 && sum.skipped.isEmpty,
                  "Retry at a copy that does not match copies again, and then the move goes through")
            Transfer.afterCopy = nil
            um.undo()
            check(text(one) == "incoming" && text(existing) == "existing", "undo of that move brings the source and the replaced item back")

            // a move that skips on a taken name says what stayed (Skip, and Replace Older with a newer existing item)
            let (s, d) = scene(root, "moveskip")
            put(s.appendingPathComponent("x.txt"), "incoming", date: Date(timeIntervalSince1970: 1_600_000_000))
            put(d.appendingPathComponent("x.txt"), "existing", date: Date(timeIntervalSince1970: 1_700_000_000))
            for answer in [ConflictAnswer.skip, .replaceOlder] {
                Transfer.prompts = ScriptedPrompts(conflict: { _ in ConflictDecision(answer: answer) })
                sum = await perform(Transfer(.move, [s.appendingPathComponent("x.txt")], into: d))
                check(sum.skipped.count == 1 && text(s.appendingPathComponent("x.txt")) == "incoming" && sum.failure == nil && !sum.cancelled,
                      "a move that skips an item on a taken name reports it stayed (\(answer))")
            }
            _ = hdiutil(["detach", vol2.path])
            Transfer.prompts = ScriptedPrompts()
            done()
        }
    }

    /// 16. with "one at a time" on, transfers wait as cards, can be moved up and down and cancelled, and run in order.
    private static func queue(_ root: URL, then done: @escaping () -> Void) {
        Task { @MainActor in
            let fm = FileManager.default
            let was = UserDefaults.standard.object(forKey: "queueTransfers")
            AppSettings.queueTransfers = true
            let (s, d) = scene(root, "queue")
            var order: [String] = []
            var finishedNames: [String] = []
            @MainActor
            func start(_ name: String, paused: Bool = false) -> Transfer {
                put(s.appendingPathComponent(name), name)
                let t = Transfer(.copy, [s.appendingPathComponent(name)], into: d)
                t.paused = paused
                t.start(window: nil, finished: { _ in finishedNames.append(name) }, ended: { _ in order.append(name) })
                return t
            }
            @MainActor
            func card(_ name: String) -> StatusCenter.Card? { StatusCenter.shared.cards.first { $0.title.contains(name) } }
            @MainActor
            func waiting() -> [String] { StatusCenter.shared.cards.filter { $0.state == .waiting }.compactMap { c in ["q2", "q3", "q4"].first { c.title.contains($0) } } }
            let first = start("q1", paused: true)
            _ = start("q2")
            _ = start("q3")
            _ = start("q4")
            check(card("q1")?.state == .running && waiting() == ["q2", "q3", "q4"], "a transfer started while another runs waits, in the order it was started (\(waiting()))")
            check(!fm.fileExists(atPath: d.appendingPathComponent("q2").path), "a waiting transfer has copied nothing")
            if let c = card("q4") { StatusCenter.shared.moveWaiting(c, by: -1) }
            check(waiting() == ["q2", "q4", "q3"], "a waiting transfer moves up (\(waiting()))")
            if let c = card("q2") { StatusCenter.shared.moveWaiting(c, by: 1) }
            check(waiting() == ["q4", "q2", "q3"], "a waiting transfer moves down (\(waiting()))")
            card("q3")?.cancel?()
            check(card("q3")?.state == .cancelled && order == ["q3"], "a waiting transfer can be cancelled before it starts")
            first.paused = false
            let began = Date()
            while order.count < 4 && Date().timeIntervalSince(began) < 15 { try? await Task.sleep(for: .milliseconds(50)) }
            check(order == ["q3", "q1", "q4", "q2"], "the rest run one after the other in queue order (\(order))")
            check(fm.fileExists(atPath: d.appendingPathComponent("q4").path) && fm.fileExists(atPath: d.appendingPathComponent("q2").path)
                  && !fm.fileExists(atPath: d.appendingPathComponent("q3").path), "a cancelled transfer never ran")
            check(!StatusCenter.shared.cards.contains { $0.state == .waiting || $0.state == .running }, "nothing is left waiting")
            check(!finishedNames.contains("q3") && finishedNames.contains("q1"), "a queued transfer cancelled before it started reports nothing finished (so the Shelf stays)")
            if let was { UserDefaults.standard.set(was, forKey: "queueTransfers") } else { UserDefaults.standard.removeObject(forKey: "queueTransfers") }
            done()
        }
    }

    /// 17. the log: what was done and what failed, newest first, and capped in size.
    private static func log(_ root: URL, then done: @escaping () -> Void) {
        let entries = Log.entries()
        check(entries.contains { $0.kind == .copy && $0.text.contains("Copied") }, "copies are logged")
        check(entries.contains { $0.kind == .move && $0.text.contains("Moved") }, "moves are logged")
        check(entries.contains { $0.kind == .error && $0.text.contains("Skipped") }, "skipped items are logged as errors")
        check(entries.contains { $0.kind == .rename } && entries.contains { $0.kind == .trash }, "renames and Trash are logged")
        check(zip(entries, entries.dropFirst()).allSatisfy { $0.date >= $1.date }, "the log reads newest first")
        let line = String(repeating: "x", count: 180)
        for i in 0..<4000 { Log.record(.copy, "filler \(i) " + line) }
        Log.record(.error, "last line")
        let after = Log.entries()
        let size = (try? FileManager.default.attributesOfItem(atPath: Log.url.path)[.size] as? Int) ?? 0
        check(size <= Log.maxBytes && after.first?.text == "last line" && after.count > 1000, "the log file is cut to its newest part when it grows too big (\(size) bytes)")
        Log.clear()
        check(Log.entries().isEmpty, "Clear empties the log")
        done()
    }
}
