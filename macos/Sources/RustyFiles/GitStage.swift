import AppKit

/// Stage, unstage and commit (ForkLift's "add, commit, push and pull"): the other half of the
/// Git bar. Pull and Push are in GitBar.swift. Nothing here discards work silently: unstaging only
/// touches the index (and asks first when the index holds the only copy of a file), a commit
/// leaves unchecked files staged, and there is no reset --hard and no checkout of files.

// MARK: - the git program

extension GitRepo {
    /// Where Xcode's or the Command Line Tools' developer directory is, if either is installed
    /// (`xcode-select -p` never asks to install anything, unlike running /usr/bin/git).
    static let developerDirectory: String? = {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        p.waitUntilExit()
        return p.terminationStatus == 0 && !text.isEmpty ? text : nil
    }()

    /// The gits this Mac has, for Settings: Apple's (only usable with developer tools: without
    /// them /usr/bin/git is a stub that offers to install them) and Homebrew's.
    static func installedPrograms() -> [(path: String, name: String)] {
        let fm = FileManager.default
        var out: [(String, String)] = []
        if developerDirectory != nil, fm.isExecutableFile(atPath: "/usr/bin/git") { out.append(("/usr/bin/git", "Apple Git")) }
        for p in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where fm.isExecutableFile(atPath: p) { out.append((p, "Homebrew Git")) }
        return out
    }

    /// The git that runs: the one chosen in Settings › Advanced › Developer tools, else the first
    /// installed one; nil when this Mac has none.
    nonisolated static var program: URL? {
        let chosen = UserDefaults.standard.string(forKey: "gitProgram") ?? ""
        if !chosen.isEmpty, FileManager.default.isExecutableFile(atPath: chosen) { return URL(fileURLWithPath: chosen) }
        return installedPrograms().first.map { URL(fileURLWithPath: $0.path) }
    }
}

/// Reads a pipe on a thread of its own, so a process that writes a lot to it never stops.
final class PipeReader: @unchecked Sendable {
    private var data = Data()
    private let group = DispatchGroup()

    init(_ handle: FileHandle) {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            data = handle.readDataToEndOfFile()
            group.leave()
        }
    }

    func finish() -> Data {
        group.wait()
        return data
    }
}

// MARK: - changes and what to do with them

/// One line of `git status`: the path (from the work tree's root) and its state in the index
/// (X) and in the work tree (Y).
struct GitChange: Sendable, Equatable {
    let path: String
    /// Where a renamed or copied file was before: git stages the removal of that path too.
    var origPath: String?
    let index: Character
    let work: Character

    /// Both sides added or deleted, or an unmerged side: git will not commit these.
    var isConflict: Bool { index == "U" || work == "U" || (index == "A" && work == "A") || (index == "D" && work == "D") }
    var isStaged: Bool { !isConflict && index != " " && index != "?" && index != "!" }

    var label: String {
        switch index {
        case "A", "C": String(localized: "Added")
        case "D": String(localized: "Deleted")
        case "R": String(localized: "Renamed")
        default: String(localized: "Modified")
        }
    }
}

extension GitRepo {
    /// The tracked files that differ from HEAD or the index; nil when git fails.
    static func changes(_ root: URL) -> [GitChange]? {
        let (st, out, _) = run(["status", "--porcelain=v1", "-z", "--untracked-files=no", "--ignore-submodules=dirty"], in: root)
        guard st == 0 else { return nil }
        var result: [GitChange] = []
        let fields = out.split(separator: "\0").map(String.init)
        var i = 0
        while i < fields.count {
            let f = fields[i]
            i += 1
            guard f.count > 3 else { continue }
            let chars = Array(f.prefix(2))
            // a rename or copy carries the old path in the next field
            var orig: String?
            if chars[0] == "R" || chars[0] == "C" || chars[1] == "R" || chars[1] == "C" {
                // a rename removes the old path too; a copy leaves it where it is
                if i < fields.count, chars[0] == "R" || chars[1] == "R" { orig = fields[i] }
                i += 1
            }
            result.append(GitChange(path: String(f.dropFirst(3)), origPath: orig, index: chars[0], work: chars[1]))
        }
        return result
    }

    /// The short hash and the whole message of the last commit; nil in a repository with none.
    static func lastCommit(_ root: URL) -> (short: String, message: String)? {
        let (st, out, _) = run(["log", "-1", "--no-show-signature", "--format=%h%x00%B"], in: root)
        guard st == 0 else { return nil }
        let parts = out.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        return (parts[0], parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `url` as git wants it: relative to the work tree's root. Both sides have their folders'
    /// links resolved (/tmp is /private/tmp), the item's own link is kept (it is what is staged).
    static func relativePath(_ url: URL, in root: URL) -> String? {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let full = (parent as NSString).appendingPathComponent(url.lastPathComponent)
        if full == base { return "." }
        guard full.hasPrefix(base + "/") else { return nil }
        return String(full.dropFirst(base.count + 1))
    }

    /// `git add`: new and changed files, and the removal of deleted ones. The paths are taken
    /// literally (a name with `*` or `[` is that name, not a pattern).
    static func stage(_ paths: [String], in root: URL) -> (Int32, String, String) {
        run(["--literal-pathspecs", "add", "--"] + paths, in: root, explicit: true)
    }

    /// Takes the paths out of the index; the files themselves are not touched. In a repository
    /// with no commit yet there is no HEAD to restore from, and the entries are dropped instead.
    static func unstage(_ paths: [String], in root: URL, env: [String: String] = [:]) -> (Int32, String, String) {
        if run(["rev-parse", "--verify", "-q", "HEAD"], in: root).0 == 0 {
            return run(["--literal-pathspecs", "restore", "--staged", "--"] + paths, in: root, env: env)
        }
        return run(["--literal-pathspecs", "rm", "--cached", "-r", "-q", "--ignore-unmatch", "--"] + paths, in: root, env: env)
    }

    /// Commits what is staged, with `message` (through standard input: no editor, no quoting).
    /// `leaveOut` are staged paths the user unchecked. They are taken out of a copy of the index
    /// that the commit is made from, so the real index is never touched: whatever happens to the
    /// commit (a hook turns it down), the unchecked files are still staged, even one staged and
    /// then deleted from disk, whose staged content is nowhere else.
    static func commit(_ root: URL, message: String, amend: Bool, leaveOut: [String]) -> (Int32, String, String) {
        var env: [String: String] = [:]
        var copy: String?
        var included: [String] = []
        defer { if let copy { try? FileManager.default.removeItem(atPath: copy) } }
        if !leaveOut.isEmpty {
            let left = Set(leaveOut)
            included = (changes(root) ?? []).filter(\.isStaged).flatMap { [$0.path] + ($0.origPath.map { [$0] } ?? []) }.filter { !left.contains($0) }
            let dir = run(["rev-parse", "--absolute-git-dir"], in: root)
            guard dir.0 == 0 else { return dir }
            // next to the real index: a split index finds its shared part by a relative name
            let gitDir = dir.1.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = gitDir + "/rf-commit-index-" + UUID().uuidString
            do { try FileManager.default.copyItem(atPath: gitDir + "/index", toPath: path) } catch { return (-1, "", error.localizedDescription) }
            copy = path
            env = ["GIT_INDEX_FILE": path]
            let r = unstage(leaveOut, in: root, env: env)
            if r.0 != 0 { return r }
        }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        let result = run(["commit", "-F", "-"] + (amend ? ["--amend"] : []), in: root, input: Data(text.utf8), env: env, explicit: true)
        // Git's own partial commit does this as well: the real index takes the committed paths from
        // the new HEAD. A hook that rewrote and re-added a file worked on the copy, and the real
        // index still holds the version from before.
        if result.0 == 0, copy != nil, !included.isEmpty {
            let sync = run(["--literal-pathspecs", "reset", "-q", "HEAD", "--"] + included, in: root)
            if sync.0 != 0 { Log.write("git reset after a partial commit: \(sync.2)") }
        }
        return result
    }
}

// MARK: - from the menus

extension FileListController {
    /// Context menu › Git, and Tools › Git: the items' changes go to / come out of the index.
    func gitStage(_ urls: [URL], in info: GitRepo.Info) {
        let paths = urls.compactMap { GitRepo.relativePath($0, in: info.root) }
        guard !paths.isEmpty else { return }
        let root = info.root
        gitJob(title: String(localized: "Stage"), in: root, card: false, failure: String(localized: "git add failed")) { GitRepo.stage(paths, in: root) }
    }

    func gitUnstage(_ urls: [URL], in info: GitRepo.Info) {
        let paths = urls.compactMap { GitRepo.relativePath($0, in: info.root) }
        guard !paths.isEmpty else { return }
        unstage(paths, title: String(localized: "Unstage"), in: info.root)
    }

    /// Unstages `paths` (relative to the root). A file staged and then deleted from disk (git
    /// status AD, MD) has its only copy in the index: that is asked about first.
    private func unstage(_ paths: [String], title: String, in root: URL) {
        Task.detached(priority: .userInitiated) {
            let lone = (GitRepo.changes(root) ?? []).filter { c in
                c.work == "D" && "AMRC".contains(c.index) && paths.contains { $0 == "." || $0 == c.path || c.path.hasPrefix($0 + "/") }
            }.map(\.path)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if !lone.isEmpty {
                    let alert = NSAlert()
                    alert.messageText = String(localized: "Unstaging would lose the only copy")
                    alert.informativeText = String(localized: "These files were staged and then deleted from disk, so the staged version exists only in Git’s index:") + "\n\n"
                        + lone.prefix(8).joined(separator: "\n") + (lone.count > 8 ? "\n…" : "")
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: String(localized: "Cancel"))
                    alert.addButton(withTitle: String(localized: "Unstage anyway"))
                    guard alert.runModal() == .alertSecondButtonReturn else { return }
                }
                self.gitJob(title: title, in: root, card: false, failure: String(localized: "git restore failed")) { GitRepo.unstage(paths, in: root) }
            }
        }
    }

    func gitStageAll(_ info: GitRepo.Info) {
        let root = info.root
        // -u: what git already tracks. New files are never swept in (.env, build output): the
        // bar and the lists do not show untracked files, so they are staged one by one
        gitJob(title: String(localized: "Stage all tracked changes"), in: root, card: false, failure: String(localized: "git add failed")) {
            GitRepo.run(["add", "-u"], in: root, explicit: true)
        }
    }

    func gitUnstageAll(_ info: GitRepo.Info) {
        unstage(["."], title: String(localized: "Unstage all"), in: info.root)
    }

    /// The Commit… sheet: the staged files with a check box each, a message, "Amend".
    /// `message` fills the box (development hook).
    func showCommitSheet(message: String = "") {
        guard let dir = url, dir.isFileURL, archive == nil, let window = card.window else { return }
        Task.detached(priority: .userInitiated) {
            guard let info = GitRepo.info(dir) else { return }
            let changes = GitRepo.changes(info.root) ?? []
            let last = GitRepo.lastCommit(info.root)
            await MainActor.run { [weak self] in
                GitCommitSheet.show(info: info, staged: changes.filter(\.isStaged), conflicts: changes.filter(\.isConflict).count, last: last, message: message, over: window) { request in
                    guard let self else { return }
                    let root = info.root
                    let title = request.amend ? String(localized: "Amend") : String(localized: "Commit")
                    self.gitJob(title: title, in: root, card: true, failure: String(localized: "git commit failed")) {
                        GitRepo.commit(root, message: request.message, amend: request.amend, leaveOut: request.leaveOut)
                    }
                }
            }
        }
    }
}

// MARK: - the Commit sheet

/// What the sheet hands back.
struct GitCommitRequest {
    let message: String
    let amend: Bool
    /// Staged paths whose box was unchecked (a renamed file brings its old path too).
    let leaveOut: [String]
}

@MainActor
final class GitCommitSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate {
    private static var open: [GitCommitSheet] = []

    static func show(
        info: GitRepo.Info, staged: [GitChange], conflicts: Int, last: (short: String, message: String)?, message: String,
        over window: NSWindow?, commit: @escaping (GitCommitRequest) -> Void
    ) {
        let s = GitCommitSheet(info: info, staged: staged, conflicts: conflicts, last: last, message: message, commit: commit)
        open.append(s)
        if let window {
            window.beginSheet(s.panel) { _ in open.removeAll { $0 === s } }
        } else {
            s.panel.center()
            s.panel.makeKeyAndOrderFront(nil)
        }
        s.panel.makeFirstResponder(s.text)
    }

    private let info: GitRepo.Info
    private let staged: [GitChange]
    private let last: (short: String, message: String)?
    private let commit: (GitCommitRequest) -> Void
    private var included: Set<Int>
    /// The message the box held before "Amend" filled in the last commit's.
    private var typedBeforeAmend: String?
    private var filledByAmend: String?

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 640), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    private let scroll = NSTextView.scrollableTextView()
    private var text: NSTextView { scroll.documentView as! NSTextView }
    private let table = NSTableView()
    private let heading = NSTextField(labelWithString: "")
    private let filesLabel = NSTextField(labelWithString: "")
    private let amend = NSButton(checkboxWithTitle: String(localized: "Amend the last commit"), target: nil, action: nil)
    private let amendNote = NSTextField(labelWithString: "")
    private let go = NSButton(title: String(localized: "Commit"), target: nil, action: nil)
    private let cancel = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)

    private init(
        info: GitRepo.Info, staged: [GitChange], conflicts: Int, last: (short: String, message: String)?, message: String,
        commit: @escaping (GitCommitRequest) -> Void
    ) {
        self.info = info
        self.staged = staged
        self.last = last
        self.commit = commit
        included = Set(staged.indices)
        super.init()
        build(conflicts: conflicts, message: message)
        refresh()
    }

    private func build(conflicts: Int, message: String) {
        panel.title = String(localized: "Commit")
        panel.minSize = NSSize(width: 480, height: 460)
        let root = NSView()
        panel.contentView = root

        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        let branch = info.branch
        heading.stringValue = String(localized: "Commit to “\(branch)”")
        let place = NSTextField(labelWithString: (info.root.path as NSString).abbreviatingWithTildeInPath)
        place.font = .systemFont(ofSize: 11)
        place.textColor = .secondaryLabelColor
        place.lineBreakMode = .byTruncatingMiddle

        let messageLabel = NSTextField(labelWithString: String(localized: "Message"))
        messageLabel.font = .systemFont(ofSize: 12, weight: .medium)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.isRichText = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.string = message
        text.delegate = self
        let hint = NSTextField(wrappingLabelWithString: String(localized: "The first line is the summary; leave a blank line before the details. Return starts a new line, ⌘Return commits."))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        filesLabel.font = .systemFont(ofSize: 12, weight: .medium)
        for (id, title, width) in [("on", "", 26.0), ("state", String(localized: "State"), 120.0), ("path", String(localized: "File"), 380.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            if id != "path" { c.minWidth = width; c.maxWidth = width } else { c.resizingMask = .autoresizingMask }
            table.addTableColumn(c)
        }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 22
        let tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.borderType = .bezelBorder

        let leaveNote = NSTextField(wrappingLabelWithString: String(localized: "A file left unchecked stays out of this commit and stays staged for the next one."))
        leaveNote.font = .systemFont(ofSize: 11)
        leaveNote.textColor = .secondaryLabelColor
        // browsing never runs this repository's own programs (GitSafety.swift), but a commit you ask for does
        let hooksNote = NSTextField(wrappingLabelWithString: String(localized: "Committing runs this repository’s own git hooks (pre-commit, commit-msg…) and filters, as git does in Terminal. Browsing never does."))
        hooksNote.font = .systemFont(ofSize: 11)
        hooksNote.textColor = .secondaryLabelColor
        let warning = NSTextField(wrappingLabelWithString: conflicts > 0 ? String(localized: "Files with unresolved conflicts are not listed; git will not commit until they are resolved.") : "")
        warning.font = .systemFont(ofSize: 11)
        warning.textColor = .systemOrange
        warning.isHidden = conflicts == 0

        amend.target = self
        amend.action = #selector(amendChanged)
        amend.state = .off
        if let last {
            amendNote.stringValue = "\(last.short) · " + (last.message.split(separator: "\n").first.map(String.init) ?? "")
        } else {
            amend.isEnabled = false
            amendNote.stringValue = String(localized: "There is no commit yet.")
        }
        amendNote.font = .systemFont(ofSize: 11)
        amendNote.textColor = .secondaryLabelColor
        amendNote.lineBreakMode = .byTruncatingTail

        go.target = self
        go.action = #selector(commitClicked)
        go.bezelStyle = .push
        go.keyEquivalent = "\r"
        go.keyEquivalentModifierMask = .command
        cancel.target = self
        cancel.action = #selector(cancelClicked)
        cancel.bezelStyle = .push
        cancel.keyEquivalent = "\u{1b}"
        let spacer = NSView()
        let buttons = NSStackView(views: [spacer, cancel, go])
        buttons.orientation = .horizontal
        buttons.spacing = 10

        let stack = NSStackView(views: [heading, place, messageLabel, scroll, hint, filesLabel, tableScroll, leaveNote, hooksNote, warning, amend, amendNote, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(2, after: heading)
        stack.setCustomSpacing(14, after: place)
        stack.setCustomSpacing(14, after: hint)
        stack.setCustomSpacing(4, after: leaveNote)
        stack.setCustomSpacing(14, after: hooksNote)
        stack.setCustomSpacing(12, after: warning)
        stack.setCustomSpacing(2, after: amend)
        stack.setCustomSpacing(16, after: amendNote)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        for v in [scroll, tableScroll, buttons, hint, leaveNote, hooksNote, warning, place, amendNote] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        tableScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    // MARK: state

    private func refresh() {
        let count = staged.count, n = included.count
        filesLabel.stringValue = count == 0 ? String(localized: "Nothing is staged") : String(localized: "Staged files: \(n) of \(count) in this commit")
        let message = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let amending = amend.state == .on
        go.title = amending ? String(localized: "Amend commit") : String(localized: "Commit")
        go.isEnabled = !message.isEmpty && (n > 0 || amending)
    }

    func textDidChange(_ notification: Notification) { refresh() }

    @objc private func amendChanged() {
        guard let last else { return }
        if amend.state == .on {
            // the last message is the starting point, unless something was typed already
            if text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                typedBeforeAmend = text.string
                filledByAmend = last.message
                text.string = last.message
            }
        } else if let filled = filledByAmend, text.string == filled {
            text.string = typedBeforeAmend ?? ""
            filledByAmend = nil
        }
        refresh()
    }

    @objc private func toggled(_ sender: NSButton) {
        if sender.state == .on { included.insert(sender.tag) } else { included.remove(sender.tag) }
        refresh()
    }

    @objc private func cancelClicked() { close() }

    @objc private func commitClicked() {
        guard go.isEnabled else { return }
        let left = staged.indices.filter { !included.contains($0) }.flatMap { [staged[$0].path] + (staged[$0].origPath.map { [$0] } ?? []) }
        let request = GitCommitRequest(message: text.string, amend: amend.state == .on, leaveOut: left)
        close()
        commit(request)
    }

    private func close() {
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
        Self.open.removeAll { $0 === self }
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { staged.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let change = staged[row]
        switch tableColumn?.identifier.rawValue {
        case "on":
            let b = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggled(_:)))
            b.tag = row
            b.state = included.contains(row) ? .on : .off
            return b
        case "state":
            let t = NSTextField(labelWithString: change.label)
            t.textColor = switch change.index {
            case "A", "C": .systemGreen
            case "D": .systemRed
            default: .secondaryLabelColor
            }
            return t
        default:
            let shown = change.origPath.map { "\($0) → \(change.path)" } ?? change.path
            let t = NSTextField(labelWithString: shown)
            t.lineBreakMode = .byTruncatingMiddle
            t.toolTip = shown
            return t
        }
    }
}
