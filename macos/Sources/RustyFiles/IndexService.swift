import AppKit
import CoreServices

extension Notification.Name {
    /// The file-name index changed (a scan finished, files came or went): views that show its results look again.
    static let rfIndexChanged = Notification.Name("rustyfiles.indexChanged")
}

/// Whether the index is on, readable from anywhere (the search options are decoded off the main actor).
enum IndexPrefs {
    static var enabled: Bool {
        let d = UserDefaults.standard
        return ProcessInfo.processInfo.environment["RF_INDEX_ROOTS"] != nil || d.object(forKey: "indexEnabled") == nil || d.bool(forKey: "indexEnabled")
    }
}

/// Settings › Search and index (docs: the index lives in the Rust core, `crates/rf-mac/src/index`).
extension AppSettings {
    private static var d: UserDefaults { .standard }

    /// The file-name index: on by default; off leaves search as it was (the folder walk and Spotlight).
    static var indexEnabled: Bool {
        get { IndexPrefs.enabled }
        set {
            d.set(newValue, forKey: "indexEnabled")
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "indexEnabled"])
        }
    }

    /// The folders the index covers (paths).
    static var indexFolders: [String] {
        get {
            if let roots = ProcessInfo.processInfo.environment["RF_INDEX_ROOTS"] { return roots.split(separator: ":").map(String.init) }
            return d.stringArray(forKey: "indexFolders") ?? IndexService.defaultFolders
        }
        set {
            d.set(newValue, forKey: "indexFolders")
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "indexFolders"])
        }
    }

    /// Dependency, cache and build folders (node_modules, .git…) are listed but not read.
    static var indexSkipDeps: Bool {
        get { d.object(forKey: "indexSkipDeps") == nil || d.bool(forKey: "indexSkipDeps") }
        set {
            d.set(newValue, forKey: "indexSkipDeps")
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "indexSkipDeps"])
        }
    }
}

/// The file-name index of the Rust core, its folder-change feed and its place in the app.
@MainActor
final class IndexService {
    static let shared = IndexService()

    /// Folders with these names are listed but not read, while "skip dependency folders" is on.
    static let skipNames = [
        "node_modules", ".git", ".svn", ".hg", "__pycache__", ".gradle", "DerivedData", ".build", "Pods", ".next", ".cache", ".npm", ".cargo", ".rustup",
        ".venv", "site-packages",
    ]

    static var defaultFolders: [String] {
        [FileManager.default.homeDirectoryForCurrentUser.path, "/Applications"]
    }

    /// Where the index is kept (RF_INDEX_DIR for development and the self-test).
    /// The self-test keeps its index in its own folder.
    static var storeDirOverride: URL?

    static var storeDir: URL {
        if let o = storeDirOverride { return o }
        if let d = ProcessInfo.processInfo.environment["RF_INDEX_DIR"] { return URL(fileURLWithPath: d, isDirectory: true) }
        return defaultDir(bundleID: Bundle.main.bundleIdentifier, development: ProcessInfo.processInfo.environment["RF_NOFERRY"] != nil)
    }

    /// The installed app keeps its index in Application Support; another bundle id (a development copy) has a folder of its own,
    /// and a copy run for development (RF_NOFERRY) keeps it in the temporary folder, so none of them touches the real index.
    static func defaultDir(bundleID: String?, development: Bool) -> URL {
        let id = bundleID ?? "com.rustyfiles.mac"
        if development {
            return FileManager.default.temporaryDirectory.appendingPathComponent("rustyfiles-index-\(id)", isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("rustyfiles", isDirectory: true)
        return support.appendingPathComponent(id == "com.rustyfiles.mac" ? "index" : "index-\(id)", isDirectory: true)
    }

    private(set) var handle: IndexHandle?
    private var watcher: IndexWatcher?
    private var starting = false
    private var buildTimer: Timer?
    /// Counts the times the index was turned off: a start that began before one must not bring the index back.
    private var epoch = 0
    /// A start was asked for while one was under way: it runs again when that one ends.
    private var restartAfter = false
    /// The files of an index turned off are deleted in the background; a start waits for that.
    private var clearTask: Task<Void, Never>?

    /// The real path of `path` (links resolved, "/tmp" as "/private/tmp"): what file events and the index name. Foundation's
    /// `resolvingSymlinksInPath` turns "/private/var" back into "/var", which is not what the file system reports.
    nonisolated static func realPath(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return path }
        defer { free(r) }
        return String(cString: r)
    }

    var enabled: Bool { AppSettings.indexEnabled }

    /// A scan has finished (or was loaded) and the index can answer.
    var ready: Bool { handle?.stats().phase == "ready" }

    var building: Bool { handle?.stats().phase == "building" || starting }

    private init() {
        NotificationCenter.default.addObserver(forName: .rfSettingsChanged, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { IndexService.shared.settingChanged(AppSettings.changedKey(note)) }
        }
    }

    private func settingChanged(_ key: String) {
        guard ["indexEnabled", "indexFolders", "indexSkipDeps"].contains(key) else { return }
        if !enabled {
            stop(deleteFiles: true)
        } else if handle != nil || starting {
            // the folders or the skipped names changed: what the index covers is read again
            start(force: true)
        }
        NotificationCenter.default.post(name: .rfIndexChanged, object: nil)
    }

    /// The configuration for the settings: real paths (the file events name those), the folders macOS keeps to
    /// itself left out, and ~/Library not read while the home folder is a root.
    func config() -> IndexConfig {
        let home = Self.realPath(FileManager.default.homeDirectoryForCurrentUser.path)
        var roots: [String] = []
        for f in AppSettings.indexFolders {
            let p = Self.realPath(f)
            if FileManager.default.fileExists(atPath: p) { roots.append(p) }
        }
        var excludes: [String] = []
        if roots.contains(home), !roots.contains(home + "/Library") { excludes.append(home + "/Library") }
        // one folder inside another is read once (unless the outer one leaves it out)
        roots = indexNormalizeRoots(roots: roots, excludes: excludes)
        return IndexConfig(roots: roots, excludes: excludes, skipNames: AppSettings.indexSkipDeps ? Self.skipNames : [], journal: IndexWatcher.journalID(roots))
    }

    /// Opens the index, makes it cover the settings' folders (a scan in the background when it does not yet) and
    /// follows the folders' changes. First use starts it; later calls do nothing unless the settings changed.
    func start(force: Bool = false) {
        guard enabled else { return }
        if starting {
            if force { restartAfter = true }
            return
        }
        guard force || handle == nil || watcher == nil && !config().roots.isEmpty else { return }
        starting = true
        let dir = Self.storeDir
        let existing = handle
        let mine = epoch
        let pendingClear = clearTask
        Task.detached(priority: .utility) {
            await pendingClear?.value
            let h = existing ?? IndexHandle.open(dir: dir.path)
            let cfg = await MainActor.run { IndexService.shared.config() }
            let since = h.stats().checkpoint
            let sameJournal = h.stats().journal == cfg.journal
            // the id to continue from: the saved checkpoint when the same journal is still there, else now
            let now = IndexWatcher.currentEventID()
            let scanning = !cfg.roots.isEmpty && h.configure(cfg: cfg, eventId: now)
            await MainActor.run {
                let s = IndexService.shared
                // turned off while this was starting: nothing is kept
                guard s.epoch == mine, s.enabled else {
                    s.starting = false
                    let before = s.clearTask
                    s.clearTask = Task.detached {
                        await before?.value
                        h.clear()
                    }
                    if s.restartAfter, s.enabled {
                        s.restartAfter = false
                        s.start(force: true)
                    }
                    return
                }
                s.handle = h
                s.starting = false
                s.watcher?.invalidate()
                s.watcher = nil
                if !cfg.roots.isEmpty {
                    // a scan reads folders while changes arrive: the feed starts at the id the scan began at, so none is lost
                    let from = scanning ? now : (sameJournal && since > 0 ? since : UInt64.max)
                    s.watcher = IndexWatcher(handle: h, roots: cfg.roots, since: from, skip: IndexService.skipFilter(cfg)) {
                        NotificationCenter.default.post(name: .rfIndexChanged, object: nil)
                    }
                }
                s.watchBuild()
                NotificationCenter.default.post(name: .rfIndexChanged, object: nil)
                if s.restartAfter {
                    s.restartAfter = false
                    s.start(force: true)
                }
            }
        }
    }

    /// Whether a change at `path` is worth reporting to the index (cheap checks only; the core checks again).
    nonisolated static func skipFilter(_ cfg: IndexConfig) -> @Sendable (String) -> Bool {
        let roots = cfg.roots.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let excludes = cfg.excludes.map { $0 + "/" }
        let names = cfg.skipNames.map { "/" + $0 + "/" }
        return { path in
            let p = path.hasSuffix("/") ? path : path + "/"
            // what is left out is judged inside the most specific index folder that holds the path
            guard let root = roots.filter({ p.hasPrefix($0) }).max(by: { $0.count < $1.count }) else { return false }
            if excludes.contains(where: { p.hasPrefix($0) && $0.count > root.count && $0.hasPrefix(root) }) { return true }
            let below = p.dropFirst(root.count - 1)
            return names.contains { below.contains($0) }
        }
    }

    /// Starts the index at launch when it was built before (so it keeps up with changes); a first build waits for first use.
    func startIfBuilt() {
        guard enabled, ProcessInfo.processInfo.environment["RF_NOFERRY"] == nil else { return }
        if FileManager.default.fileExists(atPath: Self.storeDir.appendingPathComponent("index.base").path) { start() }
    }

    /// Turns the index off: nothing is watched, held or kept (the files are deleted).
    func stop(deleteFiles: Bool) {
        epoch += 1
        restartAfter = false
        watcher?.invalidate()
        watcher = nil
        buildTimer?.invalidate()
        buildTimer = nil
        // emptying the index can wait for a long refresh to stop: not on the main thread
        if deleteFiles, let h = handle {
            let before = clearTask
            clearTask = Task.detached {
                await before?.value
                h.clear()
            }
        }
        handle = nil
        // (a start under way ends by itself: it sees it was turned off and clears what it opened)
    }

    func rebuild() {
        guard let handle else { return start() }
        handle.rebuild(eventId: IndexWatcher.currentEventID())
        watchBuild()
        NotificationCenter.default.post(name: .rfIndexChanged, object: nil)
    }

    /// While a scan runs, the Settings page and the status are told once a second how far it is.
    private func watchBuild() {
        buildTimer?.invalidate()
        guard handle?.stats().phase == "building" else {
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "indexStatus"])
            return
        }
        buildTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let s = IndexService.shared
                NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "indexStatus"])
                if s.handle?.stats().phase != "building" {
                    s.buildTimer?.invalidate()
                    s.buildTimer = nil
                    NotificationCenter.default.post(name: .rfIndexChanged, object: nil)
                }
            }
        }
    }

    // MARK: questions

    /// Whether a search of `folder` can be answered by the index (it is ready and holds the folder).
    func canServe(_ folder: URL) -> Bool {
        guard enabled, let handle, handle.stats().phase == "ready" else { return false }
        return handle.covers(path: Self.realPath(folder.path))
    }

    func parseContext() -> IndexParseContext {
        IndexParseContext(now: Int64(Date().timeIntervalSince1970), tzOffset: Int32(TimeZone.current.secondsFromGMT()), decimalSizes: AppSettings.decimalSizes)
    }

    /// `text` read as a query (no index needed).
    func parse(_ text: String) -> IndexQuery { indexParse(text: text, ctx: parseContext()) }

    func searchOptions(scope: URL?, subfolders: Bool = true, hidden: Bool = false, matchCase: Bool = false, limit: Int = 50, fuzzy: Bool = true, kind: String? = nil, exts: [String] = []) -> IndexSearchOptions {
        IndexSearchOptions(scope: scope.map { Self.realPath($0.path) }, subfolders: subfolders, includeHidden: hidden, caseSensitive: matchCase, limit: UInt32(limit), fuzzy: fuzzy, kind: kind, exts: exts)
    }

    private let queue = DispatchQueue(label: "rf-index-search", qos: .userInitiated, attributes: .concurrent)
    private var sequence = 0

    /// Searches off the main thread; `done` runs on the main thread, and not at all when a later search was asked for
    /// with the same `channel` before this one ended.
    func search(_ text: String, channel: String = "default", options: IndexSearchOptions, done: @escaping @MainActor (IndexAnswer) -> Void) {
        guard let handle else { return }
        sequence += 1
        let mine = sequence
        latest[channel] = mine
        let ctx = parseContext()
        queue.async {
            let a = handle.searchText(text: text, ctx: ctx, opts: options)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard IndexService.shared.latest[channel] == mine else { return }
                    done(a)
                }
            }
        }
    }

    private var latest: [String: Int] = [:]

    /// The files changed in the last `days` days, newest first (paths).
    func recentPaths(days: Int = 7, limit: Int = 1500) -> [String] {
        guard let handle else { return [] }
        return handle.recentFiles(since: Int64(Date().addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970), limit: UInt32(limit)).map(\.path)
    }

    /// A result was opened: it ranks higher next time.
    func recordUse(_ url: URL) {
        guard let handle else { return }
        let p = Self.realPath(url.path)
        queue.async { handle.recordUse(path: p) }
    }

    /// The resident memory of the app, for the report in Settings and the self-test.
    static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
        }
        return r == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }
}

/// The folder-change feed (FSEvents) of the folders the index covers. Changes are gathered for a moment and handed to
/// the core as folders to read again; nothing runs while nothing changes.
final class IndexWatcher: @unchecked Sendable {
    private let handle: IndexHandle
    private let queue = DispatchQueue(label: "rf-index-events", qos: .utility)
    private var stream: FSEventStreamRef?
    private var shallow = Set<String>()
    private var deep = Set<String>()
    private var lastID: UInt64 = 0
    private var scheduled = false
    private let skip: @Sendable (String) -> Bool
    private let changed: @Sendable () -> Void
    private var lastGeneration: UInt64

    init(handle: IndexHandle, roots: [String], since: UInt64, skip: @escaping @Sendable (String) -> Bool, changed: @escaping @Sendable () -> Void) {
        self.handle = handle
        self.skip = skip
        self.changed = changed
        lastGeneration = handle.stats().generation
        // the stream holds the watcher while it runs (a callback in flight never meets a freed one); `invalidate` lets go
        var ctx = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                if let info { _ = Unmanaged<IndexWatcher>.fromOpaque(info).retain() }
                return info
            },
            release: { info in
                if let info { Unmanaged<IndexWatcher>.fromOpaque(info).release() }
            }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            let me = Unmanaged<IndexWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            for i in 0..<count {
                me.take(list[i], flags: flags[i], id: ids[i])
            }
            me.schedule()
        }
        stream = FSEventStreamCreate(nil, callback, &ctx, roots as CFArray, since, 1.0, FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }


    static func currentEventID() -> UInt64 { FSEventsGetCurrentEventId() }

    /// Names the file-event journal of each root's volume: a different one means events were lost (a restore, an erased
    /// disk) and the index is read again instead of continued.
    static func journalID(_ roots: [String]) -> String {
        roots.map { path -> String in
            var st = stat()
            guard stat(path, &st) == 0, let uuid = FSEventsCopyUUIDForDevice(st.st_dev), let s = CFUUIDCreateString(nil, uuid) else { return "-" }
            return s as String
        }.joined(separator: ",")
    }

    private func take(_ path: String, flags: FSEventStreamEventFlags, id: FSEventStreamEventId) {
        lastID = max(lastID, id)
        if skip(path) { return }
        let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
        if flags & lost != 0 { deep.insert(path) } else { shallow.insert(path) }
    }

    /// Ends the feed: after this returns no callback runs or will run, and the watcher can go.
    func invalidate() {
        queue.sync {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            shallow.removeAll()
            deep.removeAll()
        }
    }

    /// Waits for the burst to end (a second of quiet is not needed: a short wait gathers what comes together).
    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.flush() }
    }

    private func flush() {
        scheduled = false
        let s = Array(shallow), d = Array(deep)
        shallow.removeAll()
        deep.removeAll()
        guard !s.isEmpty || !d.isEmpty else { return }
        // the event id is saved with the last call: a crash between the two replays the rescan
        if !d.isEmpty { handle.refresh(paths: d, deep: true, eventId: s.isEmpty ? lastID : 0) }
        if !s.isEmpty { handle.refresh(paths: s, deep: false, eventId: lastID) }
        let g = handle.stats().generation
        if g != lastGeneration {
            lastGeneration = g
            DispatchQueue.main.async { [changed] in changed() }
        }
    }
}
