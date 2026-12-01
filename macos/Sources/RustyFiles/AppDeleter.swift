import AppKit
import Security

/// App Deleter: moving an app to the Trash first shows what it left in the Library (its
/// preferences, caches, containers…), each with a checkbox, so the app and its leftovers go
/// together. Everything goes to the Trash by the usual path and is one ⌘Z step.
///
/// What counts as "the app's" is deliberately narrow. The bundle identifier must match
/// exactly (ignoring case); the team identifier only opens Group Containers whose name also
/// names this app; a folder named like the app counts only in the three folders apps really
/// name that way. Nothing under 4 characters is matched by name, nothing outside the folders
/// listed in `AppFinder`, and Apple's own apps never get their system data offered.

// MARK: - the app

struct AppInfo: Sendable {
    let url: URL
    /// What the Finder shows: the file name without ".app".
    let name: String
    let bundleID: String?
    /// The code signature's team, which prefixes the app's Group Containers.
    var team: String?
    /// The names the app's folders may carry (Application Support/<name>), 4 characters or more.
    let folderNames: [String]

    /// Apple's own apps keep their data in the system's care: only the app itself is offered.
    var isApple: Bool { bundleID?.lowercased().hasPrefix("com.apple.") == true }

    /// Names too common to say whose folder it is.
    private static let generic: Set<String> = ["electron", "python", "java", "node", "chrome", "chromium"]

    nonisolated static func read(_ app: URL) -> AppInfo {
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        let id = (plist["CFBundleIdentifier"] as? String).flatMap { $0.count >= 4 ? $0 : nil }
        let base = app.deletingPathExtension().lastPathComponent
        var names: [String] = []
        for n in [base, plist["CFBundleName"] as? String, plist["CFBundleDisplayName"] as? String, plist["CFBundleExecutable"] as? String] {
            guard let n, n.count >= 4, !generic.contains(n.lowercased()), !names.contains(where: { $0.caseInsensitiveCompare(n) == .orderedSame }) else { continue }
            names.append(n)
        }
        return AppInfo(url: app, name: base, bundleID: id, team: team(of: app), folderNames: names)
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
    let url: URL
    let isApp: Bool
    /// In /Library, or the app's own folder is not ours to change: shown, but not offered.
    let needsAdmin: Bool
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

    /// The app and what it left, quickly: only the folders below, one level deep.
    nonisolated static func find(_ info: AppInfo, roots: Roots) -> [AppItem] {
        let fm = FileManager.default
        var found = [AppItem(url: info.url, isApp: true, needsAdmin: !fm.isDeletableFile(atPath: info.url.path))]
        guard !info.isApple, let id = info.bundleID?.lowercased() else { return found }
        let names = Set(info.folderNames.map { $0.lowercased() })
        var seen = Set([info.url.standardizedFileURL.path])

        func add(_ dir: URL, admin: Bool, _ matches: (String) -> Bool, exact: [String]) {
            for name in entries(in: dir, exact: exact).sorted() where matches(name.lowercased()) {
                let u = dir.appendingPathComponent(name)
                if seen.insert(u.standardizedFileURL.path).inserted { found.append(AppItem(url: u, isApp: false, needsAdmin: admin)) }
            }
        }
        /// Named exactly like the identifier plus one of the endings.
        func ids(_ endings: [String]) -> (String) -> Bool { { n in endings.contains { n == id + $0 } } }
        // per-host preferences: <id>.<host UUID>.plist, and the same for the Squirrel updater's ".ShipIt"
        let uuid = try? NSRegularExpression(pattern: "^" + NSRegularExpression.escapedPattern(for: id) + "(\\.shipit)?\\.[0-9a-f-]{8,}\\.plist$")

        for (root, admin) in [(roots.user, false), (roots.system, true)] {
            add(root.appendingPathComponent("Application Support"), admin: admin, { $0 == id || names.contains($0) }, exact: [id] + info.folderNames)
            add(root.appendingPathComponent("Caches"), admin: admin, { $0 == id || $0 == id + ".shipit" || names.contains($0) }, exact: [id] + info.folderNames)
            add(root.appendingPathComponent("Preferences"), admin: admin, ids([".plist"]), exact: [id + ".plist"])
            add(root.appendingPathComponent("Logs"), admin: admin, { $0 == id || names.contains($0) }, exact: [id] + info.folderNames)
            // com.example.app.plist and its helpers' com.example.app.helper.plist
            add(root.appendingPathComponent("LaunchAgents"), admin: admin, { $0 == id + ".plist" || ($0.hasPrefix(id + ".") && $0.hasSuffix(".plist")) }, exact: [id + ".plist"])
            if admin { continue }
            add(root.appendingPathComponent("Preferences/ByHost"), admin: false, { n in
                uuid?.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil
            }, exact: [])
            add(root.appendingPathComponent("Containers"), admin: false, { $0 == id }, exact: [id])
            add(root.appendingPathComponent("Saved Application State"), admin: false, ids([".savedstate"]), exact: [id + ".savedState"])
            add(root.appendingPathComponent("HTTPStorages"), admin: false, ids(["", ".binarycookies"]), exact: [id, id + ".binarycookies"])
            add(root.appendingPathComponent("WebKit"), admin: false, ids([""]), exact: [id])
            add(root.appendingPathComponent("Cookies"), admin: false, ids([".binarycookies"]), exact: [id + ".binarycookies"])
            add(root.appendingPathComponent("Application Scripts"), admin: false, ids([""]), exact: [id])
            add(root.appendingPathComponent("Caches/com.apple.nsurlsessiond/Downloads"), admin: false, ids([""]), exact: [id])
            let groups = root.appendingPathComponent("Group Containers")
            add(groups, admin: false, { groupBelongs($0, id: id, team: info.team?.lowercased(), names: names)
                || groupMetadataBelongs(groups.appendingPathComponent($0), id: id, team: info.team?.lowercased(), names: names) }, exact: [])
        }
        return found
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
    let items: [AppItem]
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
            return move(others, done: done)
        }
        Task.detached(priority: .userInitiated) {
            let reports = checked.map { a -> AppReport in
                var info = AppInfo.read(a)
                if let team { info.team = team }
                return AppReport(info: info, items: AppFinder.find(info, roots: roots))
            }
            await MainActor.run {
                let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.standardizedFileURL.path })
                AppDeleterSheet.show(reports, others: others, running: running, over: window) { chosen in
                    guard let chosen else { return done(false) }
                    move(chosen, done: done)
                }
            }
        }
    }

    /// Sends `urls` to the Trash one by one, so one that can't go doesn't hold back the rest;
    /// what went is one undo step.
    static func move(_ urls: [URL], done: @escaping (Bool) -> Void) {
        Task.detached(priority: .userInitiated) {
            let result = trash(urls)
            await MainActor.run {
                if !result.pairs.isEmpty { FileUndo.shared.record(.moves(result.pairs), title: String(localized: "Move to Trash")) }
                if let first = result.failures.first {
                    let alert = NSAlert(error: first.error)
                    alert.messageText = String(localized: "Couldn’t move “\(first.url.lastPathComponent)” to the Trash.")
                    let count = result.failures.count
                    if count > 1 {
                        alert.informativeText = first.error.localizedDescription + "\n" + String(localized: "\(count - 1) more items could not be moved either.")
                    }
                    alert.runModal()
                }
                done(true)
            }
        }
    }

    /// The Trash path of every other delete (`FileOps.trash`), item by item.
    nonisolated static func trash(_ urls: [URL]) -> (pairs: [(from: URL, to: URL)], failures: [(url: URL, error: Error)]) {
        var pairs: [(from: URL, to: URL)] = []
        var failures: [(url: URL, error: Error)] = []
        for u in urls {
            do { pairs += try FileOps.trash([u]) } catch { failures.append((url: u, error: error)) }
        }
        return (pairs, failures)
    }
}

// MARK: - the sheet

/// The review: a row per app and per thing it left (ticked, with its path and size), the total,
/// Cancel and Move to Trash. Sizes are worked out while it is open.
@MainActor
final class AppDeleterSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static var open: [AppDeleterSheet] = []

    /// Opens the sheet; `done` gets what to move to the Trash, or nil when cancelled.
    static func show(_ reports: [AppReport], others: [URL], running: Set<String>, over window: NSWindow?, done: @escaping ([URL]?) -> Void) {
        let s = AppDeleterSheet(reports: reports, others: others, running: running, done: done)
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
        let needsAdmin: Bool
        var size: Int64?
        var selected: Bool
        init(_ i: AppItem) {
            url = i.url
            isApp = i.isApp
            needsAdmin = i.needsAdmin
            selected = !i.needsAdmin
        }
    }

    private enum Row {
        case group(AppInfo, running: Bool)
        case item(Entry)
    }

    private let reports: [AppReport]
    private let others: [URL]
    private let done: ([URL]?) -> Void
    private var rows: [Row] = []
    private var entries: [Entry] = []
    private var sizeTask: Task<Void, Never>?

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
    private let table = NSTableView()
    private let summary = NSTextField(labelWithString: "")
    private let move = NSButton(title: String(localized: "Move to Trash"), target: nil, action: nil)

    private static let rowHeight: CGFloat = 46

    private init(reports: [AppReport], others: [URL], running: Set<String>, done: @escaping ([URL]?) -> Void) {
        self.reports = reports
        self.others = others
        self.done = done
        super.init()
        for r in reports {
            let isRunning = running.contains(r.info.url.standardizedFileURL.path)
            // a single app is named by the title; several get a heading each
            if reports.count > 1 { rows.append(.group(r.info, running: isRunning)) }
            for i in r.items {
                let e = Entry(i)
                entries.append(e)
                rows.append(.item(e))
            }
        }
        build(running: running)
        refreshSummary()
    }

    // MARK: view

    private func build(running: Set<String>) {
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
        let runningNames = reports.filter { running.contains($0.info.url.standardizedFileURL.path) }.map(\.info.name)
        if !runningNames.isEmpty {
            let warn = NSTextField(wrappingLabelWithString: runningNames.count == 1
                ? String(localized: "“\(runningNames[0])” is running. Quit it first, or it may write its files again.")
                : String(localized: "\(runningNames.joined(separator: ", ")) are running. Quit them first, or they may write their files again."))
            warn.font = .systemFont(ofSize: 12)
            warn.textColor = .systemOrange
            let sign = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) ?? NSImage())
            sign.contentTintColor = .systemOrange
            sign.setContentHuggingPriority(.required, for: .horizontal)
            let line = NSStackView(views: [sign, warn])
            line.orientation = .horizontal
            line.alignment = .top
            line.spacing = 6
            blocks.append(line)
        }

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
        let selectable = entries.filter { !$0.needsAdmin }.count
        let known = picked.allSatisfy { $0.size != nil }
        let n = picked.count, count = selectable
        let selected = String(localized: "\(n) of \(count) selected")
        summary.stringValue = known ? selected + " · " + formatSize(bytes: UInt64(picked.reduce(Int64(0)) { $0 + ($1.size ?? 0) }))
            : selected + " · " + String(localized: "Calculating…")
        move.isEnabled = !picked.isEmpty || !others.isEmpty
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
        case .group(let info, let running):
            let cell = GroupCell()
            cell.set(info, running: running)
            return cell
        case .item(let e):
            let cell = ItemCell()
            cell.set(e.url, isApp: e.isApp, needsAdmin: e.needsAdmin, selected: e.selected, size: e.size)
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
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
        Self.open.removeAll { $0 === self }
    }

    @objc private func cancelled() {
        close()
        done(nil)
    }

    @objc private func moved() {
        let chosen = entries.filter(\.selected).map(\.url)
        close()
        done(others + chosen)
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

    func set(_ url: URL, isApp: Bool, needsAdmin: Bool, selected: Bool, size bytes: Int64?) {
        icon.image = NSWorkspace.shared.icon(forFile: url.path)
        name.stringValue = url.lastPathComponent
        let shown = (url.path as NSString).abbreviatingWithTildeInPath
        path.stringValue = shown
        path.toolTip = url.path
        check.state = selected ? .on : .off
        check.isEnabled = !needsAdmin
        check.setAccessibilityLabel(shown)
        note.stringValue = needsAdmin ? String(localized: "Needs an administrator") : ""
        note.isHidden = !needsAdmin
        name.textColor = needsAdmin ? .secondaryLabelColor : .labelColor
        size.stringValue = bytes.map { formatSize(bytes: UInt64($0)) } ?? "…"
        icon.alphaValue = needsAdmin ? 0.5 : 1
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
