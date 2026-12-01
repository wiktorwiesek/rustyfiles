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
        check(!staged().contains("s*r.txt") && fm.fileExists(atPath: repo.appendingPathComponent("s*r.txt").path), "the unchecked file is unstaged and still there")

        // with a HEAD: unstage is restore --staged, which never touches the work tree
        try? "two".write(to: repo.appendingPathComponent("a b.txt"), atomically: true, encoding: .utf8)
        _ = GitRepo.stage([rel("a b.txt")], in: info.root)
        check(staged() == ["a b.txt"], "a changed tracked file stages")
        let u2 = GitRepo.unstage([rel("a b.txt")], in: info.root)
        check(u2.0 == 0 && staged().isEmpty, "unstage after a commit works")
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

        // the git program setting: a missing path falls back, a chosen one is the one used
        let key = "gitProgram"
        let fake = root.appendingPathComponent("fakegit")
        script(fake, "echo fake-git")
        UserDefaults.standard.set("/nonexistent/git", forKey: key)
        check(GitRepo.program == program, "a git program that is gone falls back to the first found")
        UserDefaults.standard.set(fake.path, forKey: key)
        check(GitRepo.run(["x"], in: root).1 == "fake-git\n", "the git program chosen in Settings is the one that runs")
        UserDefaults.standard.removeObject(forKey: key)
        check(GitRepo.program == program, "back to automatic")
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
            let r = ToolRunner.execute("echo RFBEGIN; printf '%s\\0' " + ToolCommand.expand(template, ctx), in: scratch)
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
        check(ToolCommand.expand("echo hello world | awk '{print $2}'", ToolContext(selection: [], folder: scratch)) == "echo hello world | awk '{print $2}'"
              && awk.output.hasSuffix("world\n"), "tools: braces that are not placeholders stay as written")
        let sample = ToolContext(selection: [URL(fileURLWithPath: "/tmp/a b"), URL(fileURLWithPath: "/tmp/it's")], folder: scratch)
        check(ToolCommand.expand("cat {paths} \"{folder}\"", sample) == "cat '/tmp/a b' '/tmp/it'\\''s' \"\(scratch.path)\"", "tools: the expanded text quotes each path with single quotes")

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
        let wc = ToolRunner.execute(ToolCommand.expand("wc -c {names}", ctx), in: scratch)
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
        try? ToolRunner.terminalScript(ToolCommand.expand("wc -c {paths}", ctx) + "; false; exit 3", in: scratch).write(to: command, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let viaScript = ToolRunner.execute(ToolCommand.quote(command.path), in: root)
        check(viaScript.output.contains("8 total"), "tools: the Terminal script runs the command in the folder")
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
