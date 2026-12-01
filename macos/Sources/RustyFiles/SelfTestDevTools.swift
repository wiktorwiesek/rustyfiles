import AppKit

/// Self-test (RF_SELFTEST) for Git staging, file compare and command-line tools: real git in a
/// scratch repository, real shells, fake comparison programs. No GUI diff tool is started.
extension SelfTest {
    /// Runs the main loop until `done` (a launched process reports back through it).
    private static func wait(_ seconds: Double = 8, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    private static func script(_ url: URL, _ body: String) {
        try? ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    static func devToolsChecks(_ root: URL) {
        gitStagingChecks(root)
        compareChecks(root)
        toolChecks(root)
    }

    // MARK: Git

    private static func gitStagingChecks(_ root: URL) {
        let fm = FileManager.default
        guard let program = GitRepo.program else {
            check(false, "this Mac has a git program")
            return
        }
        // what "automatic" resolves to, whatever the user chose in Settings
        let automatic = GitRepo.installedPrograms().first.map { URL(fileURLWithPath: $0.path) }
        print("INFO git program: \(program.path)")
        let repo = root.appendingPathComponent("stage-repo")
        try? fm.createDirectory(at: repo.appendingPathComponent("dir"), withIntermediateDirectories: true)
        func git(_ args: [String]) -> (Int32, String, String) { GitRepo.run(args, in: repo) }
        check(git(["init", "-q", "-b", "main"]).0 == 0, "git init in the scratch repository")
        _ = git(["config", "user.name", "Self Test"])
        _ = git(["config", "user.email", "selftest@example.invalid"])
        _ = git(["config", "commit.gpgsign", "false"])
        let names = ["a b.txt", "it's.txt", "$x.txt", "s*r.txt", "sXr.txt", "dir/in.txt"]
        for n in names { try? "one".write(to: repo.appendingPathComponent(n), atomically: true, encoding: .utf8) }
        guard let info = GitRepo.info(repo) else { return check(false, "the scratch repository is seen as one") }
        check(info.staged == 0, "nothing is staged at first")
        func rel(_ n: String) -> String { GitRepo.relativePath(repo.appendingPathComponent(n), in: info.root) ?? "?" }
        check(rel("a b.txt") == "a b.txt" && rel("dir/in.txt") == "dir/in.txt", "a path in the repository is made relative to its root (\(rel("dir/in.txt")))")
        check(GitRepo.relativePath(root.appendingPathComponent("outside.txt"), in: info.root) == nil, "a path outside the repository has no relative path")

        // a name with * is that name, not a pattern; an untracked file is not in `changes` until staged
        let first = ["a b.txt", "it's.txt", "s*r.txt", "$x.txt"]
        let r1 = GitRepo.stage(first.map(rel), in: info.root)
        check(r1.0 == 0, "stage: git add runs (\(r1.2.trimmingCharacters(in: .whitespacesAndNewlines)))")
        func staged() -> Set<String> { Set((GitRepo.changes(info.root) ?? []).filter(\.isStaged).map(\.path)) }
        check(staged() == Set(first), "stage: exactly the chosen files are staged, `s*r.txt` did not pull in `sXr.txt` (\(staged().sorted()))")
        check(GitRepo.info(repo)?.staged == 4, "the Git bar counts 4 staged files")

        // no commit yet: unstaging drops the entries, the files stay
        let u1 = GitRepo.unstage([rel("it's.txt")], in: info.root)
        check(u1.0 == 0 && !staged().contains("it's.txt"), "unstage before the first commit works")
        check(fm.fileExists(atPath: repo.appendingPathComponent("it's.txt").path), "unstaging leaves the file on disk")

        // commit: multi-line message with quotes, $ and non-ASCII goes in exactly; an unchecked file stays out
        let message = "Add files \"quoted\" $HOME `x`\n\nSecond paragraph — ünïcode ✓\n- 'item'"
        let c1 = GitRepo.commit(info.root, message: message, amend: false, leaveOut: [rel("s*r.txt")])
        check(c1.0 == 0, "commit succeeds (\(c1.2.trimmingCharacters(in: .whitespacesAndNewlines)))")
        check(git(["log", "-1", "--format=%B"]).1.trimmingCharacters(in: .whitespacesAndNewlines) == message, "the commit message arrives exactly as typed")
        let tree = Set(git(["ls-tree", "-r", "--name-only", "HEAD"]).1.split(separator: "\n").map(String.init))
        check(tree == ["a b.txt", "$x.txt"], "the commit holds the checked files only (\(tree.sorted()))")
        check(staged() == ["s*r.txt"] && fm.fileExists(atPath: repo.appendingPathComponent("s*r.txt").path), "the unchecked file stays staged for the next commit (\(staged().sorted()))")

        // with a HEAD: unstage is restore --staged, which never touches the work tree
        try? "two".write(to: repo.appendingPathComponent("a b.txt"), atomically: true, encoding: .utf8)
        _ = GitRepo.stage([rel("a b.txt")], in: info.root)
        check(staged() == ["a b.txt", "s*r.txt"], "a changed tracked file stages")
        let u2 = GitRepo.unstage([rel("a b.txt")], in: info.root)
        check(u2.0 == 0 && staged() == ["s*r.txt"], "unstage after a commit works")
        check((try? String(contentsOf: repo.appendingPathComponent("a b.txt"), encoding: .utf8)) == "two", "unstaging does not discard the edit")

        // amend: one commit still, new message, the newly staged file inside
        _ = GitRepo.stage([rel("sXr.txt")], in: info.root)
        let c2 = GitRepo.commit(info.root, message: "Amended message", amend: true, leaveOut: [])
        check(c2.0 == 0 && git(["rev-list", "--count", "HEAD"]).1.trimmingCharacters(in: .whitespacesAndNewlines) == "1", "amend rewrites the commit, it does not add one")
        check(GitRepo.lastCommit(info.root)?.message == "Amended message", "the last commit has the new message")
        check(git(["ls-tree", "-r", "--name-only", "HEAD"]).1.contains("sXr.txt"), "the amended commit holds the newly staged file")

        // a commit that cannot be made says why (nothing staged)
        let c3 = GitRepo.commit(info.root, message: "Nothing", amend: false, leaveOut: [])
        check(c3.0 != 0 && !(c3.1 + c3.2).isEmpty, "a commit with nothing staged fails with git's own words")
        gitCommitEdgeChecks(root)

        // the git program setting: a missing path falls back, a chosen one is the one used
        let key = "gitProgram"
        // the user's own choice comes back when this is done
        let chosenBefore = UserDefaults.standard.object(forKey: key)
        defer {
            if let chosenBefore { UserDefaults.standard.set(chosenBefore, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let fake = root.appendingPathComponent("fakegit")
        script(fake, "echo fake-git")
        UserDefaults.standard.set("/nonexistent/git", forKey: key)
        check(GitRepo.program == automatic, "a git program that is gone falls back to the first found")
        UserDefaults.standard.set(fake.path, forKey: key)
        check(GitRepo.run(["x"], in: root, explicit: true).1 == "fake-git\n", "the git program chosen in Settings is the one that runs")
        UserDefaults.standard.removeObject(forKey: key)
        check(GitRepo.program == automatic, "back to automatic")
    }

    // MARK: Compare

    private static func compareChecks(_ root: URL) {
        let fm = FileManager.default
        let fake = root.appendingPathComponent("fake-mac")
        func make(_ path: String, executable: Bool = true) {
            let url = URL(fileURLWithPath: fake.path + path)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if executable { script(url, "exit 0") } else { try? fm.createDirectory(at: url, withIntermediateDirectories: true) }
        }
        var search = DiffSearch(prefix: fake.path, developerDirectory: "/Xcode/Contents/Developer", appFolders: ["/Applications"], appWithBundleID: { _ in nil })
        check(DiffTools.installed(search).isEmpty && DiffTools.current(search) == nil, "compare: nothing installed, nothing found")
        check(DiffTools.noneInstalled.contains("Kaleidoscope"), "compare: the reason for \"off\" names what to install")

        // ImageMagick's compare is on the PATH of many Macs: it is not Araxis
        make("/opt/homebrew/bin/compare")
        check(DiffTools.executable(.araxis, search) == nil, "compare: ImageMagick's `compare` is not taken for Araxis Merge")
        // opendiff alone, without FileMerge.app, is a stub
        make("/Xcode/Contents/Developer/usr/bin/opendiff")
        check(DiffTools.executable(.fileMerge, search) == nil, "compare: opendiff without FileMerge.app does not count")
        make("/Xcode/Contents/Applications/FileMerge.app", executable: false)
        make("/usr/local/bin/ksdiff")
        make("/Applications/Beyond Compare.app/Contents/MacOS/bcomp")
        let found = DiffTools.installed(search).map(\.tool)
        check(found == [.fileMerge, .kaleidoscope, .beyondCompare], "compare: FileMerge, Kaleidoscope and Beyond Compare are found (\(found.map(\.title)))")
        check(DiffTools.current(search, chosen: "")?.tool == .fileMerge, "compare: automatic takes the first installed")
        check(DiffTools.current(search, chosen: "beyondCompare")?.tool == .beyondCompare, "compare: the tool chosen in Settings is used")
        check(DiffTools.current(search, chosen: "araxis")?.tool == .fileMerge, "compare: a chosen tool that is gone falls back")
        // Araxis through its link in /usr/local/bin
        make("/Applications/Araxis Merge.app/Contents/Utilities/compare")
        try? fm.removeItem(atPath: fake.path + "/opt/homebrew/bin/compare")
        try? fm.createSymbolicLink(atPath: fake.path + "/usr/local/bin/compare", withDestinationPath: fake.path + "/Applications/Araxis Merge.app/Contents/Utilities/compare")
        search.appFolders = ["/nowhere"]
        check(DiffTools.executable(.araxis, search) != nil, "compare: Araxis's own link in /usr/local/bin is found")
        print("INFO compare tools installed on this Mac: " + (DiffTools.installed().map { "\($0.tool.title) (\($0.path))" }.joined(separator: ", ").nilIfEmpty ?? "none"))

        // the command line: both paths as separate arguments, whatever the names hold
        let out = root.appendingPathComponent("compare-args.txt")
        let launcher = root.appendingPathComponent("ksdiff-fake")
        script(launcher, "for a in \"$@\"; do printf '%s\\n' \"$a\"; done > '\(out.path)'")
        let a = root.appendingPathComponent("we ird 'q\" $HOME.txt"), b = root.appendingPathComponent("two $(x) `y`.txt")
        let c = DiffTools.command(.kaleidoscope, program: launcher.path, a, b)
        check(c.program == launcher.path && c.arguments == [a.path, b.path], "compare: the command line is the program and the two paths")
        var failure: String?
        DiffTools.launch(.kaleidoscope, program: launcher.path, a, b) { failure = $0 }
        wait { fm.fileExists(atPath: out.path) && ((try? String(contentsOf: out, encoding: .utf8))?.hasSuffix("\n") ?? false) }
        let got = (try? String(contentsOf: out, encoding: .utf8))?.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        check(got == [a.path, b.path] && failure == nil, "compare: the launched program received both paths untouched (\(got ?? []))")
        // a launcher that fails at once says why
        let broken = root.appendingPathComponent("ksdiff-broken")
        script(broken, "echo 'cannot read the file' >&2; exit 3")
        var reported: String?
        DiffTools.launch(.beyondCompare, program: broken.path, a, b) { reported = $0 }
        wait { reported != nil }
        check(reported == "cannot read the file", "compare: a launcher that fails at once is reported (\(reported ?? "nothing"))")
    }

    // MARK: command-line tools

    private static func toolChecks(_ root: URL) {
        let fm = FileManager.default
        let scratch = root.appendingPathComponent("tools")
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        // the quoting: each name comes back as one word, through a real shell
        let nasty = ["plain", "with space", "it's", "say \"hi\"", "$HOME", "`id`", "$(id)", "-n", "tab\there", "new\nline", "ünïcode ✓", "back\\slash", "{path}", "*", "~", "a;b|c&d"]
        func words(_ template: String, selection: [URL], other: URL? = nil) -> [String]? {
            let ctx = ToolContext(selection: selection, folder: scratch, other: other)
            var tool = ToolCommand.prepare("printf '%s\\0' " + template, ctx)
            tool.script = "echo RFBEGIN; " + tool.script
            let r = ToolRunner.execute(tool, in: scratch)
            guard r.status == 0, let mark = r.output.range(of: "RFBEGIN\n") else { return nil }
            return r.output[mark.upperBound...].split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
        }
        let urls = nasty.map { scratch.appendingPathComponent($0) }
        check(words("{paths}", selection: urls) == urls.map(\.path), "tools: {paths} gives every path as one word, with spaces, quotes, $, backticks and line breaks")
        check(words("{names}", selection: urls) == nasty, "tools: {names} gives every name as one word")
        let one = [scratch.appendingPathComponent("it's \"q\" $x `y`")]
        check(words("{path}", selection: one) == [one[0].path], "tools: {path} plain")
        check(words("\"{path}\"", selection: one) == [one[0].path], "tools: {path} inside double quotes the user typed")
        check(words("'{path}'", selection: one) == [one[0].path], "tools: {path} inside single quotes the user typed")
        check(words("\"pre-{name}-post\"", selection: one) == ["pre-" + one[0].lastPathComponent + "-post"], "tools: a name inside a double-quoted word")
        check(words("'pre-{name}-post'", selection: one) == ["pre-" + one[0].lastPathComponent + "-post"], "tools: a name inside a single-quoted word")
        check(words("x{name}y", selection: one) == ["x" + one[0].lastPathComponent + "y"], "tools: a name inside a bare word")
        check(words("\\{path\\}", selection: one) == ["{path}"], "tools: \\{path\\} is the text {path}, not the path")
        check(words("{folder}", selection: []) == [scratch.path] && words("{other}", selection: [], other: root) == [root.path], "tools: {folder} and {other}")
        let awk = ToolRunner.execute("echo hello world | awk '{print $2}'", in: scratch)
        check(ToolCommand.rewrite("echo hello world | awk '{print $2}'") == "echo hello world | awk '{print $2}'"
              && awk.output.hasSuffix("world\n"), "tools: braces that are not placeholders stay as written")
        let sample = ToolContext(selection: [URL(fileURLWithPath: "/tmp/a b"), URL(fileURLWithPath: "/tmp/it's")], folder: scratch)
        let prepared = ToolCommand.prepare("cat {paths} \"{folder}\" '{name}'", sample)
        check(prepared.script == "cat \"$@\" \"${RF_FOLDER}\" ''\"${1:t}\"''" && prepared.arguments == ["/tmp/a b", "/tmp/it's"] && prepared.environment["RF_FOLDER"] == scratch.path,
              "tools: the script holds references, the values travel as arguments and variables (\(prepared.script))")
        check(!prepared.script.contains("/tmp/") && !prepared.script.contains("it's"), "tools: no value is written into the script text")

        // injection: a name that is a command, in every place the shell would run one
        let evil = scratch.appendingPathComponent("$(touch pwned1).txt")
        let evil2 = scratch.appendingPathComponent("`touch pwned2`.txt")
        let evil3 = scratch.appendingPathComponent("a\"; touch pwned3; \".txt")
        for target in [evil, evil2, evil3] {
            for template in ["echo \"$(basename \"{path}\")\"", "echo \"`basename \"{path}\"`\"", "echo $(basename {path})", "cat <<EOF\n{path}\nEOF", "echo '{name}' \"{names}\" \"x{path}y\""] {
                let r = ToolRunner.execute(ToolCommand.prepare(template, ToolContext(selection: [target], folder: scratch)), in: scratch)
                check(r.status == 0 && r.output.contains(target.lastPathComponent) || template.contains("<<EOF") && r.output.contains(target.path),
                      "tools: `\(template.replacingOccurrences(of: "\n", with: "⏎"))` on “\(target.lastPathComponent)” prints the name (exit \(r.status))")
            }
        }
        check(["pwned1", "pwned2", "pwned3"].allSatisfy { !fm.fileExists(atPath: scratch.appendingPathComponent($0).path) }, "tools: no file name ran as a command (nothing named pwned* was made)")

        // Stop: the whole process group goes, a pipeline included; a Stop before the launch is kept
        let handle = ToolHandle()
        handle.grace = 1
        var finished: (Int32, String)?
        let stopStart = Date()
        let runner = Thread {
            finished = ToolRunner.execute(PreparedTool(script: "echo started; sleep 31 | cat; echo not-reached", arguments: [], environment: [:]), in: scratch, handle: handle)
        }
        runner.start()
        Thread.sleep(forTimeInterval: 1)
        handle.stop()
        wait(10) { finished != nil }
        check(finished != nil && Date().timeIntervalSince(stopStart) < 8, "tools: Stop ends a pipeline long before it would (\(Int(Date().timeIntervalSince(stopStart))) s)")
        check(finished?.1.contains("started") == true && finished?.1.contains("not-reached") == false, "tools: what ran before Stop is kept, nothing after it ran")
        Thread.sleep(forTimeInterval: 0.5)
        check(ToolRunner.execute("pgrep -f 'sleep 31' || echo none", in: scratch).output.hasSuffix("none\n"), "tools: no `sleep 31` of the stopped pipeline is left")
        let early = ToolHandle()
        early.stop()
        check(ToolRunner.execute(PreparedTool(script: "touch ran-after-early-stop", arguments: [], environment: [:]), in: scratch, handle: early).status == -1
              && !fm.fileExists(atPath: scratch.appendingPathComponent("ran-after-early-stop").path), "tools: a Stop before the launch means it never starts")
        let stubborn = ToolHandle()
        stubborn.grace = 1
        var stubbornResult: (Int32, String)?
        let t0 = Date()
        let stubbornRunner = Thread {
            stubbornResult = ToolRunner.execute(PreparedTool(script: "trap '' TERM; sleep 32 & wait", arguments: [], environment: [:]), in: scratch, handle: stubborn)
        }
        stubbornRunner.start()
        Thread.sleep(forTimeInterval: 1)
        stubborn.stop()
        wait(10) { stubbornResult != nil }
        check(stubbornResult != nil && Date().timeIntervalSince(t0) < 8, "tools: a tool that ignores SIGTERM is killed after the grace period")
        Thread.sleep(forTimeInterval: 0.5)
        check(ToolRunner.execute("pgrep -f 'sleep 32' || echo none", in: scratch).output.hasSuffix("none\n"), "tools: its children went with it")
        // a tool that sends its own output away does not make the run spin on the pipe
        func cpu() -> Double {
            var u = rusage()
            getrusage(RUSAGE_SELF, &u)
            return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
        }
        let cpuBefore = cpu()
        let quiet = ToolRunner.execute("exec >/dev/null 2>&1; sleep 2", in: scratch)
        let burned = cpu() - cpuBefore
        check(quiet.status == 0 && burned < 0.5, "tools: `exec >/dev/null 2>&1; sleep 2` used \(String(format: "%.2f", burned)) s of CPU in 2 s, not a spin")
        // a command left running in the background does not hold the card open
        let bgStart = Date()
        let bg = ToolRunner.execute("echo first; sleep 33 &", in: scratch)
        check(bg.status == 0 && bg.output.contains("first") && Date().timeIntervalSince(bgStart) < 6, "tools: a trailing & does not hold the run (\(Int(Date().timeIntervalSince(bgStart))) s)")
        _ = ToolRunner.execute("pkill -f 'sleep 33'; true", in: scratch)

        // what a tool needs
        let none = ToolContext(selection: [], folder: scratch, other: nil)
        let some = ToolContext(selection: one, folder: scratch, other: nil)
        check(!CommandTool(name: "t", command: "wc -c {paths}").runnable(in: none) && CommandTool(name: "t", command: "wc -c {paths}").runnable(in: some), "tools: a tool that names the selection needs one")
        check(CommandTool(name: "t", command: "ls {folder}").runnable(in: none), "tools: {folder} alone needs no selection")
        check(!CommandTool(name: "t", command: "diff {path} {other}").runnable(in: some), "tools: {other} needs a second pane")
        check(ToolCommand.used("wc -c {paths} '{folder}' {nope}") == ["paths", "folder"], "tools: the placeholders a command line uses")

        // a real run: wc -c on files whose names are awkward, in the folder, with its exit code
        let f1 = scratch.appendingPathComponent("we ird 'one.txt"), f2 = scratch.appendingPathComponent("$two \"x\".txt")
        try? "hello".write(to: f1, atomically: true, encoding: .utf8)
        try? "abc".write(to: f2, atomically: true, encoding: .utf8)
        let ctx = ToolContext(selection: [f1, f2], folder: scratch, other: nil)
        let wc = ToolRunner.execute(ToolCommand.prepare("wc -c {names}", ctx), in: scratch)
        print("INFO `wc -c {names}` printed:\n" + wc.output.split(separator: "\n").map { "     " + $0 }.joined(separator: "\n"))
        let lines = wc.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        check(wc.status == 0 && lines.contains { $0.hasPrefix("5 ") && $0.hasSuffix("we ird 'one.txt") } && lines.contains { $0.hasPrefix("3 ") && $0.hasSuffix("$two \"x\".txt") },
              "tools: `wc -c {names}` counted both files (exit \(wc.status))")
        check(lines.last?.hasPrefix("8 total") == true, "tools: the total is 8 bytes")
        let pwd = ToolRunner.execute("pwd -P", in: scratch)
        check(pwd.output.hasSuffix(scratch.resolvingSymlinksInPath().path + "\n"), "tools: the command runs in the folder shown")
        let bad = ToolRunner.execute("echo out; echo err >&2; exit 7", in: scratch)
        check(bad.status == 7 && bad.output.contains("out") && bad.output.contains("err"), "tools: the exit code and both output streams come back (exit \(bad.status))")
        let noinput = ToolRunner.execute("cat", in: scratch)
        check(noinput.status == 0, "tools: a command that reads input gets the end of it, not a hang")

        // in Terminal: the script file does what the card route does
        let command = root.appendingPathComponent("terminal.command")
        try? ToolRunner.terminalScript(ToolCommand.prepare("wc -c {paths}; echo \"$(basename {path})\"; false; exit 3", ctx), in: scratch).write(to: command, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let viaScript = ToolRunner.execute(ToolCommand.quote(command.path), in: root)
        check(viaScript.output.contains("8 total") && viaScript.output.contains("we ird 'one.txt"), "tools: the Terminal script runs the command in the folder, with the same arguments")
        check(viaScript.output.contains("[exit code 3]") && viaScript.status == 3, "tools: the Terminal script says how the command ended and keeps its exit code (\(viaScript.status))")

        // the list, its shortcuts and the menu
        let combo = Shortcuts.Combo(key: "j", mods: NSEvent.ModifierFlags([.control, .option]).rawValue)
        let saved = ToolStore.tools
        ToolStore.tools = [CommandTool(name: "Count bytes", command: "wc -c {paths}", output: .card, shortcut: combo), CommandTool(name: "Listing", command: "ls", output: .terminal)]
        check(ToolStore.tools.count == 2 && ToolStore.tools[0].shortcut == combo && ToolStore.tools[1].output == .terminal, "tools: the list is kept with shortcuts and output places")
        let toolsMenu = NSApp.mainMenu?.items.first { $0.submenu?.title == String(localized: "Tools") }?.submenu
        let item = toolsMenu?.items.first { $0.title == "Count bytes" }
        check(item?.keyEquivalent == "j" && item?.keyEquivalentModifierMask == [.control, .option] && item?.tag == ToolStore.menuTag, "tools: the Tools menu lists a tool with its shortcut")
        check(!Shortcuts.commands().contains { $0.title == "Count bytes" }, "tools: the shortcuts page leaves tool items to its own page")
        ToolStore.tools = saved
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: Git edge cases

extension SelfTest {
    /// Renames, a commit a hook turns down, a file staged and deleted, "stage all".
    fileprivate static func gitCommitEdgeChecks(_ root: URL) {
        let fm = FileManager.default
        let repo = root.appendingPathComponent("edge-repo")
        try? fm.createDirectory(at: repo, withIntermediateDirectories: true)
        func git(_ args: [String]) -> (Int32, String, String) { GitRepo.run(args, in: repo) }
        func write(_ n: String, _ s: String) { try? s.write(to: repo.appendingPathComponent(n), atomically: true, encoding: .utf8) }
        _ = git(["init", "-q", "-b", "main"])
        for kv in [["user.name", "Self Test"], ["user.email", "selftest@example.invalid"], ["commit.gpgsign", "false"]] { _ = git(["config"] + kv) }
        write("old.txt", "old text, long enough to be seen as a rename\nline two\nline three\n")
        write("keep.txt", "keep")
        _ = git(["add", "-A"])
        check(git(["commit", "-qm", "first"]).0 == 0, "edge: the first commit")
        func staged() -> [GitChange] { (GitRepo.changes(repo) ?? []).filter(\.isStaged) }
        func head() -> Set<String> { Set(git(["ls-tree", "-r", "--name-only", "HEAD"]).1.split(separator: "\n").map(String.init)) }

        // a rename: its old path is kept, and both are left out when it is unticked
        _ = git(["mv", "old.txt", "new.txt"])
        write("other.txt", "other")
        _ = git(["add", "other.txt"])
        let renamed = staged().first { $0.path == "new.txt" }
        check(renamed?.origPath == "old.txt", "edge: a staged rename keeps its old path (\(renamed?.origPath ?? "nil"))")
        let c1 = GitRepo.commit(repo, message: "Other only", amend: false, leaveOut: ["new.txt", "old.txt"])
        check(c1.0 == 0 && head() == ["old.txt", "keep.txt", "other.txt"], "edge: an unticked rename stays out whole: old.txt is still in the commit (\(head().sorted()))")
        let after = staged()
        check(after.contains { $0.path == "new.txt" && $0.origPath == "old.txt" }, "edge: the unticked rename is still staged as a rename")
        let c2 = GitRepo.commit(repo, message: "The rename", amend: false, leaveOut: [])
        check(c2.0 == 0 && head() == ["new.txt", "keep.txt", "other.txt"], "edge: committed together, the rename is whole (\(head().sorted()))")

        // a hook turns the commit down: the unticked file is still staged, as it was
        write("a.txt", "a")
        write("b.txt", "b")
        _ = git(["add", "a.txt", "b.txt"])
        let hook = repo.appendingPathComponent(".git/hooks/pre-commit")
        script(hook, "echo 'no way' >&2; exit 1")
        let c3 = GitRepo.commit(repo, message: "Rejected", amend: false, leaveOut: ["b.txt"])
        check(c3.0 != 0 && c3.2.contains("no way"), "edge: a hook's refusal comes back as the error")
        check(Set(staged().map(\.path)) == ["a.txt", "b.txt"], "edge: after a refused commit nothing was unstaged (\(staged().map(\.path).sorted()))")
        try? fm.removeItem(at: hook)
        let c4 = GitRepo.commit(repo, message: "A only", amend: false, leaveOut: ["b.txt"])
        check(c4.0 == 0 && head().contains("a.txt") && !head().contains("b.txt") && staged().map(\.path) == ["b.txt"], "edge: without the hook: a is in, b waits staged")
        check(!fm.fileExists(atPath: repo.appendingPathComponent(".git").path + "/rf-commit-index") && ((try? fm.contentsOfDirectory(atPath: repo.path + "/.git")) ?? []).allSatisfy { !$0.hasPrefix("rf-commit-index") }, "edge: the copy of the index is gone")

        // a hook that rewrites a file and adds it again works on the copy of the index: the real
        // index still ends up equal to HEAD for the committed file
        write("x.txt", "x")
        write("y.txt", "y")
        _ = git(["add", "x.txt", "y.txt"])
        script(hook, "echo hooked >> x.txt; git add x.txt")
        let c6 = GitRepo.commit(repo, message: "X only", amend: false, leaveOut: ["y.txt", "b.txt"])
        try? fm.removeItem(at: hook)
        let pending = git(["diff", "--cached", "--name-only"]).1.split(separator: "\n").map(String.init)
        check(c6.0 == 0 && head().contains("x.txt") && git(["show", "HEAD:x.txt"]).1.contains("hooked"), "edge: the hook's rewrite is in the commit")
        check(pending == ["b.txt", "y.txt"], "edge: the real index follows HEAD for the committed file after a hook re-added it (staged now: \(pending))")
        _ = git(["reset", "-q", "--", "y.txt"])
        try? fm.removeItem(at: repo.appendingPathComponent("y.txt"))

        // a copy is not a rename: no old path to take along
        write("copy-src.txt", String(repeating: "same content line\n", count: 20))
        _ = git(["add", "copy-src.txt"])
        _ = git(["commit", "-qm", "src", "--", "copy-src.txt"])
        write("copy-dst.txt", String(repeating: "same content line\n", count: 20))
        _ = git(["config", "status.renames", "copies"])
        _ = git(["add", "-N", "copy-dst.txt"])
        _ = git(["add", "copy-dst.txt"])
        check(staged().allSatisfy { $0.origPath == nil || $0.index == "R" }, "edge: only a rename carries an old path")
        _ = git(["rm", "-q", "--cached", "copy-dst.txt"])
        try? fm.removeItem(at: repo.appendingPathComponent("copy-dst.txt"))

        // staged, then deleted from disk: the index has the only copy, and a commit leaves it there
        try? fm.removeItem(at: repo.appendingPathComponent("b.txt"))
        let ad = (GitRepo.changes(repo) ?? []).first { $0.path == "b.txt" }
        check(ad?.index == "A" && ad?.work == "D", "edge: a file staged and deleted reads as AD")
        write("c.txt", "c")
        _ = git(["add", "c.txt"])
        let c5 = GitRepo.commit(repo, message: "C only", amend: false, leaveOut: ["b.txt"])
        check(c5.0 == 0 && git(["ls-files", "--stage", "b.txt"]).1.contains("b.txt"), "edge: the staged copy of a deleted file survives a commit that leaves it out")

        // stage all: tracked changes, never new files
        write("keep.txt", "changed")
        write("untracked.env", "SECRET=1")
        let all = GitRepo.run(["add", "-u"], in: repo)
        check(all.0 == 0 && staged().contains { $0.path == "keep.txt" } && !staged().contains { $0.path == "untracked.env" }
              && git(["ls-files", "--others", "--exclude-standard"]).1.contains("untracked.env"), "edge: stage all takes the changed tracked file and leaves the new one alone")

        // shortcuts: a key held by a tool is found
        let combo = Shortcuts.Combo(key: "k", mods: NSEvent.ModifierFlags([.control, .option, .shift]).rawValue)
        let saved = ToolStore.tools
        ToolStore.tools = [CommandTool(name: "Holder", command: "ls", shortcut: combo)]
        check(Shortcuts.toolHolding(combo)?.name == "Holder" && Shortcuts.toolHolding(Shortcuts.Combo(key: "k", mods: 0)) == nil, "shortcuts: a key a tool has is found when another command wants it")
        ToolStore.tools = saved
    }
}
