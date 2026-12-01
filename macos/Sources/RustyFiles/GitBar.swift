import AppKit

/// Built-in Git (git_ui.rs, like Files): in a Git work tree the status bar shows the branch and
/// how far it is ahead of / behind its upstream; a click offers Fetch, Pull, Push and Sync and
/// the branches to switch to, or a new one. Everything runs the git program (Settings › Advanced › Developer tools) off the main thread;
/// network operations show in the Status Center. Staging and committing are in GitStage.swift.
enum GitRepo {
    struct Info: Sendable, Equatable {
        let root: URL
        let branch: String
        let ahead: Int
        let behind: Int
        let hasUpstream: Bool
        /// Files with changes staged for the next commit.
        var staged = 0
    }

    /// Runs git in `dir`; (exit status, output, error output). `input` goes to its standard
    /// input (a commit message), else it reads nothing.
    ///
    /// A folder you only look at may hold a repository that came from somewhere else, and its
    /// `.git/config` can name programs that git runs during plain reads (see GitSafety.swift). So
    /// every call is hardened, unless `explicit` says the user asked for this very change
    /// (stage, commit, fetch, pull, push, switch): then git works as it does in a terminal, the
    /// repository's own hooks and filters included.
    static func run(_ args: [String], in dir: URL, input: Data? = nil, env: [String: String] = [:], explicit: Bool = false) -> (Int32, String, String) {
        guard let git = program else { return (-1, "", "git could not be started") }
        var extra: [String] = []
        if !explicit {
            // Fail closed: when the filter and diff drivers can't be listed, git does not run in that folder at all.
            guard let overrides = GitSafety.driverOverrides(in: dir, git: git) else {
                return (-1, "", "the repository’s git configuration could not be read safely")
            }
            extra = GitSafety.readArguments + overrides
        } else {
            extra = GitSafety.explicitArguments
        }
        let environment = GitSafety.environment(ProcessInfo.processInfo.environment, explicit: explicit).merging(env) { $1 }
        let r = execute((explicit ? [] : ["--no-optional-locks"]) + extra + args, program: git, in: dir, input: input, environment: environment)
        return (r.status, String(decoding: r.output, as: UTF8.self), String(decoding: r.error, as: UTF8.self))
    }

    /// Starts the git program and collects what it says; `arguments` and `environment` are final.
    static func execute(_ arguments: [String], program git: URL, in dir: URL, input: Data? = nil, environment: [String: String])
        -> (status: Int32, output: Data, error: Data) {
        let p = Process()
        p.executableURL = git
        p.arguments = arguments
        p.currentDirectoryURL = dir
        p.environment = environment
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = input == nil ? FileHandle.nullDevice : inp
        guard (try? p.run()) != nil else { return (-1, Data(), Data("git could not be started".utf8)) }
        // the output is read while the input is written: a full pipe either way would stop both
        let errBox = PipeReader(err.fileHandleForReading)
        if let input {
            inp.fileHandleForWriting.write(input)
            try? inp.fileHandleForWriting.close()
        }
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = errBox.finish()
        p.waitUntilExit()
        return (p.terminationStatus, o, e)
    }

    /// The repository `dir` is in, or nil.
    /// The folder holding the .git that `dir` is in, if any. By path, from the standardized
    /// folder up to "/" and never more than 128 steps: a URL above the root can come back as
    /// "/.." and then "/../..", and the walk went on for ever, a longer URL each time (issue
    /// 429: tens of GB while "/" was shown).
    nonisolated static func repoRoot(_ dir: URL) -> URL? {
        var path = dir.standardizedFileURL.path
        for _ in 0..<128 {
            if FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".git")) {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            let up = (path as NSString).deletingLastPathComponent
            if up.isEmpty || up == path || path == "/" { return nil }
            path = up
        }
        return nil
    }

    static func info(_ dir: URL) -> Info? {
        guard dir.isFileURL, program != nil else { return nil }
        // a quick look for a .git above, so folders outside any repository cost nothing
        guard let d = repoRoot(dir) else { return nil }
        let (st, out, _) = run(["status", "--porcelain=v2", "--branch", "--untracked-files=no", "--ignore-submodules=dirty"], in: dir)
        guard st == 0 else { return nil }
        var branch = "", ahead = 0, behind = 0, upstream = false, staged = 0
        for line in out.split(separator: "\n") {
            // "1 XY …" an ordinary change, "2 XY …" a rename: X is the index's side
            if line.hasPrefix("1 ") || line.hasPrefix("2 ") {
                let xy = line.dropFirst(2).prefix(2)
                if let x = xy.first, x != "." { staged += 1 }
            }
            if line.hasPrefix("# branch.head ") { branch = String(line.dropFirst("# branch.head ".count)) }
            if line.hasPrefix("# branch.upstream ") { upstream = true }
            if line.hasPrefix("# branch.ab ") {
                for part in line.dropFirst("# branch.ab ".count).split(separator: " ") {
                    if part.hasPrefix("+") { ahead = Int(part.dropFirst()) ?? 0 }
                    if part.hasPrefix("-") { behind = Int(part.dropFirst()) ?? 0 }
                }
            }
        }
        if branch == "(detached)" { branch = String(localized: "detached") }
        return Info(root: d, branch: branch, ahead: ahead, behind: behind, hasUpstream: upstream, staged: staged)
    }

    static func branches(_ root: URL) -> [String] {
        let (st, out, _) = run(["for-each-ref", "--format=%(refname:short)", "refs/heads"], in: root)
        return st == 0 ? out.split(separator: "\n").map(String.init) : []
    }
}

extension FileListController {
    /// The branch strip's menu (git_ui.rs): sync, then the branches.
    func gitMenu(_ info: GitRepo.Info) -> NSMenu {
        let b = MenuBuilder()
        let root = info.root
        b.add(String(localized: "Fetch"), "refresh-cw") { [weak self] in self?.git(["fetch", "--prune"], title: String(localized: "Fetch"), in: root, network: true) }
        b.add(String(localized: "Pull"), "arrow-down-to-line", enabled: info.hasUpstream) { [weak self] in self?.git(["pull", "--ff-only"], title: String(localized: "Pull"), in: root, network: true) }
        b.add(String(localized: "Push"), "arrow-up-from-line") { [weak self] in
            self?.git(info.hasUpstream ? ["push"] : ["push", "-u", "origin", info.branch], title: String(localized: "Push"), in: root, network: true)
        }
        b.add(String(localized: "Sync"), "refresh-ccw", enabled: info.hasUpstream) { [weak self] in
            self?.git(["pull", "--ff-only"], title: String(localized: "Sync"), in: root, network: true) {
                self?.git(["push"], title: String(localized: "Sync"), in: root, network: true)
            }
        }
        b.separator()
        let n = info.staged
        b.add(String(localized: "Stage all tracked changes"), "plus") { [weak self] in self?.gitStageAll(info) }
        b.add(String(localized: "Unstage all"), "minus", enabled: n > 0) { [weak self] in self?.gitUnstageAll(info) }
        b.add(n > 0 ? String(localized: "Commit… (\(n) staged)") : String(localized: "Commit…"), "git-commit-horizontal") { [weak self] in
            self?.showCommitSheet()
        }
        b.separator()
        b.sub(String(localized: "Switch branch"), "git-branch") { m in
            for name in GitRepo.branches(root) {
                m.add(name, checked: name == info.branch) { [weak self] in
                    guard name != info.branch else { return }
                    self?.git(["switch", name], title: String(localized: "Switch branch"), in: root, network: false)
                }
            }
        }
        b.add(String(localized: "New branch…"), "git-branch-plus") { [weak self] in
            let alert = NSAlert()
            alert.messageText = String(localized: "New branch")
            alert.informativeText = String(localized: "It starts from “\(info.branch)” and becomes the current one.")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            alert.accessoryView = field
            alert.addButton(withTitle: String(localized: "Create"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let n = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty else { return }
            self?.git(["switch", "-c", n], title: String(localized: "New branch"), in: root, network: false)
        }
        return b.done()
    }

    /// Runs one git command; a network one shows in the Status Center. Then the list and the
    /// strip are read again.
    /// Reads the branch strip again for the folder shown (off the main thread).
    func refreshGit() {
        guard let dir = url, dir.isFileURL, archive == nil else {
            status.git = nil
            return
        }
        Task.detached(priority: .utility) {
            let info = GitRepo.info(dir)
            await MainActor.run { [weak self] in
                guard let self, self.url == dir else { return }
                self.status.git = info
            }
        }
    }

    func git(_ args: [String], title: String, in root: URL, network: Bool, then: (() -> Void)? = nil) {
        gitJob(title: title, in: root, card: network, failure: String(localized: "git \(args.first ?? "") failed"), then: then) { GitRepo.run(args, in: root, explicit: true) }
    }

    /// The same for work of several git calls (staging, a commit): `work` runs off the main
    /// thread; a card in the Status Center when `card`; a failure is shown as an alert.
    func gitJob(title: String, in root: URL, card: Bool, failure: String, then: (() -> Void)? = nil, work: @escaping @Sendable () -> (Int32, String, String)) {
        let job = card ? StatusCenter.shared.add(title: "Git: \(title) · \(root.lastPathComponent)", folder: nil, cancel: nil) : nil
        Task.detached(priority: .userInitiated) {
            let (st, out, err) = work()
            await MainActor.run { [weak self] in
                let text = (err.isEmpty ? out : err).trimmingCharacters(in: .whitespacesAndNewlines)
                if let job { st == 0 ? job.succeed() : job.fail(text) }
                if st != 0 {
                    self?.onError?(text.isEmpty ? failure : text)
                } else {
                    then?()
                }
                self?.onRefresh?()
                self?.refreshGit()
            }
        }
    }
}
