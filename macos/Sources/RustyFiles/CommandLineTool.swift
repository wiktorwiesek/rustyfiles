import AppKit
import Foundation

/// The `rustyfiles` command: a small shell script that opens a folder in the running app (`rustyfiles .`,
/// `rustyfiles ~/Downloads`) or starts a search (`rustyfiles -s "invoice" [folder]`). It goes to
/// ~/.local/bin (no password) or /usr/local/bin (which may ask for one), is installed and removed from
/// Settings › Advanced › Developer tools, and talks to the app through `open`: folders as files, a search as a
/// `rustyfiles://search?…` link that the app handles (AppDelegate). The script is plain text, so the
/// user can read what runs; it carries a marker line, and only a file with it is ever replaced or removed.
enum CommandLineTool {
    static let name = "rustyfiles"
    static let marker = "# rustyfiles command-line launcher"

    enum Place: String, CaseIterable {
        /// ~/.local/bin: needs no password.
        case home
        /// /usr/local/bin: on every shell's PATH, but may be read-only for the user.
        case system

        var title: String {
            switch self {
            case .home: "~/.local/bin"
            case .system: "/usr/local/bin"
            }
        }
    }

    /// The folder for a place. `RF_CLI_BIN` / `RF_CLI_SYSTEM_BIN` (development, the self-test) stand in for the
    /// two, so a test never touches the user's own.
    static func directory(_ place: Place) -> URL {
        let env = ProcessInfo.processInfo.environment
        switch place {
        case .home:
            if let d = env["RF_CLI_BIN"] { return URL(fileURLWithPath: d, isDirectory: true) }
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
        case .system:
            return URL(fileURLWithPath: env["RF_CLI_SYSTEM_BIN"] ?? "/usr/local/bin", isDirectory: true)
        }
    }

    enum State: Equatable {
        case absent
        /// Ours; `current`: it is what this version of the app would write (the app has not moved).
        case installed(current: Bool)
        /// Something else with the name.
        case foreign
    }

    static func file(in dir: URL) -> URL { dir.appendingPathComponent(name) }

    static func state(in dir: URL, app: URL = Bundle.main.bundleURL, bundleID: String = Bundle.main.bundleIdentifier ?? "com.rustyfiles.mac") -> State {
        let path = file(in: dir).path
        guard FileManager.default.fileExists(atPath: path) || (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil else { return .absent }
        // a link or a script of someone else is not ours; only a regular file of text with the marker is
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil { return .foreign }
        guard let text = SafeRead.text(URL(fileURLWithPath: path), limit: 64 * 1024), text.contains(marker) else { return .foreign }
        return .installed(current: text == script(app: app, bundleID: bundleID, token: token(create: false) ?? ""))
    }

    // MARK: the token of the link

    private static let tokenKey = "commandLineToken"

    /// The secret of this installation, written into the launcher and checked by the app: a link to `rustyfiles://search`
    /// from a web page, a mail or another app doesn't have it. Made on the first install.
    static func token(create: Bool) -> String? {
        if let t = UserDefaults.standard.string(forKey: tokenKey), t.count == 32 { return t }
        guard create else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let t = bytes.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(t, forKey: tokenKey)
        return t
    }

    /// Folders a link may not name: the automounter's (a path under /net or /home connects to a server the moment it
    /// is looked at) and what is mounted by it.
    static func isAutomountPath(_ path: String) -> Bool {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        for root in ["/net", "/Network", "/home", "/System/Volumes/Data/net", "/System/Volumes/Data/home", "/private/net", "/private/home"] where p == root || p.hasPrefix(root + "/") { return true }
        var fs = statfs()
        return statfs(p, &fs) == 0 && withUnsafePointer(to: &fs.f_fstypename) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) } } == "autofs"
    }

    /// Where the command is installed now, if it is.
    static func installedPlaces() -> [(Place, State)] {
        Place.allCases.compactMap { p in
            let s = state(in: directory(p))
            return s == .absent ? nil : (p, s)
        }
    }

    // MARK: the script

    /// The launcher. `RF_OPEN` replaces `/usr/bin/open` (a test records what would be run).
    static func script(app: URL, bundleID: String, token: String) -> String {
        let q = ToolCommand.quote
        return """
            #!/bin/sh
            \(marker) (installed by rustyfiles; remove it in Settings › Advanced).
            RF_APP=\(q(app.path))
            RF_BUNDLE=\(q(bundleID))
            RF_TOKEN=\(q(token))
            RF_OPEN="${RF_OPEN:-/usr/bin/open}"

            usage() {
              cat <<'USAGE'
            Usage: rustyfiles [folder-or-file ...]
                   rustyfiles -s|--search "text" [folder]

              rustyfiles .                 open the current folder (several folders open as tabs)
              rustyfiles -s "invoice"      search the current folder for "invoice"
              rustyfiles -s "invoice" ~/Documents
                                           search that folder
              -h, --help                   show this text
            USAGE
            }

            # the app by its place, or by its bundle id when it has moved
            launch() {
              if [ -d "$RF_APP" ]; then "$RF_OPEN" -a "$RF_APP" "$@"; else "$RF_OPEN" -b "$RF_BUNDLE" "$@"; fi
            }

            # every byte as %XX: safe in a link whatever the text holds
            encode() {
              printf '%s' "$1" | od -An -v -tx1 | tr -d ' \\n' | sed 's/../%&/g'
            }

            absolute() {
              if [ ! -e "$1" ]; then echo "rustyfiles: $1: No such file or directory" >&2; return 1; fi
              if [ -d "$1" ]; then (cd "$1" && pwd); else (cd "$(dirname -- "$1")" && printf '%s/%s\\n' "$(pwd)" "$(basename -- "$1")"); fi
            }

            query=
            search=0
            paths=
            while [ $# -gt 0 ]; do
              case "$1" in
                -h|--help) usage; exit 0 ;;
                -s|--search)
                  if [ $# -lt 2 ]; then echo "rustyfiles: $1 needs the text to search for" >&2; usage >&2; exit 2; fi
                  search=1; query="$2"; shift 2 ;;
                --search=*) search=1; query="${1#--search=}"; shift ;;
                --) shift; break ;;
                -*) echo "rustyfiles: unknown option $1" >&2; usage >&2; exit 2 ;;
                *) break ;;
              esac
            done

            if [ "$search" = 1 ]; then
              [ $# -gt 1 ] && { echo "rustyfiles: a search takes one folder" >&2; exit 2; }
              dir="${1:-.}"
              [ -d "$dir" ] || { echo "rustyfiles: $dir: not a folder" >&2; exit 1; }
              root="$(absolute "$dir")" || exit 1
              launch "rustyfiles://search?path=$(encode "$root")&q=$(encode "$query")&t=$RF_TOKEN"
              exit $?
            fi

            [ $# -eq 0 ] && set -- .
            first=1
            for p in "$@"; do
              abs="$(absolute "$p")" || exit 1
              if [ "$first" = 1 ]; then set --; first=0; fi
              set -- "$@" "$abs"
            done
            launch "$@"

            """
    }

    // MARK: install and remove

    /// Writes the launcher into `dir` (made if missing); atomically, executable. Refuses to replace a file that is
    /// not ours.
    static func install(into dir: URL, app: URL = Bundle.main.bundleURL, bundleID: String = Bundle.main.bundleIdentifier ?? "com.rustyfiles.mac") throws {
        if state(in: dir, app: app, bundleID: bundleID) == .foreign {
            throw FileOps.Failure(message: String(localized: "There is already a different “rustyfiles” in \(dir.path). It was left alone."))
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = file(in: dir)
        let temp = dir.appendingPathComponent(".rustyfiles-\(UUID().uuidString).tmp")
        guard let token = token(create: true) else { throw FileOps.Failure(message: String(localized: "The command could not be installed.")) }
        try script(app: app, bundleID: bundleID, token: token).write(to: temp, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temp.path)
        // rename over ours (an older launcher); nothing else is ever there
        if rename(temp.path, target.path) != 0 {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: temp)
            throw FileOps.Failure(message: reason)
        }
        Log.write("installed the rustyfiles command in \(dir.path)")
    }

    static func uninstall(from dir: URL) throws {
        switch state(in: dir) {
        case .absent: return
        case .foreign: throw FileOps.Failure(message: String(localized: "The “rustyfiles” in \(dir.path) was not installed by rustyfiles. It was left alone."))
        case .installed:
            try FileManager.default.removeItem(at: file(in: dir))
            Log.write("removed the rustyfiles command from \(dir.path)")
        }
    }

    /// Install or remove in a place the user may not write to (/usr/local/bin): the same work, as the
    /// administrator, after the system's own password question.
    static func runAsAdministrator(install: Bool, into dir: URL) throws {
        let q = ToolCommand.quote
        let target = file(in: dir).path
        // never a file that is not ours: asked here, and asked again in the root shell, where it counts
        if state(in: dir) == .foreign {
            throw FileOps.Failure(message: String(localized: "There is already a different “rustyfiles” in \(dir.path). It was left alone."))
        }
        let ours = "[ ! -L \(q(target)) ] && /usr/bin/grep -q \(q(marker)) \(q(target))"
        var shell: String
        if install {
            guard let token = token(create: true) else { throw FileOps.Failure(message: String(localized: "The command could not be installed.")) }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("rustyfiles-launcher-\(UUID().uuidString)")
            try script(app: Bundle.main.bundleURL, bundleID: Bundle.main.bundleIdentifier ?? "com.rustyfiles.mac", token: token).write(to: temp, atomically: true, encoding: .utf8)
            shell = "if [ -e \(q(target)) ] || [ -L \(q(target)) ]; then \(ours) || { /bin/rm -f \(q(temp.path)); exit 3; }; fi; /bin/mkdir -p \(q(dir.path)) && /usr/bin/install -m 755 \(q(temp.path)) \(q(target)); s=$?; /bin/rm -f \(q(temp.path)); exit $s"
        } else {
            // only a file that carries the marker
            shell = "\(ours) && /bin/rm -f \(q(target))"
        }
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&error)
        if let error {
            let message = (error[NSAppleScript.errorMessage] as? String) ?? String(localized: "The command could not be installed.")
            throw FileOps.Failure(message: message)
        }
    }

    // MARK: is it on the PATH

    /// Whether the user's login shell finds `dir` on its PATH; nil when that could not be told in a few seconds.
    nonisolated static func onPath(_ dir: URL) -> Bool? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-lic", "printf '__RF_PATH__%s__RF_PATH__' \"$PATH\""]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let reader = PipeReader(out.fileHandleForReading)
        let deadline = DispatchTime.now() + 5
        DispatchQueue.global().asyncAfter(deadline: deadline) { if p.isRunning { p.terminate() } }
        let data = reader.finish()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard let a = text.range(of: "__RF_PATH__"), let b = text.range(of: "__RF_PATH__", range: a.upperBound..<text.endIndex) else { return nil }
        let entries = text[a.upperBound..<b.lowerBound].split(separator: ":").map { URL(fileURLWithPath: String($0)).standardizedFileURL.path }
        return entries.contains(dir.standardizedFileURL.path)
    }
}

// MARK: - the app's side: rustyfiles://search

extension AppDelegate {
    /// `rustyfiles://search?path=<folder>&q=<text>` (what the command sends): a search in a tab of the front window.
    /// Returns false for any other link.
    func handleLink(_ url: URL) -> Bool {
        guard url.scheme == "rustyfiles", url.host == "search",
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return false }
        // only the launcher knows this installation's token; a link from anywhere else is ignored
        guard let expected = CommandLineTool.token(create: false), items.first(where: { $0.name == "t" })?.value == expected else { return true }
        guard let path = items.first(where: { $0.name == "path" })?.value, path.hasPrefix("/"), !CommandLineTool.isAutomountPath(path) else { return true }
        let query = items.first(where: { $0.name == "q" })?.value ?? ""
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return true }
        let target = BrowserTab.searchURL(root: URL(fileURLWithPath: path), query: query, options: SearchOptions().normalized)
        if let front = frontController {
            front.openTab(target, activate: true)
            front.window?.makeKeyAndOrderFront(nil)
        } else {
            openWindow(at: target)
        }
        return true
    }
}

// MARK: - Settings › Advanced › Developer tools

@MainActor
enum CommandLineSettings {
    /// Whether each place's folder is on the shell's PATH, told once the check has run.
    private static var onPath: [String: Bool] = [:]
    private static var checking: Set<String> = []

    static func rows() -> [SettingsRow] {
        let installed = CommandLineTool.installedPlaces()
        var detail: String
        if let first = installed.first(where: { $0.1 != .foreign }) {
            let dir = CommandLineTool.directory(first.0)
            let place = dir.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
            detail = String(localized: "Installed in \(place). “rustyfiles .” opens the folder here, “rustyfiles -s \"text\"” searches it.")
            if first.1 == .installed(current: false) { detail += " " + String(localized: "It points at another copy of the app: install it again to update.") }
            switch onPath[dir.path] {
            case true?: break
            case false?: detail += "\n" + String(localized: "Your shell does not look in \(place) yet. Add this to your shell’s startup file: export PATH=\"\(place):$PATH\"")
            case nil: check(dir)
            }
        } else if installed.contains(where: { $0.1 == .foreign }) {
            detail = String(localized: "A different “rustyfiles” is already installed, and was left alone.")
        } else {
            detail = String(localized: "Adds a “rustyfiles” command to Terminal: “rustyfiles .” opens the folder in the running app, “rustyfiles -s \"text\"” opens a search.")
        }
        let home = CommandLineTool.directory(.home), system = CommandLineTool.directory(.system)
        func mine(_ dir: URL) -> Bool {
            if case .installed = CommandLineTool.state(in: dir) { return true }
            return false
        }
        let anyMine = mine(home) || mine(system)
        let place = chosenPlace
        // nothing to install over a different "rustyfiles" in the chosen place
        var buttons: [(String, () -> Void)] = []
        if CommandLineTool.state(in: CommandLineTool.directory(place)) != .foreign {
            buttons.append((anyMine ? String(localized: "Update") : String(localized: "Install"), { run(place, install: true) }))
        }
        if anyMine {
            buttons.append((String(localized: "Remove"), {
                for p in CommandLineTool.Place.allCases where mine(CommandLineTool.directory(p)) { run(p, install: false) }
            }))
        }
        return [
            .card(title: String(localized: "The rustyfiles command"), detail: detail, icon: "square-terminal", control: .buttons(buttons)),
            .card(
                title: String(localized: "Install it in"), detail: String(localized: "~/.local/bin needs no password. /usr/local/bin is on every shell’s PATH, but asks for your password."), icon: nil,
                control: .choice(options: CommandLineTool.Place.allCases.map { ($0.rawValue, $0.title) }, get: { chosenPlace.rawValue }, set: { UserDefaults.standard.set($0, forKey: placeKey) })),
        ]
    }

    private static let placeKey = "commandLinePlace"

    /// Where Install puts the command: ~/.local/bin unless the user chose the other.
    static var chosenPlace: CommandLineTool.Place {
        CommandLineTool.Place(rawValue: UserDefaults.standard.string(forKey: placeKey) ?? "") ?? .home
    }

    private static func changed() { NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "cli"]) }

    private static func check(_ dir: URL) {
        guard checking.insert(dir.path).inserted, ProcessInfo.processInfo.environment["RF_CLI_BIN"] == nil else { return }
        DispatchQueue.global(qos: .utility).async {
            let found = CommandLineTool.onPath(dir)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    checking.remove(dir.path)
                    guard let found else { return }
                    onPath[dir.path] = found
                    changed()
                }
            }
        }
    }

    private static func run(_ place: CommandLineTool.Place, install: Bool) {
        let dir = CommandLineTool.directory(place)
        onPath[dir.path] = nil
        do {
            if place == .system, !FileManager.default.isWritableFile(atPath: FileManager.default.fileExists(atPath: dir.path) ? dir.path : dir.deletingLastPathComponent().path) {
                // asks for the password, so only after the user has chosen it
                try CommandLineTool.runAsAdministrator(install: install, into: dir)
            } else if install {
                try CommandLineTool.install(into: dir)
            } else {
                try CommandLineTool.uninstall(from: dir)
            }
        } catch {
            NSAlert(error: error).runModal()
        }
        changed()
    }
}
