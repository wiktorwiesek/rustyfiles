import AppKit

/// Self-test (RF_SELFTEST) for History, git safety, the conflict diff and Finder's Put Back: everything on scratch
/// files in `root`; the History file is redirected there too.
@MainActor
enum HistorySelfTest {
    static func run(root: URL, check: (Bool, String) -> Void) {
        let base = root.appendingPathComponent("history-test")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        history(base, check)
        gitSafety(base, check)
        textDiff(base, check)
        putBack(base, check)
    }

    private static func put(_ url: URL, _ text: String = "x") {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func has(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: History

    private static func history(_ base: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let dir = base.appendingPathComponent("files"), file = base.appendingPathComponent("hist/history.json")
        check(FileUndo.shared.history.url?.path.hasPrefix(base.deletingLastPathComponent().path) == true, "history: the self-test's History file is in the scratch folder")

        // a rename, an App Deleter style batch, a copy, a group, and a merge's replaced item: all of them are kept
        let a = dir.appendingPathComponent("a.txt"), b = dir.appendingPathComponent("b.txt")
        put(a)
        try? fm.moveItem(at: a, to: b)
        let store = HistoryStore(url: file)
        let rename = store.add(.moves([(from: b, to: a)]), title: "Rename")
        let app1 = dir.appendingPathComponent("lib/one"), app2 = dir.appendingPathComponent("lib/two")
        put(app1); put(app2)
        let trashed1 = dir.appendingPathComponent(".Trash/one"), trashed2 = dir.appendingPathComponent(".Trash/two")
        try? fm.createDirectory(at: trashed1.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.moveItem(at: app1, to: trashed1)
        try? fm.moveItem(at: app2, to: trashed2)
        let appID = store.add(.movesSkippingTaken([(from: trashed1, to: app1), (from: trashed2, to: app2)]), title: "Move to Trash")
        let copy = dir.appendingPathComponent("copy of a.txt")
        put(copy)
        let copyID = store.add(.trash([copy]), title: "Copy")
        let folder = dir.appendingPathComponent("New folder"), inner = folder.appendingPathComponent("c.txt"), original = dir.appendingPathComponent("c.txt")
        put(inner)
        let groupID = store.add(.group([.moves([(from: inner, to: original)]), .trash([folder])]), title: "New Folder with Selection")
        store.flush()
        check(store.entries.map(\.title) == ["New Folder with Selection", "Copy", "Move to Trash", "Rename"], "history: operations are listed newest first")
        check(store.entries[3].detail == "a.txt → b.txt" && store.entries[2].detail.contains("→ Trash") && store.entries[1].detail == "New: copy of a.txt",
              "history: each entry says what it did (\(store.entries.map(\.detail)))")
        var mode: UInt16 = 0
        if let attrs = try? fm.attributesOfItem(atPath: file.path), let m = attrs[.posixPermissions] as? NSNumber { mode = m.uint16Value }
        check(mode == 0o600, "history: the file is readable by its owner only (\(String(mode, radix: 8)))")

        // a restart: a new store, and a new FileUndo, reading the file
        let again = HistoryStore(url: file)
        check(again.entries.map(\.id) == store.entries.map(\.id) && again.entries.map(\.title) == store.entries.map(\.title) && again.skippedWhenLoading == 0,
              "history: after a restart the same operations are there")
        func same(_ a: FileOp, _ b: FileOp?) -> Bool { b.map { (a.json() as NSDictionary).isEqual(to: $0.json()) } ?? false }
        check(again.entries.allSatisfy { same($0.op, store.entry($0.id)?.op) && !$0.undone }, "history: and each operation is the same one")
        let undo2 = FileUndo()
        undo2.history = again

        // undo from History: the group, the copy, the batch and the rename, each one's items back where they were
        func outcome(_ id: UUID, _ s: HistoryStore) -> HistoryOutcome { s.perform(id) }
        // (undoing something made sends it to the real Trash: what this test sends there is deleted again by its exact path)
        func emptyTrash(of id: UUID, _ s: HistoryStore) {
            func walk(_ op: FileOp) {
                switch op {
                case .moves(let p), .movesSkippingTaken(let p): for pair in p where pair.from.pathComponents.contains(".Trash") { try? fm.removeItem(at: pair.from) }
                case .group(let ops): ops.forEach(walk)
                case .trash, .tags, .removeEmpty, .makeFolders: break
                }
            }
            if let e = s.entry(id) { walk(e.op) }
        }
        if case .done = outcome(groupID, again) { check(has(original) && !has(folder), "history: undo after a restart puts a group back (moved back, folder made by it gone)") } else { check(false, "history: undo of a group") }
        emptyTrash(of: groupID, again)
        if case .done = outcome(copyID, again) { check(!has(copy), "history: undo of a copy sends the copy away") } else { check(false, "history: undo of a copy") }
        emptyTrash(of: copyID, again)
        if case .done(let skipped) = outcome(appID, again) { check(has(app1) && has(app2) && skipped.isEmpty, "history: undo of a batch brings every item back") } else { check(false, "history: undo of a batch") }
        if case .done = outcome(rename, again) { check(has(a) && !has(b), "history: undo of a rename") } else { check(false, "history: undo of a rename") }
        check(again.entries.allSatisfy(\.undone), "history: undone entries are marked")
        again.flush()
        check(HistoryStore(url: file).entries.allSatisfy(\.undone), "history: and stay marked after another restart")

        // redo from History: the same operation again
        if case .done = outcome(rename, again) { check(has(b) && !has(a) && again.entry(rename)?.undone == false, "history: a second press redoes it") } else { check(false, "history: redo") }
        // undo again, then look at refusals
        _ = outcome(rename, again)

        // refusal: the item was moved away since
        let gone = HistoryStore(url: base.appendingPathComponent("hist/refuse.json"))
        let x = dir.appendingPathComponent("x.txt"), y = dir.appendingPathComponent("y.txt")
        put(y)
        let moved = gone.add(.moves([(from: y, to: x)]), title: "Rename")
        try? fm.moveItem(at: y, to: dir.appendingPathComponent("elsewhere.txt"))
        if case .refused(let why) = gone.perform(moved) { check(why.contains("y.txt") && !has(x), "history: refuses when the item is no longer where it was left, and says so (\(why))") } else { check(false, "history: refuses a missing item") }
        check(gone.entry(moved)?.undone == false, "history: a refused entry stays as it was")
        // refusal: something else has the old name
        try? fm.moveItem(at: dir.appendingPathComponent("elsewhere.txt"), to: y)
        put(x, "someone else's")
        if case .refused(let why) = gone.perform(moved) { check(why.contains("x.txt") && (try? String(contentsOf: x, encoding: .utf8)) == "someone else's" && has(y), "history: refuses when the old place is taken, and leaves both alone (\(why))") } else { check(false, "history: refuses a taken place") }
        // a group is checked step by step: its second step depends on its first
        try? fm.removeItem(at: x)
        let p = dir.appendingPathComponent("p.txt"), q = dir.appendingPathComponent("q.txt"), r = dir.appendingPathComponent("r.txt")
        put(r)
        let chained = gone.add(.group([.moves([(from: r, to: q)]), .moves([(from: q, to: p)])]), title: "Organize")
        if case .done = gone.perform(chained) { check(has(p) && !has(r) && !has(q), "history: a group whose step needs the one before it is allowed") } else { check(false, "history: chained group") }
        // a case-only rename on a disk that ignores case is not 'taken'
        let low = dir.appendingPathComponent("case.txt"), up = dir.appendingPathComponent("CASE.txt")
        put(low)
        try? fm.moveItem(at: low, to: up)
        if let ignoresCase = try? dir.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames, !ignoresCase {
            check(FileOp.moves([(from: up, to: low)]).historyRefusal() == nil, "history: a case-only rename can be undone on a disk that ignores case")
        }
        // a batch whose places were all taken or gone is refused, one with something movable goes and reports the rest
        let s1 = dir.appendingPathComponent("s1"), s2 = dir.appendingPathComponent("s2"), t1 = dir.appendingPathComponent(".Trash/s1"), t2 = dir.appendingPathComponent(".Trash/s2")
        put(t1); put(t2); put(s2)
        check(FileOp.movesSkippingTaken([(from: t2, to: s2)]).historyRefusal() != nil, "history: a batch with nothing movable is refused")
        if case .done(let skipped) = HistoryStore(url: base.appendingPathComponent("hist/skip.json")).performOp(.movesSkippingTaken([(from: t1, to: s1), (from: t2, to: s2)])) {
            check(has(s1) && skipped.map(\.path) == [s2.path] && has(t2), "history: a batch with one place taken moves the rest and reports it")
        } else { check(false, "history: partial batch") }

        // ⌘Z after History already did it must not do it a second time
        let m1 = dir.appendingPathComponent("m1.txt"), m2 = dir.appendingPathComponent("m2.txt")
        put(m2)
        undo2.record(.moves([(from: m2, to: m1)]), title: "Rename")
        guard let live = undo2.history.entries.first else { return check(false, "history: FileUndo records into its store") }
        check(undo2.manager.canUndo, "history: FileUndo records into its store and its undo manager")
        if case .done = undo2.history.perform(live.id) {
            // (if ⌘Z did it again it would move this new file to m1, and no alert can block the test)
            try? fm.removeItem(at: m1)
            put(m2, "new file in the old place")
        }
        undo2.manager.undo()
        check(has(m2) && (try? String(contentsOf: m2, encoding: .utf8)) == "new file in the old place" && !has(m1), "history: ⌘Z after History undid it does nothing twice")
        // ... and a ⌘Z that is first updates the entry, so History offers Redo
        let n1 = dir.appendingPathComponent("n1.txt"), n2 = dir.appendingPathComponent("n2.txt")
        put(n2)
        undo2.record(.moves([(from: n2, to: n1)]), title: "Rename")
        let liveID = undo2.history.entries[0].id
        undo2.manager.undo()
        check(has(n1) && !has(n2) && undo2.history.entry(liveID)?.undone == true, "history: ⌘Z marks the entry undone")
        undo2.manager.redo()
        check(has(n2) && !has(n1) && undo2.history.entry(liveID)?.undone == false, "history: ⇧⌘Z marks it done again")

        // the Trash reuses a name: A/Report.pdf is trashed, the Trash is emptied, B/Report.pdf is trashed under the same name
        let areaA = dir.appendingPathComponent("A"), areaB = dir.appendingPathComponent("B"), bin = dir.appendingPathComponent(".Trash2")
        let report = areaA.appendingPathComponent("Report.pdf"), inBin = bin.appendingPathComponent("Report.pdf")
        put(report, "from A")
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try? fm.moveItem(at: report, to: inBin)
        let reuse = HistoryStore(url: base.appendingPathComponent("hist/reuse.json"))
        let reuseID = reuse.add(.moves([(from: inBin, to: report)]), title: "Move to Trash")
        check(reuse.entry(reuseID)?.op.historyRefusal(ids: reuse.entry(reuseID)?.ids) == nil, "history: the item just trashed can be put back")
        reuse.flush()
        let reloaded = HistoryStore(url: base.appendingPathComponent("hist/reuse.json"))
        check(reloaded.entry(reuseID)?.ids[inBin.path] == reuse.entry(reuseID)?.ids[inBin.path] && reloaded.entry(reuseID)?.ids[inBin.path] != nil, "history: the identity of each item is kept in the file")
        try? fm.removeItem(at: inBin)
        put(areaB.appendingPathComponent("Report.pdf"), "from B")
        try? fm.moveItem(at: areaB.appendingPathComponent("Report.pdf"), to: inBin)
        if case .refused(let why) = reloaded.perform(reuseID) {
            check(why.contains("Report.pdf") && has(inBin) && !has(report) && (try? String(contentsOf: inBin, encoding: .utf8)) == "from B", "history: after a restart a reused Trash name is not taken for the old item (\(why))")
        } else { check(false, "history: reused Trash name") }
        // the same for a trashed copy: History must not send away a file that replaced it
        let copied = dir.appendingPathComponent("copied.txt")
        put(copied, "mine")
        let copyEntry = reloaded.add(.trash([copied]), title: "Copy")
        try? fm.removeItem(at: copied)
        put(copied, "someone else's, made after")
        if case .refused = reloaded.perform(copyEntry) { check(has(copied), "history: a file that took a copy's place is not trashed by its undo") } else { check(false, "history: replaced copy") }
        // an entry with no identities (an older or damaged file) can't be verified, so its items are refused
        let legacy = base.appendingPathComponent("hist/legacy.json")
        let legacyItem = dir.appendingPathComponent("legacy.txt")
        put(legacyItem)
        try? JSONSerialization.data(withJSONObject: ["version": 1, "entries": [["id": UUID().uuidString, "date": 1_700_000_000.0, "title": "Old", "detail": "d", "undone": false,
                                                                                  "op": ["k": "trash", "u": [legacyItem.path]]]]]).write(to: legacy)
        let fromLegacy = HistoryStore(url: legacy)
        if let e = fromLegacy.entries.first, case .refused = fromLegacy.perform(e.id) { check(has(legacyItem), "history: an entry without identities is refused, and nothing moves") } else { check(false, "history: legacy entry") }
        // the window looks at a bounded number of items; the undo looks at all
        for i in 0..<40 { put(dir.appendingPathComponent("lim/\(i)")) }
        let many = (0..<120).map { (from: dir.appendingPathComponent("lim/\($0)"), to: dir.appendingPathComponent("lim/back/\($0)")) }
        check(FileOp.moves(many).historyRefusal(limit: 40) == nil && FileOp.moves(many).historyRefusal() != nil, "history: the window's check stops after a set number of items")
        // a development copy with no file of its own keeps its History in memory
        setenv("RF_NOFERRY", "1", 1)
        let envKept = ProcessInfo.processInfo.environment["RF_HISTORY"]
        unsetenv("RF_HISTORY")
        check(HistoryStore.defaultURL == nil, "history: RF_NOFERRY without RF_HISTORY gives no file (memory only)")
        if let envKept { setenv("RF_HISTORY", envKept, 1) }
        let memory = HistoryStore(url: nil)
        memory.add(.trash([copied]), title: "Memory")
        check(memory.entries.count == 1, "history: a store with no file still keeps entries")

        // bounded by count and by size
        let big = HistoryStore(url: base.appendingPathComponent("hist/big.json"))
        for i in 0..<(HistoryStore.maxEntries + 50) { big.add(.trash([URL(fileURLWithPath: "/tmp/rf-none/\(i)")]), title: "T\(i)") }
        check(big.entries.count == HistoryStore.maxEntries && big.entries.first?.title == "T\(HistoryStore.maxEntries + 49)", "history: at most \(HistoryStore.maxEntries) entries, the newest kept")
        let huge = HistoryStore(url: base.appendingPathComponent("hist/huge.json"))
        let long = String(repeating: "d", count: 150)
        for i in 0..<20 {
            huge.add(.moves((0..<1500).map { (from: URL(fileURLWithPath: "/tmp/rf-none/\(long)/\(i)/\($0)"), to: URL(fileURLWithPath: "/tmp/rf-none/\(long)/b/\(i)/\($0)")) }), title: "Big \(i)")
        }
        let encoded = HistoryStore.encodeBounded(huge.entries)
        // one entry bigger than the whole file's bound is never written; the entries around it are
        let giant = HistoryStore(url: base.appendingPathComponent("hist/giant.json"))
        giant.add(.trash([URL(fileURLWithPath: "/tmp/rf-none/small-before")]), title: "Small 1")
        giant.add(.moves((0..<14_000).map { (from: URL(fileURLWithPath: "/tmp/rf-none/\(long)/g/\($0)"), to: URL(fileURLWithPath: "/tmp/rf-none/\(long)/h/\($0)")) }), title: "Giant")
        giant.add(.trash([URL(fileURLWithPath: "/tmp/rf-none/small-after")]), title: "Small 2")
        giant.flush()
        let giantBytes = (try? fm.attributesOfItem(atPath: base.appendingPathComponent("hist/giant.json").path)[.size] as? Int) ?? -1
        check(giant.entries.count == 3 && giantBytes > 0 && giantBytes <= HistoryStore.maxBytes && HistoryStore(url: base.appendingPathComponent("hist/giant.json")).entries.map(\.title) == ["Small 2", "Small 1"],
              "history: an entry too big for the file stays in memory only, the file stays loadable (\(giantBytes >> 10) KB)")
        huge.flush()
        let onDisk = (try? fm.attributesOfItem(atPath: base.appendingPathComponent("hist/huge.json").path)[.size] as? Int) ?? -1
        check(encoded.data.count <= HistoryStore.maxBytes && encoded.kept > 1 && encoded.kept < 20 && onDisk > 0 && onDisk <= HistoryStore.maxBytes && HistoryStore(url: base.appendingPathComponent("hist/huge.json")).entries.first?.title == "Big 19",
              "history: the file stays under \(HistoryStore.maxBytes >> 20) MB, the oldest entries dropped and the newest kept (\(encoded.kept) of 20 kept, \(onDisk >> 10) KB)")

        // robust: garbage, a wrong version, a damaged entry among good ones, relative and odd paths
        let junk = base.appendingPathComponent("hist/junk.json")
        try? Data("{ not json at all \u{0}\u{1}".utf8).write(to: junk)
        let fromJunk = HistoryStore(url: junk)
        check(fromJunk.entries.isEmpty && has(junk.appendingPathExtension("damaged")) && !has(junk), "history: a file that can't be read is set aside and a fresh one starts")
        fromJunk.add(.trash([a]), title: "After")
        fromJunk.flush()
        check(HistoryStore(url: junk).entries.map(\.title) == ["After"], "history: a fresh file works after a damaged one")
        let mixed = base.appendingPathComponent("hist/mixed.json")
        let good = ["id": UUID().uuidString, "date": 1_700_000_000.0, "title": "Good", "detail": "d", "undone": false, "op": ["k": "trash", "u": ["/tmp/rf-none/g"]]] as [String: Any]
        let relative: [String: Any] = ["id": UUID().uuidString, "date": 1.0, "title": "Rel", "detail": "d", "undone": false, "op": ["k": "trash", "u": ["relative/path"]]]
        let wrongType: [String: Any] = ["id": "not-a-uuid", "date": "yesterday", "title": 5]
        let samePath: [String: Any] = ["id": UUID().uuidString, "date": 1.0, "title": "Same", "detail": "d", "undone": false, "op": ["k": "moves", "p": [["/tmp/rf-none/s", "/tmp/rf-none/s"]]]]
        let deep: [String: Any] = ["id": UUID().uuidString, "date": 1.0, "title": "Deep", "detail": "d", "undone": false,
                                   "op": (0..<12).reduce(["k": "trash", "u": ["/tmp/rf-none/z"]] as [String: Any]) { acc, _ in ["k": "group", "o": [acc]] }]
        let mixedRoot: [String: Any] = ["version": 1, "entries": [good, relative, wrongType, samePath, deep, "string", 5, good.merging(["id": UUID().uuidString, "title": "Good 2"]) { $1 }]]
        try? JSONSerialization.data(withJSONObject: mixedRoot).write(to: mixed)
        let fromMixed = HistoryStore(url: mixed)
        check(fromMixed.entries.map(\.title) == ["Good", "Good 2"] && fromMixed.skippedWhenLoading == 6, "history: damaged and unsafe entries are skipped, the good ones kept (\(fromMixed.entries.map(\.title)), skipped \(fromMixed.skippedWhenLoading))")
        let future = base.appendingPathComponent("hist/future.json")
        try? JSONSerialization.data(withJSONObject: ["version": 2, "entries": [good]]).write(to: future)
        check(HistoryStore(url: future).entries.isEmpty && has(future.appendingPathExtension("damaged")), "history: a file of another version isn't guessed at")
        // nothing but paths and names is stored: no contents of any file
        let text = String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self)
        check(!text.contains("someone else") && !text.contains("new file in the old place"), "history: file contents are never stored")
        store.clear()
        check(store.entries.isEmpty, "history: Clear History empties it")
        store.flush()
        check(HistoryStore(url: file).entries.isEmpty, "history: and stays empty")
    }

    // MARK: git

    private static func gitSafety(_ base: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        guard let git = GitRepo.program else { return check(false, "git safety: this Mac has a git program") }
        let dir = base.appendingPathComponent("evil"), repo = dir.appendingPathComponent("repo")
        try? fm.createDirectory(at: repo, withIntermediateDirectories: true)
        // a program for each way a repository can run one: each leaves its own marker file
        func marker(_ name: String) -> URL { dir.appendingPathComponent("ran-\(name)") }
        func program(_ name: String, passthrough: Bool) {
            let script = dir.appendingPathComponent("\(name).sh")
            try? "#!/bin/sh\ntouch '\(marker(name).path)'\n\(passthrough ? "if [ -n \"$1\" ] && [ -f \"$1\" ]; then cat \"$1\"; else cat; fi\n" : "")".write(to: script, atomically: true, encoding: .utf8)
            chmod(script.path, 0o755)
        }
        for n in ["fsmonitor", "filter", "textconv", "external"] { program(n, passthrough: n != "fsmonitor") }
        program("gpg", passthrough: false)
        program("sshsig", passthrough: false)
        let names = ["fsmonitor", "filter", "textconv", "external", "hook", "precommit", "gpg", "sshsig"]
        func ran() -> [String] { names.filter { has(marker($0)) } }
        func reset() { for n in names { try? fm.removeItem(at: marker(n)) } }

        // setup runs plain git with nothing of the repository's own switched on
        func plain(_ args: [String]) -> Int32 {
            let p = Process()
            p.executableURL = git
            p.arguments = ["-C", repo.path, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args
            p.environment = ["PATH": "/usr/bin:/bin", "HOME": dir.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return -1 }
            p.waitUntilExit()
            return p.terminationStatus
        }
        put(repo.appendingPathComponent("file.txt"), "tracked, version one\n")
        put(repo.appendingPathComponent(".gitattributes"), "* filter=evil\n*.txt diff=evil\n")
        let setup = [["init", "-q"], ["config", "user.name", "Self Test"], ["config", "user.email", "selftest@example.invalid"], ["config", "commit.gpgsign", "false"],
                     ["add", "."], ["commit", "-q", "-m", "first"]].map(plain)
        check(setup.allSatisfy { $0 == 0 }, "git safety: the scratch repository is made")
        // HEAD becomes a commit that carries a signature (made up: no key), as a downloaded repository's might
        func output(_ args: [String], input: Data? = nil) -> String {
            let p = Process()
            p.executableURL = git
            p.arguments = ["-C", repo.path, "-c", "core.hooksPath=/dev/null"] + args
            p.environment = ["PATH": "/usr/bin:/bin", "HOME": dir.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
            let out = Pipe(), inp = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = input == nil ? FileHandle.nullDevice : inp
            guard (try? p.run()) != nil else { return "" }
            if let input { inp.fileHandleForWriting.write(input); try? inp.fileHandleForWriting.close() }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let tree = output(["rev-parse", "HEAD^{tree}"])
        let signed = "tree \(tree)\nauthor t <t@example.invalid> 1700000000 +0000\ncommitter t <t@example.invalid> 1700000000 +0000\n"
            + "gpgsig -----BEGIN PGP SIGNATURE-----\n \n iQEzBAABCAAdFiEE0000000000000000000000000000000000000000\n =abcd\n -----END PGP SIGNATURE-----\n\nsigned\n"
        let signedHash = output(["hash-object", "-t", "commit", "-w", "--stdin"], input: Data(signed.utf8))
        check(signedHash.count >= 40 && plain(["update-ref", "HEAD", signedHash]) == 0, "git safety: HEAD is a commit with a signature")
        // a repository that arrived from elsewhere: its own configuration names a program for each way
        let hooks = repo.appendingPathComponent(".git/hooks")
        try? "#!/bin/sh\ntouch '\(marker("hook").path)'\n".write(to: hooks.appendingPathComponent("post-index-change"), atomically: true, encoding: .utf8)
        chmod(hooks.appendingPathComponent("post-index-change").path, 0o755)
        try? "#!/bin/sh\ntouch '\(marker("precommit").path)'\n".write(to: hooks.appendingPathComponent("pre-commit"), atomically: true, encoding: .utf8)
        chmod(hooks.appendingPathComponent("pre-commit").path, 0o755)
        for kv in [["core.fsmonitor", dir.appendingPathComponent("fsmonitor.sh").path], ["filter.evil.clean", dir.appendingPathComponent("filter.sh").path],
                   ["filter.evil.smudge", "cat"], ["filter.evil.required", "true"], ["diff.evil.textconv", dir.appendingPathComponent("textconv.sh").path],
                   ["diff.external", dir.appendingPathComponent("external.sh").path],
                   ["log.showSignature", "true"], ["gpg.program", dir.appendingPathComponent("gpg.sh").path],
                   ["gpg.ssh.program", dir.appendingPathComponent("sshsig.sh").path]] {
            _ = plain(["config"] + kv)
        }
        let file = repo.appendingPathComponent("file.txt")
        // same size, different bytes and a newer date: status has to hash it, which runs a clean filter
        func dirty() {
            put(file, "tracked, version two\n")
            try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 60...600))], ofItemAtPath: file.path)
        }

        // the control: plain git does run every one of them, or the check below proves nothing
        dirty()
        func control(_ args: [String]) {
            let p = Process()
            p.executableURL = git
            p.arguments = ["-C", repo.path] + args
            p.environment = ["PATH": "/usr/bin:/bin", "HOME": dir.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil { p.waitUntilExit() }
        }
        control(["status", "--porcelain"])
        // (the fsmonitor program above would tell git that nothing changed, so a diff would have nothing to show)
        control(["-c", "core.fsmonitor=false", "diff"])
        control(["-c", "core.fsmonitor=false", "diff", "--no-ext-diff"])
        control(["-c", "core.fsmonitor=false", "log", "-1", "--format=%h%x00%B"])
        let controlRan = ran()
        check(["fsmonitor", "filter", "textconv", "external", "gpg"].allSatisfy(controlRan.contains), "git safety: plain git runs the repository's fsmonitor, filter, textconv, external diff and gpg programs (control: \(controlRan))")
        let hookRuns = controlRan.contains("hook")
        reset()

        // what rustyfiles does while a folder is only looked at
        dirty()
        let info = GitRepo.info(repo)
        let changes = GitRepo.changes(repo)
        let column = GitStatus.read(repo)
        let diff = GitRepo.run(["diff"], in: repo)
        let diffText = GitRepo.run(["diff", "--no-ext-diff"], in: repo)
        let log = GitRepo.run(["log", "-p", "-1"], in: repo)
        let bareLog = GitRepo.run(["log", "-1", "--format=%h%x00%B"], in: repo)
        let last = GitRepo.lastCommit(repo)
        let branches = GitRepo.branches(repo)
        _ = diff; _ = diffText; _ = log; _ = bareLog
        check(ran().isEmpty, "git safety: the Git bar, status column, change lists, diff and log run none of the repository's programs (ran: \(ran()), hook runs in plain git: \(hookRuns))")
        check(info?.branch.isEmpty == false && changes?.contains { $0.path == "file.txt" } == true && column?["file.txt"] == "Modified" && last?.message == "signed" && !branches.isEmpty,
              "git safety: and still show the repository's state (branch \(info?.branch ?? "-"), \(changes?.count ?? -1) change, column \(column?["file.txt"] ?? "-"))")
        check((try? String(contentsOf: file, encoding: .utf8)) == "tracked, version two\n", "git safety: reading leaves the files alone")
        check(GitSafety.readArguments.contains("log.showSignature=false"), "git safety: reads switch signature verification off, which would run gpg.program / gpg.ssh.program")
        // a name `-c` can't carry makes git not run at all
        check(GitSafety.overrides(fromNames: Data("filter.a=b.clean\0".utf8)) == nil && GitSafety.overrides(fromNames: Data([0x66, 0x69, 0x6C, 0x74, 0x65, 0x72, 0x2E, 0x80, 0x2E, 0x63, 0x6C, 0x65, 0x61, 0x6E, 0])) == nil,
              "git safety: a driver name that can't be switched off fails closed")
        let distinct = GitSafety.overrides(fromNames: Data("filter.caf\u{00E9}.clean\0filter.cafe\u{0301}.clean\0".utf8)) ?? []
        check(Set(distinct.filter { $0.hasSuffix(".clean=") }.map { Data($0.utf8) }).count == 2, "git safety: driver names that look alike stay distinct")

        // a commit the user asks for is git as usual: the repository's own hook runs
        reset()
        _ = GitRepo.stage(["file.txt"], in: repo)
        let commit = GitRepo.commit(repo, message: "second", amend: false, leaveOut: [])
        check(commit.0 == 0 && has(marker("precommit")) && !has(marker("fsmonitor")), "git safety: a commit asked for runs the repository's hooks, fsmonitor stays off (exit \(commit.0): \(commit.2.prefix(80)))")
        reset()
    }

    // MARK: diff

    private static func textDiff(_ base: URL, _ check: (Bool, String) -> Void) {
        func rows(_ a: String, _ b: String) -> [TextDiff.Row] { TextDiff.rows(old: a.split(separator: "\n", omittingEmptySubsequences: false).map(String.init), new: b.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)) ?? [] }
        check(TextDiff.summary(rows("a\nb\nc", "a\nb\nc")) == (0, 0, 0), "diff: identical text has no differences")
        let r1 = rows("one\ntwo\nthree\nfour", "one\n2\nthree\nfour\nfive")
        check(r1.map(\.kind) == [.same, .changed, .same, .same, .added] && r1[1].left == "two" && r1[1].right == "2" && r1[1].leftNumber == 2 && r1[4].rightNumber == 5 && r1[4].left == nil,
              "diff: a changed line faces its replacement, an added line has nothing opposite (\(r1.map(\.kind)))")
        let r2 = rows("a\nb\nc\nd", "a\nd")
        check(r2.map(\.kind) == [.same, .removed, .removed, .same] && r2[3].leftNumber == 4 && r2[3].rightNumber == 2, "diff: removed lines keep their numbers on both sides")
        let r3 = rows("x\ny", "p\nq\nr\ns")
        check(r3.map(\.kind) == [.changed, .changed, .added, .added], "diff: a block of changes is paired and the leftover lines are added")
        check(TextDiff.summary(rows("a\nb\nc\nd\ne", "a\nB\nc\nd\ne\nf")) == (1, 0, 1), "diff: the summary counts changed, only-there and only-incoming lines")
        // rows rebuilt side by side give back both files
        let old = (1...300).map { "line \($0)" }, new = old.enumerated().compactMap { $0.offset % 7 == 0 ? nil : ($0.offset % 11 == 0 ? $0.element + "!" : $0.element) } + ["tail"]
        let big = TextDiff.rows(old: old, new: new) ?? []
        check(big.compactMap(\.left) == old && big.compactMap(\.right) == new, "diff: the two sides read back as the two files")
        check(TextDiff.rows(old: Array(repeating: "x", count: TextDiff.maxLines + 1), new: ["y"]) == nil, "diff: files with too many lines aren't compared")
        let dir = base.appendingPathComponent("diff")
        let t1 = dir.appendingPathComponent("a.txt"), t2 = dir.appendingPathComponent("b.txt"), bin = dir.appendingPathComponent("c.dat"), crlf = dir.appendingPathComponent("d.txt")
        put(t1, "one\ntwo\n"); put(t2, "one\nTWO\n")
        try? Data([0x41, 0, 0x42]).write(to: bin)
        try? Data("one\r\nTWO\r\n".utf8).write(to: crlf)
        check(TextDiff.lines(of: t1) == ["one", "two"] && TextDiff.lines(of: crlf) == ["one", "TWO"], "diff: lines are split at newlines, a final newline starts no line, CRLF is one break")
        check(TextDiff.lines(of: bin) == nil && TextDiff.lines(of: dir.appendingPathComponent("missing")) == nil, "diff: a file with a zero byte, or a missing one, isn't text")
        let info1 = ItemInfo.read(t1), info2 = ItemInfo.read(t2)
        if case .text(let rows)? = ConflictPreview.make(existing: info1, incoming: info2) { check(rows.map(\.kind) == [.same, .changed], "diff: the conflict dialog gets the differences of two text files") } else { check(false, "diff: two text files are compared") }
        if case .text(let rows)? = ConflictPreview.make(existing: info2, incoming: ItemInfo.read(crlf)) { check(TextDiff.summary(rows) == (0, 0, 0), "diff: the same text with other line breaks is the same") } else { check(false, "diff: crlf") }
        check(ConflictPreview.make(existing: info1, incoming: ItemInfo.read(bin)) == nil && ConflictPreview.make(existing: ItemInfo.read(dir), incoming: ItemInfo.read(dir)) == nil, "diff: no comparison for a binary file or two folders")
        // only regular files are opened for a preview: not a link, and not a pipe (which would wait for a writer)
        let link = dir.appendingPathComponent("link.txt"), fifo = dir.appendingPathComponent("pipe.txt")
        symlink(t1.path, link.path)
        mkfifo(fifo.path, 0o600)
        check(TextDiff.lines(of: link) == nil && TextDiff.lines(of: fifo) == nil && TextDiff.lines(of: t1) != nil, "diff: a link or a pipe is not read as a text file")
        check(ConflictPreview.make(existing: ItemInfo.read(link), incoming: info2) == nil && ConflictPreview.make(existing: info1, incoming: ItemInfo.read(fifo)) == nil, "diff: no comparison when either side is not a regular file")
        // images: both thumbnails
        let png1 = dir.appendingPathComponent("p1.png"), png2 = dir.appendingPathComponent("p2.png")
        for (u, w) in [(png1, 40), (png2, 80)] {
            let image = NSImage(size: NSSize(width: w, height: 30), flipped: false) { r in NSColor.systemRed.setFill(); r.fill(); return true }
            if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) { try? rep.representation(using: .png, properties: [:])?.write(to: u) }
        }
        if case .images(let a, let b)? = ConflictPreview.make(existing: ItemInfo.read(png1), incoming: ItemInfo.read(png2)) { check(a.size.width > 0 && b.size.width > a.size.width / 2, "diff: two images give two thumbnails") } else { check(false, "diff: two images are shown") }
        check(ConflictPreview.dimensions(png2) != nil, "diff: an image's size in pixels is read (\(ConflictPreview.dimensions(png2) ?? "-"))")
    }

    // MARK: Finder's Put Back, other disks' Trashes

    /// A .DS_Store as Finder writes the Put Back records: a single leaf node, with other records around them.
    static func dsStore(_ records: [(item: String, code: String, value: String)], extras: Bool = true) -> Data {
        var data = Data(count: 4 + 8192 + 8192)
        func u32(_ v: UInt32, at: Int) { for i in 0..<4 { data[at + i] = UInt8((v >> UInt32(24 - 8 * i)) & 0xFF) } }
        func tag(_ s: String, at: Int) { for (i, b) in s.utf8.enumerated() { data[at + i] = b } }
        u32(1, at: 0); tag("Bud1", at: 4)
        u32(32, at: 8); u32(2048, at: 12); u32(32, at: 16)
        // the allocator's block: three blocks, then the table of contents
        let info = 4 + 32
        u32(3, at: info)
        u32(32 | 11, at: info + 8); u32(2080 | 5, at: info + 12); u32(8192 | 13, at: info + 16)
        let toc = info + 8 + 256 * 4
        u32(1, at: toc); data[toc + 4] = 4; tag("DSDB", at: toc + 5); u32(1, at: toc + 9)
        // the tree's master block: the root node's id
        let master = 4 + 2080
        u32(2, at: master); u32(0, at: master + 4); u32(UInt32(records.count), at: master + 8); u32(1, at: master + 12); u32(0x1000, at: master + 16)
        var p = 4 + 8192
        u32(0, at: p); u32(UInt32(records.count) + (extras ? UInt32(records.count) * 2 : 0), at: p + 4)
        p += 8
        func utf16(_ s: String) { for u in s.utf16 { data[p] = UInt8(u >> 8); data[p + 1] = UInt8(u & 0xFF); p += 2 } }
        for r in records {
            if extras {
                u32(UInt32(r.item.utf16.count), at: p); p += 4; utf16(r.item)
                tag("dscl", at: p); tag("bool", at: p + 4); p += 8; data[p] = 1; p += 1
                u32(UInt32(r.item.utf16.count), at: p); p += 4; utf16(r.item)
                tag("Iloc", at: p); tag("blob", at: p + 4); p += 8; u32(16, at: p); p += 4 + 16
            }
            u32(UInt32(r.item.utf16.count), at: p); p += 4; utf16(r.item)
            tag(r.code, at: p); tag("ustr", at: p + 4); p += 8
            u32(UInt32(r.value.utf16.count), at: p); p += 4; utf16(r.value)
        }
        return data
    }

    private static func putBack(_ base: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let sample = dsStore([("photo (2).jpg", "ptbL", "Users/me/Desktop/"), ("photo (2).jpg", "ptbN", "photo.jpg"), ("Report ✓ (3).pdf", "ptbL", "Users/me/Documents/Ünï"),
                              ("Report ✓ (3).pdf", "ptbN", "Report ✓.pdf"), ("lonely", "ptbL", "Users/me")])
        let parsed = DSStore.putBackRecords(sample)
        check(parsed == ["photo (2).jpg": .init(folder: "Users/me/Desktop/", name: "photo.jpg"), "Report ✓ (3).pdf": .init(folder: "Users/me/Documents/Ünï", name: "Report ✓.pdf")],
              "put back: Finder's records are read from a .DS_Store (\(parsed.count) of 2, a half record ignored)")
        check(DSStore.putBackRecords(dsStore([("a", "ptbL", "x"), ("a", "ptbN", "a")], extras: false)).count == 1, "put back: records with no other kind of record around them are read too")
        // damaged files: every cut, flipped bytes, and noise give fewer records or none, and never stop
        var worst = 0
        let t0 = Date()
        for cut in stride(from: 0, to: sample.count, by: 37) { worst = max(worst, DSStore.putBackRecords(sample.prefix(cut)).count) }
        var flipped = sample
        for i in stride(from: 36, to: 600, by: 3) { flipped[4 + 8192 + i % 400] = UInt8(truncatingIfNeeded: i * 31) }
        _ = DSStore.putBackRecords(flipped)
        var noise = Data(count: 20_000)
        for i in 0..<noise.count { noise[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 7) }
        check(DSStore.putBackRecords(noise).isEmpty && DSStore.putBackRecords(Data()).isEmpty && worst <= 2 && Date().timeIntervalSince(t0) < 2, "put back: a cut, flipped or noisy .DS_Store gives fewer records, never a crash or a stall")
        // a block that points back at itself is visited once
        var loop = dsStore([("a", "ptbL", "x"), ("a", "ptbN", "a")], extras: false)
        for i in 0..<4 { loop[4 + 8192 + i] = i == 3 ? 2 : 0 }
        let loopTime = Date()
        _ = DSStore.putBackRecords(loop)
        check(Date().timeIntervalSince(loopTime) < 1, "put back: a tree that loops back on itself ends")

        // the folder it names must stay on the Trash's disk, in plain names, with the item's extension
        let vol = base.appendingPathComponent("vol")
        let trash = vol.appendingPathComponent(".Trashes/\(getuid())")
        // the scratch folder stands in for a disk: it is named as one of the places disks are mounted at
        let mounts: Set<String> = [vol.path]
        try? fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let item = trash.appendingPathComponent("photo (2).jpg")
        put(item)
        func loc(_ folder: String, _ name: String) -> String? {
            TrashBin.location(.init(folder: folder, name: name), of: item, in: trash, mounts: mounts)?.path
        }
        check(loc("Users/me/Desktop/", "photo.jpg") == vol.appendingPathComponent("Users/me/Desktop/photo.jpg").path,
              "put back: a record's folder is taken relative to the disk's root (\(loc("Users/me/Desktop/", "photo.jpg") ?? "nil"))")
        check(loc("Users/../etc", "photo.jpg") == nil && loc("Users/me", "../photo.jpg") == nil && loc("Users/me", "evil.sh") == nil && loc("Users/me", "") == nil && loc("./x", "photo.jpg") == nil,
              "put back: .., a name with a slash, another extension and an empty name are refused")
        check(loc(".Trashes/\(getuid())", "photo.jpg") == nil, "put back: a record that sends an item into a Trash is refused")
        try? fm.createDirectory(at: vol.appendingPathComponent("elsewhere"), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: vol.appendingPathComponent("Users"), withDestinationURL: vol.appendingPathComponent("elsewhere"))
        check(loc("Users/me", "photo.jpg") == nil, "put back: a link on the way is refused")
        try? fm.removeItem(at: vol.appendingPathComponent("Users"))

        // from the Trash: the record, then Put Back moves it
        let store = trash.appendingPathComponent(".DS_Store")
        try? dsStore([("photo (2).jpg", "ptbL", "Users/me/Desktop"), ("photo (2).jpg", "ptbN", "photo.jpg")]).write(to: store)
        try? fm.createDirectory(at: vol.appendingPathComponent("Users/me/Desktop"), withIntermediateDirectories: true)
        let origin = TrashBin.finderOrigin(of: item, mounts: mounts)
        check(origin?.path == vol.appendingPathComponent("Users/me/Desktop/photo.jpg").path, "put back: an item Finder trashed has its origin (\(origin?.lastPathComponent ?? "nil"))")
        check(TrashBin.origin(of: item, mounts: mounts)?.lastPathComponent == "photo.jpg", "put back: TrashBin.origin falls back to Finder's record")
        if let o = origin, let moved = try? TrashBin.putBack([(trashed: item, origin: o)]) {
            check(has(o) && !has(item) && moved.first?.to.path == item.path, "put back: Put Back moves it to where Finder took it from")
        } else { check(false, "put back: Put Back of a Finder item") }
        // a record older than the item belongs to something else that had the name
        put(item)
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: store.path)
        check(TrashBin.finderOrigin(of: item, mounts: mounts) == nil, "put back: a record written before the item arrived isn't used")
        try? fm.removeItem(at: store)
        check(TrashBin.finderOrigin(of: item, mounts: mounts) == nil, "put back: no records, no origin")

        // other disks' Trashes: counted, listed, emptied
        let home = base.appendingPathComponent("home-trash")
        put(home.appendingPathComponent("h1.txt")); put(home.appendingPathComponent("h2.txt")); put(home.appendingPathComponent(".DS_Store"))
        let vol2 = base.appendingPathComponent("vol2"), outside = base.appendingPathComponent("outside")
        put(outside.appendingPathComponent("precious.txt"))
        try? fm.createDirectory(at: vol2, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: vol2.appendingPathComponent(".Trashes"), withDestinationURL: outside)
        let vol3 = base.appendingPathComponent("vol3")
        try? fm.createDirectory(at: vol3, withIntermediateDirectories: true)
        let folders = TrashBin.folders(volumes: [vol, vol2, vol3], home: home)
        check(folders.map(\.path) == [home.path, trash.path], "trash: the home Trash and each other disk's own folder; a link or no Trash is left out")
        let counts = TrashBin.counts(volumes: [vol, vol2, vol3], home: home)
        check(counts.map(\.count) == [2, 1], "trash: every Trash is counted, Finder's .DS_Store is not an item (\(counts.map(\.count)))")
        check(TrashBin.isOtherTrash(path: trash.path, within: false, mounts: mounts) && TrashBin.isOtherTrash(path: item.path, within: true, mounts: mounts) && !TrashBin.isOtherTrash(path: trash.path + "x", within: true, mounts: mounts)
              && !TrashBin.isOtherTrash(path: vol.appendingPathComponent(".Trashes/\(getuid() + 1)/x").path, within: true, mounts: mounts), "trash: another disk's Trash is told by its path, only for this user")
        // a `.Trashes/<id>` folder in a downloaded archive, where no disk is mounted, is only a folder
        check(!TrashBin.isOtherTrash(path: trash.path, within: false, mounts: []) && !TrashBin.isOtherTrash(path: item.path, within: true, mounts: [base.path])
              && !TrashBin.isOtherTrash(path: "/.Trashes/\(getuid())", within: false, mounts: ["/"]), "trash: .Trashes counts only at the top of a mounted disk")
        check(TrashBin.mountPoints().contains("/") && !TrashBin.mountPoints().contains(vol.path), "trash: the kernel's list of mount points has the startup disk and not a scratch folder")
        try? TrashBin.empty(volumes: [vol, vol2, vol3], home: home)
        check(TrashBin.counts(volumes: [vol, vol2, vol3], home: home).map(\.count) == [0, 0] && !has(home.appendingPathComponent(".DS_Store")) && has(outside.appendingPathComponent("precious.txt")),
              "trash: Empty Trash empties all of them and never reaches through a link")
        // one item that can't go doesn't keep the rest: they are deleted and the failure is said at the end
        let home2 = base.appendingPathComponent("home-trash2")
        put(home2.appendingPathComponent("a.txt")); put(home2.appendingPathComponent("locked/inner.txt")); put(home2.appendingPathComponent("z.txt")); put(home2.appendingPathComponent(".DS_Store"))
        chmod(home2.appendingPathComponent("locked").path, 0o555)
        var failedNames: [String] = []
        do { try TrashBin.empty(volumes: [], home: home2) } catch let e as TrashBin.DeleteFailures { failedNames = e.failed.map(\.url.lastPathComponent) } catch {}
        check(!has(home2.appendingPathComponent("a.txt")) && !has(home2.appendingPathComponent("z.txt")) && failedNames == ["locked"] && has(home2.appendingPathComponent(".DS_Store")),
              "trash: Empty Trash goes on past an item it can't delete and reports it at the end (\(failedNames))")
        chmod(home2.appendingPathComponent("locked").path, 0o755)
        try? TrashBin.empty(volumes: [], home: home2)
        check(!has(home2.appendingPathComponent("locked")) && !has(home2.appendingPathComponent(".DS_Store")), "trash: and the next try empties it, records and all")
    }
}

extension HistoryStore {
    /// Undoes a bare operation as the window would (test helper for operations without an entry of their own).
    func performOp(_ op: FileOp) -> HistoryOutcome {
        let id = add(op, title: "Test")
        return perform(id)
    }
}
