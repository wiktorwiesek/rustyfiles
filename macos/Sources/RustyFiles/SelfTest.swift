import AppKit

/// Development aid (RF_SELFTEST): the file operation engine and its undo, run for real in a
/// scratch folder, each step checked; prints PASS or FAIL lines and quits.
@MainActor
enum SelfTest {
    private static var failures = 0

    static func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS " : "FAIL ") + what)
        if !ok { failures += 1 }
    }

    private static func finish(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    /// App Deleter: a fake app and a fake Library with what belongs to it and look-alikes that
    /// don't; the finder must offer exactly the first, and the Trash and its undo must work.
    private static func appDeleterChecks(_ root: URL) {
        let fm = FileManager.default
        let lib = root.appendingPathComponent("lib"), sys = root.appendingPathComponent("syslib")
        func make(_ rel: String, in base: URL, file: Bool = false) {
            let u = base.appendingPathComponent(rel)
            if file {
                try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(repeating: 1, count: 5000).write(to: u)
            } else {
                try? fm.createDirectory(at: u, withIntermediateDirectories: true)
                try? Data(repeating: 1, count: 5000).write(to: u.appendingPathComponent("data.bin"))
            }
        }
        func app(_ file: String, id: String, name: String, exe: String) -> URL {
            let a = root.appendingPathComponent("apps/\(file).app")
            try? fm.createDirectory(at: a.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleExecutable": exe]
            (plist as NSDictionary).write(to: a.appendingPathComponent("Contents/Info.plist"), atomically: true)
            try? Data(repeating: 2, count: 8000).write(to: a.appendingPathComponent("Contents/MacOS/\(exe)"))
            return a
        }
        let id = "com.example.rftestapp", team = "ABCDE12345"
        let target = app("RF Test App", id: id, name: "RF Test App", exe: "RFTestApp")
        let shortApp = app("Foo", id: "com.example.foo", name: "Foo", exe: "Foo")
        let apple = app("Fake Apple", id: "com.apple.faketool", name: "Fake Apple", exe: "FakeApple")

        let mine = [
            "Application Support/\(id)", "Application Support/RF Test App", "Caches/\(id)", "Caches/RFTestApp",
            "Logs/RF Test App", "Containers/Com.Example.RFTestApp", "Group Containers/\(team).\(id)",
            "Group Containers/group.\(id).shared", "Saved Application State/\(id).savedState", "HTTPStorages/\(id)",
            "HTTPStorages/\(id).binarycookies", "WebKit/\(id)", "Cookies/\(id).binarycookies", "Application Scripts/\(id)",
            "Caches/com.apple.nsurlsessiond/Downloads/\(id)", "Preferences/\(id).plist",
            "Preferences/ByHost/\(id).0A1B2C3D-0000-1111-2222-333344445555.plist", "LaunchAgents/\(id).helper.plist",
            "Caches/\(id).ShipIt", "Preferences/ByHost/\(id).ShipIt.0A1B2C3D-0000-1111-2222-333344445555.plist",
        ]
        let decoys = [
            "Application Support/\(id)2", "Application Support/RF Test", "Application Support/RF Test App Pro",
            "Application Support/com.example", "Caches/\(id).canary", "Logs/RFTest", "Containers/\(id)2",
            "Group Containers/\(team).shared", "Group Containers/\(team).Office", "Group Containers/ZZZZZ99999.\(id)",
            "Group Containers/group.\(id)2", "Saved Application State/\(id)2.savedState", "Preferences/\(id)2.plist",
            "Preferences/\(id).canary.plist", "Preferences/ByHost/\(id)2.0A1B2C3D-0000-1111-2222-333344445555.plist",
            "Preferences/ByHost/\(id).canary.0A1B2C3D-0000-1111-2222-333344445555.plist", "LaunchAgents/\(id)2.plist",
            "HTTPStorages/\(id)2", "WebKit/\(id)2", "Cookies/\(id)2.binarycookies", "Application Scripts/\(id)2",
            "Caches/com.apple.nsurlsessiond/Downloads/\(id)2",
            // the short app's folder is not matched by its 3-letter name
            "Application Support/Foo", "Caches/Foo", "Preferences/com.example.foo.plist",
        ]
        for m in mine + decoys { make(m, in: lib, file: m.hasSuffix(".plist") || m.hasSuffix(".binarycookies")) }
        make("Application Support/\(id)", in: sys)
        make("Preferences/\(id).plist", in: sys, file: true)
        make("Application Support/com.apple.faketool", in: lib)
        make("Preferences/com.apple.faketool.plist", in: lib, file: true)
        make("Application Support/Fake Apple", in: lib)
        let roots = AppFinder.Roots(user: lib, system: sys)

        func relative(_ items: [AppItem]) -> Set<String> {
            Set(items.filter { !$0.isApp }.map { i in
                let p = i.url.path
                return p.hasPrefix(lib.path + "/") ? String(p.dropFirst(lib.path.count + 1)) : "sys:" + String(p.dropFirst(sys.path.count + 1))
            })
        }
        var info = AppInfo.read(target)
        check(info.bundleID == id && info.name == "RF Test App" && info.folderNames == ["RF Test App", "RFTestApp"], "the app's identifier and folder names are read from its Info.plist")
        info.team = team
        let found = AppFinder.find(info, roots: roots)
        let got = relative(found)
        let want = Set(mine + ["sys:Application Support/\(id)", "sys:Preferences/\(id).plist"])
        check(found.first?.isApp == true && found.first?.url == target, "the app itself comes first")
        check(got == want, "the finder proposes exactly the app's own items (missing: \(want.subtracting(got).sorted()), extra: \(got.subtracting(want).sorted()))")
        check(found.filter { $0.needsAdmin && !$0.isApp }.count == 2 && found.filter { !$0.needsAdmin }.count == 1 + mine.count,
              "items in /Library need an administrator, the user's own do not")
        check(!got.contains("Group Containers/\(team).shared") && !got.contains("Application Support/RF Test"), "a look-alike group container or folder is left alone")

        var noTeam = info
        noTeam.team = nil
        check(!relative(AppFinder.find(noTeam, roots: roots)).contains("Group Containers/\(team).\(id)"), "without a team the team-prefixed group container is not claimed")
        let shortFound = relative(AppFinder.find(AppInfo.read(shortApp), roots: roots))
        check(shortFound == ["Preferences/com.example.foo.plist"], "a name under 4 characters matches nothing by name (\(shortFound.sorted()))")
        let appleFound = AppFinder.find(AppInfo.read(apple), roots: roots)
        check(appleFound.count == 1 && appleFound[0].isApp, "an Apple app is offered alone, never its system data")
        check(AppFinder.refusal(for: URL(fileURLWithPath: "/System/Applications/Calculator.app")) != nil
            && AppFinder.refusal(for: target) == nil, "an app inside /System is refused")
        check(AppFinder.groupBelongs("abcde12345.com.example.rftestapp", id: id, team: team.lowercased(), names: []) && !AppFinder.groupBelongs("abcde12345.office", id: id, team: team.lowercased(), names: []),
              "a group container is matched by its team and identifier only")

        // sizes, then the Trash: the ticked items leave, the look-alikes stay, one undo brings them all back
        let sized = found.first { $0.url.lastPathComponent == id && $0.url.path.hasPrefix(lib.path) }
        check(sized.map { AppFinder.size(of: $0.url) > 0 } == true && AppFinder.size(of: target) >= 8000, "the sizes of items and of the app are worked out")
        let picked = found.filter { !$0.needsAdmin }.map(\.url)
        let result = AppDeleter.trash(picked)
        FileUndo.shared.record(.moves(result.pairs), title: String(localized: "Move to Trash"))
        check(result.failures.isEmpty && result.pairs.count == picked.count, "every ticked item goes to the Trash")
        check(picked.allSatisfy { !fm.fileExists(atPath: $0.path) }, "the moved items are gone from their places")
        check(decoys.allSatisfy { fm.fileExists(atPath: lib.appendingPathComponent($0).path) } && fm.fileExists(atPath: sys.appendingPathComponent("Application Support/\(id)").path),
              "the look-alikes and the administrator's items stay")
        FileUndo.shared.manager.undo()
        check(picked.allSatisfy { fm.fileExists(atPath: $0.path) }, "one undo brings the app and all its leftovers back")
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

        RenameSelfTest.run(root: root, check: check)
        SelectSearchTest.run(check)

        let tileItem = TileItem()
        tileItem.tile.hoverPoint = NSPoint(x: 10, y: 10)
        tileItem.tile.hovered = true
        tileItem.prepareForReuse()
        check(!tileItem.tile.hovered && tileItem.tile.hoverPoint == nil, "a reused grid tile forgets the old item's hover")

        appDeleterChecks(root)
        // 0-. Finder comments, quick text edit, folder item counts
        PreviewMetaSelfTest.run(in: root, check: check)

        // 0. the Git look-up ends at the disk's root and finds a repository from inside it (issue 429)
        check(GitRepo.repoRoot(URL(fileURLWithPath: "/")) == nil, "no repository above the root")
        check(GitRepo.repoRoot(URL(string: "file:///../")!) == nil, "a URL above the root ends too")
        let repo = root.appendingPathComponent("repo")
        try? fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: repo.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        check(GitRepo.repoRoot(repo.appendingPathComponent("src/deep"))?.standardizedFileURL.path == repo.standardizedFileURL.path,
              "a folder in a repository finds its root")

        // 0a. Git staging and commits, file compare, and command-line tools (SelfTestDevTools.swift)
        devToolsChecks(root)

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
                                unreadable(root) { links(root) { conflicts(root) { failures(root) { queue(root) { log(root) { SelectSearchTest.runSpotlight(check) { finish(root) } } } } } } }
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

    /// 16. with "one at a time" on, transfers wait as cards, can be moved up and down and cancelled, and run in order.
    private static func queue(_ root: URL, then done: @escaping () -> Void) {
        Task { @MainActor in
            let fm = FileManager.default
            let was = UserDefaults.standard.object(forKey: "queueTransfers")
            AppSettings.queueTransfers = true
            let (s, d) = scene(root, "queue")
            var order: [String] = []
            @MainActor
            func start(_ name: String, paused: Bool = false) -> Transfer {
                put(s.appendingPathComponent(name), name)
                let t = Transfer(.copy, [s.appendingPathComponent(name)], into: d)
                t.paused = paused
                t.start(window: nil, finished: { _ in }, ended: { _ in order.append(name) })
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
