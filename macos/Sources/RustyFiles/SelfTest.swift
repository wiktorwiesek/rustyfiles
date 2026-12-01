import AppKit

/// Development aid (RF_SELFTEST): the file operation engine and its undo, run for real in a
/// scratch folder, each step checked; prints PASS or FAIL lines and quits.
@MainActor
enum SelfTest {
    private static var failures = 0

    private static func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS " : "FAIL ") + what)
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

        let tileItem = TileItem()
        tileItem.tile.hoverPoint = NSPoint(x: 10, y: 10)
        tileItem.tile.hovered = true
        tileItem.prepareForReuse()
        check(!tileItem.tile.hovered && tileItem.tile.hoverPoint == nil, "a reused grid tile forgets the old item's hover")

        favorites(root)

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
                                unreadable(root) { links(root) { finish(root) } }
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

    /// 14. favorites: the old pinned list moves into the default group, groups and their order,
    /// colours; the iCloud file merges (the newer change of each favorite wins, a missing or
    /// broken file takes nothing away); sessions keep dual panes and layout; the palette offers
    /// Open with. Everything runs in scratch defaults and a made-up iCloud folder.
    private static func favorites(_ root: URL) {
        let fm = FileManager.default
        let work = root.appendingPathComponent("fav")
        let names = ["a", "b", "c", "d"]
        let dirs = names.map { work.appendingPathComponent($0) }
        for d in dirs { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        // (the user defaults of two Macs, made up and thrown away at the end)
        let suites = (0..<4).map { "rf-selftest-fav-\($0)-\(UUID().uuidString)" }
        let defaultsA = UserDefaults(suiteName: suites[0])!, defaultsB = UserDefaults(suiteName: suites[1])!
        defer { for s in suites { UserDefaults.standard.removePersistentDomain(forName: s) } }
        func paths(_ urls: [URL]) -> [String] { urls.map { $0.lastPathComponent } }
        /// One sync round, waited for (the file is read off the main thread and merged back on it).
        func round(_ s: FavoritesSync) -> FavoritesSync.Outcome {
            var got: FavoritesSync.Outcome?
            s.sync { got = $0 }
            let end = Date().addingTimeInterval(5)
            while got == nil, Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            return got ?? .failed("no answer")
        }
        func inGroup(_ s: FavoritesStore, _ id: String?) -> [String] {
            paths(s.blocks.first { $0.group?.id == id }?.urls ?? [])
        }

        // migration: the old flat list lands in the default group, in its order, untouched
        defaultsA.set([dirs[0].path, dirs[1].path, dirs[2].path], forKey: "pinned")
        var clockA = 100.0
        let a = FavoritesStore(defaults: defaultsA, home: root.path, usualPlaces: [])
        a.now = { clockA += 1; return clockA }
        check(a.urls.map(\.path) == dirs.prefix(3).map(\.path) && a.data.liveGroups.isEmpty, "the old pinned folders migrate into the default group, in order")
        check(a.data.items.map(\.path).sorted() == ["~/fav/a", "~/fav/b", "~/fav/c"], "favorites are kept with the home folder as ~")
        check(defaultsA.stringArray(forKey: "pinned")?.count == 3, "the old pinned list is left as it was")
        check(FavoritesStore(defaults: defaultsA, home: root.path).urls == a.urls, "migrated favorites are read back from the new key")

        // groups: create, move in, order, rename, delete
        let work1 = a.addGroup("Work"), other = a.addGroup("Other")
        a.move(dirs[0], to: work1, before: nil)
        a.move(dirs[1], to: work1, before: nil)
        check(inGroup(a, work1) == ["a", "b"] && inGroup(a, nil) == ["c"], "favorites move into a group")
        a.move(dirs[1], to: work1, before: dirs[0])
        check(inGroup(a, work1) == ["b", "a"], "a favorite goes before another in its group")
        a.nudge(dirs[1], by: 1)
        check(inGroup(a, work1) == ["a", "b"], "a menu step moves a favorite down")
        a.move(dirs[2], to: work1, before: dirs[1])
        check(inGroup(a, work1) == ["a", "c", "b"] && inGroup(a, nil).isEmpty, "a favorite moves between groups, into the middle")
        a.nudgeGroup(other, by: -1)
        check(a.blocks.compactMap { $0.group?.name } == ["Other", "Work"], "groups reorder")
        a.moveGroup(other, before: nil)
        a.renameGroup(work1, to: "Projects")
        check(a.blocks.compactMap { $0.group?.name } == ["Projects", "Other"], "a group is renamed and moved to the end")
        a.toggleCollapsed(work1)
        check(FavoritesStore(defaults: defaultsA, home: root.path).isCollapsed(work1), "a folded group stays folded")
        a.setColor(dirs[0], .red)
        check(a.color(of: dirs[0]) == .red && a.color(of: dirs[1]) == nil, "a favorite gets a colour")
        a.deleteGroup(work1)
        check(a.blocks.compactMap { $0.group?.name } == ["Other"] && inGroup(a, nil) == ["a", "c", "b"] && a.color(of: dirs[0]) == .red,
              "deleting a group keeps its favorites (and their colours) in the default group")
        a.unpin(dirs[1])
        a.pin(dirs[1])
        check(inGroup(a, nil) == ["a", "c", "b"].filter { $0 != "b" } + ["b"] && a.color(of: dirs[1]) == nil, "a favorite pinned again comes back last, plain")
        // moving between two neighbours again and again never loses the order
        a.pin(dirs[3])
        // each move puts one favorite just before the last, so the gap to it halves every time
        for i in 0..<60 { a.move(dirs[[2, 1, 0][i % 3]], to: FavGroup.defaultID, before: dirs[3]) }
        check(inGroup(a, nil) == ["c", "b", "a", "d"], "orders that halve many times are written out again")

        // the same through a made-up iCloud folder: two Macs, A and B
        let cloud = root.appendingPathComponent("icloud/CloudDocs")
        let folder = cloud.appendingPathComponent("rustyfiles")
        try? fm.createDirectory(at: cloud, withIntermediateDirectories: true)
        var clockB = 100.0
        let b = FavoritesStore(defaults: defaultsB, home: root.path, usualPlaces: [])
        b.now = { clockB += 1; return clockB }
        let syncA = FavoritesSync(store: a, folder: folder), syncB = FavoritesSync(store: b, folder: folder)
        check(b.urls.isEmpty && !fm.fileExists(atPath: folder.path), "a second Mac starts empty, with no iCloud folder yet")
        _ = round(syncB)
        check(b.urls.isEmpty && fm.fileExists(atPath: syncB.file.path), "an empty Mac makes the file and takes nothing")
        clockA = 200
        a.addGroup("Sync group")
        check(round(syncA) == .merged(local: false, file: true), "this Mac writes its favorites to the file")
        check(round(syncB) == .merged(local: true, file: false) && b.urls == a.urls && b.data.liveGroups.map(\.name) == a.data.liveGroups.map(\.name),
              "the other Mac gets the favorites, the groups and their order")
        // concurrent edits: the newer change of each favorite wins, edits of different ones both stay
        clockA = 300; clockB = 310
        a.setColor(dirs[0], .green)
        b.setColor(dirs[0], .blue)
        a.pin(dirs[3].appendingPathComponent("x-on-a"))
        b.pin(dirs[3].appendingPathComponent("x-on-b"))
        _ = round(syncA); _ = round(syncB); _ = round(syncA)
        check(a.color(of: dirs[0]) == .blue && b.color(of: dirs[0]) == .blue, "of two edits to one favorite the newer one wins on both Macs")
        check(a.data.normalized == b.data.normalized && a.urls.count == b.urls.count, "both Macs end with the same favorites")
        check(a.isPinned(dirs[3].appendingPathComponent("x-on-b")) && b.isPinned(dirs[3].appendingPathComponent("x-on-a")), "edits to different favorites all stay")
        // an unpin travels; a newer edit elsewhere beats an older unpin
        clockA = 400; clockB = 410
        a.unpin(dirs[2])
        b.setColor(dirs[2], .purple)
        _ = round(syncA); _ = round(syncB); _ = round(syncA)
        check(a.isPinned(dirs[2]) && b.isPinned(dirs[2]) && a.color(of: dirs[2]) == .purple, "a newer colour beats an older unpin")
        clockA = 500
        a.unpin(dirs[0])
        _ = round(syncA); _ = round(syncB)
        check(!b.isPinned(dirs[0]), "an unpin on one Mac reaches the other")
        // the file missing, the folder missing, iCloud missing: nothing is taken away here
        let before = a.data
        try? fm.removeItem(at: syncA.file)
        check(round(syncA) == .merged(local: false, file: true) && a.data == before && fm.fileExists(atPath: syncA.file.path), "a missing file keeps this Mac's favorites and is made again")
        try? fm.removeItem(at: folder)
        check(round(syncA) == .merged(local: false, file: true) && a.data == before, "a missing iCloud folder is made again")
        let lost = FavoritesSync(store: a, folder: root.appendingPathComponent("no-icloud/rustyfiles"))
        check(round(lost) == .noICloud && a.data == before && !fm.fileExists(atPath: root.appendingPathComponent("no-icloud").path), "no iCloud Drive: nothing changes and nothing is made")
        // a file that isn't a favorites file is left alone and nothing here is lost
        try? Data("{ not json".utf8).write(to: syncA.file)
        check(round(syncA) == .unreadable && a.data == before && (try? String(contentsOf: syncA.file, encoding: .utf8)) == "{ not json", "a broken file keeps this Mac's favorites and stays as it is")
        try? Data("[1, 2]".utf8).write(to: syncA.file)
        check(round(syncA) == .unreadable && a.data == before, "a file of the wrong shape counts as unreadable")
        try? Data("{}".utf8).write(to: syncA.file)
        check(round(syncA) == .merged(local: false, file: true) && a.data.normalized == before.normalized, "an empty favorites file takes nothing away and gets this Mac's favorites")
        // a file that iCloud keeps only in the cloud ("dataless") is never read, and so never waited for:
        // it is asked for, the Mac's favorites stay, the file stays; once it is here it is read
        try? Data("{ not json".utf8).write(to: syncA.file)
        let atRest = a.data
        let dataless = FavoritesSync(store: a, folder: folder, hasContents: { _ in false })
        check(round(dataless) == .downloading && a.data == atRest && (try? String(contentsOf: syncA.file, encoding: .utf8)) == "{ not json",
              "a file that is only in the cloud is asked for, not read, and nothing changes")
        check(round(syncA) == .unreadable, "the same file once it is here is read")
        try? Data("{}".utf8).write(to: syncA.file)
        _ = round(syncA)
        // a Mac whose clock runs slow still wins with its newer edit (stamps never go back past the record they change)
        var base = FavoritesData()
        base.pin("~/p", at: 10)
        var fast = base
        fast.unpin("~/p", at: 1000)
        var slow = fast
        slow.pin("~/p", at: 500)
        check(fast.merged(with: slow).favorite("~/p") != nil && slow.merged(with: fast).favorite("~/p") != nil, "a favorite pinned again on a slow clock beats the unpin before it")
        var tint = FavoritesData()
        tint.pin("~/p", at: 1000)
        var red = tint
        red.setColor("~/p", .red, at: 5000)
        var blue = red
        blue.setColor("~/p", .blue, at: 10)
        check(red.merged(with: blue).favorite("~/p")?.color == "blue", "a colour changed on a slow clock beats the colour before it")
        // two Macs that each made a group have the same order: moving a group still lands where asked
        var many = FavoritesData()
        many.groups = ["g1", "g2", "g3"].map { FavGroup(id: $0, name: $0, order: 1, stamp: 1) }
        many.moveGroup("g3", before: "g2", at: 5)
        check(many.liveGroups.map(\.id) == ["g1", "g3", "g2"], "groups with the same order are written out again when one moves")
        // clocks that differ: a deletion one Mac prunes is not written back and forth
        var clockP = 10_000_000.0, clockQ = 100.0
        let p = FavoritesStore(defaults: UserDefaults(suiteName: suites[2])!, home: root.path, usualPlaces: [])
        let q = FavoritesStore(defaults: UserDefaults(suiteName: suites[3])!, home: root.path, usualPlaces: [])
        p.now = { clockP += 1; return clockP }
        q.now = { clockQ += 1; return clockQ }
        let twoClouds = root.appendingPathComponent("icloud2/CloudDocs")
        try? fm.createDirectory(at: twoClouds, withIntermediateDirectories: true)
        let syncP = FavoritesSync(store: p, folder: twoClouds.appendingPathComponent("rustyfiles"))
        let syncQ = FavoritesSync(store: q, folder: twoClouds.appendingPathComponent("rustyfiles"))
        let gone = dirs[0].appendingPathComponent("gone")
        q.pin(gone)
        q.unpin(gone)
        _ = round(syncQ)
        _ = round(syncP)
        check(round(syncP) == .merged(local: false, file: false) && round(syncQ) == .merged(local: false, file: false),
              "a deletion that a Mac with a fast clock would prune is not written back and forth")
        func tombstones(_ s: FavoritesSync) -> Int { ((try? JSONDecoder().decode(FavoritesData.self, from: Data(contentsOf: s.file)))?.items ?? []).filter(\.deleted).count }
        check(tombstones(syncP) == 1, "a file that needs no write keeps its deletions")
        p.pin(dirs[1])
        _ = round(syncP); _ = round(syncQ); _ = round(syncP)
        check(round(syncP) == .merged(local: false, file: false) && round(syncQ) == .merged(local: false, file: false) && p.urls.count == 1 && q.urls.count == 1,
              "after an edit the two Macs settle with the same favorites and stay quiet")
        // sync turned off while a round is being read: it neither merges nor writes, and starts no other
        let stopCloud = root.appendingPathComponent("icloud3/CloudDocs")
        try? fm.createDirectory(at: stopCloud, withIntermediateDirectories: true)
        let stopped = FavoritesSync(store: p, folder: stopCloud.appendingPathComponent("rustyfiles"))
        var stoppedAnswer: FavoritesSync.Outcome?
        stopped.sync { stoppedAnswer = $0 }
        stopped.sync()
        stopped.stop()
        let wait = Date().addingTimeInterval(1)
        while Date() < wait { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        check(stoppedAnswer == .failed("stopped") && !fm.fileExists(atPath: stopped.file.path), "a round under way when sync is turned off writes nothing")
        // deletions nobody can still be waiting for are dropped
        var old = FavoritesData()
        old.pin("~/old", at: 1)
        old.unpin("~/old", at: 2)
        old.pin("~/new", at: 3)
        check(old.pruned(before: 10).items.map(\.path) == ["~/new"] && old.pruned(before: 0).items.count == 2, "old deletions are forgotten, newer ones kept")
        // equal stamps (both Macs migrated at 0) settle the same way on both
        var x = FavoritesData(), y = FavoritesData()
        x.pin("~/same", group: FavGroup.defaultID, at: 0)
        y.pin("~/same", group: FavGroup.defaultID, at: 0)
        y.setColor("~/same", .red, at: 0)
        check(x.merged(with: y) == y.merged(with: x), "equal stamps give the same result on either side")

        // sessions: old ones still read; tabs, dual panes and the layout round-trip and restore
        let old1 = try? JSONDecoder().decode(NamedSessions.Saved.self, from: Data(#"{"name":"x","tabs":["/tmp"],"active":0}"#.utf8))
        check(old1?.rights == nil && old1?.layout == nil && old1?.tabs == ["/tmp"], "a session saved before dual panes still reads")
        let wc = BrowserWindowController(url: dirs[0])
        let layout = WindowLayout(frame: NSStringFromRect(NSRect(x: 120, y: 120, width: 900, height: 620)), paneShare: 0.3, sidebarWidth: 222, sidebarShown: false)
        wc.restore([dirs[0].path, "/nonexistent-folder", dirs[1].path], active: 2, rights: [dirs[2].path, "", dirs[3].path], rightActive: true, layout: layout)
        check(wc.tabAddresses == [dirs[0].path, dirs[1].path] && wc.activeTab == 1, "a restored session keeps its tabs, passing over a folder that is gone")
        check(wc.tabRights == [dirs[2].path, dirs[3].path] && wc.isDualPane && wc.rightPaneActive, "a restored session brings back both panes of a dual pane")
        let got = wc.windowLayout
        check(got.frame == layout.frame && got.paneShare == 0.3 && got.sidebarWidth == 222 && got.sidebarShown == false, "a restored session brings back the window's place, sidebar and split")
        let saved = NamedSessions.Saved(name: "t", tabs: wc.tabAddresses, active: wc.activeTab, rights: wc.tabRights, rightActive: true, layout: got)
        let again = try? JSONDecoder().decode(NamedSessions.Saved.self, from: JSONEncoder().encode(saved))
        check(again?.rights == saved.rights && again?.layout == got && again?.rightActive == true, "a session with panes and layout reads back as it was saved")
        // switching tabs doesn't start a first load again while it runs
        wc.restore([dirs[0].path, dirs[1].path], active: 0)
        check(wc.tabLoadCounts == [1, 0], "a restored background tab isn't listed until it is shown")
        wc.selectNextTab(nil); wc.selectPreviousTab(nil); wc.selectNextTab(nil)
        check(wc.tabLoadCounts == [1, 1], "switching away from a tab whose first listing is under way doesn't start it again")
        wc.close()
        // a tab on an archive that wants a password, left before it was listed, is listed again when shown (not blank)
        let sevenZip = "/opt/homebrew/bin/7zz"
        if fm.isExecutableFile(atPath: sevenZip) {
            let locked = work.appendingPathComponent("locked.7z"), secret = work.appendingPathComponent("secret.txt")
            fm.createFile(atPath: secret.path, contents: Data("s".utf8))
            let zipper = Process()
            zipper.executableURL = URL(fileURLWithPath: sevenZip)
            zipper.arguments = ["a", "-ppw", "-mhe=on", locked.path, secret.path]
            zipper.standardOutput = FileHandle.nullDevice
            try? zipper.run()
            zipper.waitUntilExit()
            let w = BrowserWindowController(url: dirs[0])
            w.openTab(locked, activate: false)
            w.selectNextTab(nil); w.selectPreviousTab(nil)
            let end = Date().addingTimeInterval(4)
            while w.tabsNeedingListing != [false, true], Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
            check(w.tabsNeedingListing == [false, true], "a tab on a password-protected archive that was left before it was listed waits to be listed")
            w.close()
        }
        // a group opened in tabs keeps its order, whether new tabs take over or not
        let switching = UserDefaults.standard.object(forKey: "switchToNewTab")
        for takesOver in [true, false] {
            UserDefaults.standard.set(takesOver, forKey: "switchToNewTab")
            let w = BrowserWindowController(url: dirs[0])
            w.openTabs([dirs[1], dirs[2], dirs[3]])
            check(w.tabAddresses == [dirs[0].path, dirs[1].path, dirs[2].path, dirs[3].path], "several tabs open in the order given (new tabs take over: \(takesOver))")
            w.close()
        }
        if let switching { UserDefaults.standard.set(switching, forKey: "switchToNewTab") } else { UserDefaults.standard.removeObject(forKey: "switchToNewTab") }

        // the palette: Open with for the selected files, favorites with their group
        let note = work.appendingPathComponent("note.txt")
        fm.createFile(atPath: note.path, contents: Data("hi".utf8))
        let opens = CommandPalette.openWithEntries([note])
        check(!opens.isEmpty && opens.allSatisfy { $0.title.hasPrefix("Open with") && $0.detail == "note.txt" } && opens.last?.title == "Open with Other…", "the palette offers Open with for a selected file")
        let defaults = opens.filter { $0.hint == "(default)" }
        check(defaults.count <= 1 && (defaults.isEmpty || opens.first?.hint == "(default)"), "the app that opens it by default comes first")
        check(opens.dropLast().contains { $0.title == "Open with TextEdit" && $0.image != nil }, "an app's own icon stands in its Open with row")
        check(CommandPalette.openWithEntries([work]).isEmpty && CommandPalette.openWithEntries([]).isEmpty, "no Open with for a folder or for nothing selected")
        a.pin(dirs[3])
        let gid = a.addGroup("Palette group")
        a.move(dirs[3], to: gid, before: nil)
        a.move(dirs[2], to: gid, before: nil)
        a.move(dirs[1], to: gid, before: nil)
        var went: URL?, tabbed: [URL] = []
        let favs = CommandPalette.favoriteEntries(a, go: { went = $0 }, openTabs: { tabbed = $0 })
        check(favs.contains { $0.title == "d" && $0.detail.hasPrefix("Palette group › ") }, "the palette lists a favorite under its group's name")
        favs.first { $0.title == "Open group “Palette group” in tabs" }?.run()
        favs.first { $0.title == "d" }?.run()
        check(tabbed.map(\.path) == [dirs[3].path, dirs[2].path, dirs[1].path] && went?.path == dirs[3].path, "the palette opens a favorite, and a group in tabs in the group's order")
    }
}
