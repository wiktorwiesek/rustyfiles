import AppKit

extension AppSettings {
    /// Large files lists files of at least this many MB.
    static var largeFileMB: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: "largeFileMB")
            return v > 0 ? v : 500
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "largeFileMB")
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "largeFileMB"])
            NotificationCenter.default.post(name: .rfIndexChanged, object: nil)
        }
    }
}

/// Settings › Search and index.
extension SettingsContent {
    /// "Ready · 1.2 million items" and the like.
    static func indexStatus() -> String {
        guard AppSettings.indexEnabled else { return String(localized: "Off") }
        guard let h = IndexService.shared.handle else {
            return IndexService.shared.building ? String(localized: "Starting…") : String(localized: "Not built yet. It starts the first time you search.")
        }
        let s = h.stats()
        switch s.phase {
        case "building": return String(localized: "Reading folders… \(s.scanned.formatted()) items so far")
        case "ready":
            let when = s.builtAt > 0 ? Date(timeIntervalSince1970: TimeInterval(s.builtAt)).formatted(date: .abbreviated, time: .shortened) : ""
            return String(localized: "Ready · \(s.entries.formatted()) items · scanned \(when)")
        default: return String(localized: "Not built yet. It starts the first time you search.")
        }
    }

    static func indexSize() -> String {
        guard let h = IndexService.shared.handle else { return "—" }
        let s = h.stats()
        let disk = formatSize(bytes: h.diskBytes())
        return String(localized: "\(disk) on disk · \(formatSize(bytes: s.memBytes)) in memory")
    }

    static func indexRows() -> [SettingsRow] {
        let folders = AppSettings.indexFolders
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var rows: [SettingsRow] = [
            .section(String(localized: "File-name index")),
            .card(
                title: String(localized: "Instant search by name"),
                detail: String(localized: "Finds files and folders by name as you type, in the search field and in ⌘K, understands “pdfs from last month”, and keeps Recents, large files and duplicates. Off: search works as before, by walking folders or with Spotlight."),
                icon: "zap",
                control: .toggle(get: { AppSettings.indexEnabled }, set: { AppSettings.indexEnabled = $0 })),
        ]
        guard AppSettings.indexEnabled else { return rows }
        rows += [
            .list(
                title: String(localized: "Indexed folders"),
                detail: String(localized: "Each folder and everything in it. ~/Library is left out while the home folder is indexed."),
                icon: "folder",
                entries: folders.map { p in (FileManager.default.displayName(atPath: p), p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p) },
                empty: String(localized: "No folders: nothing is indexed."),
                remove: { i in AppSettings.indexFolders.remove(at: i) },
                buttons: [
                    (String(localized: "Add folder…"), {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK { AppSettings.indexFolders += panel.urls.map(\.path).filter { !AppSettings.indexFolders.contains($0) } }
                    }),
                    (String(localized: "Use the home folder and Applications"), { AppSettings.indexFolders = IndexService.defaultFolders }),
                ]),
            .card(
                title: String(localized: "Skip dependency and cache folders"),
                detail: String(localized: "node_modules, .git, .build, caches and the like are listed as folders but their contents are not read, which keeps the index small and quiet."),
                icon: "list-filter",
                control: .toggle(get: { AppSettings.indexSkipDeps }, set: { AppSettings.indexSkipDeps = $0 })),
            .section(String(localized: "State")),
            .card(title: String(localized: "Status"), detail: nil, icon: "info", control: .value(indexStatus())),
            .card(title: String(localized: "Size"), detail: String(localized: "Changes are added to a small log; the file is never rewritten for one."), icon: "hard-drive", control: .value(indexSize())),
            .card(
                title: String(localized: "Read everything again"), detail: nil, icon: "rotate-cw",
                control: .buttons([(String(localized: "Rebuild"), { IndexService.shared.rebuild() })])),
            .section(String(localized: "Large files")),
            .card(
                title: String(localized: "Large files start at"), detail: nil, icon: "weight",
                control: .choice(
                    options: [("100", "100 MB"), ("250", "250 MB"), ("500", "500 MB"), ("1000", "1 GB"), ("2000", "2 GB")],
                    get: { String(AppSettings.largeFileMB) },
                    set: { AppSettings.largeFileMB = Int($0) ?? 500 })),
        ]
        return rows
    }
}
