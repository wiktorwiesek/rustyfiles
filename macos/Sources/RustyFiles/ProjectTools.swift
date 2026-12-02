import AppKit
import Foundation

/// Project tools (the project card in the preview pane): what a folder is, as a project (Node, Rust, Swift,
/// Xcode, .NET, Python, Go, or just a Makefile), the scripts it has and the folders a build leaves behind.
/// Detection reads one directory listing and the few small files that hold scripts; it never walks a
/// tree, except for a short search for `__pycache__` and for .NET projects one or two levels down. Sizes are
/// measured separately, off the main thread, and can be stopped. The idea (and the list of artifact
/// folders) is adapted from Strata Files (MIT); the code is written for this app.

// MARK: - model

enum ProjectKind: String, CaseIterable, Sendable {
    case node, rust, swift, xcode, dotnet, python, go

    var title: String {
        switch self {
        case .node: "Node.js"
        case .rust: "Rust"
        case .swift: "Swift"
        case .xcode: "Xcode"
        case .dotnet: ".NET"
        case .python: "Python"
        case .go: "Go"
        }
    }

    /// Generic SF Symbols, no brand marks.
    var symbol: String {
        switch self {
        case .node: "shippingbox"
        case .rust: "gearshape.2"
        case .swift: "swift"
        case .xcode: "hammer"
        case .dotnet: "cube"
        case .python: "terminal"
        case .go: "arrow.right.circle"
        }
    }
}

struct ProjectKindInfo: Sendable, Equatable {
    let kind: ProjectKind
    /// The package manager or build tool: "pnpm", "Cargo", "uv"…
    var detail: String
}

struct ProjectArtifact: Sendable, Identifiable {
    enum Role: Sendable {
        /// Build output: target, .build, bin / obj, .next
        case build
        /// Tool caches: __pycache__, .pytest_cache
        case cache
        /// Installed dependencies: node_modules
        case dependencies
        /// Virtual environments: they can be rebuilt, but slowly; not ticked by default.
        case environment
    }

    /// What the row shows: the folder's name, or a short relative path ("Api/bin").
    let name: String
    /// Usually one folder; scattered ones (`__pycache__`) are grouped under one row.
    let urls: [URL]
    let kind: ProjectKind
    let role: Role
    var bytes: Int64?
    var files: Int?

    var id: String { name }
    /// A name that might hold someone's own work (`dist`, `build`, `bin`, `vendor`): listed, but ticked only once git
    /// says it ignores the folder.
    var uncertain = false
    var isSelectedByDefault: Bool { role != .environment && !uncertain }
    var isMeasured: Bool { bytes != nil }
}

struct ProjectScript: Sendable, Identifiable, Equatable {
    /// The label: "dev", "build --release", "test".
    let name: String
    /// What the script does when the file says: a package.json script's body, a Makefile's `## help`.
    let detail: String
    /// The whole command, as the shell runs it.
    let command: String
    let directory: URL
    /// The file it came from, for grouping: "package.json", "Makefile", "Cargo", "Swift Package"…
    let source: String

    var id: String { source + "/" + name }
}

struct ProjectInfo: Sendable {
    let folder: URL
    var kinds: [ProjectKindInfo]
    var artifacts: [ProjectArtifact]
    var scripts: [ProjectScript]

    var isProject: Bool { !kinds.isEmpty || !scripts.isEmpty }
    var isMeasuring: Bool { artifacts.contains { !$0.isMeasured } }
}

// MARK: - detection

enum ProjectDetector {
    /// Everything the card shows for `folder`, without sizes; nil when it is not a project.
    nonisolated static func detect(_ folder: URL, derivedData: URL = ProjectDetector.defaultDerivedData) -> ProjectInfo? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        let set = Set(names)
        func has(_ n: String) -> Bool { set.contains(n) }
        func dir(_ n: String) -> URL? {
            // a real folder only: a link may lead anywhere, and is never offered for cleaning
            let u = folder.appendingPathComponent(n)
            guard let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), v.isDirectory == true, v.isSymbolicLink != true else { return nil }
            return u
        }
        var info = ProjectInfo(folder: folder, kinds: [], artifacts: [], scripts: [])
        func artifact(_ name: String, _ kind: ProjectKind, _ role: ProjectArtifact.Role) {
            if let u = dir(name) {
                info.artifacts.append(ProjectArtifact(name: name, urls: [u], kind: kind, role: role, uncertain: ["dist", "build", "vendor", "coverage"].contains(name)))
            }
        }

        // Node
        if has("package.json") {
            let manager = has("pnpm-lock.yaml") ? "pnpm" : has("yarn.lock") ? "Yarn" : (has("bun.lockb") || has("bun.lock")) ? "Bun" : "npm"
            info.kinds.append(ProjectKindInfo(kind: .node, detail: manager))
            let run = manager == "Yarn" ? "yarn run" : manager == "npm" ? "npm run" : manager.lowercased() + " run"
            for (name, body) in packageScripts(folder.appendingPathComponent("package.json")) {
                info.scripts.append(ProjectScript(name: name, detail: body, command: "\(run) \(shellWord(name))", directory: folder, source: "package.json"))
            }
            artifact("node_modules", .node, .dependencies)
            for n in [".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".vite", "dist", "build"] {
                artifact(n, .node, n.hasPrefix(".") && n != ".next" && n != ".nuxt" && n != ".svelte-kit" ? .cache : .build)
            }
            artifact("coverage", .node, .cache)
        }

        // Rust
        if has("Cargo.toml") {
            info.kinds.append(ProjectKindInfo(kind: .rust, detail: "Cargo"))
            for sub in ["build", "build --release", "run", "test", "check", "clippy"] {
                info.scripts.append(ProjectScript(name: sub, detail: "", command: "cargo \(sub)", directory: folder, source: "Cargo"))
            }
            artifact("target", .rust, .build)
        }

        // Swift package and Xcode
        if has("Package.swift") {
            info.kinds.append(ProjectKindInfo(kind: .swift, detail: "SwiftPM"))
            for sub in ["build", "build -c release", "run", "test", "package resolve"] {
                info.scripts.append(ProjectScript(name: sub, detail: "", command: "swift \(sub)", directory: folder, source: "Swift Package"))
            }
            artifact(".build", .swift, .build)
        }
        let xcodeEntries = names.filter { $0.hasSuffix(".xcworkspace") || $0.hasSuffix(".xcodeproj") }.sorted()
        if !xcodeEntries.isEmpty {
            // a workspace inside a .xcodeproj is not a second project
            let top = xcodeEntries.first { $0.hasSuffix(".xcworkspace") } ?? xcodeEntries[0]
            info.kinds.append(ProjectKindInfo(kind: .xcode, detail: "Xcode"))
            let flag = top.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
            for scheme in sharedSchemes(in: folder, entries: xcodeEntries) {
                for action in ["build", "test"] {
                    info.scripts.append(ProjectScript(name: "\(scheme) · \(action)", detail: "", command: "xcodebuild \(flag) \(shellWord(top)) -scheme \(shellWord(scheme)) \(action)", directory: folder, source: "Xcode"))
                }
            }
            let derived = derivedFolders(for: xcodeEntries.map { folder.appendingPathComponent($0).path }, in: derivedData)
            if !derived.isEmpty { info.artifacts.append(ProjectArtifact(name: "DerivedData", urls: derived, kind: .xcode, role: .build)) }
        }

        // .NET
        let dotnetProjects = dotnetProjectFolders(folder, names: names)
        if !dotnetProjects.isEmpty || names.contains(where: { $0.hasSuffix(".sln") || $0.hasSuffix(".slnx") }) {
            info.kinds.append(ProjectKindInfo(kind: .dotnet, detail: "dotnet"))
            for sub in ["build", "run", "test", "restore", "clean"] {
                info.scripts.append(ProjectScript(name: sub, detail: "", command: "dotnet \(sub)", directory: folder, source: ".NET"))
            }
            for p in dotnetProjects {
                for n in ["bin", "obj"] {
                    let u = p.appendingPathComponent(n)
                    guard let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), v.isDirectory == true, v.isSymbolicLink != true else { continue }
                    let rel = relative(u, to: folder)
                    info.artifacts.append(ProjectArtifact(name: rel, urls: [u], kind: .dotnet, role: .build, uncertain: true))
                }
            }
        }

        // Python
        let pythonMarkers = ["pyproject.toml", "requirements.txt", "setup.py", "setup.cfg", "Pipfile"]
        if pythonMarkers.contains(where: has) {
            let pyproject = has("pyproject.toml") ? SafeRead.text(folder.appendingPathComponent("pyproject.toml")) ?? "" : ""
            let tool = has("uv.lock") ? "uv" : (has("poetry.lock") || pyproject.contains("[tool.poetry]")) ? "Poetry" : has("Pipfile") ? "Pipenv" : "pip"
            info.kinds.append(ProjectKindInfo(kind: .python, detail: tool))
            for (n, target) in tomlScripts(pyproject) {
                let command = tool == "uv" ? "uv run \(shellWord(n))" : tool == "Poetry" ? "poetry run \(shellWord(n))" : shellWord(n)
                info.scripts.append(ProjectScript(name: n, detail: target, command: command, directory: folder, source: "pyproject.toml"))
            }
            switch tool {
            case "uv":
                info.scripts.append(ProjectScript(name: "sync", detail: "", command: "uv sync", directory: folder, source: "uv"))
                info.scripts.append(ProjectScript(name: "pytest", detail: "", command: "uv run pytest", directory: folder, source: "uv"))
            case "Poetry":
                info.scripts.append(ProjectScript(name: "install", detail: "", command: "poetry install", directory: folder, source: "Poetry"))
                info.scripts.append(ProjectScript(name: "pytest", detail: "", command: "poetry run pytest", directory: folder, source: "Poetry"))
            default:
                info.scripts.append(ProjectScript(name: "pytest", detail: "", command: "python3 -m pytest", directory: folder, source: "Python"))
            }
            artifact(".venv", .python, .environment)
            artifact("venv", .python, .environment)
            for n in [".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox"] { artifact(n, .python, .cache) }
            for n in ["build", "dist"] where has(n) && !info.artifacts.contains(where: { $0.name == n }) { artifact(n, .python, .build) }
            let eggs = names.filter { $0.hasSuffix(".egg-info") }.compactMap(dir)
            if !eggs.isEmpty { info.artifacts.append(ProjectArtifact(name: "*.egg-info", urls: eggs, kind: .python, role: .cache)) }
            let caches = pycacheFolders(in: folder)
            if !caches.isEmpty { info.artifacts.append(ProjectArtifact(name: "__pycache__", urls: caches, kind: .python, role: .cache)) }
        }

        // Go
        if has("go.mod") {
            info.kinds.append(ProjectKindInfo(kind: .go, detail: "Go"))
            for sub in ["build ./...", "run .", "test ./...", "vet ./...", "mod tidy"] {
                info.scripts.append(ProjectScript(name: sub, detail: "", command: "go \(sub)", directory: folder, source: "Go"))
            }
            if has("vendor") { artifact("vendor", .go, .dependencies) }
        }

        // a Makefile, whatever else the folder is
        for n in ["Makefile", "makefile", "GNUmakefile"] where has(n) {
            for t in makeTargets(folder.appendingPathComponent(n)) {
                info.scripts.append(ProjectScript(name: t.name, detail: t.help, command: "make \(shellWord(t.name))", directory: folder, source: "Makefile"))
            }
            break
        }
        return info.isProject ? info : nil
    }

    // MARK: files that hold scripts

    /// The `scripts` of a package.json, the usual ones first.
    nonisolated static func packageScripts(_ file: URL) -> [(String, String)] {
        guard let data = SafeRead.data(file), let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let scripts = json["scripts"] as? [String: Any]
        else { return [] }
        let usual = ["dev", "start", "build", "test", "lint", "preview"]
        let names = scripts.keys.sorted { a, b in
            let ia = usual.firstIndex(of: a) ?? Int.max, ib = usual.firstIndex(of: b) ?? Int.max
            return ia != ib ? ia < ib : a < b
        }
        return names.map { ($0, (scripts[$0] as? String) ?? "") }
    }

    /// Targets of a Makefile that someone would run: not pattern rules, not `.PHONY` and friends, not variable
    /// assignments (`A := b`). The text after `##` on the same line is its description.
    nonisolated static func makeTargets(_ file: URL) -> [(name: String, help: String)] {
        guard let text = SafeRead.text(file) else { return [] }
        var out: [(name: String, help: String)] = []
        var seen = Set<String>()
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true).prefix(5000) {
            // recipe lines start with a tab; the rest is the rule
            guard let first = raw.first, first != "\t", first != " ", first != "#", first != ".", first != "@" else { continue }
            guard let colon = raw.firstIndex(of: ":") else { continue }
            let after = raw.index(after: colon)
            if after < raw.endIndex, raw[after] == "=" { continue }
            let head = raw[..<colon]
            if head.contains("=") || head.contains("%") || head.contains("$") || head.contains("(") { continue }
            let help: String = {
                guard let r = raw.range(of: "##") else { return "" }
                return raw[r.upperBound...].trimmingCharacters(in: .whitespaces)
            }()
            for word in head.split(separator: " ") where !word.contains("/") && !word.contains("*") && seen.insert(String(word)).inserted {
                out.append((String(word), help))
            }
        }
        return Array(out.prefix(40))
    }

    /// `name = "module:fn"` lines under `[project.scripts]` or `[tool.poetry.scripts]`.
    nonisolated static func tomlScripts(_ text: String) -> [(String, String)] {
        var inside = false
        var out: [(String, String)] = []
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") {
                inside = t == "[project.scripts]" || t == "[tool.poetry.scripts]"
                continue
            }
            guard inside, let eq = t.firstIndex(of: "="), !t.hasPrefix("#") else { continue }
            let name = t[..<eq].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            let target = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !name.isEmpty { out.append((name, target)) }
        }
        return out
    }

    nonisolated static func sharedSchemes(in folder: URL, entries: [String]) -> [String] {
        var found = Set<String>()
        for e in entries {
            let dir = folder.appendingPathComponent(e).appendingPathComponent("xcshareddata/xcschemes")
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".xcscheme") {
                found.insert(String(f.dropLast(".xcscheme".count)))
            }
        }
        return found.sorted()
    }

    // MARK: folders that hold artifacts

    nonisolated static var defaultDerivedData: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
    }

    /// DerivedData folders Xcode made for this project: each one's info.plist names the workspace it is for.
    nonisolated static func derivedFolders(for projectPaths: [String], in derived: URL) -> [URL] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: derived, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return [] }
        let wanted = Set(projectPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        var out: [URL] = []
        for c in children {
            let v = try? c.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard v?.isDirectory == true, v?.isSymbolicLink != true,
                let data = SafeRead.data(c.appendingPathComponent("info.plist")),
                let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                let path = plist["WorkspacePath"] as? String
            else { continue }
            if wanted.contains(URL(fileURLWithPath: path).standardizedFileURL.path) { out.append(c) }
        }
        return out
    }

    /// Folders with a .csproj / .fsproj / .vbproj: the folder itself and those one or two levels down.
    nonisolated static func dotnetProjectFolders(_ folder: URL, names: [String]) -> [URL] {
        let fm = FileManager.default
        let skip: Set<String> = ["node_modules", ".git", "bin", "obj", ".venv", "venv", "target", ".build", "Pods", "packages"]
        func isProject(_ n: String) -> Bool { n.hasSuffix(".csproj") || n.hasSuffix(".fsproj") || n.hasSuffix(".vbproj") }
        var out: [URL] = []
        if names.contains(where: isProject) { out.append(folder) }
        // folders below are looked at only for a solution: a plain listing of ~ must not walk ~/Library and ~/Pictures
        guard names.contains(where: { $0.hasSuffix(".sln") || $0.hasSuffix(".slnx") }) else { return out }
        for n in names.sorted() where !n.hasPrefix(".") && !skip.contains(n) {
            let u = folder.appendingPathComponent(n)
            guard let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), v.isDirectory == true, v.isSymbolicLink != true else { continue }
            let inner = (try? fm.contentsOfDirectory(atPath: u.path)) ?? []
            if inner.contains(where: isProject) { out.append(u) }
            for m in inner.sorted() where !m.hasPrefix(".") && !skip.contains(m) {
                let w = u.appendingPathComponent(m)
                guard let wv = try? w.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), wv.isDirectory == true, wv.isSymbolicLink != true else { continue }
                if ((try? fm.contentsOfDirectory(atPath: w.path)) ?? []).contains(where: isProject) { out.append(w) }
            }
        }
        return out
    }

    /// `__pycache__` folders up to four levels down, leaving out the folders that hold other people's code.
    nonisolated static func pycacheFolders(in folder: URL) -> [URL] {
        let fm = FileManager.default
        let skip: Set<String> = ["node_modules", ".git", ".venv", "venv", "site-packages", ".tox", "target", ".build", "env"]
        var out: [URL] = []
        func walk(_ dir: URL, depth: Int) {
            guard depth <= 4, out.count < 200, let kids = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return }
            for k in kids {
                let name = k.lastPathComponent
                guard let v = try? k.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), v.isDirectory == true, v.isSymbolicLink != true else { continue }
                if name == "__pycache__" { out.append(k) } else if !skip.contains(name), !name.hasPrefix(".") { walk(k, depth: depth + 1) }
            }
        }
        walk(folder, depth: 1)
        return out
    }

    nonisolated static func relative(_ url: URL, to base: URL) -> String {
        let b = base.standardizedFileURL.path, p = url.standardizedFileURL.path
        return p.hasPrefix(b + "/") ? String(p.dropFirst(b.count + 1)) : url.lastPathComponent
    }

    /// A word for a shell command line: plain when it is only safe characters, else in single quotes.
    nonisolated static func shellWord(_ s: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.:/@+=,")
        if !s.isEmpty, s.unicodeScalars.allSatisfy(safe.contains) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: git

    /// Drops the artifacts git tracks (a committed `bin/` or `dist/` is not a build output) and, when the folder
    /// is in a repository whose answer could not be had, the ones that need it: never offer to delete what could
    /// not be checked. Runs git, so call it off the main thread.
    nonisolated static func untracked(_ artifacts: [ProjectArtifact], in folder: URL) -> [ProjectArtifact] {
        guard !artifacts.isEmpty, GitRepo.repoRoot(folder) != nil else { return artifacts }
        // git is asked about the folders themselves: anything tracked inside one makes it not an artifact
        // (--literal-pathspecs: a folder named ":(exclude)x" is a name, not a pattern)
        let paths = artifacts.flatMap(\.urls).map { relative($0, to: folder) }
        let (status, out, _) = GitRepo.run(["--literal-pathspecs", "ls-files", "-z", "--"] + paths, in: folder)
        guard status == 0 else { return [] }
        let tracked = out.split(separator: "\0").map(String.init)
        var kept = artifacts.filter { a in
            let rels = a.urls.map { relative($0, to: folder) }
            return !tracked.contains { t in rels.contains { t == $0 || t.hasPrefix($0 + "/") } }
        }
        // a name that might hold own work is ticked only when git ignores it
        let doubtful = kept.flatMap { $0.uncertain ? $0.urls : [] }.map { relative($0, to: folder) }
        if !doubtful.isEmpty {
            let (code, ignoredOut, _) = GitRepo.run(["check-ignore", "-z", "--stdin"], in: folder, input: Data((doubtful.joined(separator: "\0") + "\0").utf8))
            if code <= 1 {
                let ignored = Set(ignoredOut.split(separator: "\0").map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
                for i in kept.indices where kept[i].uncertain {
                    if kept[i].urls.allSatisfy({ ignored.contains(relative($0, to: folder)) }) { kept[i].uncertain = false }
                }
            }
        }
        return kept
    }
}

/// Reads a file that a repository, an archive or an app hands over: only a regular file (a link is followed first, so
/// `package.json -> /dev/zero` is a device and refused; a FIFO is refused before it can block), and not more than `limit`
/// bytes.
enum SafeRead {
    nonisolated static func data(_ url: URL, limit: Int = 1_000_000) -> Data? {
        let path = url.resolvingSymlinksInPath().path
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(limit) else { return nil }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while out.count <= limit {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { return nil }
            if n == 0 { break }
            out.append(contentsOf: buffer[0..<n])
        }
        return out.count <= limit ? out : nil
    }

    nonisolated static func text(_ url: URL, limit: Int = 1_000_000) -> String? {
        data(url, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
    }
}

// MARK: - sizes

/// A flag a background walk looks at, so a walk for a card no longer shown stops.
final class ProjectCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func cancel() { lock.lock(); flag = true; lock.unlock() }
}

enum ProjectSizes {
    /// Bytes on disk and the number of files under `url`; nil when `cancel` stopped it. Links are counted as
    /// themselves, never followed.
    nonisolated static func measure(_ urls: [URL], cancel: ProjectCancel) -> (bytes: Int64, files: Int)? {
        var bytes: Int64 = 0, files = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        for url in urls {
            guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { continue }
            var n = 0
            for case let u as URL in walker {
                n += 1
                if n & 0x3FF == 0, cancel.isCancelled { return nil }
                guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
                if v.isRegularFile == true {
                    files += 1
                    bytes += Int64(v.totalFileAllocatedSize ?? 0)
                }
            }
        }
        return cancel.isCancelled ? nil : (bytes, files)
    }

    /// Sizes measured in the last minute, so going back to a project does not walk node_modules again.
    private nonisolated(unsafe) static var cache: [String: (bytes: Int64, files: Int, date: Date)] = [:]
    private static let lock = NSLock()

    nonisolated static func cached(_ a: ProjectArtifact) -> (bytes: Int64, files: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard let c = cache[key(a)], -c.date.timeIntervalSinceNow < 60 else { return nil }
        return (c.bytes, c.files)
    }

    nonisolated static func remember(_ a: ProjectArtifact, _ size: (bytes: Int64, files: Int)) {
        lock.lock(); defer { lock.unlock() }
        cache[key(a)] = (size.bytes, size.files, Date())
    }

    nonisolated static func forget(under folder: URL) {
        lock.lock(); defer { lock.unlock() }
        let prefix = folder.standardizedFileURL.path
        cache = cache.filter { !$0.key.hasPrefix(prefix) }
    }

    private nonisolated static func key(_ a: ProjectArtifact) -> String { a.urls.map(\.standardizedFileURL.path).joined(separator: "|") }
}

// MARK: - actions

@MainActor
enum ProjectActions {
    /// The file a terminal runs for a script: go to the folder, say what runs, run it in the user's own login shell
    /// (so nvm and Homebrew are on the PATH as they are in a terminal window), say how it ended, and leave a shell open.
    nonisolated static func commandFile(_ script: ProjectScript) -> String {
        let q = ToolCommand.quote
        let ended = String(localized: "exit code")
        // the command is handed to the user's shell as data, in the environment, and run by /bin/sh from the folder:
        // their startup files can't change where it runs, and their shell never parses the quoting
        return """
            #!/bin/sh
            cd \(q(script.directory.path)) || exit 1
            export RF_DIR=\(q(script.directory.path)) RF_COMMAND=\(q(script.command))
            printf '$ %s\\n' "$RF_COMMAND"
            rf_shell="${SHELL:-/bin/zsh}"
            "$rf_shell" -lic 'cd "$RF_DIR" && exec /bin/sh -c "$RF_COMMAND"'
            rf_status=$?
            printf '\\n[%s %d]\\n' \(q(ended)) "$rf_status"
            exec "$rf_shell" -l

            """
    }

    /// Opens the configured terminal (Settings › Advanced › Developer tools) on a script file that runs `script`.
    /// `directory` replaces the folder scripts are written to (the self-test's).
    @discardableResult
    static func run(_ script: ProjectScript, directory: URL? = nil) throws -> URL {
        guard let terminal = Terminals.app() else { throw FileOps.Failure(message: String(localized: "No terminal was found.")) }
        let dir = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("rustyfiles-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for old in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date.timeIntervalSinceNow < -86_400 { try? FileManager.default.removeItem(at: old) }
        }
        let file = dir.appendingPathComponent(UUID().uuidString + ".command")
        try commandFile(script).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        if directory == nil { NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration()) }
        Log.write("project script “\(script.command)” in \(script.directory.path)")
        return file
    }

    /// Moves the folders to the Trash one by one, through the same path as everything else (so Put Back and ⌘Z know
    /// them). One that cannot go is reported and the rest still go. Off the main thread.
    nonisolated static func trash(_ artifacts: [ProjectArtifact]) -> (pairs: [(from: URL, to: URL)], failures: [(url: URL, error: Error)]) {
        var pairs: [(from: URL, to: URL)] = []
        var failures: [(url: URL, error: Error)] = []
        for u in artifacts.flatMap(\.urls) {
            do { pairs += try FileOps.trash([u]) } catch { failures.append((u, error)) }
        }
        return (pairs, failures)
    }

    /// The question before the Trash: what goes and how much room it frees.
    static func confirmClean(_ artifacts: [ProjectArtifact], project: String, window: NSWindow?, done: @escaping ([(from: URL, to: URL)]) -> Void) {
        let alert = NSAlert()
        let total = artifacts.compactMap(\.bytes).reduce(0, +)
        let size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        let n = artifacts.count
        alert.messageText = String(localized: "Move \(n) folders of “\(project)” to the Trash?")
        alert.informativeText = String(localized: "They can be made again by building the project. ⌘Z puts them back.") + (total > 0 ? "\n" + String(localized: "About \(size) is freed once the Trash is emptied.") : "")
        let lines = artifacts.map { a -> String in
            let s = a.bytes.map { "  " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
            return "• " + a.name + s
        }.joined(separator: "\n")
        let text = NSTextField(wrappingLabelWithString: lines)
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.frame = NSRect(x: 0, y: 0, width: 320, height: min(CGFloat(artifacts.count) * 17 + 6, 220))
        alert.accessoryView = text
        alert.addButton(withTitle: String(localized: "Move to Trash"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return done([]) }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = trash(artifacts)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if !result.pairs.isEmpty { FileUndo.shared.record(.moves(result.pairs), title: String(localized: "Clean Project")) }
                        if let failure = result.failures.first {
                            let alert = NSAlert()
                            alert.messageText = String(localized: "“\(failure.url.lastPathComponent)” could not be moved to the Trash.")
                            alert.informativeText = failure.error.localizedDescription
                            alert.runModal()
                        }
                        done(result.pairs)
                    }
                }
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }
}
