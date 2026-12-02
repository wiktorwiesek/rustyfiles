import AppKit

/// The Trash (the Windows app's Recycle Bin view): where each item came from, putting it
/// back, deleting for good, emptying.
///
/// Where an item came from: rustyfiles remembers the places of the items it trashed itself, and for
/// what Finder (or another app) trashed it reads the put-back records Finder keeps in the Trash's
/// `.DS_Store` (DSStore.swift), so Put Back works for those too. A disk other than the startup disk
/// has a Trash of its own (`/Volumes/<disk>/.Trashes/<user id>`); they count with the Trash.
extension Notification.Name {
    static let rfTrashChanged = Notification.Name("rustyfiles.trashChanged")
}

@MainActor
enum TrashBin {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
    nonisolated private static let key = "trashOrigins"
    nonisolated private static let uid = String(getuid())
    nonisolated static let homeTrash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")

    /// `mounts` are the places disks are mounted at (the kernel's table unless a test says otherwise).
    static func contains(_ u: URL?, mounts: Set<String>? = nil) -> Bool {
        guard let u else { return false }
        let p = u.standardizedFileURL.path, t = url.standardizedFileURL.path
        return p == t || p.hasPrefix(t + "/") || isOtherTrash(path: p, within: true, mounts: mounts)
    }

    static func isTrash(_ u: URL?, mounts: Set<String>? = nil) -> Bool {
        guard let u else { return false }
        let p = u.standardizedFileURL.path
        return p == url.standardizedFileURL.path || isOtherTrash(path: p, within: false, mounts: mounts)
    }

    /// `<disk>/.Trashes/<your user id>`, or something inside it. A folder called `.Trashes` anywhere else (in a
    /// downloaded archive, say) is nothing special: the folder holding it has to be where a disk is mounted.
    nonisolated static func isOtherTrash(path: String, within: Bool, mounts: Set<String>? = nil) -> Bool {
        guard path.contains("/.Trashes/") else { return false }
        let parts = path.split(separator: "/").map(String.init)
        guard let i = parts.firstIndex(of: ".Trashes"), i >= 1, i + 1 < parts.count, parts[i + 1] == uid,
              (mounts ?? mountPoints()).contains("/" + parts[..<i].joined(separator: "/")) else { return false }
        return within || parts.count == i + 2
    }

    /// Where disks are mounted, from the kernel's table (no disk is asked, so a share that stopped answering can't stall it).
    nonisolated static func mountPoints() -> Set<String> {
        let n = getfsstat(nil, 0, MNT_NOWAIT)
        guard n > 0 else { return [] }
        var list = [Darwin.statfs](repeating: Darwin.statfs(), count: Int(n))
        let size = Int32(MemoryLayout<statfs>.stride * list.count)
        let got = getfsstat(&list, size, MNT_NOWAIT)
        guard got > 0 else { return [] }
        return Set(list.prefix(Int(got)).map { entry in
            var name = entry.f_mntonname
            return withUnsafePointer(to: &name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
        })
    }

    /// The Trash of every disk that has one: the home Trash first, then each other disk's folder for you.
    /// `volumes` are the mounted disks (the startup disk's own Trash is the home one).
    nonisolated static func folders(volumes: [URL] = mountedVolumes(), home: URL = homeTrash, uid: String = TrashBin.uid) -> [URL] {
        var out = [home]
        for v in volumes {
            let trashes = v.appendingPathComponent(".Trashes", isDirectory: true)
            let mine = trashes.appendingPathComponent(uid, isDirectory: true)
            // real folders only: a disk could carry a link there, and emptying must never reach anything outside the Trash
            if isRealFolder(trashes), isRealFolder(mine) { out.append(mine) }
        }
        return out
    }

    nonisolated private static func isRealFolder(_ u: URL) -> Bool {
        var info = stat()
        return lstat(u.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// The local disks other than the startup disk that can be written to (a network disk's server could swap a folder for
    /// a link between a check and a delete, and nothing can be deleted from a read-only one).
    nonisolated static func mountedVolumes() -> [URL] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsReadOnlyKey]
        let all = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return all.filter {
            let v = try? $0.resourceValues(forKeys: Set(keys))
            return $0.path != "/" && v?.volumeIsLocal == true && v?.volumeIsReadOnly != true
        }
    }

    /// What each Trash holds (items, not Finder's `.DS_Store`), and the disk's name.
    nonisolated static func counts(volumes: [URL] = mountedVolumes(), home: URL = homeTrash) -> [(folder: URL, disk: String, count: Int)] {
        folders(volumes: volumes, home: home).map { f in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: f.path)) ?? []
            let isHome = f == home
            let root = isHome ? URL(fileURLWithPath: "/") : f.deletingLastPathComponent().deletingLastPathComponent()
            let disk = (try? root.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName ?? root.lastPathComponent
            return (f, disk, names.filter { $0 != ".DS_Store" }.count)
        }
    }

    /// Remembers that `trashed` (in the Trash) came from `origin`.
    nonisolated static func remember(_ pairs: [(from: URL, to: URL)]) {
        var map = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        for p in pairs { map[p.from.standardizedFileURL.path] = p.to.path }
        // forget what is no longer there
        map = map.filter { FileManager.default.fileExists(atPath: $0.key) }
        UserDefaults.standard.set(map, forKey: key)
        changed()
    }

    nonisolated private static func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .rfTrashChanged, object: nil) }
    }

    /// Where `trashed` (directly in a Trash) came from: where rustyfiles moved it from, else where Finder's
    /// put-back record says it was.
    static func origin(of trashed: URL, mounts: Set<String>? = nil) -> URL? {
        let map = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        if let own = map[trashed.standardizedFileURL.path] { return URL(fileURLWithPath: own) }
        return finderOrigin(of: trashed, mounts: mounts)
    }

    /// Put-back records by Trash folder, read again only when that folder's `.DS_Store` changes.
    private static var recordCache: [String: (modified: Date, records: [String: DSStore.PutBack])] = [:]

    static func finderOrigin(of item: URL, mounts: Set<String>? = nil) -> URL? {
        let trash = item.deletingLastPathComponent()
        guard isTrash(trash, mounts: mounts) else { return nil }
        let file = trash.appendingPathComponent(".DS_Store")
        guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
        var records = recordCache[trash.path]?.modified == modified ? recordCache[trash.path]?.records : nil
        if records == nil {
            records = DSStore.putBackRecords(at: file)
            recordCache[trash.path] = (modified, records ?? [:])
        }
        guard let record = records?[item.lastPathComponent] else { return nil }
        // A record older than the item is about something else that once had its name (the Trash writes it a little after
        // the item arrives). Disks that keep no such dates can't tell: the record is taken.
        let values = try? item.resourceValues(forKeys: [.addedToDirectoryDateKey, .attributeModificationDateKey])
        if let arrived = values?.addedToDirectoryDate ?? values?.attributeModificationDate, modified.timeIntervalSince(arrived) < -2 { return nil }
        return location(record, of: item, in: trash, mounts: mounts)
    }

    /// Where a record says `item` was. The record is untrusted: the result must stay on the Trash's disk without passing a
    /// link, use plain names (never ".."), keep the item's extension and not be in a Trash.
    static func location(_ record: DSStore.PutBack, of item: URL, in trash: URL, mounts: Set<String>? = nil) -> URL? {
        let parts = record.folder.split(separator: "/").map(String.init)
        guard !record.name.isEmpty, !record.name.contains("/"),
              !(parts + [record.name]).contains(where: { $0 == "." || $0 == ".." || $0.contains("\0") }),
              (record.name as NSString).pathExtension.lowercased() == item.pathExtension.lowercased() else { return nil }
        // the home Trash is on the startup disk, another is <disk>/.Trashes/<user id>
        let home = trash.standardizedFileURL.path == url.standardizedFileURL.path
        let base = home ? URL(fileURLWithPath: "/", isDirectory: true) : trash.deletingLastPathComponent().deletingLastPathComponent()
        var info = stat()
        guard lstat(trash.path, &info) == 0 else { return nil }
        let device = info.st_dev
        var dir = base
        var exists = true
        for part in parts {
            dir.appendPathComponent(part, isDirectory: true)
            guard exists else { continue }
            if lstat(dir.path, &info) != 0 { exists = false; continue }
            // a folder that is there must be a real folder on the Trash's disk; missing ones are made when it is put back
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device else { return nil }
        }
        let result = dir.appendingPathComponent(record.name)
        return contains(result, mounts: mounts) ? nil : result
    }

    /// Puts the items back where they were (a name taken there gets " (2)"); returns
    /// (where it went, where it was in the Trash) for the undo.
    nonisolated static func putBack(_ pairs: [(trashed: URL, origin: URL)]) throws -> [(from: URL, to: URL)] {
        let fm = FileManager.default
        var done: [(from: URL, to: URL)] = []
        for p in pairs {
            var dest = p.origin
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) {
                dest = FileOps.unique(dest.deletingPathExtension().lastPathComponent, ext: dest.pathExtension, in: dest.deletingLastPathComponent())
            }
            try fm.moveItem(at: p.trashed, to: dest)
            done.append((from: dest, to: p.trashed))
        }
        let n = done.count
        Log.record(.move, n == 1 ? String(localized: "Put back “\(done[0].from.lastPathComponent)”") : String(localized: "Put back \(n) items"))
        changed()
        return done
    }

    /// Asks, then deletes for good (this can't be undone).
    /// `others` says what else goes when other disks' Trashes are emptied too ("Backup: 3 items").
    static func confirmDelete(_ urls: [URL], everything: Bool, others: String? = nil, in window: NSWindow?) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = everything
            ? String(localized: "Empty the Trash?")
            : urls.count == 1 ? String(localized: "Delete “\(urls[0].lastPathComponent)” immediately?")
            : String(localized: "Delete these \(urls.count) items immediately?")
        alert.informativeText = (others.map { $0 + "\n" } ?? "") + String(localized: "This can’t be undone.")
        alert.addButton(withTitle: everything ? String(localized: "Empty Trash") : String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.buttons[0].hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// What could not be deleted, said at the end: one item that can't go never keeps the others.
    struct DeleteFailures: LocalizedError {
        let failed: [(url: URL, reason: String)]
        var errorDescription: String? {
            let first = failed.prefix(3).map { "“\($0.url.lastPathComponent)”: \($0.reason)" }.joined(separator: "\n")
            let count = failed.count - 3
            let n = failed.count
            return String(localized: "\(n) items could not be deleted.") + "\n" + first + (count > 0 ? "\n" + String(localized: "… and \(count) more") : "")
        }
    }

    nonisolated static func delete(_ urls: [URL]) throws {
        let fm = FileManager.default
        var failed: [(url: URL, reason: String)] = []
        for u in urls {
            do {
                // a locked item first loses its lock
                var v = URLResourceValues()
                v.isUserImmutable = false
                var w = u
                try? w.setResourceValues(v)
                try fm.removeItem(at: u)
            } catch {
                // gone meanwhile (emptied elsewhere) is not a failure
                if (error as NSError).code == NSFileNoSuchFileError || (error as NSError).code == NSFileReadNoSuchFileError { continue }
                failed.append((u, error.localizedDescription))
                Log.write("Could not delete “\(u.lastPathComponent)”: \(error.localizedDescription)")
            }
        }
        let n = urls.count - failed.count
        if n > 0 {
            Log.record(.delete, n == 1 ? String(localized: "Deleted “\(urls.first { u in !failed.contains { $0.url == u } }?.lastPathComponent ?? "")” for good") : String(localized: "Deleted \(n) items for good"))
        }
        changed()
        if !failed.isEmpty { throw DeleteFailures(failed: failed) }
    }

    /// Everything in every Trash (Finder's own `.DS_Store` is not an item).
    nonisolated static func everything(volumes: [URL] = mountedVolumes(), home: URL = homeTrash) -> [URL] {
        folders(volumes: volumes, home: home).flatMap { f in
            ((try? FileManager.default.contentsOfDirectory(at: f, includingPropertiesForKeys: nil, options: [])) ?? []).filter { $0.lastPathComponent != ".DS_Store" }
        }
    }

    /// Empties every Trash; each one's put-back records go too, they would be about nothing.
    nonisolated static func empty(volumes: [URL] = mountedVolumes(), home: URL = homeTrash) throws {
        // the rest is emptied whatever one item does; the records go only from a Trash that is empty now
        defer {
            for f in folders(volumes: volumes, home: home) where everything(volumes: [], home: f).isEmpty {
                try? FileManager.default.removeItem(at: f.appendingPathComponent(".DS_Store"))
            }
        }
        try delete(everything(volumes: volumes, home: home))
    }

    // MARK: self-test housekeeping

    /// RF_SELFTEST: which items the app sends to the real Trash while testing, as who they are (disk, inode, birth time), so the
    /// test deletes exactly those at the end, whatever name the Trash gave them, and leaves the user's Trash as it found it.
    nonisolated(unsafe) private static var recorded = Set<ItemID>()
    nonisolated(unsafe) static var recording = false
    nonisolated private static let recordLock = NSLock()

    /// Every place that sends something to the Trash tells it here, just before.
    nonisolated static func willTrash(_ url: URL) {
        guard recording, let id = ItemID.of(url.path) else { return }
        _ = recordLock.withLock { recorded.insert(id) }
    }

    /// Deletes what is in the home Trash and was recorded; returns how many recorded items were not found there (undone,
    /// put back or deleted already).
    @discardableResult
    nonisolated static func removeRecorded() -> Int {
        let ids = recordLock.withLock { () -> Set<ItemID> in defer { recorded = [] }; return recorded }
        var found = 0
        for item in (try? FileManager.default.contentsOfDirectory(at: homeTrash, includingPropertiesForKeys: nil, options: [])) ?? [] {
            guard let id = ItemID.of(item.path), ids.contains(id) else { continue }
            found += 1
            var v = URLResourceValues()
            v.isUserImmutable = false
            var w = item
            try? w.setResourceValues(v)
            try? FileManager.default.removeItem(at: item)
        }
        return ids.count - found
    }

    static func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}
