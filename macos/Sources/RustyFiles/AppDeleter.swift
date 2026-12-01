import AppKit
import Security

/// App Deleter: moving an app to the Trash first shows what it left in the Library (its
/// preferences, caches, containers…), each with a checkbox, so the app and its leftovers go
/// together. Everything goes to the Trash by the usual path and is one ⌘Z step.
///
/// What counts as "the app's" is deliberately narrow. The bundle identifier must match
/// exactly (ignoring case); the team identifier only opens Group Containers whose name also
/// names this app; a folder named like the app counts only in the three folders apps really
/// name that way, and is never ticked by itself. Nothing under 4 characters is matched by
/// name, nothing outside the folders listed in `AppFinder`, and Apple's own apps never get
/// their system data offered. When another copy of the app is installed (an old version, a
/// beta, the same app on a disk image), what the copies share is listed but left unticked.

// MARK: - the app

struct AppInfo: Sendable {
    let url: URL
    /// What the Finder shows: the file name without ".app".
    let name: String
    /// As written in the Info.plist (the search ignores its case, the lookups keep it).
    let bundleID: String?
    /// The code signature's team, which prefixes the app's Group Containers.
    var team: String?
    /// The names the app's folders may carry (Application Support/<name>), 4 characters or more.
    /// The executable's name is left out: every channel of an app (Firefox, Nightly…) has the same one.
    let folderNames: [String]

    /// Apple's own apps keep their data in the system's care: only the app itself is offered.
    var isApple: Bool { bundleID?.lowercased().hasPrefix("com.apple.") == true }

    /// Names too common to say whose folder it is.
    private static let generic: Set<String> = ["electron", "python", "java", "node", "chrome", "chromium"]

    nonisolated static func read(_ app: URL, withTeam: Bool = true) -> AppInfo {
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        let id = (plist["CFBundleIdentifier"] as? String).flatMap { $0.count >= 4 ? $0 : nil }
        let base = app.deletingPathExtension().lastPathComponent
        var names: [String] = []
        for n in [base, plist["CFBundleName"] as? String, plist["CFBundleDisplayName"] as? String] {
            guard let n, n.count >= 4, !generic.contains(n.lowercased()), !names.contains(where: { $0.caseInsensitiveCompare(n) == .orderedSame }) else { continue }
            names.append(n)
        }
        return AppInfo(url: app, name: base, bundleID: id, team: withTeam ? team(of: app) : nil, folderNames: names)
    }

    /// The signature's team identifier (nil for an unsigned or ad-hoc signed app).
    nonisolated private static func team(of app: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }
}

/// One thing the sheet offers: the app itself or something it left.
struct AppItem: Sendable {
    /// Why an item is not ticked, or not offered at all.
    enum Flag: Sendable {
        /// Ticked.
        case none
        /// In /Library, or the app itself is not ours to change: shown, but not offered.
        case admin
        /// Its app can't be moved, so what it left stays too.
        case blocked
        /// Found only because a folder carries the app's name: could be someone else's.
        case nameOnly
        /// Another copy of the app may still use it.
        case shared
    }

    let url: URL
    let isApp: Bool
    let flag: Flag

    var disabled: Bool { flag == .admin || flag == .blocked }
    var ticked: Bool { flag == .none }
}

// MARK: - the search

enum AppFinder {
    /// The two Library folders the search looks in; injectable so the self-test can use a
    /// fake one.
    struct Roots: Sendable {
        let user: URL
        let system: URL

        static let real = Roots(
            user: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),
            system: URL(fileURLWithPath: "/Library"))
    }

    /// Why the app can't be removed at all, or nil. Whatever is in /System is sealed by macOS.
    nonisolated static func refusal(for app: URL) -> String? {
        let paths = [app.standardizedFileURL.path, app.resolvingSymlinksInPath().path]
        return paths.contains { $0 == "/System" || $0.hasPrefix("/System/") }
            ? String(localized: "“\(app.deletingPathExtension().lastPathComponent)” is part of macOS and can’t be moved to the Trash.")
            : nil
    }

    nonisolated static func canonical(_ u: URL) -> String { u.resolvingSymlinksInPath().standardizedFileURL.path }

    /// The apps in the usual folders (one level deep): where other copies of an app are likely to be.
    nonisolated static func appsInStandardFolders() -> [URL] {
        let fm = FileManager.default
        return [URL(fileURLWithPath: "/Applications"), fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")].flatMap { dir in
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])) ?? []).filter { $0.pathExtension.lowercased() == "app" }
        }
    }

    /// The other apps among `candidates` that share the app's bundle identifier or one of its
    /// folder names. Apps in `selected` (being deleted too), inside the Trash or inside another
    /// app do not count.
    nonisolated static func siblings(of info: AppInfo, among candidates: [URL], excluding selected: Set<String>) -> [AppInfo] {
        let id = info.bundleID?.lowercased()
        let names = Set(info.folderNames.map { $0.lowercased() })
        var seen: Set<String> = [canonical(info.url)]
        var out: [AppInfo] = []
        for c in candidates {
            let p = canonical(c)
            let inner = p.components(separatedBy: "/").dropLast().contains { $0.lowercased().hasSuffix(".app") }
            guard !selected.contains(p), !inner, !p.contains("/.Trash/"), seen.insert(p).inserted else { continue }
            let other = AppInfo.read(c, withTeam: false)
            let sameID = id != nil && other.bundleID?.lowercased() == id
            if sameID || !names.isDisjoint(with: other.folderNames.map { $0.lowercased() }) { out.append(other) }
        }
        return out
    }

    /// Whether a process running from `bundle` is the app that is being deleted: it is at the
    /// app's path, or it is a translocated copy of it (macOS runs an app opened from Downloads
    /// from /AppTranslocation/…/<same name>.app). One of the copies that `keeping` stays never is.
    nonisolated static func runsFromApp(_ bundle: URL, app: URL, keeping: [URL]) -> Bool {
        let p = canonical(bundle)
        if keeping.contains(where: { canonical($0) == p }) { return false }
        if p == canonical(app) { return true }
        return p.contains("/AppTranslocation/") && bundle.lastPathComponent == app.lastPathComponent
    }

    /// The app and what it left, quickly: only the folders below, one level deep. `siblings` are
    /// other copies of the app that stay, whose shared items come out unticked.
    nonisolated static func find(_ info: AppInfo, roots: Roots, siblings: [AppInfo] = []) -> [AppItem] {
        let fm = FileManager.default
        let appFlag: AppItem.Flag = fm.isDeletableFile(atPath: info.url.path) ? .none : .admin
        var found = [AppItem(url: info.url, isApp: true, flag: appFlag)]
        guard !info.isApple, let idRaw = info.bundleID else { return found }
        let id = idRaw.lowercased()
        let names = Set(info.folderNames.map { $0.lowercased() })
        let sharedID = siblings.contains { $0.bundleID?.lowercased() == id }
        let sharedNames = Set(siblings.flatMap { $0.folderNames.map { $0.lowercased() } }).intersection(names)
        var seen = Set([info.url.standardizedFileURL.path])

        /// `byID` says it is the app's by identifier; `byName` by a name only (never ticked).
        func add(_ dir: URL, admin: Bool, byID: (String) -> Bool, byName: (String) -> Bool = { _ in false },
                 nameShared: (String) -> Bool = { _ in false }, exact: [String]) {
            for name in entries(in: dir, exact: exact).sorted() {
                let low = name.lowercased()
                var flag: AppItem.Flag
                if byID(low) {
                    flag = sharedID ? .shared : .none
                } else if byName(low) {
                    flag = nameShared(low) ? .shared : .nameOnly
                } else {
                    continue
                }
                // what is not ours to move outranks the rest
                if admin { flag = .admin } else if appFlag != .none { flag = .blocked }
                let u = dir.appendingPathComponent(name)
                if seen.insert(u.standardizedFileURL.path).inserted { found.append(AppItem(url: u, isApp: false, flag: flag)) }
            }
        }
        /// Named exactly like the identifier plus one of the endings.
        func ids(_ endings: [String]) -> (String) -> Bool { { n in endings.contains { n == id + $0 } } }
        let inNames: (String) -> Bool = { names.contains($0) }
        let nameIsShared: (String) -> Bool = { sharedNames.contains($0) }
        let nameFolders = info.folderNames
        // per-host preferences: <id>.<host UUID>.plist, and the same for the Squirrel updater's ".ShipIt"
        let uuid = try? NSRegularExpression(pattern: "^" + NSRegularExpression.escapedPattern(for: id) + "(\\.shipit)?\\.[0-9a-f-]{8,}\\.plist$")

        for (root, admin) in [(roots.user, false), (roots.system, true)] {
            add(root.appendingPathComponent("Application Support"), admin: admin, byID: { $0 == id }, byName: inNames, nameShared: nameIsShared, exact: [idRaw] + nameFolders)
            add(root.appendingPathComponent("Caches"), admin: admin, byID: { $0 == id || $0 == id + ".shipit" }, byName: inNames, nameShared: nameIsShared, exact: [idRaw] + nameFolders)
            add(root.appendingPathComponent("Preferences"), admin: admin, byID: ids([".plist"]), exact: [idRaw + ".plist"])
            add(root.appendingPathComponent("Logs"), admin: admin, byID: { $0 == id }, byName: inNames, nameShared: nameIsShared, exact: [idRaw] + nameFolders)
            // com.example.app.plist and its helpers' com.example.app.helper.plist
            add(root.appendingPathComponent("LaunchAgents"), admin: admin, byID: { $0 == id + ".plist" || ($0.hasPrefix(id + ".") && $0.hasSuffix(".plist")) }, exact: [idRaw + ".plist"])
            if admin { continue }
            add(root.appendingPathComponent("Preferences/ByHost"), admin: false, byID: { n in
                uuid?.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil
            }, exact: [])
            add(root.appendingPathComponent("Containers"), admin: false, byID: { $0 == id }, exact: [idRaw])
            add(root.appendingPathComponent("Saved Application State"), admin: false, byID: ids([".savedstate"]), exact: [idRaw + ".savedState"])
            add(root.appendingPathComponent("HTTPStorages"), admin: false, byID: ids(["", ".binarycookies"]), exact: [idRaw, idRaw + ".binarycookies"])
            add(root.appendingPathComponent("WebKit"), admin: false, byID: ids([""]), exact: [idRaw])
            add(root.appendingPathComponent("Cookies"), admin: false, byID: ids([".binarycookies"]), exact: [idRaw + ".binarycookies"])
            add(root.appendingPathComponent("Application Scripts"), admin: false, byID: ids([""]), exact: [idRaw])
            add(root.appendingPathComponent("Caches/com.apple.nsurlsessiond/Downloads"), admin: false, byID: ids([""]), exact: [idRaw])
            let groups = root.appendingPathComponent("Group Containers")
            let team = info.team?.lowercased()
            add(groups, admin: false, byID: { groupBelongs($0, id: id, team: team, names: [])
                || groupMetadataBelongs(groups.appendingPathComponent($0), id: id, team: team, names: []) },
                byName: { groupBelongs($0, id: id, team: team, names: names) },
                nameShared: { _ in !sharedNames.isEmpty }, exact: [])
        }
        return found
    }

    /// An item two selected apps would both offer is listed once, under the first.
    nonisolated static func dedupe(_ reports: [AppReport]) -> [AppReport] {
        var seen = Set(reports.map { $0.info.url.standardizedFileURL.path })
        return reports.map { r in
            var report = r
            report.items = r.items.filter { $0.isApp || seen.insert($0.url.standardizedFileURL.path).inserted }
            return report
        }
    }

    /// The names inside `dir`. A folder macOS keeps closed (Containers without Full Disk
    /// Access) can't be listed, so the names that are certain are looked for one by one.
    nonisolated private static func entries(in dir: URL, exact: [String]) -> [String] {
        let fm = FileManager.default
        if let all = try? fm.contentsOfDirectory(atPath: dir.path) { return all }
        return exact.filter { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// A Group Container is this app's when its name is `<team>.<id>` or `group.<id>` (the id
    /// may go on with a dot) or `<team>.<a name of the app>`. The team alone says nothing:
    /// one team's apps share containers like "UBF8T346G9.Office".
    nonisolated static func groupBelongs(_ lowered: String, id: String, team: String?, names: Set<String>) -> Bool {
        var rest = lowered
        if let team, lowered.hasPrefix(team + ".") {
            rest = String(lowered.dropFirst(team.count + 1))
            if names.contains(rest) { return true }
        } else if lowered.hasPrefix("group.") {
            rest = String(lowered.dropFirst(6))
        } else {
            return false
        }
        if rest.hasPrefix("group.") { rest = String(rest.dropFirst(6)) }
        return rest == id || rest.hasPrefix(id + ".")
    }

    /// The container's own metadata says which group it is, which is checked for our team's.
    nonisolated private static func groupMetadataBelongs(_ dir: URL, id: String, team: String?, names: Set<String>) -> Bool {
        guard let team, dir.lastPathComponent.lowercased().hasPrefix(team + ".") else { return false }
        let meta = NSDictionary(contentsOf: dir.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")) as? [String: Any]
        guard let ident = (meta?["MCMMetadataIdentifier"] as? String)?.lowercased() else { return false }
        return groupBelongs(ident, id: id, team: team, names: names)
    }

    /// What `url` takes on the disk, in bytes (a folder's whole inside; links are not followed).
    nonisolated static func size(of url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isDirectoryKey]
        let own = try? url.resourceValues(forKeys: Set(keys))
        guard own?.isDirectory == true else { return Int64(own?.totalFileAllocatedSize ?? 0) }
        var total = Int64(own?.totalFileAllocatedSize ?? 0)
        let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true })
        while let u = walk?.nextObject() as? URL {
            if Task.isCancelled { return total }
            total += Int64((try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

// MARK: - the flow

/// What the search found for one app.
struct AppReport: Sendable {
    let info: AppInfo
    var items: [AppItem]
    /// Other copies of the app that stay.
    var siblings: [AppInfo] = []
}

/// What the sheet's Move to Trash sends: the apps, each with the leftovers ticked for it (which
/// stay in place if the app itself can't be moved), and whatever else was selected.
struct TrashPlan: Sendable {
    var others: [URL]
    var apps: [(app: URL?, leftovers: [URL])] = []
}

@MainActor
enum AppDeleter {
    /// The apps among `urls`: bundles ending in ".app", not those inside another selected app.
    static func apps(in urls: [URL]) -> [URL] {
        let apps = urls.filter { $0.pathExtension.lowercased() == "app" && ((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) }
        return apps.filter { a in !apps.contains { $0 != a && a.path.hasPrefix($0.path + "/") } }
    }

    /// Looks for what the apps in `urls` left, then shows the sheet; the rest of `urls` goes to
    /// the Trash with whatever is ticked. `done(true)` once something was moved, `done(false)`
    /// when the user cancelled.
    static func review(_ urls: [URL], over window: NSWindow?, roots: AppFinder.Roots = .real, team: String? = nil, done: @escaping (Bool) -> Void) {
        let bundles = apps(in: urls)
        let refused = bundles.compactMap { a in AppFinder.refusal(for: a).map { (a, $0) } }
        for (_, message) in refused {
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = String(localized: "macOS protects what it comes with.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
        }
        let refusedApps = Set(refused.map { $0.0 })
        let checked = bundles.filter { !refusedApps.contains($0) }
        // what is neither a checked app nor inside one goes to the Trash as it is
        let others = urls.filter { u in !refusedApps.contains(u) && !checked.contains(u) && !checked.contains { u.path.hasPrefix($0.path + "/") } }
        guard !checked.isEmpty else {
            guard !others.isEmpty else { return done(false) }
            // the sheet isn't there to ask, so "Ask before deleting: Always" still does
            if AppSettings.confirmDelete == .always, !FileListController.confirmTrash(others) { return done(false) }
            return move(TrashPlan(others: others), done: done)
        }
        let selected = Set(checked.map { AppFinder.canonical($0) })
        Task.detached(priority: .userInitiated) {
            let installed = AppFinder.appsInStandardFolders()
            let reports = AppFinder.dedupe(checked.map { a -> AppReport in
                var info = AppInfo.read(a)
                if let team { info.team = team }
                let candidates = (info.bundleID.map { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) } ?? []) + installed
                let siblings = AppFinder.siblings(of: info, among: candidates, excluding: selected)
                return AppReport(info: info, items: AppFinder.find(info, roots: roots, siblings: siblings), siblings: siblings)
            })
            await MainActor.run {
                AppDeleterSheet.show(reports, others: others, over: window) { plan in
                    guard let plan else { return done(false) }
                    move(plan, done: done)
                }
            }
        }
    }

    /// Sends the plan to the Trash one by one, so one that can't go doesn't hold back the rest;
    /// what went is one undo step.
    static func move(_ plan: TrashPlan, done: @escaping (Bool) -> Void) {
        Task.detached(priority: .userInitiated) {
            let result = trash(plan)
            await MainActor.run {
                if !result.pairs.isEmpty { FileUndo.shared.record(.movesSkippingTaken(result.pairs), title: String(localized: "Move to Trash")) }
                if let first = result.failures.first {
                    let alert = NSAlert(error: first.error)
                    alert.messageText = String(localized: "Couldn’t move “\(first.url.lastPathComponent)” to the Trash.")
                    var more: [String] = [first.error.localizedDescription]
                    let count = result.failures.count
                    if count > 1 { more.append(String(localized: "\(count - 1) more items could not be moved either.")) }
                    let n = result.skipped.count
                    if n > 0 { more.append(String(localized: "\(n) related files were left in place, because the app itself could not be moved.")) }
                    alert.informativeText = more.joined(separator: "\n")
                    alert.runModal()
                }
                done(true)
            }
        }
    }

    /// The Trash path of every other delete (`FileOps.trash`), item by item. An app's
    /// leftovers are not touched when the app itself failed to go.
    nonisolated static func trash(_ plan: TrashPlan) -> (pairs: [(from: URL, to: URL)], failures: [(url: URL, error: Error)], skipped: [URL]) {
        var pairs: [(from: URL, to: URL)] = []
        var failures: [(url: URL, error: Error)] = []
        var skipped: [URL] = []
        func go(_ u: URL) -> Bool {
            do { pairs += try FileOps.trash([u]); return true } catch { failures.append((url: u, error: error)); return false }
        }
        for u in plan.others { _ = go(u) }
        for group in plan.apps {
            let appWent = group.app.map(go) ?? true
            for l in group.leftovers {
                if appWent { _ = go(l) } else { skipped.append(l) }
            }
        }
        return (pairs, failures, skipped)
    }
}

// MARK: - the sheet

/// The review: a row per app and per thing it left (ticked, with its path and size), the total,
/// Cancel and Move to Trash. Sizes are worked out while it is open.
@MainActor
final class AppDeleterSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static var open: [AppDeleterSheet] = []

    /// Opens the sheet; `done` gets what to move to the Trash, or nil when cancelled.
    static func show(_ reports: [AppReport], others: [URL], over window: NSWindow?, done: @escaping (TrashPlan?) -> Void) {
        let s = AppDeleterSheet(reports: reports, others: others, done: done)
        open.append(s)
        if let window {
            window.beginSheet(s.panel) { _ in open.removeAll { $0 === s } }
        } else {
            s.panel.center()
            s.panel.makeKeyAndOrderFront(nil)
        }
        s.startSizes()
    }

    private final class Entry {
        let url: URL
        let isApp: Bool
        let flag: AppItem.Flag
        /// The index of the app (report) it belongs to.
        let owner: Int
        var size: Int64?
        var selected: Bool
        var disabled: Bool { flag == .admin || flag == .blocked }
        init(_ i: AppItem, owner: Int) {
            url = i.url
            isApp = i.isApp
            flag = i.flag
            self.owner = owner
            selected = i.ticked
        }
    }

    private enum Row {
        case group(AppInfo, owner: Int)
        case item(Entry)
    }

    private let reports: [AppReport]
    private let others: [URL]
    private let done: (TrashPlan?) -> Void
    private var rows: [Row] = []
    private var entries: [Entry] = []
    private var sizeTask: Task<Void, Never>?
    /// The running processes of each app, by the app's index; the sheet stays shut to Move while any is.
    private var running: [Int: [NSRunningApplication]] = [:]
    private var observers: [NSObjectProtocol] = []
    private let warnLine = NSStackView()
    private let warnText = NSTextField(wrappingLabelWithString: "")
    private let quit = NSButton(title: String(localized: "Quit"), target: nil, action: nil)

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
    private let table = NSTableView()
    private let summary = NSTextField(labelWithString: "")
    private let move = NSButton(title: String(localized: "Move to Trash"), target: nil, action: nil)

    private static let rowHeight: CGFloat = 46

    private init(reports: [AppReport], others: [URL], done: @escaping (TrashPlan?) -> Void) {
        self.reports = reports
        self.others = others
        self.done = done
        super.init()
        for (n, r) in reports.enumerated() {
            // a single app is named by the title; several get a heading each
            if reports.count > 1 { rows.append(.group(r.info, owner: n)) }
            for i in r.items {
                let e = Entry(i, owner: n)
                entries.append(e)
                rows.append(.item(e))
            }
        }
        build()
        refreshRunning()
        // an app quit (or started) while the sheet is open changes the warning at once
        for name in [NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didLaunchApplicationNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshRunning() }
            })
        }
    }

    // MARK: running apps

    /// The processes of the app being deleted: those of its bundle identifier that run from its
    /// path or from a translocated copy of it. A process of a copy that stays is not in the way.
    private func processes(of report: AppReport) -> [NSRunningApplication] {
        let own = ProcessInfo.processInfo.processIdentifier
        let candidates = (report.info.bundleID.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0) } ?? [])
            + NSWorkspace.shared.runningApplications
        var found: [NSRunningApplication] = []
        for a in candidates where !a.isTerminated && a.processIdentifier != own && !found.contains(a) {
            guard let url = a.bundleURL else { continue }
            if AppFinder.runsFromApp(url, app: report.info.url, keeping: report.siblings.map(\.url)) { found.append(a) }
        }
        return found
    }

    /// Looks again at what is running: the warning line, the headings and whether Move is open.
    private func refreshRunning() {
        running = [:]
        for (n, r) in reports.enumerated() {
            let p = processes(of: r)
            if !p.isEmpty { running[n] = p }
        }
        let names = running.keys.sorted().map { reports[$0].info.name }
        warnLine.isHidden = names.isEmpty
        if names.count == 1 {
            warnText.stringValue = String(localized: "“\(names[0])” is running. Quit it before moving it to the Trash, or it may write its files again.")
        } else if names.count > 1 {
            warnText.stringValue = String(localized: "\(names.joined(separator: ", ")) are running. Quit them before moving them to the Trash, or they may write their files again.")
        }
        table.reloadData()
        refreshSummary()
    }

    @objc private func quitRunning() {
        for p in running.values.joined() { p.terminate() }
    }

    // MARK: view

    private func build() {
        let root = NSView()
        panel.contentView = root

        let first = reports[0].info
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: first.url.path))
        icon.imageScaling = .scaleProportionallyUpOrDown
        let n = reports.count
        let title = NSTextField(wrappingLabelWithString: n == 1
            ? String(localized: "Move “\(first.name)” and its related files to the Trash?")
            : String(localized: "Move these \(n) apps and their related files to the Trash?"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let leftovers = entries.filter { !$0.isApp }.count
        let apple = reports.contains { $0.info.isApple }
        let detail = NSTextField(wrappingLabelWithString: apple
            ? String(localized: "Apple apps keep their data in the system’s care: only the app itself is listed.")
            : reports.contains { !$0.siblings.isEmpty }
            ? String(localized: "Another copy of this app is installed. What the copies may share is not ticked. You can put everything back with ⌘Z.")
            : leftovers == 0
            ? String(localized: "No files left in your Library were found.")
            : String(localized: "Untick what you want to keep. You can put everything back with ⌘Z."))
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [title, detail])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 3

        let top = NSStackView(views: [icon, heading])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 14

        var blocks: [NSView] = [top]
        warnText.font = .systemFont(ofSize: 12)
        warnText.textColor = .systemOrange
        let sign = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) ?? NSImage())
        sign.contentTintColor = .systemOrange
        sign.setContentHuggingPriority(.required, for: .horizontal)
        quit.target = self
        quit.action = #selector(quitRunning)
        quit.controlSize = .small
        quit.setContentHuggingPriority(.required, for: .horizontal)
        warnLine.setViews([sign, warnText, quit], in: .leading)
        warnLine.orientation = .horizontal
        warnLine.alignment = .top
        warnLine.spacing = 6
        blocks.append(warnLine)

        let column = NSTableColumn(identifier: .init("item"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.usesAutomaticRowHeights = false
        table.allowsEmptySelection = true
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor
        scroll.layer?.masksToBounds = true
        blocks.append(scroll)

        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancelled))
        cancel.keyEquivalent = "\u{1b}"
        move.target = self
        move.action = #selector(moved)
        move.keyEquivalent = "\r"
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [summary, NSView(), cancel, move])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        blocks.append(buttons)

        let stack = NSStackView(views: blocks)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        let width: CGFloat = 620
        // about 7 rows show before the list scrolls
        let listHeight = min(max(CGFloat(rows.count) * Self.rowHeight + 12, 70), 7 * Self.rowHeight + 12)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: width),
            icon.widthAnchor.constraint(equalToConstant: 48), icon.heightAnchor.constraint(equalToConstant: 48),
            scroll.heightAnchor.constraint(equalToConstant: listHeight),
        ])
        for b in blocks where b !== top {
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        top.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        panel.initialFirstResponder = move
        panel.defaultButtonCell = move.cell as? NSButtonCell
    }

    // MARK: sizes and total

    /// Works every size out in the background; each lands in its row and in the total as it is known.
    private func startSizes() {
        let todo = entries.map(\.url)
        sizeTask = Task { [weak self] in
            await withTaskGroup(of: (URL, Int64).self) { group in
                for u in todo { group.addTask(priority: .utility) { (u, AppFinder.size(of: u)) } }
                for await (u, size) in group {
                    guard let self, !Task.isCancelled else { return }
                    self.entries.first { $0.url == u }?.size = size
                    if let row = self.rows.firstIndex(where: { if case .item(let e) = $0 { e.url == u } else { false } }) {
                        self.table.reloadData(forRowIndexes: [row], columnIndexes: [0])
                    }
                    self.refreshSummary()
                }
            }
        }
    }

    private func refreshSummary() {
        let picked = entries.filter(\.selected)
        let selectable = entries.filter { !$0.disabled }.count
        let known = picked.allSatisfy { $0.size != nil }
        let n = picked.count, count = selectable
        let selected = String(localized: "\(n) of \(count) selected")
        summary.stringValue = known ? selected + " · " + formatSize(bytes: UInt64(picked.reduce(Int64(0)) { $0 + ($1.size ?? 0) }))
            : selected + " · " + String(localized: "Calculating…")
        move.isEnabled = (!picked.isEmpty || !others.isEmpty) && running.isEmpty
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .group = rows[row] { true } else { false }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .group = rows[row] { 30 } else { Self.rowHeight }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .group(let info, let owner):
            let cell = GroupCell()
            cell.set(info, running: running[owner] != nil)
            return cell
        case .item(let e):
            let cell = ItemCell()
            cell.set(e.url, flag: e.flag, selected: e.selected, size: e.size)
            cell.onToggle = { [weak self] on in
                e.selected = on
                self?.refreshSummary()
            }
            return cell
        }
    }

    // MARK: finishing

    private func close() {
        sizeTask?.cancel()
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        observers = []
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
        Self.open.removeAll { $0 === self }
    }

    @objc private func cancelled() {
        close()
        done(nil)
    }

    @objc private func moved() {
        // looked at again: the app may have been started since the sheet opened
        refreshRunning()
        guard running.isEmpty else { return NSSound.beep() }
        var plan = TrashPlan(others: others)
        for (n, _) in reports.enumerated() {
            let mine = entries.filter { $0.owner == n && $0.selected }
            plan.apps.append((app: mine.first { $0.isApp }?.url, leftovers: mine.filter { !$0.isApp }.map(\.url)))
        }
        close()
        done(plan)
    }
}

// MARK: - cells

/// A row's text: the name over the path, both cut in the middle when they don't fit.
private func label(_ size: CGFloat, _ color: NSColor, weight: NSFont.Weight = .regular) -> NSTextField {
    let f = NSTextField(labelWithString: "")
    f.font = .systemFont(ofSize: size, weight: weight)
    f.textColor = color
    f.lineBreakMode = .byTruncatingMiddle
    f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return f
}

@MainActor
private final class ItemCell: NSView {
    var onToggle: ((Bool) -> Void)?
    private let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let icon = NSImageView()
    private let name = label(13, .labelColor)
    private let note = label(11, .systemOrange)
    private let path = label(11, .secondaryLabelColor)
    private let size = label(12, .secondaryLabelColor)

    init() {
        super.init(frame: .zero)
        check.target = self
        check.action = #selector(toggled)
        icon.imageScaling = .scaleProportionallyUpOrDown
        size.alignment = .right
        size.lineBreakMode = .byClipping
        size.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        note.setContentCompressionResistancePriority(.required, for: .horizontal)
        note.setContentHuggingPriority(.required, for: .horizontal)
        size.setContentCompressionResistancePriority(.required, for: .horizontal)
        size.setContentHuggingPriority(.required, for: .horizontal)

        let spare = NSView()
        spare.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let first = NSStackView(views: [name, note, spare])
        first.orientation = .horizontal
        first.spacing = 6
        let text = NSStackView(views: [first, path])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        // the text takes the spare width, which keeps the sizes in a column at the right edge
        text.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        first.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let row = NSStackView(views: [check, icon, text, size])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.setCustomSpacing(10, after: icon)
        row.setCustomSpacing(12, after: text)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 28), icon.heightAnchor.constraint(equalToConstant: 28),
            size.widthAnchor.constraint(greaterThanOrEqualToConstant: 62),
            text.trailingAnchor.constraint(lessThanOrEqualTo: size.leadingAnchor, constant: -12),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func set(_ url: URL, flag: AppItem.Flag, selected: Bool, size bytes: Int64?) {
        let disabled = flag == .admin || flag == .blocked
        icon.image = NSWorkspace.shared.icon(forFile: url.path)
        name.stringValue = url.lastPathComponent
        let shown = (url.path as NSString).abbreviatingWithTildeInPath
        path.stringValue = shown
        path.toolTip = url.path
        check.state = selected ? .on : .off
        check.isEnabled = !disabled
        check.setAccessibilityLabel(shown)
        switch flag {
        case .admin: note.stringValue = String(localized: "Needs an administrator")
        case .blocked: note.stringValue = String(localized: "The app can’t be moved")
        case .nameOnly: note.stringValue = String(localized: "Found by name only")
        case .shared: note.stringValue = String(localized: "May be used by another copy")
        case .none: note.stringValue = ""
        }
        note.isHidden = flag == .none
        name.textColor = disabled ? .secondaryLabelColor : .labelColor
        size.stringValue = bytes.map { formatSize(bytes: UInt64($0)) } ?? "…"
        icon.alphaValue = disabled ? 0.5 : 1
    }

    @objc private func toggled() { onToggle?(check.state == .on) }
}

/// The heading of an app's rows when several apps are reviewed together.
@MainActor
private final class GroupCell: NSView {
    private let icon = NSImageView()
    private let name = label(13, .labelColor, weight: .semibold)
    private let note = label(11, .systemOrange)

    init() {
        super.init(frame: .zero)
        icon.imageScaling = .scaleProportionallyUpOrDown
        note.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: [icon, name, note])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18), icon.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func set(_ info: AppInfo, running: Bool) {
        icon.image = NSWorkspace.shared.icon(forFile: info.url.path)
        name.stringValue = info.name
        note.stringValue = running ? String(localized: "Running") : ""
        note.isHidden = !running
    }
}
