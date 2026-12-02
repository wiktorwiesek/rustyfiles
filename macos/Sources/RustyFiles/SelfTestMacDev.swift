import AppKit
import ImageIO

/// Self-test (RF_SELFTEST) for project tools, the update checker, the rustyfiles command and Ask: scratch projects
/// and apps, a fixture appcast, the real launcher script run by `sh` with a stand-in for `open`, plans checked
/// and run on scratch files. Nothing here uses the network or the user's own folders; what goes to the Trash is
/// removed from it again by its exact path.
@MainActor
enum MacDevSelfTest {
    typealias Check = (Bool, String) -> Void

    private static func write(_ url: URL, _ text: String = "x", bytes: Int? = nil) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let bytes { try? Data(repeating: 7, count: bytes).write(to: url) } else { try? text.write(to: url, atomically: true, encoding: .utf8) }
    }

    /// Runs the main loop until `done` (async work reports back through it).
    private static func spin(_ seconds: Double = 20, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    private static func exec(_ program: URL, _ args: [String], cwd: URL? = nil, env: [String: String] = [:]) -> (status: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = program
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        let errReader = PipeReader(err.fileHandleForReading)
        guard (try? p.run()) != nil else { return (-1, "", "") }
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = errReader.finish()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    static func run(_ root: URL, _ check: @escaping Check) {
        let work = root.appendingPathComponent("macdev", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        projectChecks(work, check)
        updateChecks(work, check)
        commandLineChecks(work, check)
        askChecks(work, check)
    }

    // MARK: project tools

    private static func projectChecks(_ work: URL, _ check: Check) {
        let fm = FileManager.default
        let p = work.appendingPathComponent("projects", isDirectory: true)

        // Node (pnpm), with a Makefile, build folders, and a symlinked folder that must not be offered
        let node = p.appendingPathComponent("web app")
        write(node.appendingPathComponent("package.json"), #"{"name":"w","scripts":{"lint":"eslint .","test":"vitest","dev":"vite","build":"vite build","weird name":"echo hi"}}"#)
        write(node.appendingPathComponent("pnpm-lock.yaml"))
        write(node.appendingPathComponent("node_modules/a/blob.bin"), bytes: 100_000)
        write(node.appendingPathComponent("node_modules/b/blob.bin"), bytes: 50_000)
        write(node.appendingPathComponent("dist/index.js"), bytes: 10)
        try? fm.createDirectory(at: p.appendingPathComponent("elsewhere"), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: node.appendingPathComponent(".next"), withDestinationURL: p.appendingPathComponent("elsewhere"))
        write(node.appendingPathComponent("Makefile"), "CC := gcc\n.PHONY: all\nall: build ## build everything\nbuild:\n\techo b\n%.o: %.c\n\t$(CC)\nclean:\n\trm -rf out\nVAR = x\n")
        let nodeInfo = ProjectDetector.detect(node)
        check(nodeInfo?.kinds == [ProjectKindInfo(kind: .node, detail: "pnpm")], "a package.json folder is a Node project, with pnpm from its lock file (\(String(describing: nodeInfo?.kinds)))")
        let nodeScripts = nodeInfo?.scripts.filter { $0.source == "package.json" } ?? []
        check(nodeScripts.map(\.name) == ["dev", "build", "test", "lint", "weird name"], "package.json scripts: the usual ones first (\(nodeScripts.map(\.name)))")
        check(nodeScripts.first?.command == "pnpm run dev" && nodeScripts.last?.command == "pnpm run 'weird name'", "a script runs through the project's package manager, its name quoted (\(nodeScripts.last?.command ?? ""))")
        let makes = nodeInfo?.scripts.filter { $0.source == "Makefile" }.map(\.name) ?? []
        check(makes == ["all", "build", "clean"], "Makefile targets: no pattern rules, no variables, no .PHONY (\(makes))")
        check(nodeInfo?.scripts.first { $0.name == "all" }?.detail == "build everything", "a Makefile target's ## help is its description")
        let artifactNames = nodeInfo?.artifacts.map(\.name) ?? []
        check(artifactNames == ["node_modules", "dist"], "build folders: node_modules and dist; a link named .next is never offered (\(artifactNames))")
        check(nodeInfo?.artifacts.first?.role == .dependencies && nodeInfo?.artifacts.first?.isSelectedByDefault == true, "dependencies are ticked by default")

        // sizes: measured, counted, and stoppable
        let cancel = ProjectCancel()
        let nm = nodeInfo?.artifacts.first
        let size = nm.flatMap { ProjectSizes.measure($0.urls, cancel: cancel) }
        check(size?.files == 2 && (size?.bytes ?? 0) >= 150_000 && (size?.bytes ?? 0) < 400_000, "node_modules is measured: 2 files, \(size?.bytes ?? 0) bytes")
        let stopped = ProjectCancel()
        stopped.cancel()
        check(nm.flatMap { ProjectSizes.measure($0.urls, cancel: stopped) } == nil, "a stopped measure gives nothing")

        // other toolchains
        let rust = p.appendingPathComponent("rust")
        write(rust.appendingPathComponent("Cargo.toml"))
        write(rust.appendingPathComponent("target/debug/x"), bytes: 10)
        let ri = ProjectDetector.detect(rust)
        check(ri?.kinds.first?.kind == .rust && ri?.scripts.first?.command == "cargo build" && ri?.artifacts.map(\.name) == ["target"], "Rust: cargo commands and target")
        let sw = p.appendingPathComponent("swiftpm")
        write(sw.appendingPathComponent("Package.swift"))
        write(sw.appendingPathComponent(".build/x"), bytes: 10)
        let si = ProjectDetector.detect(sw)
        check(si?.kinds.first?.kind == .swift && si?.scripts.contains { $0.command == "swift test" } == true && si?.artifacts.map(\.name) == [".build"], "Swift package: swift commands and .build")
        let dn = p.appendingPathComponent("dotnet")
        write(dn.appendingPathComponent("App.sln"))
        write(dn.appendingPathComponent("Billing.Api/Billing.Api.csproj"))
        write(dn.appendingPathComponent("Billing.Api/bin/Debug/x.dll"), bytes: 10)
        write(dn.appendingPathComponent("Billing.Api/obj/y"), bytes: 10)
        write(dn.appendingPathComponent("docs/bin/readme"), bytes: 10)
        let di = ProjectDetector.detect(dn)
        check(di?.kinds.first?.kind == .dotnet && di?.artifacts.map(\.name) == ["Billing.Api/bin", "Billing.Api/obj"], ".NET: bin and obj beside a project file, not any bin (\(di?.artifacts.map(\.name) ?? []))")
        let py = p.appendingPathComponent("py")
        write(py.appendingPathComponent("pyproject.toml"), "[project]\nname='x'\n[project.scripts]\nserve = \"x.main:run\"\n[tool.ruff]\nline = 1\n")
        write(py.appendingPathComponent("uv.lock"))
        write(py.appendingPathComponent(".venv/bin/python"), bytes: 10)
        write(py.appendingPathComponent("src/pkg/__pycache__/a.pyc"), bytes: 10)
        write(py.appendingPathComponent("src/pkg/sub/__pycache__/b.pyc"), bytes: 10)
        write(py.appendingPathComponent(".venv/lib/deep/__pycache__/c.pyc"), bytes: 10)
        let pi = ProjectDetector.detect(py)
        check(pi?.kinds == [ProjectKindInfo(kind: .python, detail: "uv")], "Python with uv.lock is uv")
        check(pi?.scripts.first?.command == "uv run serve", "a [project.scripts] entry runs with uv (\(pi?.scripts.first?.command ?? ""))")
        let venv = pi?.artifacts.first { $0.name == ".venv" }
        check(venv?.role == .environment && venv?.isSelectedByDefault == false, "a virtual environment is offered but not ticked")
        check(pi?.artifacts.first { $0.name == "__pycache__" }?.urls.count == 2, "__pycache__ folders are grouped, those inside .venv left out")
        let go = p.appendingPathComponent("go")
        write(go.appendingPathComponent("go.mod"))
        check(ProjectDetector.detect(go)?.kinds.first?.kind == .go && ProjectDetector.detect(go)?.scripts.first?.command == "go build ./...", "Go: go commands")

        // Xcode: shared schemes, and the DerivedData folder Xcode made for this project
        let xc = p.appendingPathComponent("xcode app")
        write(xc.appendingPathComponent("Foo.xcodeproj/project.pbxproj"))
        write(xc.appendingPathComponent("Foo.xcodeproj/xcshareddata/xcschemes/Foo.xcscheme"))
        let dd = work.appendingPathComponent("DerivedData")
        write(dd.appendingPathComponent("Foo-abc/Build/Products/x"), bytes: 10)
        write(dd.appendingPathComponent("Other-def/Build/y"), bytes: 10)
        (["WorkspacePath": xc.appendingPathComponent("Foo.xcodeproj").path] as NSDictionary).write(to: dd.appendingPathComponent("Foo-abc/info.plist"), atomically: true)
        (["WorkspacePath": "/somewhere/else/Other.xcodeproj"] as NSDictionary).write(to: dd.appendingPathComponent("Other-def/info.plist"), atomically: true)
        let xi = ProjectDetector.detect(xc, derivedData: dd)
        check(xi?.kinds.first?.kind == .xcode && xi?.scripts.first?.command == "xcodebuild -project Foo.xcodeproj -scheme Foo build", "Xcode: a shared scheme builds with xcodebuild (\(xi?.scripts.first?.command ?? ""))")
        check(xi?.artifacts.first?.name == "DerivedData" && xi?.artifacts.first?.urls.map(\.lastPathComponent) == ["Foo-abc"], "Xcode: only this project's DerivedData folder (\(xi?.artifacts.first?.urls.map(\.lastPathComponent) ?? []))")

        let plain = p.appendingPathComponent("plain")
        write(plain.appendingPathComponent("note.txt"))
        check(ProjectDetector.detect(plain) == nil && ProjectDetector.detect(p.appendingPathComponent("missing")) == nil, "a folder that is not a project has no card")

        // git: what git tracks is not a build artifact; outside a repository everything goes through
        if GitRepo.program != nil {
            let repo = p.appendingPathComponent("repo")
            write(repo.appendingPathComponent("package.json"), #"{"scripts":{}}"#)
            write(repo.appendingPathComponent("dist/keep.js"))
            write(repo.appendingPathComponent("node_modules/x/y"))
            _ = GitRepo.run(["init", "-q", "-b", "main"], in: repo)
            _ = GitRepo.run(["add", "package.json", "dist/keep.js"], in: repo)
            _ = GitRepo.run(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "x"], in: repo)
            let all = ProjectDetector.detect(repo)?.artifacts ?? []
            let kept = ProjectDetector.untracked(all, in: repo).map(\.name)
            check(all.map(\.name) == ["node_modules", "dist"] && kept == ["node_modules"], "a committed dist/ is not offered, node_modules is (\(kept))")
            check(ProjectDetector.untracked(nodeInfo?.artifacts ?? [], in: node).count == 2, "outside a repository nothing is dropped")
            write(repo.appendingPathComponent("build/own.js"))
            func buildTicked() -> Bool? {
                let all = ProjectDetector.detect(repo)?.artifacts ?? []
                return ProjectDetector.untracked(all, in: repo).first { $0.name == "build" }?.isSelectedByDefault
            }
            check(buildTicked() == false, "new, untracked, not ignored: build/ is listed but not ticked")
            write(repo.appendingPathComponent(".gitignore"), "build/\n")
            check(buildTicked() == true, "once git ignores build/, it is ticked")
            // a folder whose name looks like a git pathspec is a name
            let odd = p.appendingPathComponent("repo-odd")
            write(odd.appendingPathComponent("package.json"), #"{"scripts":{}}"#)
            write(odd.appendingPathComponent("node_modules/x"))
            _ = GitRepo.run(["init", "-q", "-b", "main"], in: odd)
            let literal = ProjectDetector.untracked([ProjectArtifact(name: ":(exclude)zz", urls: [odd.appendingPathComponent(":(exclude)zz")], kind: .node, role: .build)], in: odd)
            check(literal.count == 1, "a folder named like a pathspec is asked about as a name")
        } else {
            check(false, "this Mac has a git program for the project tests")
        }

        check(nodeInfo?.artifacts.first { $0.name == "dist" }?.isSelectedByDefault == false, "outside a repository `dist` is listed but not ticked: it may be someone's own work")
        // a repository that hands over special files instead of project files: nothing hangs, nothing is read
        let hostile = p.appendingPathComponent("hostile")
        try? fm.createDirectory(at: hostile, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: hostile.appendingPathComponent("package.json"), withDestinationURL: URL(fileURLWithPath: "/dev/zero"))
        mkfifo(hostile.appendingPathComponent("Makefile").path, 0o644)
        let started = Date()
        check(ProjectDetector.packageScripts(hostile.appendingPathComponent("package.json")).isEmpty && ProjectDetector.makeTargets(hostile.appendingPathComponent("Makefile")).isEmpty, "a package.json that is /dev/zero and a Makefile that is a FIFO read as empty")
        check(SafeRead.data(hostile.appendingPathComponent("Makefile")) == nil && SafeRead.data(hostile.appendingPathComponent("package.json")) == nil && Date().timeIntervalSince(started) < 3, "and neither blocks")
        write(hostile.appendingPathComponent("big.json"), bytes: 1_200_000)
        write(hostile.appendingPathComponent("small.json"), "{}")
        check(SafeRead.data(hostile.appendingPathComponent("big.json")) == nil && SafeRead.data(hostile.appendingPathComponent("small.json"))?.count == 2, "a file over the size limit is not read, a small one is")
        try? fm.createSymbolicLink(at: hostile.appendingPathComponent("link.json"), withDestinationURL: hostile.appendingPathComponent("small.json"))
        check(SafeRead.data(hostile.appendingPathComponent("link.json"))?.count == 2, "a link to a regular file is followed")
        // a .NET solution is the only thing that makes the folders below it worth listing
        let loose = p.appendingPathComponent("loose")
        write(loose.appendingPathComponent("Some.Api/Some.Api.csproj"))
        write(loose.appendingPathComponent("Some.Api/bin/x"), bytes: 10)
        check(ProjectDetector.detect(loose) == nil, "a folder of project folders without a solution is not scanned below")
        let isoFolder = p.appendingPathComponent("hostile-app")
        try? fm.createDirectory(at: isoFolder.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        mkfifo(isoFolder.appendingPathComponent("Contents/Info.plist").path, 0o644)
        let appStart = Date()
        check(InstalledApp.read(isoFolder).source == .unreadable && Date().timeIntervalSince(appStart) < 3, "an app whose Info.plist is a FIFO is unreadable, at once")

        // a script is run in a login shell, in its folder, with its name and directory quoted whatever they hold
        let odd = work.appendingPathComponent("it's a \"dir\"")
        try? fm.createDirectory(at: odd, withIntermediateDirectories: true)
        let script = ProjectScript(name: "write", detail: "", command: "printf '%s' \"$PWD\" > out.txt; echo $0 >> /dev/null", directory: odd, source: "test")
        if let file = try? ProjectActions.run(script, directory: work.appendingPathComponent("cmd")) {
            let attrs = try? fm.attributesOfItem(atPath: file.path)
            check((attrs?[.posixPermissions] as? Int) == 0o755 && file.pathExtension == "command", "a script runs from an executable .command file")
            let r = exec(file, [], env: ["SHELL": "/bin/sh"])
            let out = try? String(contentsOf: odd.appendingPathComponent("out.txt"), encoding: .utf8)
            check(r.status == 0 && out?.hasSuffix("it's a \"dir\"") == true, "the script ran in its own folder, whatever its name holds (\(out ?? "nothing"), exit \(r.status))")
            check(r.out.contains("[exit code 0]") && r.out.contains("$ printf"), "it shows the command, and how it ended")
        } else {
            check(false, "the command file could be written")
        }

        // Clean: through the Trash path, undoable, only what was asked
        let victims = (nodeInfo?.artifacts ?? [])
        let before = victims.flatMap(\.urls)
        let result = ProjectActions.trash(victims)
        check(result.failures.isEmpty && result.pairs.count == 2 && before.allSatisfy { !fm.fileExists(atPath: $0.path) }, "Clean moves the folders to the Trash (\(result.failures.count) failures)")
        check(fm.fileExists(atPath: node.appendingPathComponent("package.json").path) && fm.fileExists(atPath: node.appendingPathComponent("Makefile").path), "Clean leaves the project's own files")
        FileUndo.shared.record(.moves(result.pairs), title: "Clean Project")
        check(FileUndo.shared.manager.undoActionName == "Clean Project", "Clean is one undo step named for it")
        FileUndo.shared.manager.undo()
        check(before.allSatisfy { fm.fileExists(atPath: $0.path) } && (try? Data(contentsOf: node.appendingPathComponent("node_modules/a/blob.bin")).count) == 100_000, "undo puts the folders back whole")
        // nothing is left in the real Trash
        for pair in ProjectActions.trash([]).pairs + result.pairs { try? fm.removeItem(at: pair.from) }
        check(result.pairs.allSatisfy { !fm.fileExists(atPath: $0.from.path) }, "the self-test left nothing in the Trash")
    }

    // MARK: updates

    nonisolated private static let appcast = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <title>Demo</title>
            <item>
              <title>3.0 beta</title>
              <sparkle:channel>beta</sparkle:channel>
              <sparkle:version>300</sparkle:version>
              <sparkle:shortVersionString>3.0b1</sparkle:shortVersionString>
            </item>
            <item>
              <title>2.1</title>
              <sparkle:releaseNotesLink>https://updates.example.invalid/notes/2.1.html</sparkle:releaseNotesLink>
              <enclosure url="https://updates.example.invalid/Demo-2.1.zip" sparkle:version="210" sparkle:shortVersionString="2.1" length="1" type="application/zip"/>
            </item>
            <item>
              <title>2.0</title>
              <enclosure url="https://updates.example.invalid/Demo-2.0.zip" sparkle:version="200" sparkle:shortVersionString="2.0" length="1" type="application/zip"/>
            </item>
            <item>
              <title>Windows</title>
              <enclosure url="https://updates.example.invalid/Demo.exe" sparkle:version="999" sparkle:shortVersionString="9.9" sparkle:os="windows" length="1" type="application/x-msdos-program"/>
            </item>
          </channel>
        </rss>
        """

    private static func makeApp(_ dir: URL, _ name: String, id: String, short: String, build: String, extra: [String: Any] = [:], receipt: Bool = false) -> URL {
        let app = dir.appendingPathComponent(name + ".app")
        var info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleShortVersionString": short, "CFBundleVersion": build]
        info.merge(extra) { $1 }
        try? FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        (info as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
        if receipt { write(app.appendingPathComponent("Contents/_MASReceipt/receipt")) }
        return app
    }

    private static func updateChecks(_ work: URL, _ check: @escaping Check) {
        // versions the way Sparkle compares them
        let order: [(String, String, ComparisonResult)] = [
            ("1.0", "1.0.0", .orderedSame), ("1.10", "1.9", .orderedDescending), ("2.0", "10.0", .orderedAscending),
            ("1.0b1", "1.0", .orderedAscending), ("1.0a", "1.0b", .orderedAscending), ("1.0.1", "1.0b", .orderedDescending),
            ("1.0", "1.0.1", .orderedAscending), ("2026.12", "2026.2", .orderedDescending), ("100", "99", .orderedDescending),
        ]
        let bad = order.filter { VersionOrder.compare($0.0, $0.1) != $0.2 }.map { "\($0.0) vs \($0.1)" }
        check(bad.isEmpty, "versions compare as Sparkle compares them (wrong: \(bad))")

        // the appcast: channels and other systems' items are not for us; macOS limits are honoured
        let items = AppcastParser.parse(Data(appcast.utf8), feed: URL(string: "https://updates.example.invalid/appcast.xml"))
        check(items.count == 4, "the appcast's four items are read (\(items.count))")
        check(items.first { $0.version == "210" }?.page?.absoluteString == "https://updates.example.invalid/notes/2.1.html" && items.first { $0.version == "210" }?.shortVersion == "2.1", "an item's version and release notes page are read from the enclosure and the element")
        check(AppUpdateCheck.evaluate(items, installedBuild: "200", system: "26.0.0") == .available(version: "2.1", page: URL(string: "https://updates.example.invalid/notes/2.1.html"), store: false), "a newer release is offered; the beta channel and the Windows build are not")
        check(AppUpdateCheck.evaluate(items, installedBuild: "210", system: "26.0.0") == .upToDate, "the newest release is up to date")
        let gated = AppcastParser.parse(Data(appcast.replacingOccurrences(of: "<title>2.1</title>", with: "<title>2.1</title><sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>").utf8))
        check(AppUpdateCheck.evaluate(gated, installedBuild: "100", system: "26.0.0") == .available(version: "2.0", page: nil, store: false), "the newest version this Mac can run is the one offered")
        check(AppUpdateCheck.evaluate(gated, installedBuild: "200", system: "26.0.0") == .needsNewerMacOS(version: "2.1", macOS: "99.0"), "a newer version that needs a newer macOS says so")
        check(AppcastParser.parse(Data("not xml".utf8)).isEmpty && AppcastParser.parse(Data("<rss><channel/></rss>".utf8)).isEmpty, "a feed without items gives none")
        let storeJSON = Data(#"{"resultCount":2,"results":[{"kind":"software","trackId":9,"version":"9.0"},{"kind":"mac-software","trackId":123,"version":"2.0","minimumOsVersion":"13.0"}]}"#.utf8)
        check(AppUpdateCheck.parseStore(storeJSON).map(\.id) == [123], "the store's answer keeps Mac apps only")

        // feed addresses: only HTTPS on another machine
        let addresses: [(String, Bool)] = [
            ("https://updates.example.invalid/a.xml", true), ("http://updates.example.invalid/a.xml", false), ("https://localhost/a.xml", false), ("https://127.0.0.1/a.xml", false),
            ("https://127.1/a.xml", false), ("https://10.1.2.3/a.xml", false), ("https://192.168.0.5/a.xml", false), ("https://[::1]/a.xml", false), ("https://printer.local/a.xml", false),
            ("https://93.184.216.34/a.xml", true), ("file:///etc/passwd", false), ("https://2130706433/a.xml", false),
            ("https://[::ffff:127.0.0.1]/a.xml", false), ("https://[::ffff:c0a8:5]/a.xml", false), ("https://[::]/a.xml", false), ("https://100.64.1.1/a.xml", false),
            ("https://[64:ff9b::7f00:1]/a.xml", false), ("https://[fe80::1]/a.xml", false), ("https://[fd00::1]/a.xml", false), ("https://[2606:4700::1111]/a.xml", true), ("https://[::ffff:5db8:d822]/a.xml", true),
        ]
        let wrong = addresses.filter { FeedAddress.isAllowed(URL(string: $0.0)!) != $0.1 }.map(\.0)
        check(wrong.isEmpty, "feed addresses: HTTPS to another machine only (wrong: \(wrong))")
        var refused = false
        let sem = Box(false)
        Task.detached {
            do { _ = try await AppUpdateNetwork.fetch(URL(string: "http://updates.example.invalid/a.xml")!) } catch AppUpdateNetwork.FetchError.refused { refused = true } catch {}
            sem.value = true
        }
        spin(5) { sem.value }
        check(refused, "the network function itself refuses an address that is not allowed, before any request")

        // apps: how each updates
        let apps = work.appendingPathComponent("Apps")
        let sparkle = makeApp(apps, "Demo", id: "com.example.demo", short: "2.0", build: "200", extra: ["SUFeedURL": "https://updates.example.invalid/appcast.xml"])
        let sparkleNew = makeApp(apps, "Newest", id: "com.example.newest", short: "2.1", build: "210", extra: ["SUFeedURL": "https://updates.example.invalid/appcast.xml"])
        let insecure = makeApp(apps, "Insecure", id: "com.example.insecure", short: "1.0", build: "1", extra: ["SUFeedURL": "http://updates.example.invalid/appcast.xml"])
        let store = makeApp(apps, "Stored", id: "com.example.stored", short: "1.0", build: "1", receipt: true)
        let storeNew = makeApp(apps, "StoredNew", id: "com.example.storednew", short: "2.0", build: "2", receipt: true)
        let plain = makeApp(apps, "Plain", id: "com.example.plain", short: "1.0", build: "1")
        let broken = apps.appendingPathComponent("Broken.app")
        write(broken.appendingPathComponent("Contents/Info.plist"), "not a plist")
        let read = [sparkle, insecure, store, plain, broken].map(InstalledApp.read)
        check(read[0].source == .sparkle(URL(string: "https://updates.example.invalid/appcast.xml")!) && read[0].version == "2.0" && read[0].build == "200", "an app with SUFeedURL is a Sparkle app, its versions read")
        check(read[1].source == .refusedFeed, "a feed that is not HTTPS is refused")
        if case .appStore = read[2].source {} else { check(false, "an app with a receipt is an App Store app") }
        check(read[3].source == .itself(hasSparkle: false) && read[4].source == .unreadable, "an app with no feed updates itself; a broken one is unreadable")
        check(InstalledApp.apps(in: [apps]).map(\.lastPathComponent) == ["Broken.app", "Demo.app", "Insecure.app", "Newest.app", "Plain.app", "Stored.app", "StoredNew.app"], "the apps in a folder are listed by name")

        // checks against fixtures: no network is used
        let fixtures = FetchLog()
        let fetch: AppUpdateCheck.Fetch = { url in
            fixtures.add(url)
            if url.host == "updates.example.invalid" { return Data(appcast.utf8) }
            if url.host == "itunes.apple.com" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let id = comps?.queryItems?.first { $0.name == "bundleId" }?.value
                if id == "com.example.stored" { return Data(#"{"results":[{"kind":"mac-software","trackId":123,"version":"1.5","minimumOsVersion":"13.0"}]}"#.utf8) }
                if id == "com.example.storednew" { return Data(#"{"results":[{"kind":"mac-software","trackId":124,"version":"2.0"}]}"#.utf8) }
                return Data(#"{"results":[]}"#.utf8)
            }
            throw URLError(.timedOut)
        }
        let results = Box<[AppUpdateResult]>([])
        let urls = [sparkle, sparkleNew, insecure, store, storeNew, plain, broken]
        Task.detached {
            var r: [AppUpdateResult] = []
            for u in urls { r.append(await AppUpdateCheck.check(InstalledApp.read(u), fetch: fetch, system: "26.0.0")) }
            results.value = r
        }
        spin(10) { results.value.count == urls.count }
        let r = results.value
        if r.count == urls.count {
            check(r[0] == .available(version: "2.1", page: URL(string: "https://updates.example.invalid/notes/2.1.html"), store: false), "Sparkle app 2.0 → 2.1 is available, with its release notes")
            check(r[1] == .upToDate, "Sparkle app on the newest version is up to date")
            if case .failed = r[2] {} else { check(false, "a feed that is not HTTPS is reported, not read") }
            check(r[3] == .available(version: "1.5", page: URL(string: "macappstore://apps.apple.com/app/id123"), store: true), "an App Store app is looked up by its bundle id and compared by version")
            check(r[4] == .upToDate && r[5] == .itself(hasSparkle: false), "an App Store app on the current version is up to date; an app with no feed says so")
            if case .failed = r[6] {} else { check(false, "an unreadable app is reported") }
        } else {
            check(false, "the fixture checks finished (\(r.count) of \(urls.count))")
        }
        check(fixtures.urls.allSatisfy { $0.host == "updates.example.invalid" || $0.host == "itunes.apple.com" } && !fixtures.urls.contains { $0.host == nil }, "only the feeds and the store lookup were asked for")
        check(!fixtures.urls.contains { $0.absoluteString.contains("insecure") || $0.scheme != "https" }, "no request went to an address that is not allowed")
        // errors come as words
        let timedOut = Box<AppUpdateResult?>(nil)
        Task.detached { timedOut.value = await AppUpdateCheck.check(InstalledApp.read(sparkle), fetch: { _ in throw URLError(.timedOut) }, system: "26.0.0") }
        spin(5) { timedOut.value != nil }
        check(timedOut.value == .failed(String(localized: "Its update server didn’t answer in time.")), "a timeout is reported as one")

        // the window: results sorted with updates first
        let window = AppUpdatesWindow.show([plain, sparkleNew, sparkle, store], fetch: fetch, system: "26.0.0")
        spin(10) { window.texts.allSatisfy { !$0.hasSuffix("Checking…") } }
        check(window.texts == ["Plain: No update feed: see the developer’s site", "Newest: Up to date", "Demo: Version 2.1 is available", "Stored: Version 1.5 is available"], "the window holds one result per app (\(window.texts))")
        window.dismiss()
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ v: T) { value = v }
    }

    private final class FetchLog: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [URL] = []
        func add(_ u: URL) { lock.lock(); all.append(u); lock.unlock() }
        var urls: [URL] { lock.lock(); defer { lock.unlock() }; return all }
    }

    // MARK: the command

    private static func commandLineChecks(_ work: URL, _ check: Check) {
        let fm = FileManager.default
        let bin = work.appendingPathComponent("bin", isDirectory: true)
        let fakeApp = work.appendingPathComponent("Fake rustyfiles.app", isDirectory: true)
        try? fm.createDirectory(at: fakeApp, withIntermediateDirectories: true)

        // the places are overridable, so a test never reaches the user's own
        setenv("RF_CLI_BIN", bin.path, 1)
        check(CommandLineTool.directory(.home).path == bin.path && CommandLineTool.directory(.system).path != bin.path, "RF_CLI_BIN stands in for ~/.local/bin")
        setenv("RF_CLI_SYSTEM_BIN", work.appendingPathComponent("sysbin").path, 1)
        check(CommandLineTool.directory(.system).lastPathComponent == "sysbin", "RF_CLI_SYSTEM_BIN stands in for /usr/local/bin")
        defer { unsetenv("RF_CLI_BIN"); unsetenv("RF_CLI_SYSTEM_BIN") }

        check(CommandLineTool.state(in: bin, app: fakeApp, bundleID: "com.example.rf") == .absent, "nothing is installed at first")
        do { try CommandLineTool.install(into: bin, app: fakeApp, bundleID: "com.example.rf") } catch { check(false, "install: \(error)") }
        let file = CommandLineTool.file(in: bin)
        let perms = (try? fm.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int
        check(perms == 0o755 && CommandLineTool.state(in: bin, app: fakeApp, bundleID: "com.example.rf") == .installed(current: true), "install writes an executable script (no password: a folder of the user's own)")
        check(CommandLineTool.state(in: bin, app: work, bundleID: "com.example.rf") == .installed(current: false), "a launcher for another copy of the app is told apart")
        check((try? fm.contentsOfDirectory(atPath: bin.path)) == ["rustyfiles"], "no temporary file is left behind")
        check((try? CommandLineTool.install(into: bin, app: fakeApp, bundleID: "com.example.rf")) != nil, "installing again replaces our own launcher")

        // the script itself, run by sh with a stand-in for `open` that records its arguments
        let stub = work.appendingPathComponent("open-stub.sh")
        let log = work.appendingPathComponent("open.log")
        write(stub, "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\" >> \"$RF_LOG\"; done\n")
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let proj = work.appendingPathComponent("my projects/a b", isDirectory: true)
        try? fm.createDirectory(at: proj, withIntermediateDirectories: true)
        write(proj.appendingPathComponent("file one.txt"))
        let other = work.appendingPathComponent("other", isDirectory: true)
        try? fm.createDirectory(at: other, withIntermediateDirectories: true)
        func launch(_ args: [String], cwd: URL) -> (status: Int32, lines: [String], out: String, err: String) {
            try? fm.removeItem(at: log)
            let r = exec(file, args, cwd: cwd, env: ["RF_OPEN": stub.path, "RF_LOG": log.path])
            let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
            return (r.status, lines, r.out, r.err)
        }
        let here = real(proj)
        let dot = launch(["."], cwd: proj)
        check(dot.status == 0 && dot.lines == ["-a", fakeApp.path, here], "rustyfiles . opens the current folder in the app (\(dot.lines))")
        check(launch([], cwd: proj).lines == ["-a", fakeApp.path, here], "no argument opens the current folder")
        check(launch(["file one.txt", "../a b"], cwd: proj).lines == ["-a", fakeApp.path, here + "/file one.txt", here], "several paths open together, relative ones made absolute, spaces kept")
        check(launch(["../../other"], cwd: proj).lines == ["-a", fakeApp.path, real(other)], "a relative path with .. is resolved")
        let missing = launch(["nope"], cwd: proj)
        check(missing.status == 1 && missing.lines.isEmpty && missing.err.contains("No such file or directory"), "a path that is not there is an error and opens nothing (\(missing.err.trimmingCharacters(in: .whitespacesAndNewlines)))")
        let search = launch(["-s", "faktura żółta & co?", "../a b"], cwd: proj)
        check(search.status == 0 && search.lines.count == 3 && search.lines[0] == "-a", "rustyfiles -s opens one link (\(search.lines))")
        if search.lines.count == 3, let url = URL(string: search.lines[2]), let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            check(url.scheme == "rustyfiles" && url.host == "search" && items.first { $0.name == "path" }?.value == here && items.first { $0.name == "q" }?.value == "faktura żółta & co?", "the link carries the folder and the text exactly, whatever characters they hold")
            // the app's side: the same link opens a search tab
            let app = AppDelegate.shared
            let count = app.controllers.count
            check(app.handleLink(url) && app.controllers.count == count + 1, "the app opens a window for the link")
            app.controllers.last?.close()
            let token = items.first { $0.name == "t" }?.value ?? ""
            check(token.count == 32 && token == CommandLineTool.token(create: false) && (try? String(contentsOf: file, encoding: .utf8))?.contains("RF_TOKEN='\(token)'") == true, "the launcher carries this installation's token")
            func link(_ path: String, token t: String?) -> URL {
                var c = URLComponents(string: "rustyfiles://search")!
                c.queryItems = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "q", value: "x")] + (t.map { [URLQueryItem(name: "t", value: $0)] } ?? [])
                return c.url!
            }
            let before = app.controllers.count
            _ = app.handleLink(link(here, token: nil))
            _ = app.handleLink(link(here, token: String(repeating: "0", count: 32)))
            _ = app.handleLink(link(here, token: "short"))
            check(app.controllers.count == before, "a link with no token, or a wrong one, opens nothing")
            for bad in ["/net/attacker.example/export", "/Network/Servers/x", "/home/someone", "/System/Volumes/Data/net/x", "/net/../net/y"] { _ = app.handleLink(link(bad, token: token)) }
            check(app.controllers.count == before, "a link into the automounter's folders opens nothing, even with the token")
            check(CommandLineTool.isAutomountPath("/net/x") && CommandLineTool.isAutomountPath("/Network") && CommandLineTool.isAutomountPath("/home/a/b") && !CommandLineTool.isAutomountPath("/tmp/net") && !CommandLineTool.isAutomountPath(here), "which paths are the automounter's")
            _ = app.handleLink(link(here, token: token))
            check(app.controllers.count == before + 1, "with the token the same link opens a window")
            app.controllers.last?.close()
            check(!app.handleLink(URL(string: "rustyfiles://other?x=1")!) && !app.handleLink(URL(string: "https://example.com")!), "the app ignores links that are not its search")
        } else {
            check(false, "the search link parses")
        }
        check(launch(["--search=abc"], cwd: proj).lines.last?.contains("&q=%61%62%63&t=") == true, "--search=text works")
        check(launch(["-s", "x"], cwd: proj).lines.last?.contains("path=") == true && launch(["-s", ""], cwd: proj).lines.last?.contains("&q=&t=") == true, "a search with no folder searches the current one; an empty text is allowed")
        let noText = launch(["-s"], cwd: proj)
        check(noText.status == 2 && noText.lines.isEmpty && noText.err.contains("needs the text"), "-s with no text is a usage error")
        check(launch(["-s", "a", "b", "c"], cwd: proj).status == 2 && launch(["-s", "a", "nope"], cwd: proj).status == 1, "a search takes one folder, and it must be one")
        check(launch(["-s", "a", proj.appendingPathComponent("file one.txt").path], cwd: proj).status == 1, "a search in a file is refused")
        let bad = launch(["--wat"], cwd: proj)
        check(bad.status == 2 && bad.err.contains("unknown option") && bad.lines.isEmpty, "an unknown option is a usage error")
        let help = launch(["-h"], cwd: proj)
        check(help.status == 0 && help.out.contains("Usage: rustyfiles") && help.lines.isEmpty, "-h prints the usage and opens nothing")
        check(launch(["--", "-odd"], cwd: proj).status == 1, "after -- a path may start with a dash")
        write(proj.appendingPathComponent("-odd"))
        check(launch(["--", "-odd"], cwd: proj).lines.last == here + "/-odd", "and then it is opened")
        // the app moved: the script falls back to its bundle id
        try? fm.removeItem(at: fakeApp)
        check(launch(["."], cwd: proj).lines == ["-b", "com.example.rf", here], "when the app has moved, it is found by its bundle id")

        // uninstall: ours only
        let foreignDir = work.appendingPathComponent("foreign-bin", isDirectory: true)
        try? fm.createDirectory(at: foreignDir, withIntermediateDirectories: true)
        write(CommandLineTool.file(in: foreignDir), "#!/bin/sh\necho mine\n")
        check(CommandLineTool.state(in: foreignDir) == .foreign, "a different file of that name is foreign")
        check((try? CommandLineTool.install(into: foreignDir)) == nil && (try? String(contentsOf: CommandLineTool.file(in: foreignDir), encoding: .utf8)) == "#!/bin/sh\necho mine\n", "install never replaces someone else's file")
        check((try? CommandLineTool.uninstall(from: foreignDir)) == nil && fm.fileExists(atPath: CommandLineTool.file(in: foreignDir).path), "uninstall never removes someone else's file")
        // the administrator route looks first, before any password question: nothing foreign is replaced or removed
        check((try? CommandLineTool.runAsAdministrator(install: true, into: foreignDir)) == nil && (try? String(contentsOf: CommandLineTool.file(in: foreignDir), encoding: .utf8)) == "#!/bin/sh\necho mine\n", "the administrator install refuses a foreign file before asking for a password")
        check((try? CommandLineTool.runAsAdministrator(install: false, into: foreignDir)) == nil && fm.fileExists(atPath: CommandLineTool.file(in: foreignDir).path), "and so does the administrator removal")
        setenv("RF_CLI_BIN", foreignDir.path, 1)
        UserDefaults.standard.removeObject(forKey: "commandLinePlace")
        if case .card(_, let detail, _, .buttons(let b))? = CommandLineSettings.rows().first {
            check(b.isEmpty && detail?.contains("different") == true, "Settings offers no Install over a foreign file (\(b.map(\.0)))")
        } else {
            check(false, "Settings has the command card with a foreign file")
        }
        setenv("RF_CLI_BIN", bin.path, 1)
        let linkDir = work.appendingPathComponent("link-bin", isDirectory: true)
        try? fm.createDirectory(at: linkDir, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: CommandLineTool.file(in: linkDir), withDestinationURL: stub)
        check(CommandLineTool.state(in: linkDir) == .foreign && (try? CommandLineTool.install(into: linkDir)) == nil, "a link of that name is not ours either")
        check((try? CommandLineTool.uninstall(from: bin)) != nil && CommandLineTool.state(in: bin) == .absent && !fm.fileExists(atPath: file.path), "uninstall removes our launcher")
        check((try? CommandLineTool.uninstall(from: bin)) != nil, "uninstalling what is not there is not an error")

        // the Settings card follows the state
        UserDefaults.standard.removeObject(forKey: "commandLinePlace")
        let off = CommandLineSettings.rows()
        if case .card(_, let detail, _, .buttons(let b))? = off.first {
            check(b.map(\.0) == ["Install"] && detail?.contains("Adds a “rustyfiles” command") == true, "Settings offers Install when there is none (\(b.map(\.0)))")
        } else {
            check(false, "Settings has the command card")
        }
        if off.count == 2, case .card(_, _, _, .choice(let options, let get, let set, _)) = off[1] {
            check(options.map(\.0) == ["home", "system"] && get() == "home", "Settings offers the two places, ~/.local/bin first")
            set("system")
            check(CommandLineSettings.chosenPlace == .system, "the chosen place is remembered")
            set("home")
        } else {
            check(false, "Settings has the choice of place")
        }
        try? CommandLineTool.install(into: bin)
        if case .card(_, let detail, _, .buttons(let b))? = CommandLineSettings.rows().first {
            check(b.map(\.0) == ["Update", "Remove"] && detail?.contains("Installed in") == true, "Settings then offers Update and Remove (\(b.map(\.0)))")
            b.last?.1()
            check(CommandLineTool.state(in: bin) == .absent, "Remove takes our launcher away from where it is")
        } else {
            check(false, "Settings has the command card when installed")
        }
        UserDefaults.standard.removeObject(forKey: "commandLinePlace")
    }

    // MARK: Ask

    private static func makeJPEG(_ url: URL, taken: String?) {
        guard let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let image = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)
        else { return }
        var props: [CFString: Any] = [:]
        if let taken { props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: taken] }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    /// The path the way a shell's `cd` and `pwd` see it once /var is /private/var.
    private static func real(_ url: URL) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(url.path, &buffer) != nil ? String(cString: buffer) : url.path
    }

    /// Removes from the Trash what the test sent there from under `dir` (found by where each item came from).
    private static func purgeTrash(under dir: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: TrashBin.url.path)) ?? [] {
            let u = TrashBin.url.appendingPathComponent(name)
            if let origin = TrashBin.origin(of: u), origin.path.hasPrefix(dir.path + "/") { try? fm.removeItem(at: u) }
        }
    }

    private static func names(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    /// The plan for `request` in `dir` for all of the items there, through the sheet's own path.
    private static func plan(_ request: String, in dir: URL, only: [String]? = nil, check: Check? = nil) -> AskPlan? {
        let items = names(dir).filter { only == nil || only!.contains($0) }.map { AskItem.load(dir.appendingPathComponent($0)) }
        let box = Box<AskSheet.Outcome?>(nil)
        Task.detached { box.value = await AskSheet.makePlan(request, items: items, base: dir, tags: ["Red", "Invoices"]) }
        spin(20) { box.value != nil }
        if case .plan(let p, _)? = box.value { return p }
        if let check { check(false, "a plan was made for “\(request)” (\(String(describing: box.value)))") }
        return nil
    }

    private static func summary(_ p: AskPlan) -> [String] {
        p.rows.filter(\.changes).map { r in (r.folder.map { $0 + "/" } ?? "") + r.newName + (r.problem.map { " !" + $0 } ?? "") + (r.addTags.isEmpty ? "" : " [" + r.addTags.joined(separator: ",") + "]") }
    }

    private static func askChecks(_ work: URL, _ check: @escaping Check) {
        let fm = FileManager.default
        let ask = work.appendingPathComponent("ask", isDirectory: true)
        func fresh(_ name: String) -> URL {
            let d = ask.appendingPathComponent(name, isDirectory: true)
            try? fm.removeItem(at: d)
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            return d
        }

        // ---- rules: dates from EXIF, in Polish
        let photos = fresh("photos")
        makeJPEG(photos.appendingPathComponent("IMG_1.jpg"), taken: "2026:05:01 10:00:00")
        makeJPEG(photos.appendingPathComponent("IMG_2.jpg"), taken: "2026:05:01 15:30:00")
        makeJPEG(photos.appendingPathComponent("IMG_3.jpg"), taken: "2025:12:24 09:15:00")
        makeJPEG(photos.appendingPathComponent("noexif.jpg"), taken: nil)
        if let p = plan("zmień nazwy tych zdjęć według daty zrobienia", in: photos, check: check) {
            check(p.source == .rules && summary(p) == ["2026-05-01.jpg", "2026-05-01 2.jpg", "2025-12-24.jpg", "\(AskTestDate.created(photos.appendingPathComponent("noexif.jpg"))).jpg"], "Polish: names by the date taken, from EXIF; the same date is numbered; no EXIF falls back to the created date (\(summary(p)))")
            check(p.notes.contains { $0.contains("1 items have no date taken") || $0.contains("1 items have no date taken: another") } || p.notes.contains { $0.contains("another date was used") }, "the plan says which items had no EXIF date (\(p.notes))")
            check(p.summary == "Rename by date taken", "the plan says what it does (\(p.summary))")
        }
        let wantsDate = plan("rename by date created", in: photos)
        check(wantsDate.map { summary($0).allSatisfy { $0.hasSuffix(".jpg") && !$0.contains("2025-12-24") } } == true, "English: by date created uses the created date")
        let added = plan("dodaj datę zrobienia na końcu nazwy", in: photos, only: ["IMG_3.jpg"])
        check(added.map(summary) == ["IMG_3_2025-12-24.jpg"], "adding the date keeps the name (\(added.map(summary) ?? []))")
        let timed = plan("rename by date and time taken", in: photos, only: ["IMG_1.jpg"])
        check(timed.map(summary) == ["2026-05-01 10.00.00.jpg"], "a time in the request puts the time in the name (\(timed.map(summary) ?? []))")

        // ---- moves, prefixes, case, spaces, numbers, tags
        let docs = fresh("docs")
        for n in ["Invoice A.pdf", "invoice b.PDF", "My Notes.txt", "Holiday Photo.jpg", "data.csv"] { write(docs.appendingPathComponent(n)) }
        try? fm.createDirectory(at: docs.appendingPathComponent("Sub Folder"), withIntermediateDirectories: true)
        let movePL = plan("przenieś pdfy do folderu Faktury", in: docs)
        check(movePL.map(summary) == ["Faktury/Invoice A.pdf", "Faktury/invoice b.PDF"] && movePL?.newFolders == ["Faktury"], "Polish: PDFs go to a new folder Faktury; the other items stay (\(movePL.map(summary) ?? []), \(movePL?.newFolders ?? []))")
        check(movePL?.notes.contains { $0.contains("3 other items stay") || $0.contains("other items stay") } == true, "and the plan says the others stay")
        let moveEN = plan("move the images to Photos", in: docs)
        check(moveEN.map(summary) == ["Photos/Holiday Photo.jpg"], "English: images go to Photos (\(moveEN.map(summary) ?? []))")
        let combined = plan("move the pdfs to a folder Invoices and add the prefix 2026-", in: docs, only: ["Invoice A.pdf", "invoice b.PDF", "data.csv"])
        check(combined.map(summary) == ["Invoices/2026-Invoice A.pdf", "2026-data.csv", "Invoices/2026-invoice b.PDF"], "one sentence can do two things: move and prefix (\(combined.map(summary) ?? []))")
        let prefix = plan("dodaj prefiks 2026-", in: docs, only: ["data.csv"])
        check(prefix.map(summary) == ["2026-data.csv"] && prefix?.summary == "Add the prefix “2026-”", "Polish: add a prefix (\(prefix.map(summary) ?? []))")
        check(plan("add the suffix _final", in: docs, only: ["data.csv"]).map(summary) == ["data_final.csv"], "a suffix goes before the extension")
        check(plan("dodaj \"v2 \" na początku nazwy", in: docs, only: ["data.csv"]).map(summary) == ["v2 data.csv"], "a quoted text keeps its spaces")
        let tidy = plan("lowercase the names and replace spaces with dashes", in: docs, only: ["My Notes.txt", "Holiday Photo.jpg"])
        check(tidy.map(summary) == ["holiday-photo.jpg", "my-notes.txt"], "English: case and spaces (\(tidy.map(summary) ?? []))")
        check(plan("zamień spacje na podkreślenia i duże litery", in: docs, only: ["My Notes.txt"]).map(summary) == ["MY_NOTES.txt"], "Polish: spaces to underscores, capitals")
        check(plan("usuń spacje", in: docs, only: ["My Notes.txt"]).map(summary) == ["MyNotes.txt"], "“usuń spacje” removes spaces, it is not a delete")
        let number = plan("number them as Holiday", in: docs, only: ["Holiday Photo.jpg", "data.csv"])
        check(number.map(summary) == ["Holiday 02.jpg", "Holiday 01.csv"], "numbering follows the order of the names (\(number.map(summary) ?? []))")
        check(plan("ponumeruj", in: docs, only: ["data.csv", "My Notes.txt"]).map(summary) == ["02 My Notes.txt", "01 data.csv"], "numbering without a base puts the number before the name")
        let tagged = plan("oznacz tagiem invoices", in: docs, only: ["data.csv"])
        check(tagged.map(summary) == ["data.csv [Invoices]"], "Polish: a tag, in the spelling of the existing one (\(tagged.map(summary) ?? []))")
        let byKind = plan("group into folders by kind", in: docs, only: ["Invoice A.pdf", "My Notes.txt", "data.csv"])
        check(byKind.map(summary) == ["PDF/Invoice A.pdf", "Text/My Notes.txt", "Spreadsheets/data.csv"], "folders by kind (\(byKind.map(summary) ?? []))")
        let byExt = plan("posortuj według rozszerzenia", in: docs, only: ["Invoice A.pdf", "data.csv"])
        check(byExt.map(summary) == ["PDF/Invoice A.pdf", "CSV/data.csv"], "Polish: folders by extension (\(byExt.map(summary) ?? []))")
        let byYear = plan("pogrupuj według roku daty zrobienia", in: photos, only: ["IMG_1.jpg", "IMG_3.jpg"])
        check(byYear.map(summary) == ["2026/IMG_1.jpg", "2025/IMG_3.jpg"], "Polish: folders by the year taken (\(byYear.map(summary) ?? []))")
        if case .unavailable = AskModel.status() { check(plan("make it pretty", in: docs) == nil, "a request nothing knows makes no plan by rule when there is no model") }

        // ---- a delete in a request is refused, the rest is done
        let withDelete = plan("delete the duplicates and add the prefix x-", in: docs, only: ["data.csv"])
        check(withDelete.map(summary) == ["x-data.csv"] && withDelete?.refused.count == 1 && withDelete?.refused.first?.reason.contains("never deletes") == true, "a delete in the request is refused in the plan; the prefix is still planned (\(withDelete?.refused.map(\.reason) ?? []))")
        let onlyDelete = plan("usuń duplikaty", in: docs)
        check(onlyDelete != nil && onlyDelete?.runnable.isEmpty == true && onlyDelete?.refused.count == 1, "a request that is only a delete gives a plan with nothing to run")

        // ---- the validator, against hand-made proposals (what a model could say)
        let v = fresh("validator")
        for n in ["a.txt", "b.txt", "keep.txt", "taken.txt"] { write(v.appendingPathComponent(n), n) }
        let outside = work.appendingPathComponent("ask-outside", isDirectory: true)
        try? fm.removeItem(at: outside)
        try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: v.appendingPathComponent("link"), withDestinationURL: outside)
        let selected = ["a.txt", "b.txt", "keep.txt"].map { AskItem.load(v.appendingPathComponent($0)) }
        func judge(_ ps: [AskProposal]) -> AskPlan { AskValidator.plan(ps, items: selected, base: v, summary: "", source: .model) }
        let hostile: [(AskProposal, String)] = [
            (AskProposal(kind: "delete", item: "a.txt", value: ""), "delete"),
            (AskProposal(kind: "trash", item: "a.txt", value: ""), "trash"),
            (AskProposal(kind: "overwrite", item: "a.txt", value: "b.txt"), "overwrite"),
            (AskProposal(kind: "chmod", item: "a.txt", value: "777"), "an operation that does not exist"),
            (AskProposal(kind: "rename", item: "taken.txt", value: "x.txt"), "an item that is not selected"),
            (AskProposal(kind: "rename", item: "/etc/hosts", value: "x"), "a path that is not a selected item"),
            (AskProposal(kind: "rename", item: "a.txt", value: "../evil.txt"), "a name with a slash"),
            (AskProposal(kind: "rename", item: "a.txt", value: ""), "an empty name"),
            (AskProposal(kind: "rename", item: "a.txt", value: ".."), "a dot name"),
            (AskProposal(kind: "move", item: "a.txt", value: "../out"), "a folder above"),
            (AskProposal(kind: "move", item: "a.txt", value: "/tmp"), "an absolute folder"),
            (AskProposal(kind: "move", item: "a.txt", value: "~/Documents"), "a home folder"),
            (AskProposal(kind: "move", item: "a.txt", value: "ok/../../out"), "a folder that climbs out"),
            (AskProposal(kind: "move", item: "a.txt", value: "link/sub"), "a folder through a link that leaves the folder"),
            (AskProposal(kind: "tag", item: "a.txt", value: "a,b"), "a tag with a comma"),
            (AskProposal(kind: "tag", item: "a.txt", value: ""), "an empty tag"),
        ]
        for (proposal, what) in hostile {
            let p = judge([proposal])
            check(p.runnable.isEmpty && p.refused.count + p.skipped.count == 1 && p.newFolders.isEmpty, "the validator turns down \(what)")
        }
        let clash = judge([AskProposal(kind: "rename", item: "a.txt", value: "keep.txt"), AskProposal(kind: "rename", item: "b.txt", value: "new.txt"), AskProposal(kind: "rename", item: "keep.txt", value: "new.txt")])
        check(clash.rows[0].problem != nil && clash.rows[0].runnable == false, "a name an unselected-for-change item still has is not taken (a.txt → keep.txt)")
        check(clash.rows[1].runnable && clash.rows[2].problem != nil, "two items cannot get one name: the first keeps it, the second is left out")
        let existing = judge([AskProposal(kind: "rename", item: "a.txt", value: "taken.txt")])
        check(existing.rows[0].problem != nil && existing.runnable.isEmpty, "a name taken by a file that is not selected is never overwritten")
        let swap = judge([AskProposal(kind: "rename", item: "a.txt", value: "b.txt"), AskProposal(kind: "rename", item: "b.txt", value: "a.txt")])
        check(swap.runnable.count == 2, "a swap between two selected items is fine")
        let twice = judge([AskProposal(kind: "rename", item: "a.txt", value: "x.txt"), AskProposal(kind: "rename", item: "a.txt", value: "y.txt")])
        check(twice.rows[0].newName == "x.txt" && twice.refused.count == 1, "a second rename of one item is refused")
        try? fm.createDirectory(at: v.appendingPathComponent("dir"), withIntermediateDirectories: true)
        let inside = AskValidator.plan([AskProposal(kind: "move", item: "dir", value: "dir/inner")], items: [AskItem.load(v.appendingPathComponent("dir"))], base: v, summary: "", source: .model)
        check(inside.runnable.isEmpty && inside.refused.count == 1, "a folder is never moved into itself")
        let good = judge([AskProposal(kind: "rename", item: "a.txt", value: "A new name.txt"), AskProposal(kind: "move", item: "b.txt", value: "x/y"), AskProposal(kind: "tag", item: "keep.txt", value: "Red")])
        check(good.runnable.count == 3 && good.newFolders == ["x", "x/y"] && good.refused.isEmpty, "sound steps pass, the new folders parents first (\(good.newFolders))")
        check(names(v) == ["a.txt", "b.txt", "dir", "keep.txt", "link", "taken.txt"] && names(outside).isEmpty, "validating changes nothing on disk")

        // ---- running a plan, and undoing it
        let run = fresh("run")
        for n in ["a.txt", "b.txt", "c.pdf", "d.pdf"] { write(run.appendingPathComponent(n), n) }
        let rows = ["a.txt", "b.txt", "c.pdf", "d.pdf"].map { AskItem.load(run.appendingPathComponent($0)) }
        let props = [
            AskProposal(kind: "rename", item: "a.txt", value: "b.txt"), AskProposal(kind: "rename", item: "b.txt", value: "a.txt"),
            AskProposal(kind: "rename", item: "c.pdf", value: "2026-c.pdf"), AskProposal(kind: "move", item: "c.pdf", value: "Faktury/2026"),
            AskProposal(kind: "move", item: "d.pdf", value: "Faktury/2026"), AskProposal(kind: "tag", item: "d.pdf", value: "Red"),
        ]
        let runPlan = AskValidator.plan(props, items: rows, base: run, summary: "test", source: .model)
        check(runPlan.runnable.count == 4 && runPlan.newFolders == ["Faktury", "Faktury/2026"], "the plan to run is sound (\(summary(runPlan)))")
        let before = (try? String(contentsOf: run.appendingPathComponent("a.txt"), encoding: .utf8)) ?? ""
        do {
            let done = try AskExecutor.run(runPlan)
            check(done.changed == 4 && names(run) == ["Faktury", "a.txt", "b.txt"], "run: items renamed, moved into the new folders (\(names(run)))")
            check((try? String(contentsOf: run.appendingPathComponent("b.txt"), encoding: .utf8)) == "a.txt" && (try? String(contentsOf: run.appendingPathComponent("a.txt"), encoding: .utf8)) == "b.txt", "run: the swap swapped the contents' names without losing any")
            check(names(run.appendingPathComponent("Faktury/2026")) == ["2026-c.pdf", "d.pdf"], "run: the moved items are under their new names")
            let tags = (try? run.appendingPathComponent("Faktury/2026/d.pdf").resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
            check(tags == ["Red"], "run: the tag is on the moved item (\(tags))")
            FileUndo.shared.record(done.undo, title: "Ask")
            FileUndo.shared.manager.undo()
            check(names(run) == ["a.txt", "b.txt", "c.pdf", "d.pdf"], "undo: everything is back and the folders the plan made are gone (\(names(run)))")
            check((try? String(contentsOf: run.appendingPathComponent("a.txt"), encoding: .utf8)) == before, "undo: names are back on the right files")
            let tagsBack = (try? run.appendingPathComponent("d.pdf").resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
            check(tagsBack.isEmpty, "undo: the tag is gone again (\(tagsBack))")
            FileUndo.shared.manager.redo()
            check(names(run) == ["Faktury", "a.txt", "b.txt"], "redo does the plan again (\(names(run)))")
            FileUndo.shared.manager.undo()
        } catch {
            check(false, "running the plan: \(error)")
        }
        // the disk changed since the plan was shown: it is not run
        write(run.appendingPathComponent("Faktury/2026/d.pdf"), "late")
        let stale = Box<Bool>(false)
        do { _ = try AskExecutor.run(runPlan) } catch { stale.value = true }
        check(stale.value && names(run) == ["Faktury", "a.txt", "b.txt", "c.pdf", "d.pdf"] && names(run.appendingPathComponent("Faktury/2026")) == ["d.pdf"], "a plan the disk no longer agrees with is not run, and nothing changes (\(names(run)))")

        // ---- moves into a folder the plan moves or renames itself
        let nest = fresh("nest")
        try? fm.createDirectory(at: nest.appendingPathComponent("Images"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: nest.appendingPathComponent("X"), withIntermediateDirectories: true)
        for n in ["a.jpg", "b.jpg", "A", "B.txt"] { write(nest.appendingPathComponent(n), n) }
        let nestItems = ["Images", "X", "a.jpg", "b.jpg", "A", "B.txt"].map { AskItem.load(nest.appendingPathComponent($0)) }
        func nestPlan(_ ps: [AskProposal]) -> AskPlan { AskValidator.plan(ps, items: nestItems, base: nest, summary: "", source: .model) }
        let into = nestPlan([AskProposal(kind: "move", item: "Images", value: "Folders"), AskProposal(kind: "move", item: "a.jpg", value: "Images")])
        check(into.rows[0].runnable && into.rows[2].problem?.contains("moved or renamed") == true, "a file can't go into a folder the same plan moves (\(summary(into)))")
        let intoCase = nestPlan([AskProposal(kind: "move", item: "Images", value: "Folders"), AskProposal(kind: "move", item: "a.jpg", value: "images/sub")])
        check(intoCase.rows[2].problem != nil, "the folder name is compared without regard to case")
        let intoRenamed = nestPlan([AskProposal(kind: "rename", item: "X", value: "Y"), AskProposal(kind: "move", item: "a.jpg", value: "X")])
        check(intoRenamed.rows[1].runnable && intoRenamed.rows[2].problem != nil, "nor into a folder the plan renames")
        let swapFolders = nestPlan([AskProposal(kind: "rename", item: "Images", value: "X2"), AskProposal(kind: "rename", item: "X", value: "Images"), AskProposal(kind: "move", item: "b.jpg", value: "Images")])
        check(swapFolders.rows[3].problem != nil && swapFolders.runnable.count == 2, "a swap of two folders leaves out a move into either name")
        let plainInto = nestPlan([AskProposal(kind: "move", item: "a.jpg", value: "Images"), AskProposal(kind: "move", item: "b.jpg", value: "Images")])
        check(plainInto.runnable.count == 2 && plainInto.newFolders.isEmpty, "into a folder that stays as it is, nothing is in the way")
        let fileFolder = nestPlan([AskProposal(kind: "move", item: "B.txt", value: "A/sub")])
        check(fileFolder.rows[5].problem != nil && fileFolder.newFolders.isEmpty, "a file where the folder should be leaves the row out and makes no folder")
        let chain = nestPlan([AskProposal(kind: "rename", item: "a.jpg", value: "A"), AskProposal(kind: "move", item: "B.txt", value: "A/sub")])
        check(chain.runnable.count <= 1 && AskExecutorTestHelper.runnableRunsClean(chain), "a row left out for a file in its folder's place never makes Apply fail (\(summary(chain)))")

        // ---- a move that fails part way: ⌘Z puts back what was moved, and the folder it made goes only if empty
        let part = fresh("partial")
        for n in ["p1.pdf", "p2.pdf", "p3.pdf", "p4.pdf"] { write(part.appendingPathComponent(n), n) }
        let partItems = ["p1.pdf", "p2.pdf", "p3.pdf", "p4.pdf"].map { AskItem.load(part.appendingPathComponent($0)) }
        let partPlan = AskValidator.plan(partItems.map { AskProposal(kind: "move", item: $0.name, value: "Invoices") }, items: partItems, base: part, summary: "", source: .model)
        let locked = part.appendingPathComponent("p3.pdf").path
        chflags(locked, UInt32(UF_IMMUTABLE))
        var partFailure: AskExecutor.Failure?
        do { _ = try AskExecutor.run(partPlan) } catch { partFailure = error as? AskExecutor.Failure }
        chflags(locked, 0)
        check(partFailure != nil && partFailure?.undo != nil, "a locked file in the middle stops the plan, with the part that was done recorded")
        check(names(part) == ["Invoices", "p3.pdf", "p4.pdf"] && names(part.appendingPathComponent("Invoices")) == ["p1.pdf", "p2.pdf"], "p1 and p2 had moved (\(names(part)))")
        if let undo = partFailure?.undo {
            FileUndo.shared.record(undo, title: "Ask")
            FileUndo.shared.manager.undo()
            check(names(part) == ["p1.pdf", "p2.pdf", "p3.pdf", "p4.pdf"] && (try? String(contentsOf: part.appendingPathComponent("p2.pdf"), encoding: .utf8)) == "p2.pdf", "⌘Z puts p1 and p2 back and removes the empty folder (\(names(part)))")
            check(!((try? fm.contentsOfDirectory(atPath: TrashBin.url.path)) ?? []).contains { TrashBin.origin(of: TrashBin.url.appendingPathComponent($0))?.path.hasPrefix(part.path) == true }, "nothing went to the Trash")
            FileUndo.shared.manager.redo()
            check(names(part) == ["Invoices", "p3.pdf", "p4.pdf"], "and a redo moves them again (\(names(part)))")
            FileUndo.shared.manager.undo()
        }
        // a folder the plan made that has something else in it by the time of the undo stays
        let keep = fresh("keep")
        let made = keep.appendingPathComponent("Made")
        try? fm.createDirectory(at: made, withIntermediateDirectories: true)
        write(made.appendingPathComponent("someone-elses.txt"), "x")
        _ = try? FileOp.removeEmpty([made]).perform()
        check(fm.fileExists(atPath: made.appendingPathComponent("someone-elses.txt").path), "removeEmpty leaves a folder that has something in it")
        try? fm.removeItem(at: made.appendingPathComponent("someone-elses.txt"))
        let inverse = try? FileOp.removeEmpty([made]).perform()
        check(!fm.fileExists(atPath: made.path), "and removes an empty one")
        _ = try? inverse?.perform()
        check(fm.fileExists(atPath: made.path), "whose inverse makes it again")
        let encoded = FileOp.group([.removeEmpty([made]), .makeFolders([made])]).json()
        if case .group(let ops)? = FileOp.decode(encoded, depth: 0), ops.count == 2, case .removeEmpty = ops[0], case .makeFolders = ops[1] {
            check(true, "the two folder operations survive the history file")
        } else {
            check(false, "the two folder operations survive the history file")
        }
        // tags: one that fails puts back the ones already changed
        let tg = fresh("tags")
        write(tg.appendingPathComponent("t1.txt")); write(tg.appendingPathComponent("t2.txt"))
        let lockedTag = tg.appendingPathComponent("t2.txt").path
        chflags(lockedTag, UInt32(UF_IMMUTABLE))
        let tagResult = Result { try FileOp.tags([(url: tg.appendingPathComponent("t1.txt"), tags: ["Red"]), (url: tg.appendingPathComponent("t2.txt"), tags: ["Red"])]).perform() }
        chflags(lockedTag, 0)
        if case .failure = tagResult {
            check(((try? tg.appendingPathComponent("t1.txt").resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []).isEmpty, "a tag change that fails half way puts back the tags already changed")
        } else {
            check(false, "a locked file refuses a tag change")
        }
        purgeTrash(under: ask)
        check(!((try? fm.contentsOfDirectory(atPath: TrashBin.url.path)) ?? []).contains { TrashBin.origin(of: TrashBin.url.appendingPathComponent($0))?.path.hasPrefix(ask.path) == true }, "the Ask tests left nothing in the Trash")

        // ---- the model path, with a stand-in for the model
        let status = AskModel.status()
        print("INFO on-device model on this Mac: \(status)")
        AskModel.stub = { request, items in
            ([AskProposal(kind: "rename", item: "data.csv", value: "Data " + request.prefix(3) + ".csv"), AskProposal(kind: "delete", item: "My Notes.txt", value: ""),
              AskProposal(kind: "move", item: "data.csv", value: "../escape"), AskProposal(kind: "rename", item: "ghost.txt", value: "x")], "Stand-in")
        }
        let viaModel = plan("zrób porządek", in: docs, only: ["data.csv", "My Notes.txt"])
        check(viaModel?.source == .model && summary(viaModel!) == ["Data zró.csv"] && viaModel?.refused.count == 3, "what a model proposes goes through the same validator: its delete, its escape and its ghost item are refused (\(viaModel.map(summary) ?? []), \(viaModel?.refused.count ?? -1))")
        AskModel.stub = nil
        let direct = Box<AskSheet.Outcome?>(nil)
        let items = names(docs).map { AskItem.load(docs.appendingPathComponent($0)) }
        Task.detached { direct.value = await AskSheet.makePlan("zrób porządek", items: items, base: docs) }
        spin(status == .available ? 120 : 20) { direct.value != nil }
        switch (status, direct.value) {
        case (.unavailable(let why), .nothing(let message)?):
            check(message.contains(why), "with no model on this Mac, the sheet says why (\(message))")
        case (.available, _):
            print("INFO the model was available: its answer was not asserted")
        default:
            check(false, "an unknown request with no model gives a message")
        }
        // too many items for the model
        if case .available = status {} else {
            let many = (0..<(AskModel.itemLimit + 1)).map { AskItem.load(docs.appendingPathComponent("n\($0).txt")) }
            let big = Box<String?>(nil)
            AskModel.stub = nil
            Task.detached { do { _ = try await AskModel.propose("x", items: many) } catch { big.value = error.localizedDescription } }
            spin(5) { big.value != nil }
            check(big.value != nil, "the model path reports when it is not usable")
        }
    }
}

enum AskExecutorTestHelper {
    /// Whether every runnable row of the plan, run on a copy of nothing, would pass the executor's own re-check.
    static func runnableRunsClean(_ plan: AskPlan) -> Bool {
        let items = plan.runnable.map(\.item)
        let again = AskValidator.plan(plan.runnable.flatMap { r -> [AskProposal] in
            var out: [AskProposal] = []
            if r.renames { out.append(AskProposal(kind: "rename", item: r.item.name, value: r.newName)) }
            if let f = r.folder { out.append(AskProposal(kind: "move", item: r.item.name, value: f)) }
            return out
        }, items: items, base: plan.base, summary: "", source: plan.source)
        return again.refused.isEmpty && again.skipped.isEmpty
    }
}

enum AskTestDate {
    /// The created date of a file as Ask writes it ("2026-05-01").
    static func created(_ url: URL) -> String {
        let d = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
}
