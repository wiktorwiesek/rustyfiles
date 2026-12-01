import AppKit

/// Command-line tools (ForkLift's "invoking command line tools and apply them by using
/// shortcuts"): commands the user writes once, with placeholders for what is selected, and runs
/// from the Tools menu, the context menu, the command palette or a shortcut of their own.

// MARK: - the tools

struct CommandTool: Codable, Equatable, Identifiable, Sendable {
    enum Output: String, Codable, Sendable { case card, terminal }

    var id = UUID().uuidString
    var name: String
    var command: String
    var output: Output = .card
    var shortcut: Shortcuts.Combo?
}

@MainActor
enum ToolStore {
    private static let key = "commandTools"

    /// Menu items made for tools carry this tag, so Settings › Keyboard shortcuts (which names
    /// commands by their action) leaves them to the Command-line tools page.
    static let menuTag = 7311

    static var tools: [CommandTool] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([CommandTool].self, from: data)) ?? []
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: key) }
            // the Tools menu lists them, with their shortcuts
            NSApp.mainMenu = MainMenu.make()
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": key])
        }
    }

    static func tool(_ id: String?) -> CommandTool? { tools.first { $0.id == id } }

    static func update(_ tool: CommandTool) {
        var all = tools
        if let i = all.firstIndex(where: { $0.id == tool.id }) { all[i] = tool } else { all.append(tool) }
        tools = all
    }
}

// MARK: - placeholders

/// What a tool is run on.
struct ToolContext {
    var selection: [URL]
    var folder: URL
    /// The folder in the other pane of a dual pane.
    var other: URL?
}

/// A command line ready to run: the text for the shell, and the values it refers to.
struct PreparedTool {
    var script: String
    /// The selected items' paths: the shell's positional arguments (`"$@"`, `"$1"`).
    var arguments: [String]
    var environment: [String: String]
}

/// Turns a tool's command line into a script and the values it uses. The values are never
/// pasted into the script: `{path}` becomes `"${1}"`, `{paths}` becomes `"$@"` and so on, and
/// the shell is handed the paths as arguments and the folders as variables. Whatever a name
/// holds (spaces, quotes, `$(…)`, backticks, line breaks) is data the shell expands and never
/// reads as commands, wherever the placeholder sits: in the user's own quotes, in `$(…)`,
/// in a here-document.
enum ToolCommand {
    static let selectionNames: Set<String> = ["paths", "path", "names", "name"]
    static let names = ["paths", "path", "names", "name", "folder", "other"]

    /// POSIX single quotes: nothing inside is special but the quote itself. Used where text has
    /// to be written into a script file (the Terminal route), never for the command line.
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func placeholder(_ c: [Character], at i: Int) -> (name: String, end: Int)? {
        guard c[i] == "{" else { return nil }
        var j = i + 1
        while j < c.count, j - i <= 7, c[j] != "}" { j += 1 }
        guard j < c.count, c[j] == "}" else { return nil }
        let name = String(c[(i + 1)..<j])
        return names.contains(name) ? (name, j + 1) : nil
    }

    /// The shell's reference to a placeholder's value. `inQuotes`: the user's own double quotes
    /// are already round it, so it carries none. (zsh: `${@:t}` is each argument's last component.)
    private static func reference(_ name: String, inQuotes: Bool) -> String {
        let body: String
        switch name {
        case "paths": body = "$@"
        case "path": body = "${1}"
        case "names": body = "${@:t}"
        case "name": body = "${1:t}"
        case "folder": body = "${RF_FOLDER}"
        default: body = "${RF_OTHER}"
        }
        return inQuotes ? body : "\"" + body + "\""
    }

    /// Replaces each known placeholder with its reference; `used` is told which ones. Text that
    /// is not a known placeholder (`{print $1}` in awk) stays as written, and a placeholder with
    /// its braces escaped (`\{path\}`) is left as that text. The quotes the user wrote are
    /// followed so that a placeholder inside them still comes out as one word; where this
    /// misreads a tangle of nested quotes, the reference is still a variable, never the value.
    static func rewrite(_ template: String, used: (String) -> Void = { _ in }) -> String {
        enum Quoting { case none, single, double }
        var quoting = Quoting.none
        var out = ""
        let c = Array(template)
        var i = 0
        while i < c.count {
            let ch = c[i]
            switch quoting {
            case .none:
                if ch == "\\", i + 1 < c.count {
                    out.append(ch)
                    out.append(c[i + 1])
                    i += 2
                    continue
                }
                if ch == "'" {
                    quoting = .single
                } else if ch == "\"" {
                    quoting = .double
                } else if let p = placeholder(c, at: i) {
                    used(p.name)
                    out += reference(p.name, inQuotes: false)
                    i = p.end
                    continue
                }
            case .single:
                if ch == "'" {
                    quoting = .none
                } else if let p = placeholder(c, at: i) {
                    // out of the quotes, the reference, back in
                    used(p.name)
                    out += "'" + reference(p.name, inQuotes: false) + "'"
                    i = p.end
                    continue
                }
            case .double:
                if ch == "\\", i + 1 < c.count {
                    out.append(ch)
                    out.append(c[i + 1])
                    i += 2
                    continue
                }
                if ch == "\"" {
                    quoting = .none
                } else if let p = placeholder(c, at: i) {
                    used(p.name)
                    out += reference(p.name, inQuotes: true)
                    i = p.end
                    continue
                }
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    static func prepare(_ template: String, _ ctx: ToolContext) -> PreparedTool {
        var env = ["RF_FOLDER": ctx.folder.path]
        if let other = ctx.other { env["RF_OTHER"] = other.path }
        return PreparedTool(script: rewrite(template), arguments: ctx.selection.map(\.path), environment: env)
    }

    /// The placeholders a command line uses.
    static func used(_ template: String) -> Set<String> {
        var found = Set<String>()
        _ = rewrite(template) { found.insert($0) }
        return found
    }
}

extension CommandTool {
    /// Whether the tool can run on `ctx`: what it names is there (a selection for {paths}, a
    /// second pane for {other}).
    func runnable(in ctx: ToolContext?) -> Bool {
        guard let ctx else { return false }
        let used = ToolCommand.used(command)
        if !used.isDisjoint(with: ToolCommand.selectionNames), ctx.selection.isEmpty { return false }
        if used.contains("other"), ctx.other == nil { return false }
        return true
    }
}

// MARK: - running

/// Collects a process's output: the first part of it, up to a limit.
private final class OutputSink: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var cut = false
    private let limit = 1_000_000

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        if data.count < limit {
            data.append(chunk.prefix(limit - data.count))
            if data.count >= limit { cut = true }
        } else {
            cut = true
        }
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self) + (cut ? "\n…" : "")
    }
}

/// A running tool, so that the card's Stop can end all of it. The shell runs as the leader of a
/// process group of its own; Stop signals the group (a pipeline, a subshell, whatever it started),
/// first politely, then for good after a grace period. A Stop before the launch is remembered.
final class ToolHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var pgid: pid_t = 0
    private(set) var stopped = false
    /// Seconds between SIGTERM and SIGKILL.
    var grace: Double = 3

    /// The shell has started as group leader `pid`. A Stop that came first ends it at once.
    func started(_ pid: pid_t) {
        lock.lock()
        pgid = pid
        let already = stopped
        lock.unlock()
        if already { kill(-pid, SIGKILL) }
    }

    func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        let group = pgid
        lock.unlock()
        guard first, group > 0 else { return }
        kill(-group, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            // whatever is left of the group (an unreaped group keeps its id, so this is the same group)
            if kill(-group, 0) == 0 { kill(-group, SIGKILL) }
        }
    }
}

@MainActor
enum ToolRunner {
    /// The shell that reads the command line. A login shell, so that Homebrew's and the user's
    /// own PATH are there although the app was started from the Dock.
    nonisolated private static let shell = "/bin/zsh"

    nonisolated private static func environment(_ extra: [String: String]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["TERM"] = "dumb"
        return env.merging(extra) { $1 }
    }

    /// Runs a prepared tool in `cwd` and waits; (exit status, what it printed, both streams in
    /// order). `progress` gets the output so far while it runs, at most five times a second.
    nonisolated static func execute(_ tool: PreparedTool, in cwd: URL, progress: (@Sendable (String) -> Void)? = nil) -> (status: Int32, output: String) {
        execute(tool, in: cwd, handle: ToolHandle(), progress: progress)
    }

    /// The same for a bare script: no arguments, no variables.
    nonisolated static func execute(_ script: String, in cwd: URL) -> (status: Int32, output: String) {
        execute(PreparedTool(script: script, arguments: [], environment: [:]), in: cwd)
    }

    /// posix_spawn rather than Process: it can make the shell a group leader (POSIX_SPAWN_SETPGROUP),
    /// which Process cannot. The tool's standard output and error are one pipe, its input is
    /// /dev/null. Reading ends when the shell has ended and the pipe is empty, so a command left
    /// running in the background (`… &`) does not hold the card open.
    nonisolated static func execute(_ tool: PreparedTool, in cwd: URL, handle: ToolHandle, progress: (@Sendable (String) -> Void)? = nil) -> (status: Int32, output: String) {
        if handle.stopped { return (-1, "") }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return (-1, "pipe failed") }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        posix_spawn_file_actions_addclose(&actions, readEnd)
        posix_spawn_file_actions_addclose(&actions, writeEnd)
        posix_spawn_file_actions_addchdir_np(&actions, cwd.path)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var defaults = sigset_t(), mask = sigset_t()
        sigfillset(&defaults)
        sigemptyset(&mask)
        posix_spawnattr_setsigdefault(&attr, &defaults)
        posix_spawnattr_setsigmask(&attr, &mask)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attr)
        }

        // argv: zsh -l -c <script> zsh <paths…>  ($0 is "zsh", the paths are $1…)
        let argv: [UnsafeMutablePointer<CChar>?] = (["zsh", "-l", "-c", tool.script, "zsh"] + tool.arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment(tool.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, shell, &actions, &attr, argv, envp)
        close(writeEnd)
        guard rc == 0 else {
            close(readEnd)
            return (-1, String(cString: strerror(rc)))
        }
        handle.started(pid)

        let sink = OutputSink()
        var last = Date.distantPast
        var status: Int32 = 0
        var ended = false
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        enum Read { case data, nothing, eof }
        func drain(wait: Int32) -> Read {
            var p = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, wait) > 0, p.revents & Int16(POLLIN | POLLHUP) != 0 else { return .nothing }
            let n = read(readEnd, &buffer, buffer.count)
            guard n > 0 else { return .eof }
            sink.append(Data(buffer[0..<n]))
            if let progress, Date().timeIntervalSince(last) > 0.2 {
                last = Date()
                progress(sink.text)
            }
            return .data
        }
        while !ended {
            // at the end of the output (the tool sent its own output elsewhere: `exec >log 2>&1`)
            // the pipe reports "hung up" at once, for ever: no more polling, wait for the shell
            if drain(wait: 100) == .eof {
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                ended = true
            } else if waitpid(pid, &status, WNOHANG) == pid {
                ended = true
            }
        }
        // what the shell wrote last
        while drain(wait: 0) == .data {}
        close(readEnd)
        // a stopped tool leaves nothing of its group behind
        if handle.stopped { kill(-pid, SIGKILL) }
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return (code, sink.text)
    }

    /// Runs the tool on what is selected, as the tool says: a card in the Status Center with
    /// the output and the exit code, or the command in the terminal chosen in Settings.
    static func run(_ tool: CommandTool, _ ctx: ToolContext, onError: @escaping (String) -> Void) {
        guard tool.runnable(in: ctx) else { return }
        let prepared = ToolCommand.prepare(tool.command, ctx)
        let cwd = ctx.folder
        switch tool.output {
        case .terminal:
            do { try openInTerminal(prepared, in: cwd) } catch { onError(error.localizedDescription) }
        case .card:
            let handle = ToolHandle()
            let name = tool.name
            let card = StatusCenter.shared.add(title: String(localized: "Tool: \(name)"), folder: cwd, cancel: { handle.stop() })
            card.note = String(localized: "Running…")
            Task.detached(priority: .userInitiated) {
                let result = execute(prepared, in: cwd, handle: handle) { text in
                    DispatchQueue.main.async { MainActor.assumeIsolated { card.setOutput(text) } }
                }
                await MainActor.run {
                    card.setOutput(result.output)
                    card.exitCode = result.status
                    if handle.stopped {
                        card.cancelled()
                    } else if result.status == 0 {
                        card.succeed()
                    } else {
                        let n = Int(result.status)
                        card.fail(String(localized: "Exit code \(n)"))
                    }
                    Log.write("tool “\(name)” ended with \(result.status)")
                }
            }
        }
    }

    /// The file's text: the values as the shell's own arguments and variables (written with
    /// single quotes, here the only place a value is written into text), go to the folder, run
    /// the command in a subshell (so an `exit` in it still lets the script say how it ended),
    /// say how it ended.
    nonisolated static func terminalScript(_ tool: PreparedTool, in cwd: URL) -> String {
        let ended = String(localized: "exit code")
        let exports = tool.environment.sorted { $0.key < $1.key }.map { "export \($0.key)=\(ToolCommand.quote($0.value))" }.joined(separator: "\n")
        let arguments = (["set", "--"] + tool.arguments.map(ToolCommand.quote)).joined(separator: " ")
        return """
            #!/bin/zsh -l
            cd \(ToolCommand.quote(cwd.path)) || exit 1
            \(exports)
            \(arguments)
            (
            \(tool.script)
            )
            rf_status=$?
            printf '\\n[%s %d]\\n' \(ToolCommand.quote(ended)) "$rf_status"
            exit "$rf_status"

            """
    }

    /// A script file the terminal runs. (Terminal and iTerm2 run a .command file as it opens.)
    static func openInTerminal(_ tool: PreparedTool, in cwd: URL) throws {
        guard let terminal = Terminals.app() else { throw FileOps.Failure(message: String(localized: "No terminal was found.")) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rustyfiles-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // earlier scripts are not needed any more
        for old in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date.timeIntervalSinceNow < -86_400 { try? FileManager.default.removeItem(at: old) }
        }
        let file = dir.appendingPathComponent(UUID().uuidString + ".command")
        try terminalScript(tool, in: cwd).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - the output window

/// A card's whole output in a window of its own; it follows the card while the tool runs.
@MainActor
final class ToolOutputWindow: NSObject, NSWindowDelegate {
    private static var open: [ToolOutputWindow] = []

    static func show(_ card: StatusCenter.Card) {
        if let w = open.first(where: { $0.card === card }) {
            w.window.makeKeyAndOrderFront(nil)
            return
        }
        let w = ToolOutputWindow(card)
        open.append(w)
        w.window.makeKeyAndOrderFront(nil)
    }

    private let card: StatusCenter.Card
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 440), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let scroll = NSTextView.scrollableTextView()
    private var text: NSTextView { scroll.documentView as! NSTextView }

    private init(_ card: StatusCenter.Card) {
        self.card = card
        super.init()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 360, height: 200)
        window.contentView = scroll
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 8, height: 8)
        scroll.hasVerticalScroller = true
        window.center()
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: .rfStatusCenterChanged, object: nil)
    }

    @objc private func refresh() {
        var title = card.title
        if let code = card.exitCode {
            let n = Int(code)
            title += " · " + String(localized: "exit code \(n)")
        }
        window.title = title
        let output = card.output ?? ""
        guard text.string != output else { return }
        let atEnd = scroll.verticalScroller.map { $0.doubleValue > 0.98 || $0.knobProportion >= 1 } ?? true
        text.string = output.isEmpty ? String(localized: "(no output)") : output
        if atEnd { text.scrollToEndOfDocument(nil) }
    }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        Self.open.removeAll { $0 === self }
    }
}

// MARK: - Settings › Command-line tools

@MainActor
enum ToolEditor {
    /// The sheet for a new tool (`tool` nil) or an existing one; nil when cancelled.
    static func edit(_ tool: CommandTool?) -> CommandTool? {
        let alert = NSAlert()
        alert.messageText = tool == nil ? String(localized: "New tool") : String(localized: "Edit tool")
        alert.informativeText = String(localized: "The selected items’ paths go where the placeholders are, already quoted: {paths} {path} {names} {name} {folder} {other}.")
        let name = NSTextField(string: tool?.name ?? "")
        name.placeholderString = String(localized: "Name in the menu")
        let command = NSTextField(string: tool?.command ?? "")
        command.placeholderString = "wc -c {paths}"
        command.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        let output = NSPopUpButton()
        output.addItems(withTitles: [String(localized: "In a Status Center card"), String(localized: "In Terminal")])
        output.selectItem(at: tool?.output == .terminal ? 1 : 0)

        func label(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.alignment = .right
            return l
        }
        let grid = NSGridView(views: [
            [label(String(localized: "Name")), name],
            [label(String(localized: "Command")), command],
            [label(String(localized: "Show the output")), output],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = 380
        grid.frame = NSRect(x: 0, y: 0, width: 500, height: 92)
        alert.accessoryView = grid
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = name
        while alert.runModal() == .alertFirstButtonReturn {
            let n = name.stringValue.trimmingCharacters(in: .whitespaces)
            let c = command.stringValue.trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty, !c.isEmpty else {
                alert.informativeText = String(localized: "A tool needs a name and a command.")
                continue
            }
            var t = tool ?? CommandTool(name: n, command: c)
            t.name = n
            t.command = c
            t.output = output.indexOfSelectedItem == 1 ? .terminal : .card
            return t
        }
        return nil
    }

    /// Records a shortcut for `tool`. The keys may belong to a menu command or
    /// another tool already: say so, and take them over if wanted.
    static func recordShortcut(_ tool: CommandTool) {
        guard let combo = ShortcutRecorder.record(tool.name) else { return }
        let other = ToolStore.tools.first { $0.id != tool.id && $0.shortcut == combo }
        let command = Shortcuts.commands().first { $0.combo == combo }
        if command != nil || other != nil {
            let who = command?.title ?? other?.name ?? ""
            let a = NSAlert()
            a.messageText = String(localized: "Same shortcut: \(who)")
            a.informativeText = String(localized: "\(combo.label) is already “\(who)”. Use it here and take it from there?")
            a.addButton(withTitle: String(localized: "Use it here"))
            a.addButton(withTitle: String(localized: "Cancel"))
            guard a.runModal() == .alertFirstButtonReturn else { return }
            if let command { Shortcuts.clear(command.selector) }
            var all = ToolStore.tools
            for i in all.indices where all[i].shortcut == combo { all[i].shortcut = nil }
            if let i = all.firstIndex(where: { $0.id == tool.id }) { all[i].shortcut = combo }
            ToolStore.tools = all
            return
        }
        var t = tool
        t.shortcut = combo
        ToolStore.update(t)
    }

    /// Three tools that show what the placeholders do.
    static var examples: [CommandTool] {
        [
            CommandTool(name: String(localized: "Count bytes"), command: "wc -c {paths}"),
            CommandTool(name: String(localized: "SHA-256 checksums"), command: "shasum -a 256 {paths}"),
            CommandTool(name: String(localized: "List the folder"), command: "ls -la {folder}", output: .terminal),
        ]
    }
}

extension SettingsContent {
    static func toolRows() -> [SettingsRow] {
        let tools = ToolStore.tools
        return [
            .card(
                title: String(localized: "Command-line tools"),
                detail: String(localized: "Your own commands for the selected items. A tool shows in the Tools menu, in the right-click menu and in the command palette (⌘K), and can have a shortcut."),
                icon: "square-terminal", control: .none),
            .card(
                title: String(localized: "Placeholders"),
                detail: String(localized: "{paths} the selected items’ full paths · {path} the first one · {names} their names · {name} the first name · {folder} the open folder, where the command runs · {other} the folder in the other pane. Each is quoted for you, so don’t add quotes of your own."),
                icon: "code", control: .none),
            .table(
                title: String(localized: "Your tools"), detail: nil, icon: "wrench",
                entries: tools.map { t in
                    var detail = t.command + "  ·  " + (t.output == .terminal ? String(localized: "Terminal") : String(localized: "Status Center"))
                    if let s = t.shortcut, !s.key.isEmpty { detail += "  ·  " + s.label }
                    return (t.name, detail, nil)
                },
                empty: String(localized: "No tools yet"),
                rowActions: [
                    (String(localized: "Edit…"), { i in
                        let all = ToolStore.tools
                        guard all.indices.contains(i), let t = ToolEditor.edit(all[i]) else { return }
                        ToolStore.update(t)
                    }),
                    (String(localized: "Shortcut…"), { i in
                        let all = ToolStore.tools
                        if all.indices.contains(i) { ToolEditor.recordShortcut(all[i]) }
                    }),
                    (String(localized: "No shortcut"), { i in
                        var all = ToolStore.tools
                        guard all.indices.contains(i) else { return }
                        all[i].shortcut = nil
                        ToolStore.tools = all
                    }),
                    (String(localized: "Delete"), { i in
                        var all = ToolStore.tools
                        guard all.indices.contains(i) else { return }
                        all.remove(at: i)
                        ToolStore.tools = all
                    }),
                ],
                buttons: [
                    (String(localized: "New tool…"), { if let t = ToolEditor.edit(nil) { ToolStore.update(t) } }),
                    (String(localized: "Add examples"), { ToolStore.tools += ToolEditor.examples }),
                ]),
            .card(
                title: String(localized: "Terminal"),
                detail: String(localized: "A tool set to show its output in Terminal opens the terminal chosen in Advanced › Developer tools."),
                icon: "square-terminal", control: .none),
        ]
    }
}
