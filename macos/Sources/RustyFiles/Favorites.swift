import AppKit

// MARK: - the favorites model (pure: no disk, no UI, so the self-test can drive it)

/// The colours a favorite can carry: Finder's tag colours, so a colour means the same thing in
/// both. In the sidebar they colour the favorite's icon, which makes them colour labels.
enum FavColor: String, CaseIterable {
    case red, orange, yellow, green, blue, purple, gray

    var title: String {
        switch self {
        case .red: String(localized: "Red")
        case .orange: String(localized: "Orange")
        case .yellow: String(localized: "Yellow")
        case .green: String(localized: "Green")
        case .blue: String(localized: "Blue")
        case .purple: String(localized: "Purple")
        case .gray: String(localized: "Gray")
        }
    }

    var color: NSColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .gray: .systemGray
        }
    }
}

/// A named group of favorites in the sidebar. The first group, "Pinned", is not stored: it is
/// the place favorites live in until moved (`FavGroup.defaultID`), and it cannot be renamed or
/// deleted. A deleted group stays as a tombstone so the deletion reaches the other Macs.
struct FavGroup: Codable, Equatable {
    static let defaultID = "default"

    var id: String
    var name: String
    var order: Double
    var stamp: Double
    var deleted = false
}

/// One favorite folder. `path` is the home folder written as "~", so the same favorite is the
/// same favorite on a Mac whose user has another name; `stamp` is when it last changed (the
/// newer one wins when two Macs disagree); `deleted` marks a tombstone.
struct Favorite: Codable, Equatable {
    var path: String
    var group: String
    var order: Double
    var color: String?
    var stamp: Double
    var deleted = false
}

struct FavoritesData: Codable, Equatable {
    var groups: [FavGroup] = []
    var items: [Favorite] = []

    init(groups: [FavGroup] = [], items: [Favorite] = []) {
        self.groups = groups
        self.items = items
    }

    // a file that lacks one of the lists (a hand-made one) still reads
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        groups = try c.decodeIfPresent([FavGroup].self, forKey: .groups) ?? []
        items = try c.decodeIfPresent([Favorite].self, forKey: .items) ?? []
    }

    private enum Keys: String, CodingKey { case groups, items }

    // MARK: reading

    /// The group an item is shown in: its own, or the default one when its group is gone.
    func effectiveGroup(_ f: Favorite) -> String {
        f.group == FavGroup.defaultID || groups.contains { $0.id == f.group && !$0.deleted } ? f.group : FavGroup.defaultID
    }

    /// The named groups that exist, in their order.
    var liveGroups: [FavGroup] {
        groups.filter { !$0.deleted }.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    }

    /// The favorites shown in group `id`, in their order.
    func live(in id: String) -> [Favorite] {
        items.filter { !$0.deleted && effectiveGroup($0) == id }.sorted { ($0.order, $0.path) < ($1.order, $1.path) }
    }

    /// Every favorite in the order the sidebar shows them: the default group, then each named one.
    var ordered: [Favorite] {
        ([FavGroup.defaultID] + liveGroups.map(\.id)).flatMap { live(in: $0) }
    }

    func favorite(_ key: String) -> Favorite? { items.first { $0.path == key && !$0.deleted } }

    // MARK: changing (`stamp`: when, for the other Macs to compare)

    /// A change is stamped with the time, but never earlier than the record it changes: a Mac whose
    /// clock runs slow can't have its newer edit lose to an older one (Lamport-style).
    private static func later(_ stamp: Double, than previous: Double) -> Double { max(stamp, previous + 0.001) }

    private func nextOrder(in group: String) -> Double { (live(in: group).last?.order ?? 0) + 1 }

    /// A favorite, at the end of `group`; one that was removed before comes back.
    mutating func pin(_ key: String, group: String = FavGroup.defaultID, at stamp: Double) {
        guard favorite(key) == nil else { return }
        let target = groups.contains { $0.id == group && !$0.deleted } ? group : FavGroup.defaultID
        let order = nextOrder(in: target)
        if let i = items.firstIndex(where: { $0.path == key }) {
            items[i] = Favorite(path: key, group: target, order: order, color: nil, stamp: Self.later(stamp, than: items[i].stamp))
        } else {
            items.append(Favorite(path: key, group: target, order: order, color: nil, stamp: stamp))
        }
    }

    mutating func unpin(_ key: String, at stamp: Double) {
        guard let i = items.firstIndex(where: { $0.path == key && !$0.deleted }) else { return }
        items[i].deleted = true
        items[i].stamp = Self.later(stamp, than: items[i].stamp)
    }

    mutating func setColor(_ key: String, _ color: FavColor?, at stamp: Double) {
        guard let i = items.firstIndex(where: { $0.path == key && !$0.deleted }) else { return }
        items[i].color = color?.rawValue
        items[i].stamp = Self.later(stamp, than: items[i].stamp)
    }

    /// A sort key between `prev` and `next` (either end may be open).
    private static func between(_ prev: Double?, _ next: Double?) -> Double {
        switch (prev, next) {
        case (nil, nil): 1
        case (nil, let n?): n - 1
        case (let p?, nil): p + 1
        case (let p?, let n?): (p + n) / 2
        }
    }

    /// `key` goes into `group`, before the favorite `target` (nil: at the end).
    mutating func move(_ key: String, to group: String, before target: String?, at stamp: Double) {
        guard let i = items.firstIndex(where: { $0.path == key && !$0.deleted }),
            group == FavGroup.defaultID || groups.contains(where: { $0.id == group && !$0.deleted })
        else { return }
        var siblings = live(in: group).filter { $0.path != key }
        var order: Double
        if let target, let t = siblings.firstIndex(where: { $0.path == target }) {
            // orders that halve down to nothing, or collide, are written out again as 1, 2, 3…
            if t > 0, siblings[t].order - siblings[t - 1].order < 1e-6 {
                for (n, s) in siblings.enumerated() {
                    guard let j = items.firstIndex(where: { $0.path == s.path }) else { continue }
                    items[j].order = Double(n + 1)
                    items[j].stamp = Self.later(stamp, than: items[j].stamp)
                }
                siblings = live(in: group).filter { $0.path != key }
            }
            order = Self.between(t > 0 ? siblings[t - 1].order : nil, siblings[t].order)
        } else {
            order = (siblings.last?.order ?? 0) + 1
        }
        items[i].group = group
        items[i].order = order
        items[i].stamp = Self.later(stamp, than: items[i].stamp)
    }

    /// A new group at the end; returns its id.
    @discardableResult
    mutating func addGroup(_ name: String, at stamp: Double, id: String = UUID().uuidString) -> String {
        let order = (liveGroups.last?.order ?? 0) + 1
        groups.append(FavGroup(id: id, name: name, order: order, stamp: stamp))
        return id
    }

    mutating func renameGroup(_ id: String, to name: String, at stamp: Double) {
        guard let i = groups.firstIndex(where: { $0.id == id && !$0.deleted }) else { return }
        groups[i].name = name
        groups[i].stamp = Self.later(stamp, than: groups[i].stamp)
    }

    /// The group goes; its favorites move on to the default group, in their order, after the
    /// ones that are there.
    mutating func deleteGroup(_ id: String, at stamp: Double) {
        guard let g = groups.firstIndex(where: { $0.id == id && !$0.deleted }) else { return }
        for f in live(in: id) { move(f.path, to: FavGroup.defaultID, before: nil, at: stamp) }
        groups[g].deleted = true
        groups[g].stamp = Self.later(stamp, than: groups[g].stamp)
    }

    /// Group `id` goes before group `target` (nil: last).
    mutating func moveGroup(_ id: String, before target: String?, at stamp: Double) {
        guard let i = groups.firstIndex(where: { $0.id == id && !$0.deleted }) else { return }
        var others = liveGroups.filter { $0.id != id }
        if let target, let t = others.firstIndex(where: { $0.id == target }) {
            // two Macs that each made a group give them the same order: written out again as 1, 2, 3…
            if t > 0, others[t].order - others[t - 1].order < 1e-6 {
                for (n, g) in others.enumerated() {
                    guard let j = groups.firstIndex(where: { $0.id == g.id }) else { continue }
                    groups[j].order = Double(n + 1)
                    groups[j].stamp = Self.later(stamp, than: groups[j].stamp)
                }
                others = liveGroups.filter { $0.id != id }
            }
            groups[i].order = Self.between(t > 0 ? others[t - 1].order : nil, others[t].order)
        } else {
            groups[i].order = (others.last?.order ?? 0) + 1
        }
        groups[i].stamp = Self.later(stamp, than: groups[i].stamp)
    }

    // MARK: merging two copies (this Mac's and the file's)

    /// The newer change of each favorite and group wins. Equal stamps (the first time two Macs
    /// meet, both migrated at stamp 0) pick the same side on both Macs, so they converge.
    func merged(with other: FavoritesData) -> FavoritesData {
        func pick<T>(_ a: T, _ b: T, _ stamp: (T) -> Double, _ tie: (T) -> String) -> T {
            if stamp(a) != stamp(b) { return stamp(a) > stamp(b) ? a : b }
            return tie(a) >= tie(b) ? a : b
        }
        var items: [String: Favorite] = [:]
        for f in self.items + other.items {
            items[f.path] = items[f.path].map { pick($0, f, \.stamp) { "\($0.group)|\($0.order)|\($0.color ?? "")|\($0.deleted)" } } ?? f
        }
        var groups: [String: FavGroup] = [:]
        for g in self.groups + other.groups {
            groups[g.id] = groups[g.id].map { pick($0, g, \.stamp) { "\($0.name)|\($0.order)|\($0.deleted)" } } ?? g
        }
        return FavoritesData(groups: Array(groups.values), items: Array(items.values)).normalized
    }

    /// Sorted, so two copies with the same content are equal and a written file is stable.
    var normalized: FavoritesData {
        FavoritesData(groups: groups.sorted { $0.id < $1.id }, items: items.sorted { $0.path < $1.path })
    }

    /// Without deletions older than `cutoff` (every Mac has heard of them by then).
    func pruned(before cutoff: Double) -> FavoritesData {
        FavoritesData(groups: groups.filter { !($0.deleted && $0.stamp < cutoff) }, items: items.filter { !($0.deleted && $0.stamp < cutoff) })
    }
}

/// A path as it is kept in the favorites: the home folder as "~".
enum FavPath {
    static func key(_ url: URL, home: String = NSHomeDirectory()) -> String {
        let p = url.standardizedFileURL.path
        if p == home { return "~" }
        return p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
    }

    static func url(_ key: String, home: String = NSHomeDirectory()) -> URL {
        if key == "~" { return URL(fileURLWithPath: home) }
        return URL(fileURLWithPath: key.hasPrefix("~/") ? home + key.dropFirst() : key)
    }
}

// MARK: - the favorites kept on this Mac

/// The favorites of this Mac, in the user defaults (`favorites`, as JSON). The first start after
/// the groups came reads the old flat list of pinned folders (`pinned`) into the default group,
/// in its order. Everything that changes them posts `rfPinsChanged` (the sidebar and Home
/// listen); a change that came from the iCloud file says so (`["sync": true]`).
@MainActor
final class FavoritesStore {
    static let shared = FavoritesStore(defaults: .standard)

    private let defaults: UserDefaults
    let home: String
    /// The clock the changes are stamped with (the self-test moves it).
    var now: () -> Double = { Date().timeIntervalSince1970 }
    private(set) var data: FavoritesData

    private static let key = "favorites"
    private static let collapsedKey = "favoritesCollapsed"

    init(defaults: UserDefaults, home: String = NSHomeDirectory(), usualPlaces: [URL]? = nil) {
        self.defaults = defaults
        self.home = home
        if let json = defaults.data(forKey: Self.key), let saved = try? JSONDecoder().decode(FavoritesData.self, from: json) {
            data = saved
            return
        }
        // the old list (or, on a first start, the usual places) into the default group
        let urls = defaults.stringArray(forKey: "pinned")?.map { URL(fileURLWithPath: $0) } ?? usualPlaces ?? Self.usualPlaces()
        var migrated = FavoritesData()
        for u in urls { migrated.pin(FavPath.key(u, home: home), at: 0) }
        data = migrated
        save()
    }

    static func usualPlaces() -> [URL] {
        let fm = FileManager.default
        let dirs: [FileManager.SearchPathDirectory] = [.desktopDirectory, .downloadsDirectory, .documentDirectory, .picturesDirectory, .musicDirectory, .moviesDirectory]
        return dirs.compactMap { fm.urls(for: $0, in: .userDomainMask).first }.filter { fm.fileExists(atPath: $0.path) }
    }

    private func save() {
        if let json = try? JSONEncoder().encode(data) { defaults.set(json, forKey: Self.key) }
    }

    /// Takes a change: kept, and announced unless it came from the sync.
    private func apply(_ new: FavoritesData, fromSync: Bool = false) {
        guard new != data else { return }
        data = new
        save()
        NotificationCenter.default.post(name: .rfPinsChanged, object: nil, userInfo: fromSync ? ["sync": true] : nil)
    }

    private func change(_ edit: (inout FavoritesData, Double) -> Void) {
        var copy = data
        edit(&copy, now())
        apply(copy)
    }

    /// What the file's merge produced.
    func replace(with merged: FavoritesData) { apply(merged, fromSync: true) }

    // MARK: reading

    func key(_ url: URL) -> String { FavPath.key(url, home: home) }
    func url(_ key: String) -> URL { FavPath.url(key, home: home) }

    /// Every favorite's folder, in the order the sidebar shows them.
    var urls: [URL] { data.ordered.map { url($0.path) } }

    func isPinned(_ url: URL) -> Bool { data.favorite(key(url)) != nil }

    func color(of url: URL) -> FavColor? { data.favorite(key(url))?.color.flatMap(FavColor.init(rawValue:)) }

    /// The sidebar's blocks: the default group first (`group` nil), then the named ones.
    struct Block {
        let group: FavGroup?
        let urls: [URL]
    }

    var blocks: [Block] {
        [Block(group: nil, urls: data.live(in: FavGroup.defaultID).map { url($0.path) })]
            + data.liveGroups.map { g in Block(group: g, urls: data.live(in: g.id).map { url($0.path) }) }
    }

    func groupID(of url: URL) -> String? { data.favorite(key(url)).map { data.effectiveGroup($0) } }

    // MARK: changing

    func pin(_ url: URL, group: String = FavGroup.defaultID) { change { $0.pin(key(url), group: group, at: $1) } }
    func unpin(_ url: URL) { change { $0.unpin(key(url), at: $1) } }
    func setColor(_ url: URL, _ color: FavColor?) { change { $0.setColor(key(url), color, at: $1) } }

    func move(_ url: URL, to group: String, before target: URL?) {
        change { $0.move(key(url), to: group, before: target.map(key), at: $1) }
    }

    /// Up (-1) or down (1) one place in its group.
    func nudge(_ url: URL, by step: Int) {
        guard let f = data.favorite(key(url)) else { return }
        let g = data.effectiveGroup(f)
        let list = data.live(in: g).map(\.path)
        guard let i = list.firstIndex(of: f.path), list.indices.contains(i + step) else { return }
        // down: before the one after the next (or last); up: before the previous one
        let before: String? = step < 0 ? list[i - 1] : (i + 2 < list.count ? list[i + 2] : nil)
        change { $0.move(f.path, to: g, before: before, at: $1) }
    }

    @discardableResult
    func addGroup(_ name: String) -> String {
        var id = ""
        change { id = $0.addGroup(name, at: $1) }
        return id
    }

    func renameGroup(_ id: String, to name: String) { change { $0.renameGroup(id, to: name, at: $1) } }

    func deleteGroup(_ id: String) {
        var collapsed = collapsedGroups
        if collapsed.remove(id) != nil { defaults.set(Array(collapsed), forKey: Self.collapsedKey) }
        change { $0.deleteGroup(id, at: $1) }
    }

    func moveGroup(_ id: String, before target: String?) { change { $0.moveGroup(id, before: target, at: $1) } }

    /// Up (-1) or down (1) one place among the groups.
    func nudgeGroup(_ id: String, by step: Int) {
        let list = data.liveGroups.map(\.id)
        guard let i = list.firstIndex(of: id), list.indices.contains(i + step) else { return }
        moveGroup(id, before: step < 0 ? list[i - 1] : (i + 2 < list.count ? list[i + 2] : nil))
    }

    // MARK: folded groups (a thing of this Mac: not synced)

    private var collapsedGroups: Set<String> { Set(defaults.stringArray(forKey: Self.collapsedKey) ?? []) }

    func isCollapsed(_ id: String) -> Bool { collapsedGroups.contains(id) }

    func toggleCollapsed(_ id: String) {
        var s = collapsedGroups
        if s.contains(id) { s.remove(id) } else { s.insert(id) }
        defaults.set(Array(s), forKey: Self.collapsedKey)
        NotificationCenter.default.post(name: .rfPinsChanged, object: nil, userInfo: ["sync": true])
    }
}

// MARK: - the same favorites in iCloud Drive

/// Keeps `favorites.json` in a folder of iCloud Drive in step with the favorites of this Mac
/// (Settings › Appearance › Sync favorites with iCloud Drive). The folder is a plain one under
/// ~/Library/Mobile Documents/com~apple~CloudDocs, so no iCloud entitlement is needed. The two
/// copies are merged (the newer change of each favorite wins); the file being missing,
/// unreadable or not yet downloaded never removes anything here, and a file that can't be
/// read is left as it is.
@MainActor
final class FavoritesSync {
    static let shared = FavoritesSync(store: .shared, folder: defaultFolder)

    /// RF_FAVORITES_DIR (development) points the sync at a scratch folder, so a test run never
    /// writes into the real iCloud Drive.
    static var defaultFolder: URL {
        if let dir = ProcessInfo.processInfo.environment["RF_FAVORITES_DIR"] { return URL(fileURLWithPath: dir) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/rustyfiles")
    }

    enum Outcome: Equatable {
        /// Merged; whether this Mac's favorites changed and whether the file did.
        case merged(local: Bool, file: Bool)
        /// iCloud Drive is not there (signed out or off for this Mac).
        case noICloud
        /// The file is still being downloaded by iCloud.
        case downloading
        /// The file is there but isn't a favorites file; nothing was touched.
        case unreadable
        case failed(String)
    }

    /// What reading the file found (read off the main thread, merged on it).
    enum Remote: Sendable {
        case missing
        case data(FavoritesData)
        case noICloud, downloading, unreadable
        case failed(String)
    }

    /// Whether the file's contents are on this Mac. iCloud can keep a file only in the cloud
    /// under its real name ("dataless"): reading it would wait for the download, so it is asked
    /// for instead and the file's change says when it came. Anything not in iCloud is current.
    nonisolated static let iCloudHasContents: @Sendable (URL) -> Bool = { url in
        guard let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus else { return true }
        return status == .current
    }

    private let store: FavoritesStore
    private let folder: URL
    /// The check for a file that is only in the cloud (the self-test swaps it).
    private let hasContents: @Sendable (URL) -> Bool
    private var watcher: DirectoryWatcher?
    /// The file itself (its contents changing in place leaves the folder alone); a file that is
    /// replaced is a new one, so this is made again after every round.
    private var fileWatcher: DirectoryWatcher?
    private var watching = false
    private var observer: NSObjectProtocol?
    private var pending: DispatchWorkItem?
    /// A round is under way (asked for again while it runs: one more follows) and who waits for it.
    private var busy = false
    private var rerun = false
    /// Counts the times sync was stopped: a round that began before is dropped when it comes back.
    private var epoch = 0
    private var waiting: [(Outcome) -> Void] = []
    /// How the last sync ended (Settings shows it).
    private(set) var last: Outcome?

    init(store: FavoritesStore, folder: URL, hasContents: @escaping @Sendable (URL) -> Bool = FavoritesSync.iCloudHasContents) {
        self.store = store
        self.folder = folder
        self.hasContents = hasContents
    }

    var file: URL { folder.appendingPathComponent("favorites.json") }

    /// One round: the file is read and decoded off the main thread; then, here, merged with this
    /// Mac's favorites, this Mac's side kept, and the file written when it differs. `done` hears how it ended.
    func sync(then done: ((Outcome) -> Void)? = nil) {
        if let done { waiting.append(done) }
        guard !busy else {
            rerun = true
            return
        }
        busy = true
        let (folder, file, hasContents, began) = (folder, file, hasContents, epoch)
        DispatchQueue.global(qos: .utility).async {
            let remote = Self.read(folder: folder, file: file, hasContents: hasContents)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(remote, began: began) } }
        }
    }

    /// Opening a watcher on the file can wait for iCloud (the file may be only in the cloud), so it is opened off the main thread.
    private final class WatcherBox: @unchecked Sendable { var watcher: DirectoryWatcher? }

    private func watchFile() {
        let (file, began) = (file, epoch)
        let box = WatcherBox()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            box.watcher = DirectoryWatcher(url: file) { self?.sync() }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // (sync turned off meanwhile: the watcher is let go)
                    if let self, self.watching, self.epoch == began { self.fileWatcher = box.watcher }
                }
            }
        }
    }

    private func finish(_ remote: Remote, began: Int) {
        busy = false
        // sync was turned off while the file was being read: no merge, no write, no further round
        guard began == epoch else {
            let callbacks = waiting
            waiting = []
            for callback in callbacks { callback(last ?? .failed("stopped")) }
            if rerun, watching {
                rerun = false
                sync()
            }
            return
        }
        let outcome = merge(remote)
        let changed = outcome != last
        last = outcome
        if watching { watchFile() }
        // Settings shows how the last round went
        if changed { NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "favoritesSyncStatus"]) }
        let callbacks = waiting
        waiting = []
        for callback in callbacks { callback(outcome) }
        if rerun {
            rerun = false
            sync()
        }
    }

    /// Looks at the folder and the file; never waits for iCloud (see `iCloudHasContents`).
    nonisolated static func read(folder: URL, file: URL, hasContents: @Sendable (URL) -> Bool) -> Remote {
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) {
            // the folder is made inside iCloud Drive, never the drive itself
            guard fm.fileExists(atPath: folder.deletingLastPathComponent().path) else { return .noICloud }
            do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return .failed(error.localizedDescription) }
        }
        if fm.fileExists(atPath: file.path) {
            guard hasContents(file) else {
                try? fm.startDownloadingUbiquitousItem(at: file)
                return .downloading
            }
            guard let bytes = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(FavoritesData.self, from: bytes) else { return .unreadable }
            return .data(decoded)
        }
        // (older macOS keeps an evicted file as a hidden placeholder; a new file beside it would make a conflict copy)
        let placeholder = folder.appendingPathComponent(".favorites.json.icloud")
        if fm.fileExists(atPath: placeholder.path) {
            try? fm.startDownloadingUbiquitousItem(at: file)
            return .downloading
        }
        return .missing
    }

    private func merge(_ remote: Remote) -> Outcome {
        let theirs: FavoritesData?
        switch remote {
        case .noICloud: return .noICloud
        case .downloading: return .downloading
        case .unreadable: return .unreadable
        case .failed(let why): return .failed(why)
        case .missing: theirs = nil
        case .data(let d): theirs = d
        }
        let merged = theirs.map { store.data.merged(with: $0) } ?? store.data.normalized
        // Whether to write is settled by the merge. Deletions nobody can still be waiting for are
        // dropped only when the file is written anyway: two Macs whose clocks differ would
        // otherwise each "change" it back and forth.
        let writing = theirs?.normalized != merged
        let result = writing ? merged.pruned(before: store.now() - 90 * 86_400) : merged
        let localChanged = result != store.data.normalized
        if localChanged { store.replace(with: result) }
        if writing {
            do {
                let json = JSONEncoder()
                json.outputFormatting = [.prettyPrinted, .sortedKeys]
                try json.encode(result).write(to: file, options: .atomic)
            } catch { return .failed(error.localizedDescription) }
        }
        return .merged(local: localChanged, file: writing)
    }

    /// At the start: sync when the setting is on, and follow the setting from then on. A
    /// development copy (RF_NOFERRY) syncs only into RF_FAVORITES_DIR, never the real iCloud Drive.
    func launch() {
        let env = ProcessInfo.processInfo.environment
        guard env["RF_NOFERRY"] == nil || env["RF_FAVORITES_DIR"] != nil else { return }
        startIfEnabled()
        NotificationCenter.default.addObserver(forName: .rfSettingsChanged, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                if AppSettings.changedKey(note) == "syncFavorites" { self?.startIfEnabled() }
            }
        }
    }

    /// Sync is on (Settings): a round now, then again when this Mac's favorites change or the
    /// file changes under us (the other Mac's edit arriving).
    func startIfEnabled() {
        stop()
        guard AppSettings.syncFavorites else { return }
        watching = true
        sync()
        watcher = DirectoryWatcher(url: folder) { [weak self] in self?.sync() }
        observer = NotificationCenter.default.addObserver(forName: .rfPinsChanged, object: nil, queue: .main) { [weak self] note in
            // (what the sync itself changed, and folding a group, are not news for the file)
            guard note.userInfo?["sync"] == nil else { return }
            MainActor.assumeIsolated { self?.schedule() }
        }
    }

    func stop() {
        epoch += 1
        rerun = false
        watcher = nil
        fileWatcher = nil
        watching = false
        pending?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// A little later, so a run of changes (a drag, a rename) writes the file once.
    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { _ = self?.sync() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// The line Settings shows under the switch.
    var status: String {
        switch last {
        case nil: String(localized: "Not synced yet")
        case .merged: String(localized: "Up to date")
        case .noICloud: String(localized: "iCloud Drive isn’t available on this Mac")
        case .downloading: String(localized: "iCloud is still downloading the file")
        case .unreadable: String(localized: "The file in iCloud Drive can’t be read; this Mac’s favorites are kept as they are")
        case .failed(let why): String(localized: "Sync failed: \(why)")
        }
    }
}

// MARK: - development

extension FavoritesStore {
    /// Development aid (RF_DEMO_FAVORITES=<folder>): this copy's favorites become a demo set in
    /// that folder: two groups, colours, a folder of another Mac that isn't here. The usual
    /// places stay where they were.
    func demo(in root: URL) {
        let fm = FileManager.default
        func folder(_ name: String) -> URL {
            let u = root.appendingPathComponent(name)
            try? fm.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        var d = FavoritesData()
        for u in Self.usualPlaces().prefix(3) { d.pin(FavPath.key(u, home: home), at: 1) }
        let work = d.addGroup("Work", at: 1, id: "demo-work")
        let photos = d.addGroup("Photos and scans", at: 1, id: "demo-photos")
        let placed: [(String, String, FavColor?)] = [
            ("Invoices 2026", work, .red), ("Clients", work, .orange), ("Contracts", work, nil),
            ("Scans", photos, .green), ("Holiday photos", photos, .blue),
        ]
        for (name, group, color) in placed {
            let key = FavPath.key(folder(name), home: home)
            d.pin(key, group: group, at: 1)
            d.setColor(key, color, at: 2)
        }
        // a favorite from another Mac, whose folder this one doesn't have
        d.pin("~/Work/Archive 2019", group: work, at: 1)
        apply(d)
    }
}
