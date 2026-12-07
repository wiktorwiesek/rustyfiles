import AppKit

/// Development aid (RF_SELFTEST): the file operation engine and its undo, run for real in a
/// scratch folder, each step checked; prints PASS or FAIL lines and quits.
@MainActor
enum SelfTest {
    private static var failures = 0

    static func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS " : "FAIL ") + what)
        fflush(stdout)
        if !ok { failures += 1 }
    }

    private static func finish(_ root: URL) {
        // (the History file's last write must land before its folder goes)
        FileUndo.shared.history.flush()
        // whatever the test sent to the real Trash goes again, by exact path, and nothing else
        let leftBehind = TrashBin.removeRecorded()
        if leftBehind > 0 { print("INFO \(leftBehind) items sent to the Trash were no longer there (undone or put back), nothing else was touched") }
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
            "Application Support/\(id)", "Application Support/RF Test App", "Caches/\(id)",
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
            // the executable's name says nothing: every channel of an app has the same one
            "Caches/RFTestApp",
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
        check(info.bundleID == id && info.name == "RF Test App" && info.folderNames == ["RF Test App"], "the app's identifier and folder names are read from its Info.plist")
        info.team = team
        let found = AppFinder.find(info, roots: roots)
        let got = relative(found)
        let want = Set(mine + ["sys:Application Support/\(id)", "sys:Preferences/\(id).plist"])
        check(found.first?.isApp == true && found.first?.url == target, "the app itself comes first")
        check(got == want, "the finder proposes exactly the app's own items (missing: \(want.subtracting(got).sorted()), extra: \(got.subtracting(want).sorted()))")
        check(found.filter { $0.flag == .admin && !$0.isApp }.count == 2 && found.filter { !$0.disabled }.count == 1 + mine.count,
              "items in /Library need an administrator, the user's own do not")
        let byName: Set<String> = ["Application Support/RF Test App", "Logs/RF Test App"]
        let ticked = relative(found.filter(\.ticked))
        check(ticked == Set(mine).subtracting(byName) && found.filter(\.ticked).contains { $0.isApp }, "what was found by a name only is not ticked (\(ticked.symmetricDifference(Set(mine).subtracting(byName)).sorted()))")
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

        // another copy of the app that stays: what the copies may share is offered unticked
        let copy = root.appendingPathComponent("apps2/RF Test App.app")
        try? fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.copyItem(at: target, to: copy)
        let sameName = root.appendingPathComponent("apps2/Other.app")
        try? fm.createDirectory(at: sameName.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        ([ "CFBundleIdentifier": "com.example.other", "CFBundleName": "RF Test App" ] as NSDictionary).write(to: sameName.appendingPathComponent("Contents/Info.plist"), atomically: true)
        let unrelated = app("Unrelated", id: "com.example.unrelated", name: "Unrelated Thing", exe: "Unrelated")
        let candidates = [target, copy, sameName, unrelated, shortApp]
        let sibs = AppFinder.siblings(of: info, among: candidates, excluding: [])
        check(Set(sibs.map(\.url.lastPathComponent)) == ["RF Test App.app", "Other.app"] && !sibs.contains { $0.url == target }, "other copies are found by identifier and by name, not the app itself or strangers")
        check(AppFinder.siblings(of: info, among: candidates, excluding: [AppFinder.canonical(copy), AppFinder.canonical(sameName)]).isEmpty, "copies that are deleted too do not count")
        let withCopy = AppFinder.find(info, roots: roots, siblings: sibs.filter { $0.url == copy })
        check(withCopy.filter(\.ticked).count == 1 && withCopy.filter { $0.flag == .shared }.count == mine.count, "with another copy installed nothing but the app is ticked")
        let withName = AppFinder.find(info, roots: roots, siblings: sibs.filter { $0.url == sameName })
        check(Set(withName.filter { $0.flag == .shared }.map { $0.url.lastPathComponent }) == ["RF Test App"] && withName.filter { $0.flag == .nameOnly }.isEmpty
              && withName.filter(\.ticked).count == 1 + mine.count - 2, "a stranger sharing only the name makes the name's folders shared, not the identifier's")

        // a running copy that stays does not block deleting another; the app's own path and its translocated copy do
        check(AppFinder.runsFromApp(target, app: target, keeping: [copy]), "a process running from the app's own path is in the way")
        check(!AppFinder.runsFromApp(copy, app: target, keeping: [copy]), "a process of a copy that stays is not in the way")
        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/0A1B2C3D/d/RF Test App.app")
        check(AppFinder.runsFromApp(translocated, app: target, keeping: [copy]), "a translocated copy of the app is in the way")
        check(!AppFinder.runsFromApp(URL(fileURLWithPath: "/Applications/Other Thing.app"), app: target, keeping: [copy]) && !AppFinder.runsFromApp(URL(fileURLWithPath: "/private/var/x/AppTranslocation/1/d/Other.app"), app: target, keeping: []),
              "a process from another place or another translocated app is not")

        // two selected apps that would offer the same item: it is listed once
        let copyInfo = { var i = AppInfo.read(copy); i.team = team; return i }()
        let twin = AppFinder.dedupe([AppReport(info: info, items: found), AppReport(info: copyInfo, items: AppFinder.find(copyInfo, roots: roots))])
        let twinPaths = twin.flatMap { $0.items.map(\.url.path) }
        check(Set(twinPaths).count == twinPaths.count && twin[0].items.count == found.count && twin[1].items.count == 1, "an item two apps share is listed once, under the first")

        // names keep their case when a folder can't be listed and the items are looked up one by one
        let id3 = "com.example.RFMixed"
        let mixed = app("RF Mixed", id: id3, name: "RF Mixed", exe: "RFMixed")
        let lib3 = root.appendingPathComponent("lib3")
        make("Containers/\(id3)", in: lib3)
        make("Preferences/\(id3).plist", in: lib3, file: true)
        for d in ["Containers", "Preferences"] { chmod(lib3.appendingPathComponent(d).path, 0o111) }
        let mixedFound = Set(AppFinder.find(AppInfo.read(mixed), roots: AppFinder.Roots(user: lib3, system: sys)).filter { !$0.isApp }.map(\.url.lastPathComponent))
        for d in ["Containers", "Preferences"] { chmod(lib3.appendingPathComponent(d).path, 0o755) }
        check(mixedFound == [id3, id3 + ".plist"], "items looked up without a listing keep the identifier's case (\(mixedFound.sorted()))")

        // an app that can't be moved keeps its leftovers: they are blocked, and the Trash step leaves them
        let lockedDir = root.appendingPathComponent("lockedapps")
        let locked = app("Locked App", id: "com.example.locked", name: "Locked App", exe: "LockedApp")
        try? fm.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        try? fm.moveItem(at: locked, to: lockedDir.appendingPathComponent("Locked App.app"))
        let lockedApp = lockedDir.appendingPathComponent("Locked App.app")
        make("Caches/com.example.locked", in: lib)
        make("Preferences/com.example.locked.plist", in: lib, file: true)
        chmod(lockedDir.path, 0o555)
        let lockedFound = AppFinder.find(AppInfo.read(lockedApp), roots: roots)
        check(lockedFound.first?.flag == .admin && lockedFound.dropFirst().count == 2 && lockedFound.dropFirst().allSatisfy { $0.flag == .blocked }, "the leftovers of an app that can't be moved are blocked")
        let lockedResult = AppDeleter.trash(TrashPlan(others: [], apps: [(app: lockedApp, leftovers: lockedFound.dropFirst().map(\.url))]))
        chmod(lockedDir.path, 0o755)
        check(lockedResult.failures.count == 1 && lockedResult.skipped.count == 2 && lockedResult.pairs.isEmpty
              && fm.fileExists(atPath: lockedApp.path) && lockedFound.dropFirst().allSatisfy { fm.fileExists(atPath: $0.url.path) }, "when the app fails to go, its leftovers are not touched")

        // sizes, then the Trash: the ticked items leave, the look-alikes stay, one undo brings them all back
        let sized = found.first { $0.url.lastPathComponent == id && $0.url.path.hasPrefix(lib.path) }
        check(sized.map { AppFinder.size(of: $0.url) > 0 } == true && AppFinder.size(of: target) >= 8000, "the sizes of items and of the app are worked out")
        let picked = found.filter { !$0.disabled }.map(\.url)
        let plan = TrashPlan(others: [], apps: [(app: target, leftovers: found.filter { !$0.disabled && !$0.isApp }.map(\.url))])
        let result = AppDeleter.trash(plan)
        FileUndo.shared.record(.movesSkippingTaken(result.pairs), title: String(localized: "Move to Trash"))
        check(result.failures.isEmpty && result.skipped.isEmpty && result.pairs.count == picked.count, "every ticked item goes to the Trash")
        check(picked.allSatisfy { !fm.fileExists(atPath: $0.path) }, "the moved items are gone from their places")
        check(decoys.allSatisfy { fm.fileExists(atPath: lib.appendingPathComponent($0).path) } && fm.fileExists(atPath: sys.appendingPathComponent("Application Support/\(id)").path),
              "the look-alikes and the administrator's items stay")
        FileUndo.shared.manager.undo()
        check(picked.allSatisfy { fm.fileExists(atPath: $0.path) }, "one undo brings the app and all its leftovers back")

        // the app starts again and recreates a folder before the undo: that one is reported and the rest still comes back
        let again = AppDeleter.trash(plan)
        FileUndo.shared.record(.movesSkippingTaken(again.pairs), title: String(localized: "Move to Trash"))
        let recreated = lib.appendingPathComponent("Caches/\(id)")
        make("Caches/\(id)", in: lib)
        try? fm.removeItem(at: recreated.appendingPathComponent("data.bin"))
        var skipped: [URL] = []
        FileUndo.shared.onSkipped = { skipped = $0 }
        FileUndo.shared.manager.undo()
        FileUndo.shared.onSkipped = nil
        let rest = picked.filter { $0.path != recreated.path }
        check(rest.allSatisfy { fm.fileExists(atPath: $0.path) }, "an undo with one place taken still brings back everything else")
        check(skipped.map(\.path) == [recreated.path] && !fm.fileExists(atPath: recreated.appendingPathComponent("data.bin").path), "the item whose place was taken is reported and left in the Trash")
        if let t = again.pairs.first(where: { $0.to.path == recreated.path })?.from { try? fm.removeItem(at: t) }
        FileUndo.shared.manager.redo()
        check(rest.allSatisfy { !fm.fileExists(atPath: $0.path) }, "a redo sends back to the Trash what the undo brought back")
        FileUndo.shared.manager.undo()
        check(rest.allSatisfy { fm.fileExists(atPath: $0.path) }, "and the undo again returns them")
    }

    static func run() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("rf-selftest-\(UUID().uuidString)")
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        try? fm.createDirectory(at: a.appendingPathComponent("folder/inner"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: b, withIntermediateDirectories: true)
        try? Data(repeating: 7, count: 3_000_000).write(to: a.appendingPathComponent("big.bin"))
        try? "hello".write(to: a.appendingPathComponent("folder/inner/note.txt"), atomically: true, encoding: .utf8)
        TrashBin.recording = true
        // the History file goes in the scratch folder too, before anything records into it
        setenv("RF_HISTORY", root.appendingPathComponent("history.json").path, 1)
        let um = FileUndo.shared.manager
        // what the self-test logs goes to its own file, and a transfer that has to ask answers Stop (as it always did)
        Log.url = root.appendingPathComponent("rustyfiles.log")
        Transfer.prompts = ScriptedPrompts()
        // RF_PREVIEWS_ONLY (development): just the rich previews' checks
        if ProcessInfo.processInfo.environment["RF_PREVIEWS_ONLY"]?.isEmpty == false {
            PreviewsSelfTest.run(in: root, check: check)
            return finish(root)
        }

        RenameSelfTest.run(root: root, check: check)
        HistorySelfTest.run(root: root, check: check)
        SelectSearchTest.run(check)
        IndexSelfTest.run(root: root, check: check)
        ViewsSelfTest.run(root: root, check)

        check(AppSettings.normalizedPackageExtension(" .APP ") == "app" && AppSettings.normalizedPackageExtension("xcodeproj") == "xcodeproj",
              "package extension entries normalize case and accept an optional leading dot")
        check([" ", ".", "..app", "bad/path", "app, bundle"].allSatisfy { AppSettings.normalizedPackageExtension($0) == nil },
              "package extension entries reject empty input, paths and multiple extensions")
        check(Set(["app", "framework", "xcodeproj"]).isSubset(of: Set(AppSettings.defaultPackageExtensions)),
              "default package extensions cover apps, frameworks and Xcode projects")
        check(ItemDisplay.isPackageDirectory(named: "Demo.app", extraExtensions: []),
              "system package types are recognized with an empty extra list")
        let custom = "Demo.RFSELFTESTBUNDLE"
        check(!ItemDisplay.isPackageDirectory(named: custom, extraExtensions: [])
                  && ItemDisplay.isPackageDirectory(named: custom, extraExtensions: ["rfselftestbundle"])
                  && !ItemDisplay.isPackageDirectory(named: custom, extraExtensions: []),
              "custom extensions supplement rather than alter the cached system result")

        let tileItem = TileItem()
        tileItem.tile.hoverPoint = NSPoint(x: 10, y: 10)
        tileItem.tile.hovered = true
        tileItem.prepareForReuse()
        check(!tileItem.tile.hovered && tileItem.tile.hoverPoint == nil, "a reused grid tile forgets the old item's hover")
        // a press beside an item's picture / icon and short name is on empty space: a drag there draws a selection box
        let grabTile = TileItem().tile
        grabTile.label.stringValue = "a.txt"
        grabTile.frame = NSRect(origin: .zero, size: ViewMode.tiles.cellSize)
        grabTile.layoutSubtreeIfNeeded()
        let tg = grabTile.grabRect, textY = grabTile.label.frame.minY + 4
        check(tg.contains(NSPoint(x: grabTile.picture.frame.midX, y: grabTile.picture.frame.midY))
                  && tg.contains(NSPoint(x: grabTile.label.frame.midX, y: textY))
                  && !tg.contains(NSPoint(x: grabTile.bounds.maxX - 2, y: textY))
                  && !tg.contains(NSPoint(x: grabTile.bounds.midX, y: grabTile.bounds.maxY - 2)),
              "a grid tile is taken hold of on its picture and name, not beside them (\(tg) in \(grabTile.bounds))")
        let grabCell = NameCellView(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        grabCell.textField?.stringValue = "a.txt"
        grabCell.layoutSubtreeIfNeeded()
        let cg = grabCell.grabRect, rowY = grabCell.bounds.midY
        check(cg.contains(NSPoint(x: grabCell.imageView?.frame.midX ?? 0, y: rowY)) && cg.contains(NSPoint(x: (grabCell.textField?.frame.minX ?? 0) + 6, y: rowY))
                  && !cg.contains(NSPoint(x: 250, y: rowY)),
              "a list row is taken hold of on its icon and name, not on the rest of the row (\(cg))")
        let onName = NSPoint(x: (grabCell.textField?.frame.minX ?? 0) + 6, y: rowY), beside = NSPoint(x: 250, y: rowY)
        check(SelectionMarquee.startsBox(onItem: false, selected: false, grab: nil, at: beside),
              "a press on no item starts a selection box")
        check(SelectionMarquee.startsBox(onItem: true, selected: false, grab: cg, at: beside),
              "a press on an unselected row beside its name starts a selection box")
        check(!SelectionMarquee.startsBox(onItem: true, selected: false, grab: cg, at: onName),
              "a press on an unselected row's name takes hold of the item")
        check(!SelectionMarquee.startsBox(onItem: true, selected: true, grab: cg, at: beside),
              "a press anywhere on a selected row takes hold of the selection")
        check(!SelectionMarquee.startsBox(onItem: true, selected: false, grab: nil, at: beside),
              "a row with no name cell to measure is taken hold of anywhere")

        appDeleterChecks(root)
        // 0-. Finder comments, quick text edit, folder item counts
        PreviewMetaSelfTest.run(in: root, check: check)
        PreviewsSelfTest.run(in: root, check: check)
        favorites(root)
        var crc = CRC32()
        crc.update(Data("123456789".utf8))
        check(crc.value == 0xCBF4_3926, "CRC32 gives the standard check value")
        check(PropertiesWindow.normalizedHash(" 0xAB-CD:ef 12 ") == "abcdef12", "a pasted hash is compared without spaces, dashes and 0x")
        let sample = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <DL><p>
                <DT><H3 ADD_DATE="1" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
                <DL><p>
                    <DT><A HREF="file:///Users/me/My%20Folder" ICON="data:x">My Folder</A>
                    <DT><H3>More</H3>
                    <DL><p>
                        <DT><A HREF="https://example.com/a?b=1&amp;c=2">Web &amp; more</A>
                    </DL><p>
                </DL><p>
                <DT><A HREF="file:///Applications">Apps</A>
            </DL><p>
            """
        let marks = Bookmarks.parse(sample)
        check(marks == [
            .link(name: "My Folder", target: "/Users/me/My Folder"),
            .folder(name: "More", children: [.link(name: "Web & more", target: "https://example.com/a?b=1&c=2")]),
            .link(name: "Apps", target: "/Applications"),
        ], "a browser's bookmark file is read, its toolbar folder first")
        check(Bookmarks.parse(Bookmarks.toHTML(marks)) == marks, "the bookmarks bar is written as a bookmark file that reads back the same")
        check(GitRepo.isValidBranchName("feature/new-look") && !GitRepo.isValidBranchName("bad name")
              && !GitRepo.isValidBranchName("a..b") && !GitRepo.isValidBranchName("-x") && !GitRepo.isValidBranchName("x.lock"),
              "a branch name is checked as git does")
        let tagged: [String: Set<String>] = ["red": ["/a", "/b"], "work": ["/b", "/c"], "done": ["/c"]]
        let tq = { (q: String) in TagQuery.eval(TagQuery.parse(TagQuery.expression(q) ?? ""), with: { tagged[$0] ?? [] }, all: { ["/a", "/b", "/c"] }) }
        check(tq("tag:red AND work") == ["/b"] && tq("tag:red OR work NOT done") == ["/a", "/b"] && tq("etiket:değil done") == ["/a", "/b"],
              "tag searches with AND, OR and NOT read left to right")
        let held = root.appendingPathComponent("held.txt")
        try? "x".write(to: held, atomically: true, encoding: .utf8)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        holder.arguments = ["-f", held.path]
        holder.standardOutput = FileHandle.nullDevice
        try? holder.run()
        Thread.sleep(forTimeInterval: 0.3)
        check(Lockers.holders([held]).contains { $0.pid == holder.processIdentifier }, "\"Programs using it\" finds a program that has the file open")
        holder.terminate()
        let qa = QuickCommands.arguments("--open \"two words\" {selection} -C {folder}", folder: URL(fileURLWithPath: "/tmp/d"),
                                         selection: [URL(fileURLWithPath: "/a b"), URL(fileURLWithPath: "/c")])
        check((try? qa.get()) == ["--open", "two words", "/a b", "/c", "-C", "/tmp/d"], "a command's arguments get the folder and the selection")
        if case .failure(.noSelection) = QuickCommands.arguments("{selection}", folder: nil, selection: []) {
            check(true, "a command that needs a selection says so when there is none")
        } else { check(false, "a command that needs a selection says so when there is none") }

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
        MacDevSelfTest.run(root, check)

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

        // 0c. a full folder keeps room under its last row whose right click opens the
        // folder's own menu (Open in Terminal…): the inset below the document
        let room = SwipeScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        room.documentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
        room.automaticallyAdjustsContentInsets = false
        room.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4 + FileListController.tailRoom, right: 0)
        let roomWin = NSWindow(contentRect: room.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        roomWin.contentView = room
        room.contentView.scroll(to: NSPoint(x: 0, y: 2000 - 300 + 4 + FileListController.tailRoom))
        room.reflectScrolledClipView(room.contentView)
        let below = room.hitTest(NSPoint(x: 200, y: 20))
        check(below != nil && below !== room.documentView, "the room under the last row is not a row (\(String(describing: below)))")
        let marker = NSMenu(title: "folder")
        room.emptyMenu = { marker }
        let click = NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 200, y: 20), modifierFlags: [], timestamp: 0,
            windowNumber: roomWin.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        check(click.map { room.menu(for: $0) === marker } ?? false, "a right click there opens the folder's menu")
        // 0d. light mode contrast and glass appearance (issue 682): active tabs, lenses and option
        // labels stay readable in light mode across Liquid Glass, Translucent and Solid materials
        do {
            let d = UserDefaults.standard
            let savedMaterial = d.object(forKey: "material")
            let savedWash = d.object(forKey: "surfaceWash")
            let savedAccent = d.object(forKey: "accent")
            defer {
                if let savedMaterial { d.set(savedMaterial, forKey: "material") } else { d.removeObject(forKey: "material") }
                if let savedWash { d.set(savedWash, forKey: "surfaceWash") } else { d.removeObject(forKey: "surfaceWash") }
                if let savedAccent { d.set(savedAccent, forKey: "accent") } else { d.removeObject(forKey: "accent") }
                Palette.invalidate()
            }
            d.set(50, forKey: "surfaceWash")
            d.set("", forKey: "accent")
            let lightHost = NSView()
            lightHost.appearance = NSAppearance(named: .aqua)
            let darkHost = NSView()
            darkHost.appearance = NSAppearance(named: .darkAqua)
            let darkWallpaper = Palette.hex(0x1E1E1E)
            let whiteBg = Palette.hex(0xFFFFFF)

            for mat in AppSettings.Material.allCases {
                d.set(mat.rawValue, forKey: "material")
                Palette.invalidate()
                let p = Palette.of(lightHost)
                check(!p.dark, "aqua view resolves light palette (\(mat.rawValue))")
                let baseBg: NSColor
                switch mat {
                case .glass:
                    baseBg = Palette.composite(p.windowBg, over: darkWallpaper)
                case .finder:
                    baseBg = Palette.hex(0xE6E6E6)
                case .solid:
                    baseBg = Palette.composite(p.windowBg, over: darkWallpaper)
                }
                let contentSurface = Palette.composite(p.contentBg, over: baseBg)
                let tabSurface = Palette.composite(mat == .glass ? p.tabActive.withAlphaComponent(0.65) : p.tabActive, over: baseBg)
                check(Palette.contrastRatio(p.text, over: tabSurface) >= 7.0, "light active tab text contrast (\(mat.rawValue))")
                check(Palette.contrastRatio(p.text, over: contentSurface) >= 7.0, "light option title contrast (\(mat.rawValue))")
                check(Palette.contrastRatio(p.textSecondary, over: contentSurface) >= 4.5, "light option detail contrast (\(mat.rawValue))")
                check(Palette.contrastRatio(p.textTertiary, over: whiteBg) >= 4.5, "light tertiary label contrast on white (\(mat.rawValue))")
            }

            d.set("glass", forKey: "material")
            Palette.invalidate()
            for hex in AppSettings.swatches {
                d.set(String(format: "#%06X", hex), forKey: "accent")
                Palette.invalidate()
                let p = Palette.of(lightHost)
                check(Palette.contrastRatio(p.accentText, over: p.accent) >= 4.5, String(format: "light accentText contrast on #%06X", hex))
            }

            let lightLens = LensView(cornerRadius: 8)
            lightLens.appearance = NSAppearance(named: .aqua)
            lightLens.applyAppearance()
            let darkLens = LensView(cornerRadius: 8)
            darkLens.appearance = NSAppearance(named: .darkAqua)
            darkLens.applyAppearance()
            check(lightLens.style == .regular, "light lens uses frosted regular glass")
            check(darkLens.style == .clear, "dark lens keeps clear glass")
            check(Palette.of(darkHost).dark, "darkAqua view resolves dark palette")
        }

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
                                unreadable(root) { links(root) { inside(root) { conflicts(root) { failures(root) { safety(root) { queue(root) { log(root) { SelectSearchTest.runSpotlight(check) { windowChecks(root) { finish(root) } } } } } } } } } }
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

    /// 14. a folder can't be put inside itself by another spelling of the way in (issue 759):
    /// through a link to its own subfolder, or in other letter case on a disk that ignores it.
    private static func inside(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let box = root.appendingPathComponent("Box"), sub = box.appendingPathComponent("sub")
        let link = root.appendingPathComponent("to-sub"), other = root.appendingPathComponent("box/sub")
        try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
        fm.createFile(atPath: box.appendingPathComponent("f.txt").path, contents: Data("f".utf8))
        try? fm.createSymbolicLink(at: link, withDestinationURL: sub)
        let caseless = fm.fileExists(atPath: other.path)
        var done1 = false, done2 = false
        Transfer(.copy, [box], into: link).start(window: nil) { _ in done1 = true }
        if caseless { Transfer(.copy, [box], into: other).start(window: nil) { _ in done2 = true } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            check(!done1 && !fm.fileExists(atPath: sub.appendingPathComponent("Box").path),
                  "a copy into a link to its own subfolder is refused")
            if caseless {
                check(!done2 && !fm.fileExists(atPath: sub.appendingPathComponent("Box").path),
                      "a copy into its own subfolder in other letter case is refused")
            }
            check((try? FileOps.paste([box], into: link, move: false)) == nil
                  && !fm.fileExists(atPath: sub.appendingPathComponent("Box").path),
                  "a paste into a link to its own subfolder is refused")
            if caseless {
                check((try? FileOps.paste([box], into: other, move: false)) == nil
                      && !fm.fileExists(atPath: sub.appendingPathComponent("Box").path),
                      "a paste into its own subfolder in other letter case is refused")
            }
            let toBox = root.appendingPathComponent("to-box")
            try? fm.createSymbolicLink(at: toBox, withDestinationURL: box)
            let pasted = (try? FileOps.paste([toBox], into: sub, move: false))?.first
            check(pasted.flatMap { try? fm.destinationOfSymbolicLink(atPath: $0.path) } != nil,
                  "a link to a folder pastes into that folder as a link")
            // the same two ways in on exFAT, a disk without APFS's file identities of its own
            let image = root.appendingPathComponent("inside.dmg"), volume = root.appendingPathComponent("inside")
            guard hdiutil(["create", "-size", "8m", "-fs", "ExFAT", "-volname", "RFTEST3", image.path]),
                  hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path]) else {
                check(false, "a test exFAT image mounts")
                return done()
            }
            let xbox = volume.appendingPathComponent("Box"), xsub = xbox.appendingPathComponent("sub")
            let xlink = volume.appendingPathComponent("to-sub")
            try? fm.createDirectory(at: xsub, withIntermediateDirectories: true)
            fm.createFile(atPath: xbox.appendingPathComponent("f.txt").path, contents: Data("f".utf8))
            try? fm.createSymbolicLink(at: xlink, withDestinationURL: xsub)
            var xdone1 = false, xdone2 = false
            Transfer(.copy, [xbox], into: xlink).start(window: nil) { _ in xdone1 = true }
            Transfer(.copy, [xbox], into: volume.appendingPathComponent("box/sub")).start(window: nil) { _ in xdone2 = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                check(!xdone1 && !xdone2 && !fm.fileExists(atPath: xsub.appendingPathComponent("Box").path),
                      "on exFAT a copy into its own subfolder by a link or other letter case is refused")
                let vol = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
                check(vol.map { HomeView.freeBytes($0) > 0 } ?? false, "an exFAT disk's free space is not 0 (issue 758)")
                _ = hdiutil(["detach", volume.path])
                done()
            }
        }
    }
}
