import AppKit

/// Development aid (RF_SELFTEST): Quick Select's matching, the filter box's tag terms, and the
/// search options: the query Spotlight is given, what the Rust walk is told, the address of a
/// search, and (where Spotlight indexes the scratch folder) a real search by contents.
@MainActor
enum SelectSearchTest {
    typealias Check = (Bool, String) -> Void

    private static func names(_ text: String, in items: [(String, Bool)], tags: [String: [String]] = [:]) -> [String] {
        let m = NameTerms.parse(text).matcher()
        return items.filter { item in m.matches(name: item.0, isDir: item.1, tags: { tags[item.0] ?? [] }) }.map(\.0)
    }

    static func run(_ check: Check) {
        let items: [(String, Bool)] = [
            ("IMG_001.JPG", false), ("img_002.png", false), ("IMG_10.jpgx", false), ("Annual REPORT 2024.pdf", false), ("report.pdf", false),
            ("zażółć.txt", false), ("Holiday.mov", false), ("Projects", true), ("Photos.app", true), ("notes.md", false),
        ]
        let tags = ["IMG_001.JPG": ["Pilne"], "report.pdf": ["Do zrobienia", "Pilne"], "notes.md": ["Zrobione"]]

        // wildcards, case, extensions, kinds, words, phrases
        check(names("*.jpg", in: items) == ["IMG_001.JPG"], "pattern *.jpg matches a name by its end, any case, and not .jpgx")
        check(names("IMG_*", in: items) == ["IMG_001.JPG", "img_002.png", "IMG_10.jpgx"], "pattern IMG_* matches any case")
        check(names("img_00?.*", in: items) == ["IMG_001.JPG", "img_002.png"], "? stands for one character")
        check(names("zazolc", in: items) == ["zażółć.txt"], "accents do not matter")
        check(names(".png", in: items) == ["img_002.png"], ".png is an extension")
        check(names("ext:jpg,mov", in: items) == ["IMG_001.JPG", "Holiday.mov"], "ext: takes a list")
        check(names("kind:image", in: items) == ["IMG_001.JPG", "img_002.png"], "kind:image is the image extensions")
        check(names("rodzaj:wideo", in: items) == ["Holiday.mov"], "a Polish kind word works")
        check(names("kind:folder", in: items) == ["Projects", "Photos.app"], "kind:folder is the folders")
        check(names("report 2024", in: items) == ["Annual REPORT 2024.pdf"], "words must all be in the name")
        check(names("\"annual report\"", in: items) == ["Annual REPORT 2024.pdf"], "a quoted phrase is one word")
        check(names("report .pdf", in: items) == ["Annual REPORT 2024.pdf", "report.pdf"], "a word and an extension together")
        check(NameTerms.parse("tag:").isEmpty && NameTerms.parse("kind:").isEmpty && NameTerms.parse("  ").isEmpty, "a key still being typed asks for nothing")

        // tags
        check(names("tag:pilne", in: items, tags: tags) == ["IMG_001.JPG", "report.pdf"], "tag:pilne matches any case")
        check(names("tag:\"Do zrobienia\"", in: items, tags: tags) == ["report.pdf"], "a tag with a space in quotes")
        check(names("tag:Zrobione,Pilne", in: items, tags: tags) == ["IMG_001.JPG", "report.pdf", "notes.md"], "tag:a,b is either")
        check(names("tag:Pilne tag:\"Do zrobienia\"", in: items, tags: tags) == ["report.pdf"], "several tag: words are all required")
        check(names("tag:Pilne *.pdf", in: items, tags: tags) == ["report.pdf"], "tag and pattern together")
        let split = NameTerms.splitTags("holiday tag:Pilne kind:video")
        check(split?.rest == "holiday kind:video" && split?.groups == [["Pilne"]] && NameTerms.splitTags("holiday") == nil, "the filter box hands tag terms apart from the name filter")

        // what the Rust walk is told, and what it can't tell
        check(NameTerms.parse("\"my file\" .jpg tag:Red").rustText == "my file ext:jpg" && NameTerms.parse("tag:Red").rustText == "*", "the Rust walk gets the name part (no quotes) and extensions, not tags; tags alone ask for every name")
        check(NameTerms.parse("kind:pdf").rustText == "ext:pdf" && NameTerms.parse("kind:folder x").rustText == "x", "a kind is its extensions; folders are checked on the hits")
        check(NameTerms.parse("kind:pdf ext:png").rustText == "ext:-", "a kind and an extension it lacks match nothing")

        // Spotlight's query
        func q(_ text: String, _ configure: (inout SearchOptions) -> Void = { _ in }) -> String? {
            var o = SearchOptions()
            o.engine = .spotlight
            configure(&o)
            return SearchPlan(text: text, options: o).spotlightQuery
        }
        check(q("rapor") == "kMDItemFSName == \"*rapor*\"cd", "Spotlight name query: \(q("rapor") ?? "nil")")
        check(q("zebra") { $0.scope = .content } == "kMDItemTextContent == \"*zebra*\"cd", "Spotlight content query")
        check(q("zebra") { $0.scope = .both } == "(kMDItemFSName == \"*zebra*\"cd || kMDItemTextContent == \"*zebra*\"cd)", "Spotlight names-and-contents query")
        check(q("a b") == "kMDItemFSName == \"*a*\"cd && kMDItemFSName == \"*b*\"cd", "every word is required")
        check(q("IMG_*") == "kMDItemFSName == \"IMG_*\"cd" && q("IMG_0?") == "kMDItemFSName == \"IMG_0*\"cd", "a pattern keeps its wildcards")
        check(q("*zebra*") { $0.scope = .content } == "kMDItemTextContent == \"*zebra*\"cd", "a pattern in contents searches its words")
        check(q("x .pdf") == "kMDItemFSName == \"*x*\"cd && kMDItemFSName == \"*.pdf\"cd", "an extension")
        check(q("", { $0.kind = .image }) == "kMDItemContentTypeTree == \"public.image\"cd", "a kind alone")
        check(q("", { $0.tags = ["Do zrobienia"] }) == "kMDItemUserTags == \"Do zrobienia\"cd", "a tag alone")
        check(q("tag:a,b ext:txt,md") == "(kMDItemFSName == \"*.txt\"cd || kMDItemFSName == \"*.md\"cd) && (kMDItemUserTags == \"a\"cd || kMDItemUserTags == \"b\"cd)", "criteria typed in the text")
        check(q("say \"hi\\there\"") == "kMDItemFSName == \"*say*\"cd && kMDItemFSName == \"*hi\\\\there*\"cd", "quotes and backslashes are escaped")
        check(q("") == nil, "nothing typed, nothing chosen: no query")
        check(q("report", { $0.kind = .pdf; $0.tags = ["Pilne"]; $0.exts = [".PDF", " "] }) == "kMDItemFSName == \"*report*\"cd && kMDItemFSName == \"*.pdf\"cd && kMDItemContentTypeTree == \"com.adobe.pdf\"cd && kMDItemUserTags == \"Pilne\"cd", "all of it together")
        check(SearchOptions(items: [URLQueryItem(name: "engine", value: "rustyfiles"), URLQueryItem(name: "in", value: "content")]).scope == .name, "the Rust walk can't read contents")

        // which paths Spotlight reports count
        let r = "/Users/x/Docs"
        check(SpotlightJob.accepts("/Users/x/Docs/a.txt", roots: [r], subfolders: true, includeHidden: false)
            && SpotlightJob.accepts("/Users/x/Docs/sub/deep/a.txt", roots: [r], subfolders: true, includeHidden: false), "Spotlight hits below the folder count")
        check(!SpotlightJob.accepts("/Users/x/Docs", roots: [r], subfolders: true, includeHidden: false), "the folder itself is not a hit")
        check(!SpotlightJob.accepts("/Users/x/Docs/sub/a.txt", roots: [r], subfolders: false, includeHidden: false)
            && SpotlightJob.accepts("/Users/x/Docs/a.txt", roots: [r], subfolders: false, includeHidden: false), "without subfolders only the folder's own items")
        check(!SpotlightJob.accepts("/Users/x/Docs/.git/config", roots: [r], subfolders: true, includeHidden: false)
            && SpotlightJob.accepts("/Users/x/Docs/.git/config", roots: [r], subfolders: true, includeHidden: true), "hidden items only when shown")
        check(!SpotlightJob.accepts("/Users/x/Docs/Foo.app/Contents/x", roots: [r], subfolders: true, includeHidden: false)
            && SpotlightJob.accepts("/Users/x/Docs/Foo.app", roots: [r], subfolders: true, includeHidden: false), "what is inside a package is not a hit, the package is")

        check(!SpotlightJob.accepts("/Elsewhere/a.txt", roots: [r], subfolders: true, includeHidden: false)
            && !SpotlightJob.accepts("/Users/x/Docs2/a.txt", roots: [r], subfolders: true, includeHidden: false), "a path from outside the folder is not a hit")
        check(SpotlightJob.accepts("/private/tmp/x/a.txt", roots: ["/private/tmp/x", "/tmp/x"], subfolders: true, includeHidden: false)
            && SpotlightJob.accepts("/tmp/x/a.txt", roots: ["/private/tmp/x", "/tmp/x"], subfolders: true, includeHidden: false), "a folder may be spelled with or without /private")

        // a search is an address
        var o = SearchOptions()
        o.engine = .spotlight
        o.scope = .both
        o.subfolders = false
        o.kind = .video
        o.exts = ["mov"]
        o.tags = ["Pilne", "A,B"]
        let url = BrowserTab.searchURL(root: URL(fileURLWithPath: "/tmp/x"), query: "zebra", options: o)
        let tab = BrowserTab(url: url)
        check(tab.searchSpec?.options == o.normalized && tab.searchSpec?.query == "zebra" && tab.searchSpec?.root.path == "/tmp/x", "a search's options survive its address")
        check(BrowserTab.searchURL(root: URL(fileURLWithPath: "/tmp/x"), query: "a").absoluteString == "rustyfiles:search?root=/tmp/x&q=a", "a plain search's address is unchanged")

        listTests(check)
        capTest(check)
    }

    /// A tag-only search over more names than the walk buffers: every tagged file is found, the walk
    /// is not cut short while the caller is slow to take what it found.
    private static func capTest(_ check: Check) {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: "/tmp/rf-dev-selectsearch/cap-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let folders = 8, per = 6_500
        for f in 0..<folders {
            let d = dir.appendingPathComponent("d\(f)")
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            for i in 0..<per { fm.createFile(atPath: d.appendingPathComponent("f\(i)").path, contents: nil) }
        }
        for n in ["d1/f7", "d4/f100", "d7/f6499"] {
            var u = dir.appendingPathComponent(n)
            try? (u as NSURL).setResourceValue(["Pilne"], forKey: .tagNamesKey)
            u.removeAllCachedResourceValues()
        }
        let plan = SearchPlan(text: "tag:Pilne", options: SearchOptions())
        let job = SearchJob.start(root: dir.path, query: plan.terms.rustText, includeHidden: false, subfolders: true)
        // slow to take: the buffer fills while nothing is taken
        Thread.sleep(forTimeInterval: 1.5)
        var all: [String] = []
        while true {
            let finished = job.isDone()
            all += job.take()
            if finished { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let found = plan.checked(all).map { URL(fileURLWithPath: $0).lastPathComponent }.sorted()
        check(all.count >= folders * per && found == ["f100", "f6499", "f7"], "a tag-only search over \(all.count) names finds all three tagged files (\(found))")
    }

    /// The list: Quick Select in every view, and the filter box's tag terms, on real files.
    private static func listTests(_ check: Check) {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: "/tmp/rf-dev-selectsearch/selftest-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for n in ["a.jpg", "b.jpg", "c.png", "d.txt", "IMG_1.mov"] { fm.createFile(atPath: dir.appendingPathComponent(n).path, contents: Data("x".utf8)) }
        for n in ["a.jpg", "d.txt"] {
            var u = dir.appendingPathComponent(n)
            try? (u as NSURL).setResourceValue(["Pilne"], forKey: .tagNamesKey)
            u.removeAllCachedResourceValues()
        }
        guard let folder = try? Folder.open(path: dir.path, column: .name, ascending: true, foldersFirst: true, showHidden: false) else {
            return check(false, "a scratch folder opens for the Quick Select tests")
        }
        let list = FileListController()
        list.show(folder, at: dir, selecting: [])
        // the tags are read off the main thread: the run loop turns until they are in
        func spin(_ what: String, until done: () -> Bool) {
            let end = Date().addingTimeInterval(10)
            while !done() && Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
            if !done() { check(false, "waited for \(what)") }
        }
        var ready = false
        list.loadTags { ready = true }
        spin("the tags") { ready }
        check(list.tagsLoaded, "tags are read off the main thread and then known")
        for mode in [ViewMode.details, .tiles, .cards, .list, .columns, .gallery] {
            list.setViewMode(mode)
            list.quickSelect(NameTerms.parse("*.jpg"), .replace)
            var ok = list.selectedNames == ["a.jpg", "b.jpg"]
            list.quickSelect(NameTerms.parse(".png"), .add)
            ok = ok && list.selectedNames == ["a.jpg", "b.jpg", "c.png"]
            list.quickSelect(NameTerms.parse("b.*"), .remove)
            ok = ok && list.selectedNames == ["a.jpg", "c.png"]
            list.quickSelect(NameTerms.parse("tag:Pilne"), .replace)
            ok = ok && list.selectedNames == ["a.jpg", "d.txt"]
            list.quickSelect(NameTerms.parse("img_*"), .replace)
            ok = ok && list.selectedNames == ["IMG_1.mov"]
            list.quickSelect(NameTerms.parse("nomatchatall"), .replace)
            ok = ok && list.selectedNames.isEmpty
            check(ok, "Quick Select replaces, adds and removes in the \(mode) view (\(list.selectedNames))")
        }
        list.setViewMode(.details)
        list.filter = "tag:Pilne"
        spin("the tag filter") { list.folder?.count() == 2 }
        check((0..<Int(list.folder?.count() ?? 0)).compactMap { list.folder?.item(row: UInt32($0))?.name } == ["a.jpg", "d.txt"], "tag:Pilne in the filter box lists only the tagged files")
        list.filter = "tag:Pilne .txt"
        spin("the tag filter with an extension") { list.folder?.count() == 1 }
        check(list.folder?.count() == 1, "tag: and an extension in the filter box together")
        // a load that the lookup is replaced during does not leave the filter waiting for it
        list.filter = ""
        list.filter = "tag:Pilne"
        list.forgetTags()
        spin("the tag filter after the tags were forgotten") { list.folder?.count() == 2 }
        check(list.folder?.count() == 2, "a tag filter still filters when the tags are forgotten while they are read")
        // a refresh of the same folder reads the tags again; an edit made here does too
        var b = dir.appendingPathComponent("b.jpg")
        try? (b as NSURL).setResourceValue(["Pilne"], forKey: .tagNamesKey)
        b.removeAllCachedResourceValues()
        if let again = try? Folder.open(path: dir.path, column: .name, ascending: true, foldersFirst: true, showHidden: false) {
            list.show(again, at: dir, selecting: [])
        }
        spin("the tag filter after a refresh") { list.folder?.count() == 3 }
        check(list.folder?.count() == 3, "a file tagged elsewhere shows in the tag filter after a refresh")
        try? (b as NSURL).setResourceValue([String](), forKey: .tagNamesKey)
        b.removeAllCachedResourceValues()
        TagStore.edited()
        spin("the tag filter after an edit") { list.folder?.count() == 2 }
        check(list.folder?.count() == 2, "a tag taken off here leaves the tag filter at once")
        list.filter = ""
        check(list.folder?.count() == 5, "clearing the filter brings every file back")

        // the Rust walk: tags only, folders only, a quoted phrase
        func found(_ text: String) -> [String] {
            let plan = SearchPlan(text: text, options: SearchOptions())
            let job = SearchJob.start(root: dir.path, query: plan.terms.rustText, includeHidden: false, subfolders: true)
            while !job.isDone() { Thread.sleep(forTimeInterval: 0.01) }
            return plan.checked(job.take()).map { URL(fileURLWithPath: $0).lastPathComponent }.sorted()
        }
        fm.createFile(atPath: dir.appendingPathComponent("my file.txt").path, contents: Data("x".utf8))
        try? fm.createDirectory(at: dir.appendingPathComponent("sub/inner"), withIntermediateDirectories: true)
        check(found("tag:Pilne") == ["a.jpg", "d.txt"], "a search by tag alone finds the tagged files (\(found("tag:Pilne")))")
        check(found("kind:folder") == ["inner", "sub"], "a search for folders alone finds the folders (\(found("kind:folder")))")
        check(found("\"my file\"") == ["my file.txt"], "a quoted phrase is found by the rustyfiles search (\(found("\"my file\"")))")
        check(found("tag:Pilne \"my file\"").isEmpty && found("tag:Pilne .txt") == ["d.txt"], "tags narrow the words and extensions")

        // the Rust walk: with subfolders, then without
        let deep = dir.appendingPathComponent("sub/inner")
        fm.createFile(atPath: deep.appendingPathComponent("zz-deep.txt").path, contents: Data("x".utf8))
        fm.createFile(atPath: dir.appendingPathComponent("zz-top.txt").path, contents: Data("x".utf8))
        func walk(_ subfolders: Bool) -> [String] {
            let job = SearchJob.start(root: dir.path, query: "zz-", includeHidden: false, subfolders: subfolders)
            while !job.isDone() { Thread.sleep(forTimeInterval: 0.01) }
            return job.take().map { URL(fileURLWithPath: $0).lastPathComponent }.sorted()
        }
        check(walk(true) == ["zz-deep.txt", "zz-top.txt"], "the rustyfiles search goes into subfolders by default")
        check(walk(false) == ["zz-top.txt"], "the rustyfiles search without subfolders stays in the folder")
    }

    /// Spotlight for real: files with a word inside them in an indexed scratch folder are found by that word
    /// (and by their tag), and not found by a word that is not in them. Skipped where the folder isn't indexed.
    static func runSpotlight(_ check: @escaping Check, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let token = "zebrafruit" + UUID().uuidString.prefix(8).lowercased().filter(\.isLetter)
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("rf-dev-selectsearch-scratch/selftest-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try? "the \(token) is here".write(to: dir.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
        try? "deep \(token)".write(to: dir.appendingPathComponent("sub/deep.md"), atomically: true, encoding: .utf8)
        try? "nothing".write(to: dir.appendingPathComponent("\(token)-name.txt"), atomically: true, encoding: .utf8)
        // a name with a newline in it is one path, not two
        let oddName = "\(token)\nbreak.txt"
        try? "nothing".write(to: dir.appendingPathComponent(oddName), atomically: true, encoding: .utf8)
        var tagged = dir.appendingPathComponent("tagged.txt")
        try? "tagged".write(to: tagged, atomically: true, encoding: .utf8)
        try? (tagged as NSURL).setResourceValue(["PilneTest"], forKey: .tagNamesKey)
        tagged.removeAllCachedResourceValues()
        func finish() {
            try? fm.removeItem(at: dir)
            done()
        }
        var tries = 0
        func attempt() {
            tries += 1
            var options = SearchOptions()
            options.engine = .spotlight
            options.scope = .content
            let plan = SearchPlan(text: token, options: options)
            let job = SpotlightJob(root: dir, query: plan.spotlightQuery ?? "", subfolders: true, includeHidden: false)
            wait(job) { hits in
                let found = Set(hits.map { URL(fileURLWithPath: $0).lastPathComponent })
                if found.count < 2 && tries < 45 {
                    // Spotlight indexes a few seconds after a file is written; a folder it never gets to is not indexed
                    if tries == 25, !SpotlightJob.indexed(job.root) {
                        print("SKIP Spotlight search by contents: \(dir.path) is not indexed")
                        return finish()
                    }
                    return DispatchQueue.main.asyncAfter(deadline: .now() + 1) { attempt() }
                }
                check(found == ["inside.txt", "deep.md"], "Spotlight finds the word inside files, in subfolders too (\(found.sorted()))")
                search(dir, token, { $0.scope = .name }) { names in
                    check(names == ["\(token)-name.txt", oddName].sorted(), "Spotlight by name finds the names (a newline in one of them too), not the contents (\(names))")
                    search(dir, token, { $0.scope = .both }) { names in
                        check(names == ["inside.txt", "deep.md", "\(token)-name.txt", oddName].sorted(), "Spotlight by names and contents finds both (\(names))")
                        search(dir, token, { $0.scope = .content; $0.subfolders = false }) { names in
                            check(names == ["inside.txt"], "without subfolders only the folder's own items are found (\(names))")
                            search(dir, "", { $0.tags = ["PilneTest"] }) { names in
                                check(names == ["tagged.txt"], "Spotlight finds files by tag (\(names))")
                                search(dir, "", { $0.kind = .pdf; $0.exts = ["txt"] }) { names in
                                    check(names.isEmpty, "a kind and an extension it lacks find nothing (\(names))")
                                    finish()
                                }
                            }
                        }
                    }
                }
            }
        }
        attempt()
    }

    private static func search(_ dir: URL, _ text: String, _ configure: (inout SearchOptions) -> Void, _ then: @escaping ([String]) -> Void) {
        var options = SearchOptions()
        options.engine = .spotlight
        configure(&options)
        let plan = SearchPlan(text: text, options: options)
        guard let query = plan.spotlightQuery else { return then([]) }
        let job = SpotlightJob(root: dir, query: query, subfolders: plan.options.subfolders, includeHidden: false)
        wait(job) { then(Set($0.map { URL(fileURLWithPath: $0).lastPathComponent }).sorted()) }
    }

    /// Calls back with everything `job` found, once it is done.
    private static func wait(_ job: SpotlightJob, _ then: @escaping ([String]) -> Void) {
        var all: [String] = []
        func poll() {
            let finished = job.isDone()
            all += job.take()
            if finished { return then(all) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
        }
        poll()
    }
}
