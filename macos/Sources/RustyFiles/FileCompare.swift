import AppKit

/// File compare (ForkLift's "compare two text or image files"): two files, or two folders, open
/// in a comparison app the user has: FileMerge (Xcode's, through opendiff), Kaleidoscope,
/// Beyond Compare or Araxis Merge. rustyfiles draws no diff of its own; it finds what is
/// installed, builds the tool's command line and starts it, never through a shell.
enum DiffTool: String, CaseIterable, Sendable {
    case fileMerge, kaleidoscope, beyondCompare, araxis

    var title: String {
        switch self {
        case .fileMerge: "FileMerge"
        case .kaleidoscope: "Kaleidoscope"
        case .beyondCompare: "Beyond Compare"
        case .araxis: "Araxis Merge"
        }
    }
}

/// Where detection looks. The defaults are this Mac; the self-test points `prefix` at a scratch
/// folder that stands in for "/".
struct DiffSearch {
    var prefix = ""
    var developerDirectory: String? = GitRepo.developerDirectory
    var appFolders = ["/Applications", NSHomeDirectory() + "/Applications"]
    /// Where an app with this bundle id is, wherever it was put.
    var appWithBundleID: (String) -> String? = { id in NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.path }
}

enum DiffTools {
    /// The program that starts `tool`, or nil when it is not installed.
    static func executable(_ tool: DiffTool, _ s: DiffSearch = DiffSearch()) -> String? {
        let fm = FileManager.default
        func exe(_ path: String) -> String? { fm.isExecutableFile(atPath: s.prefix + path) ? s.prefix + path : nil }
        func has(_ path: String) -> Bool { fm.fileExists(atPath: s.prefix + path) }
        /// The app's folder in the usual places, and wherever its bundle id says.
        func apps(_ name: String, _ id: String) -> [String] {
            s.appFolders.map { $0 + "/" + name + ".app" } + (s.appWithBundleID(id).map { [$0] } ?? [])
        }
        func first(_ candidates: [String]) -> String? { candidates.lazy.compactMap(exe).first }

        switch tool {
        case .fileMerge:
            // opendiff is only a stub without Xcode; the app itself is what has to be there
            guard let dev = s.developerDirectory else { return nil }
            let merge = [dev + "/../Applications/FileMerge.app"] + s.appFolders.map { $0 + "/FileMerge.app" }
            guard merge.contains(where: has) else { return nil }
            return first([dev + "/usr/bin/opendiff", "/usr/bin/opendiff"])
        case .kaleidoscope:
            let inApps = apps("Kaleidoscope", "com.blackpixel.kaleidoscope")
            return first(["/usr/local/bin/ksdiff", "/opt/homebrew/bin/ksdiff"]
                + inApps.flatMap { [$0 + "/Contents/MacOS/ksdiff", $0 + "/Contents/Resources/bin/ksdiff"] })
        case .beyondCompare:
            let inApps = apps("Beyond Compare", "com.ScooterSoftware.BeyondCompare")
            return first(["/usr/local/bin/bcomp", "/opt/homebrew/bin/bcomp"] + inApps.map { $0 + "/Contents/MacOS/bcomp" })
        case .araxis:
            if let inApp = first(apps("Araxis Merge", "com.araxis.merge").map { $0 + "/Contents/Utilities/compare" }) { return inApp }
            // "compare" on the PATH is often ImageMagick's: only Araxis's own link counts
            for dir in ["/usr/local/bin", "/opt/homebrew/bin"] {
                guard let found = exe(dir + "/compare") else { continue }
                if URL(fileURLWithPath: found).resolvingSymlinksInPath().path.contains("Araxis") { return found }
            }
            return nil
        }
    }

    static func installed(_ s: DiffSearch = DiffSearch()) -> [(tool: DiffTool, path: String)] {
        DiffTool.allCases.compactMap { t in executable(t, s).map { (t, $0) } }
    }

    /// The tool to use: the one chosen in Settings if it is installed, else the first that is.
    static func current(_ s: DiffSearch = DiffSearch(), chosen: String = UserDefaults.standard.string(forKey: "compareTool") ?? "") -> (tool: DiffTool, path: String)? {
        let found = installed(s)
        return found.first { $0.tool.rawValue == chosen } ?? found.first
    }

    private static var recent: (time: Date, tool: (tool: DiffTool, path: String)?)?

    /// `current()` for menus, which ask on every open: what was found stays for ten seconds.
    @MainActor
    static func currentCached() -> (tool: DiffTool, path: String)? {
        if let recent, Date().timeIntervalSince(recent.time) < 10 { return recent.tool }
        let found = current()
        recent = (Date(), found)
        return found
    }

    /// Why Compare is off when nothing is installed.
    static var noneInstalled: String {
        String(localized: "No file comparison app was found. Install Xcode (FileMerge), Kaleidoscope, Beyond Compare or Araxis Merge, and rustyfiles finds it by itself.")
    }

    /// The program and arguments for comparing `a` with `b`. The paths are separate arguments,
    /// so spaces, quotes and `$` in names need no care.
    static func command(_ tool: DiffTool, program: String, _ a: URL, _ b: URL) -> (program: String, arguments: [String]) {
        switch tool {
        case .fileMerge: (program, [a.path, b.path])
        case .kaleidoscope: (program, [a.path, b.path])
        case .beyondCompare: (program, [a.path, b.path])
        case .araxis: (program, [a.path, b.path])
        }
    }

    /// Starts the comparison. The app opens by itself and the launcher is gone in a moment; a
    /// launcher that fails at once (a file it cannot read) is reported by `failed`.
    @MainActor
    static func launch(_ tool: DiffTool, program: String, _ a: URL, _ b: URL, failed: @escaping @MainActor (String) -> Void) {
        let c = command(tool, program: program, a, b)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: c.program)
        p.arguments = c.arguments
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        let started = Date()
        p.terminationHandler = { p in
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // a tool that keeps running and ends later says nothing about this click
            guard p.terminationStatus != 0, !text.isEmpty, Date().timeIntervalSince(started) < 5 else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { failed(text) } }
        }
        do { try p.run() } catch { failed(String(localized: "“\(tool.title)” could not be started.")) }
    }
}

extension AppSettings {
    /// Settings › Advanced › Developer tools › File comparison: a DiffTool's raw value; "" is
    /// the first one installed.
    static var compareTool: String {
        get { UserDefaults.standard.string(forKey: "compareTool") ?? "" }
        set {
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: "compareTool") } else { UserDefaults.standard.set(newValue, forKey: "compareTool") }
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "compareTool"])
        }
    }

    /// Settings › Advanced › Developer tools › Git: a program's path; "" is the first one found.
    static var gitProgram: String {
        get { UserDefaults.standard.string(forKey: "gitProgram") ?? "" }
        set {
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: "gitProgram") } else { UserDefaults.standard.set(newValue, forKey: "gitProgram") }
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "gitProgram"])
        }
    }
}

extension SettingsContent {
    /// The Git and File comparison cards of Advanced › Developer tools.
    static func compareAndGitRows() -> [SettingsRow] {
        var gits: [(String, String)] = GitRepo.installedPrograms().map { ($0.path, "\($0.name) · \($0.path)") }
        let chosenGit = AppSettings.gitProgram
        if !chosenGit.isEmpty, !gits.contains(where: { $0.0 == chosenGit }) { gits.append((chosenGit, chosenGit)) }
        let automaticGit = GitRepo.installedPrograms().first.map { String(localized: "Automatic: \($0.name)") } ?? String(localized: "Automatic")
        let found = DiffTools.installed()
        let automaticTool = found.first.map { String(localized: "Automatic: \($0.tool.title)") } ?? String(localized: "None installed")
        return [
            .card(
                title: String(localized: "Git"),
                detail: GitRepo.program == nil
                    ? String(localized: "No git was found. Install Xcode or its Command Line Tools, or Homebrew’s git, to see branches and commit from rustyfiles.")
                    : String(localized: "The program behind the Git bar, Stage and Commit."),
                icon: "git-branch",
                control: .choice(options: [("", automaticGit)] + gits, get: { AppSettings.gitProgram }, set: { AppSettings.gitProgram = $0 })),
            .card(
                title: String(localized: "Another git"), detail: nil, icon: nil,
                control: .buttons([
                    (String(localized: "Choose…"), {
                        let panel = NSOpenPanel()
                        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
                        panel.canChooseDirectories = false
                        panel.message = String(localized: "Choose the git program.")
                        if panel.runModal() == .OK, let u = panel.url { AppSettings.gitProgram = u.path }
                    }),
                ])),
            .card(
                title: String(localized: "File comparison"),
                detail: found.isEmpty
                    ? DiffTools.noneInstalled
                    : String(localized: "Compare in the menus opens two selected files, or one in each pane of dual pane, in this app."),
                icon: "git-compare",
                control: .choice(
                    options: [("", automaticTool)] + found.map { ($0.tool.rawValue, $0.tool.title) },
                    get: { AppSettings.compareTool }, set: { AppSettings.compareTool = $0 })),
        ]
    }
}
