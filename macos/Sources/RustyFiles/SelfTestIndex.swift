import AppKit

/// Development aid (RF_SELFTEST): the file-name index. A scratch tree is indexed; incremental changes, the bytes they write,
/// a restart, ranking, the plain-word queries in English and Polish (with a fixed date), the live feed, saved searches,
/// Recents, duplicates with their trash flow, path suggestions and Frequent folders. RF_SELFTEST_BIG=<files> adds the
/// measurements on a generated tree of that many files (build time, memory, bytes written for 1,000 changes).
@MainActor
enum IndexSelfTest {
    typealias Check = (Bool, String) -> Void

    static func spin(_ seconds: Double, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    private static func waitReady(_ h: IndexHandle, _ seconds: Double = 60) {
        let end = Date().addingTimeInterval(seconds)
        while h.stats().phase != "ready" && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
    }

    private static func utc(_ y: Int, _ m: Int, _ d: Int) -> Int64 {
        var c = DateComponents()
        c.year = y
        c.month = m
        c.day = d
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return Int64(cal.date(from: c)!.timeIntervalSince1970)
    }

    private static func names(_ h: IndexHandle, _ text: String, ctx: IndexParseContext, scope: String? = nil, limit: UInt32 = 100) -> [String] {
        let o = IndexSearchOptions(scope: scope, subfolders: true, includeHidden: false, caseSensitive: false, limit: limit, fuzzy: true, kind: nil, exts: [])
        return h.searchText(text: text, ctx: ctx, opts: o).hits.map { ($0.path as NSString).lastPathComponent }
    }

    private static func write(_ url: URL, _ bytes: Int = 10) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(repeating: 7, count: bytes).write(to: url)
    }

    static func run(root: URL, check: Check) {
        let fm = FileManager.default
        let data0 = root.appendingPathComponent("index-data")
        try? fm.createDirectory(at: data0, withIntermediateDirectories: true)
        // the real path: file events name those
        let data = URL(fileURLWithPath: IndexService.realPath(data0.path))
        let storeURL = root.appendingPathComponent("index-store")
        for (p, size) in [
            ("report/inner.txt", 5), ("Report 2024.pdf", 2000), ("my-report.txt", 20), ("xreportx.md", 20), ("budget-a.txt", 5), ("budget-b.txt", 5), ("Żółć faktura.pdf", 30), ("movie.mp4", 3000), ("small.mp4", 10),
            ("pics/IMG_1.jpg", 40), ("Projects/acme-web/readme.md", 3), ("Projects/acme-api/readme.md", 3), ("node_modules/pkg/index.js", 9), ("Foo.app/Contents/x", 9),
        ] { write(data.appendingPathComponent(p), size) }
        // the same size and content, twice, and the same size with other content
        write(data.appendingPathComponent("dups/a/copy1.bin"), 4000)
        write(data.appendingPathComponent("dups/b/copy2.bin"), 4000)
        try? Data(repeating: 9, count: 4000).write(to: data.appendingPathComponent("dups/other.bin"))
        let old = Date().addingTimeInterval(-40 * 86_400)
        try? fm.setAttributes([.modificationDate: old], ofItemAtPath: data.appendingPathComponent("my-report.txt").path)

        // the date the plain-word queries are read against: 2026-12-01 12:00 UTC (a Tuesday)
        let ctx = IndexParseContext(now: utc(2026, 12, 1) + 12 * 3600, tzOffset: 0, decimalSizes: true)

        // 1. a scan of the tree
        let cfg = IndexConfig(roots: [data.path], excludes: [], skipNames: ["node_modules"], journal: "selftest")
        let h = IndexHandle.open(dir: storeURL.path)
        check(h.stats().phase == "empty", "an index with nothing saved is empty")
        let began = Date()
        check(h.configure(cfg: cfg, eventId: 1), "a first configuration starts a scan")
        waitReady(h)
        let st = h.stats()
        check(st.phase == "ready" && st.entries > 20, "the scan finishes on its own: \(st.entries) rows in \(Int(Date().timeIntervalSince(began) * 1000)) ms")
        check(names(h, "inner", ctx: ctx) == ["inner.txt"], "a file inside a folder is found by name")
        check(names(h, "pkg", ctx: ctx).isEmpty && names(h, "node_modules", ctx: ctx) == ["node_modules"], "a skipped folder is listed, what is in it is not read")
        check(names(h, "contents", ctx: ctx).isEmpty, "what is inside an app is not listed, the app is")
        check(names(h, "foo", ctx: ctx) == ["Foo.app"], "an app is found by name")

        // 2. ranking: exact, prefix, start of a word, inside; recently used first; letters in order; accents
        check(names(h, "report", ctx: ctx) == ["report", "Report 2024.pdf", "my-report.txt", "xreportx.md"], "ranked: exact, prefix, word start, inside — \(names(h, "report", ctx: ctx))")
        // of two names that fit alike, the one opened before comes first (and the one opened more often)
        let a = data.appendingPathComponent("budget-a.txt").path, b = data.appendingPathComponent("budget-b.txt").path
        h.recordUse(path: a)
        let afterA = names(h, "budget", ctx: ctx)
        h.recordUse(path: b)
        h.recordUse(path: b)
        let afterB = names(h, "budget", ctx: ctx)
        check(afterA == ["budget-a.txt", "budget-b.txt"] && afterB == ["budget-b.txt", "budget-a.txt"], "what was opened before comes first: \(afterA) then \(afterB)")
        check(names(h, "rprt", ctx: ctx).first == "report", "the letters in order find a name when few contain the word")
        check(names(h, "zolc", ctx: ctx) == ["Żółć faktura.pdf"], "a name with Polish letters is found without them")
        check(names(h, "REPORT 2024", ctx: ctx) == ["Report 2024.pdf"], "case does not matter, every word must be in the name")
        let inProjects = names(h, "readme", ctx: ctx, scope: data.appendingPathComponent("Projects/acme-web").path)
        check(inProjects == ["readme.md"], "a search inside one folder stays in it")
        check(h.searchText(text: "readme", ctx: ctx, opts: IndexSearchOptions(scope: "/nowhere/at/all", subfolders: true, includeHidden: false, caseSensitive: false, limit: 5, fuzzy: false, kind: nil, exts: [])).error == "scope", "a folder the index does not hold is reported")

        // 3. plain words, English and Polish, against the fixed date
        let lastMonth = (utc(2026, 11, 1), utc(2026, 12, 1))
        for text in ["pdfs from last month", "pdfy z zeszłego miesiąca"] {
            let q = indexParse(text: text, ctx: ctx)
            check(q.kind == "pdf" && q.mtimeFrom == lastMonth.0 && q.mtimeTo == lastMonth.1 && q.words.isEmpty && q.natural, "“\(text)” is PDFs of November 2026")
        }
        var q = indexParse(text: "zdjęcia z ostatniego tygodnia", ctx: ctx)
        check(q.kind == "image" && q.mtimeFrom == ctx.now - 7 * 86_400 && q.mtimeTo == nil, "“zdjęcia z ostatniego tygodnia” is photos of the last 7 days")
        q = indexParse(text: "photos in the last week", ctx: ctx)
        check(q.kind == "image" && q.mtimeFrom == ctx.now - 7 * 86_400, "“photos in the last week” counts back from now")
        q = indexParse(text: "dzisiaj", ctx: ctx)
        check(q.mtimeFrom == utc(2026, 12, 1) && q.mtimeTo == utc(2026, 12, 2) && q.dateLabel == "today", "“dzisiaj” is today")
        q = indexParse(text: "last month", ctx: ctx)
        check(q.mtimeFrom == lastMonth.0 && q.dateLabel == "lastmonth", "“last month” is the month before this one")
        q = indexParse(text: "z zeszłego miesiąca", ctx: ctx)
        check(q.mtimeFrom == lastMonth.0 && q.mtimeTo == lastMonth.1, "“z zeszłego miesiąca” is the month before this one")
        for text in ["większe niż 500 MB", "bigger than 500MB", "plików większych niż 500mb"] {
            q = indexParse(text: text, ctx: ctx)
            check(q.sizeMin == 500_000_001 && q.sizeMax == nil, "“\(text)” is more than 500 MB")
        }
        q = indexParse(text: "filmy mniejsze niż 1,5 GB", ctx: ctx)
        check(q.kind == "video" && q.sizeMax == 1_499_999_999, "“filmy mniejsze niż 1,5 GB”")
        q = indexParse(text: "videos under 10mb", ctx: ctx)
        check(q.kind == "video" && q.sizeMax == 9_999_999, "“videos under 10mb”")
        q = indexParse(text: "invoice ext:pdf,docx .png -draft \"my file\" docs/2024 regex:^a case:", ctx: ctx)
        check(q.words == ["invoice", "my file"] && q.exts == ["pdf", "docx", "png"] && q.excluded == ["draft"] && q.pathTerms == ["docs/2024"] && q.regex == "^a" && q.caseSensitive && !q.natural,
              "the syntax: words, ext:, .ext, -word, quotes, a/b, regex:, case:")
        q = indexParse(text: "size:1mb..1gb modified:2026-11-15 kind:video", ctx: ctx)
        check(q.sizeMin == 1_000_000 && q.sizeMax == 1_000_000_000 && q.mtimeFrom == utc(2026, 11, 15) && q.kind == "video", "size:, modified: and kind: take values")
        q = indexParse(text: "report 2024", ctx: ctx)
        check(!q.natural && q.words == ["report", "2024"], "a name with a year in it stays a name")
        q = indexParse(text: "may notes", ctx: ctx)
        check(q.mtimeFrom == nil, "“may” alone is a word, not a month")
        // …and what they find
        check(names(h, "videos bigger than 1 KB", ctx: ctx) == ["movie.mp4"], "“videos bigger than 1 KB” finds the big one: \(names(h, "videos bigger than 1 KB", ctx: ctx))")
        check(names(h, "filmy mniejsze niż 1 KB", ctx: ctx) == ["small.mp4"], "“filmy mniejsze niż 1 KB” finds the small one")
        let nowCtx = IndexParseContext(now: Int64(Date().timeIntervalSince1970), tzOffset: Int32(TimeZone.current.secondsFromGMT()), decimalSizes: true)
        check(names(h, "txt z zeszłego miesiąca", ctx: nowCtx).isEmpty && names(h, "pdf starsze niż 1 dzień", ctx: nowCtx).isEmpty, "dates narrow the results")
        check(names(h, "txt starsze niż 2 tygodnie", ctx: nowCtx) == ["my-report.txt"], "“starsze niż 2 tygodnie” finds a file 40 days old: \(names(h, "txt starsze niż 2 tygodnie", ctx: nowCtx))")
        check(names(h, "regex:^Report.*pdf$", ctx: ctx) == ["Report 2024.pdf"] && names(h, "report -2024 .pdf", ctx: ctx).isEmpty, "regex: and an excluded word")
        let caseOpts = IndexSearchOptions(scope: nil, subfolders: true, includeHidden: false, caseSensitive: true, limit: 10, fuzzy: false, kind: nil, exts: [])
        check(Set(h.searchText(text: "report", ctx: ctx, opts: caseOpts).hits.map { ($0.path as NSString).lastPathComponent }) == ["report", "my-report.txt", "xreportx.md"], "Match case: “report” does not match “Report 2024.pdf”")
        check(names(h, "photos", ctx: ctx).first.map { $0 == "pics" || $0 == "IMG_1.jpg" } ?? false, "a plain kind word also lists names with it")
        // the line under the field
        check(QueryChips.items(indexParse(text: "pdfs from last month", ctx: ctx)) == ["PDF", "Modified last month"], "the chips say how a query was read: \(QueryChips.items(indexParse(text: "pdfs from last month", ctx: ctx)))")
        check(QueryChips.items(indexParse(text: "bigger than 500MB videos", ctx: ctx)).contains("Larger than \(formatSize(bytes: 500_000_001))"), "the size shows in the chips")
        check(QueryChips.isStructured(indexParse(text: "report", ctx: ctx)) == false, "a name alone has no line")

        // 4. incremental changes and what they write
        let before = h.stats()
        write(data.appendingPathComponent("Report 2025.pdf"), 7)
        try? fm.moveItem(at: data.appendingPathComponent("small.mp4"), to: data.appendingPathComponent("tiny.mp4"))
        try? fm.removeItem(at: data.appendingPathComponent("movie.mp4"))
        h.refresh(paths: [data.path], deep: false, eventId: 5)
        let after = h.stats()
        check(names(h, "report 2025", ctx: ctx) == ["Report 2025.pdf"], "a new file is found")
        check(names(h, "tiny", ctx: ctx) == ["tiny.mp4"] && names(h, "small", ctx: ctx).isEmpty, "a renamed file is found by its new name only")
        check(names(h, "movie.mp4", ctx: ctx).isEmpty, "a deleted file is gone")
        check(after.writtenBase == before.writtenBase && after.writtenLog > before.writtenLog && after.writtenLog - before.writtenLog < 800, "three changes write \(after.writtenLog - before.writtenLog) bytes to the log, none to the base")
        write(data.appendingPathComponent("brand/new/deeper/deep-note.txt"), 3)
        h.refresh(paths: [data.appendingPathComponent("brand/new/deeper").path], deep: false, eventId: 6)
        check(names(h, "deep-note", ctx: ctx) == ["deep-note.txt"], "a folder made at once with its parents is found from the folder named")
        try? fm.removeItem(at: data.appendingPathComponent("brand"))
        h.refresh(paths: [data.appendingPathComponent("brand").path], deep: false, eventId: 7)
        check(names(h, "deep-note", ctx: ctx).isEmpty && names(h, "brand", ctx: ctx).isEmpty, "a removed folder takes what is in it")
        // 1,000 single-file changes
        let b1 = h.stats()
        let busy = data.appendingPathComponent("busy")
        for i in 0..<1000 {
            write(busy.appendingPathComponent("change-\(i).txt"), 1)
            h.refresh(paths: [busy.path], deep: false, eventId: UInt64(100 + i))
        }
        let b2 = h.stats()
        let perChange = (b2.writtenLog - b1.writtenLog) / 1000
        check(b2.writtenBase == b1.writtenBase && perChange < 250, "1,000 single-file changes wrote \(b2.writtenLog - b1.writtenLog) bytes to the log (\(perChange) each) and \(b2.writtenBase - b1.writtenBase) to the base")
        check(names(h, "change-999", ctx: ctx) == ["change-999.txt"], "…and all of them are there")
        let diskBefore = h.diskBytes()

        // 5. restart: base and log give the same answers, nothing is read again
        let usedRank = names(h, "budget", ctx: ctx)
        let checkpoint = h.stats().checkpoint
        let h2 = IndexHandle.open(dir: storeURL.path)
        check(h2.stats().phase == "ready" && h2.stats().entries == h.stats().entries, "a reopened index is ready with the same \(h2.stats().entries) rows")
        check(names(h2, "budget", ctx: ctx) == usedRank && usedRank.first == "budget-b.txt" && names(h2, "tiny", ctx: ctx) == ["tiny.mp4"] && names(h2, "change-500", ctx: ctx) == ["change-500.txt"], "…and answers the same, what was opened too")
        check(h2.stats().checkpoint == checkpoint && !h2.configure(cfg: cfg, eventId: 9), "the file-event position is kept, and the same configuration is not scanned again")
        check(h2.diskBytes() == diskBefore, "opening writes nothing")
        let w0 = h2.stats().writtenBase
        h2.compact()
        check(h2.stats().writtenBase > w0 && h2.stats().logBytes <= 16 && h2.searchText(text: "change-1", ctx: ctx, opts: IndexSearchOptions(scope: nil, subfolders: true, includeHidden: false, caseSensitive: false, limit: 5, fuzzy: false, kind: nil, exts: [])).total > 100, "compacting folds the log into a new base")
        var other = cfg
        other.skipNames = ["node_modules", "pics"]
        check(h2.configure(cfg: other, eventId: 10), "another configuration is scanned again")
        waitReady(h2)
        check(names(h2, "img_1", ctx: ctx).isEmpty && names(h2, "pics", ctx: ctx) == ["pics"], "…with its new rules")

        // 6. Recents, large files, duplicates
        let recents = h2.recentFiles(since: Int64(Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970), limit: 5000).map { ($0.path as NSString).lastPathComponent }
        check(recents.contains("Report 2025.pdf") && !recents.contains("my-report.txt"), "Recents: files changed in the last 7 days, not a 40-day-old one")
        let scan = h2.findDuplicates(minSize: 1000)
        spin(10) { scan.isDone() }
        let groups = scan.groups()
        check(groups.count == 1 && groups[0].paths.count == 2 && groups[0].paths.allSatisfy { $0.hasSuffix("copy1.bin") || $0.hasSuffix("copy2.bin") }, "duplicates: two files of the same content, not the one of the same size: \(groups.map(\.paths))")
        if let g = groups.first, g.paths.count == 2 {
            let keep = g.paths[0], other = g.paths[1]
            let (result, trashed, different) = DuplicatesView.trashCopies([(keep, [other])])
            var pairs: [(from: URL, to: URL)] = []
            if case .success(let p) = result { pairs = p }
            check(trashed == [other] && different == 0 && fm.fileExists(atPath: keep) && !fm.fileExists(atPath: other), "keep one: the other copy goes to the Trash, the kept one stays")
            FileUndo.shared.record(.moves(pairs), title: "test")
            FileUndo.shared.manager.undo()
            check(fm.fileExists(atPath: other), "…and ⌘Z puts it back")
            // a copy that changed since the scan is not trashed
            try? Data(repeating: 1, count: 4000).write(to: URL(fileURLWithPath: other))
            let (r2, t2, d2) = DuplicatesView.trashCopies([(keep, [other])])
            _ = r2
            check(t2.isEmpty && d2 == 1 && fm.fileExists(atPath: other), "a copy that changed since the scan stays")
            for p in pairs { try? fm.removeItem(at: p.from) }
        }

        // 7. path suggestions and Frequent folders
        let projects = data.appendingPathComponent("Projects")
        let here = PathSuggest.local("acme", current: projects, visited: [], showHidden: false).map { $0.url.lastPathComponent }
        check(Set(here) == ["acme-web", "acme-api"], "path suggestions: folders of the folder shown by their name: \(here)")
        check(PathSuggest.local(projects.path + "/acme-w", current: data, visited: [], showHidden: false).map { $0.url.lastPathComponent } == ["acme-web"], "a typed path lists the folders inside as you type")
        check(PathSuggest.local(projects.path + "/", current: data, visited: [], showHidden: false).count == 2, "after a slash, all the folders inside")
        check(PathSuggest.local("Proj/acme", current: data, visited: [], showHidden: false).map { $0.url.lastPathComponent }.isEmpty, "a relative path needs the folders on its way to exist by name")
        let merged = PathSuggest.merge([], indexed: [data.path + "/Projects/acme-web", data.path + "/Projects/acme-web", data.path + "/pics"], typed: "acme")
        check(merged.count == 2 && merged[0].lastPathComponent == "acme-web", "indexed folders are merged, once each, the best fit first")
        let entries: [FolderHistory.Entry] = [
            .init(path: "/a", visits: 9, last: 1), .init(path: "/b", visits: 3, last: 5), .init(path: "/c", visits: 1, last: 9), .init(path: "/d", visits: 3, last: 7), .init(path: "/home", visits: 50, last: 1), .init(path: "/fav", visits: 20, last: 1),
        ]
        let top = FolderHistory.topVisited(entries, limit: 3, skipping: ["/fav"], home: "/home", exists: { _ in true }).map(\.path)
        check(top == ["/a", "/d", "/b"], "Frequent: by visits, then recency, without favorites, home or one-time visits: \(top)")

        // 8. the live feed, saved searches and the options in an address
        let service = IndexService.shared
        IndexService.storeDirOverride = root.appendingPathComponent("index-service-store")
        let savedDefaults = (UserDefaults.standard.object(forKey: "indexFolders"), UserDefaults.standard.object(forKey: "indexSkipDeps"))
        AppSettings.indexFolders = [data.path]
        service.start()
        spin(30) { service.ready }
        check(service.ready && service.canServe(data) && !service.canServe(URL(fileURLWithPath: "/usr")), "the service scans the folders of the settings and serves them, not others")
        var options = SearchOptions()
        options.engine = .index
        options.matchCase = true
        let url = BrowserTab.searchURL(root: data, query: "saved-live", options: options)
        let spec = BrowserTab(url: url).searchSpec
        check(spec?.options.engine == .index && spec?.options.matchCase == true && spec?.query == "saved-live", "the engine and Match case are in the address of a search")
        let saved = SavedSearches.add(name: "Saved live", url: url)
        spin(5) { SavedSearches.counts[saved.id] != nil }
        check(SavedSearches.counts[saved.id] == 0, "a saved search counts what it finds: nothing yet")
        write(data.appendingPathComponent("saved-live-1.txt"), 4)
        // the folder's changes arrive by themselves (file events), a moment later
        spin(15) { !(service.handle.map { names($0, "saved-live", ctx: ctx) } ?? []).isEmpty }
        check(service.handle.map { names($0, "saved-live", ctx: ctx) } == ["saved-live-1.txt"], "a file made on disk reaches the index by itself, through file events")
        SavedSearches.refreshCounts()
        spin(5) { SavedSearches.counts[saved.id] == 1 }
        check(SavedSearches.counts[saved.id] == 1, "…and the saved search finds it: it stays live as files change")
        try? fm.removeItem(at: data.appendingPathComponent("saved-live-1.txt"))
        spin(15) { (service.handle.map { names($0, "saved-live", ctx: ctx) } ?? ["x"]).isEmpty }
        SavedSearches.refreshCounts()
        spin(5) { SavedSearches.counts[saved.id] == 0 }
        check(SavedSearches.counts[saved.id] == 0, "…and loses it when the file goes")
        SavedSearches.remove(saved.id)
        check(SavedSearches.all.allSatisfy { $0.id != saved.id }, "a saved search can be removed")
        service.stop(deleteFiles: true)
        check(!fm.fileExists(atPath: IndexService.storeDir.appendingPathComponent("index.base").path), "turning the index off deletes what it saved")
        if let v = savedDefaults.0 { UserDefaults.standard.set(v, forKey: "indexFolders") } else { UserDefaults.standard.removeObject(forKey: "indexFolders") }
        if let v = savedDefaults.1 { UserDefaults.standard.set(v, forKey: "indexSkipDeps") } else { UserDefaults.standard.removeObject(forKey: "indexSkipDeps") }
        IndexService.storeDirOverride = nil

        // 9. at size (RF_SELFTEST_BIG=<files>)
        if let n = ProcessInfo.processInfo.environment["RF_SELFTEST_BIG"].flatMap(UInt64.init) { big(root: root, files: n, check: check) }
        h.clear()
        h2.clear()
    }

    private static func big(root: URL, files: UInt64, check: Check) {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("index-big")
        let t0 = Date()
        let made = indexGenerateTree(root: dir.path, files: files, perDir: 50)
        print("BIG: generated \(made) rows in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
        let real = dir.resolvingSymlinksInPath()
        let store = root.appendingPathComponent("index-big-store")
        let rss0 = IndexService.residentBytes()
        let h = IndexHandle.open(dir: store.path)
        let t1 = Date()
        _ = h.configure(cfg: IndexConfig(roots: [real.path], excludes: [], skipNames: [], journal: ""), eventId: 1)
        waitReady(h, 600)
        let build = Date().timeIntervalSince(t1)
        let s = h.stats()
        let rssDelta = IndexService.residentBytes() &- rss0
        let per100k = Double(s.memBytes) / 1e6 / (Double(s.entries) / 1e5)
        print("BIG: build \(String(format: "%.2f", build)) s for \(s.entries) rows · index memory \(s.memBytes >> 20) MB (\(String(format: "%.1f", per100k)) MB per 100k rows) · process memory grew \(rssDelta >> 20) MB · base \(s.baseBytes >> 10) KB")
        check(s.entries >= files, "the big tree is indexed: \(s.entries) rows")
        let ctx = IndexParseContext(now: Int64(Date().timeIntervalSince1970), tzOffset: 0, decimalSizes: true)
        for q in ["report", "invoice final", "photo pdf"] {
            let t = Date()
            let a = h.searchText(text: q, ctx: ctx, opts: IndexSearchOptions(scope: nil, subfolders: true, includeHidden: false, caseSensitive: false, limit: 50, fuzzy: true, kind: nil, exts: []))
            print("BIG: search “\(q)” → \(a.total) matches in \(String(format: "%.1f", Date().timeIntervalSince(t) * 1000)) ms")
        }
        let busy = real.appendingPathComponent("g0/h0/i0/folder-0")
        let b1 = h.stats()
        let t2 = Date()
        for i in 0..<1000 {
            write(busy.appendingPathComponent("bigchange-\(i).txt"), 1)
            h.refresh(paths: [busy.path], deep: false, eventId: UInt64(10 + i))
        }
        let b2 = h.stats()
        print("BIG: 1000 single-file changes → \(b2.writtenLog - b1.writtenLog) bytes appended to the log (\((b2.writtenLog - b1.writtenLog) / 1000) per change), \(b2.writtenBase - b1.writtenBase) bytes written to the base (\(s.baseBytes >> 10) KB), \(String(format: "%.1f", Date().timeIntervalSince(t2))) s")
        check(b2.writtenBase == b1.writtenBase && (b2.writtenLog - b1.writtenLog) < 1000 * 250, "bytes written for 1,000 changes follow the changes, not the index")
        let t3 = Date()
        let again = IndexHandle.open(dir: store.path)
        print("BIG: reopened in \(String(format: "%.0f", Date().timeIntervalSince(t3) * 1000)) ms with \(again.stats().entries) rows")
        again.clear()
        h.clear()
        try? fm.removeItem(at: dir)
        try? fm.removeItem(at: store)
    }
}
