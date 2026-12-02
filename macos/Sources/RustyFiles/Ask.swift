import AppKit
import Foundation
import UniformTypeIdentifiers

/// Ask: select files, say in your own words what to change in them ("zmień nazwy tych zdjęć według daty
/// zrobienia", "move the pdfs to a folder Invoices", "add the prefix 2026-"), and get a plan of renames, moves into
/// folders and tags to look over before anything happens. Requests the app knows by rule (dates, numbers, prefixes
/// and suffixes, letter case, spaces, moving by kind, folders by type or date, tags) are answered by AskRules;
/// anything else goes to Apple's on-device model when this Mac has one (AskModel.swift). Whatever comes
/// out, a plan is checked by AskValidator before it is shown, and by the same check again before it is run: only
/// the selected items, never an overwrite, never a path outside the folder, never a delete. It runs through the
/// ordinary rename and move code, so ⌘Z takes all of it back. The idea is adapted from Strata Files (MIT).

// MARK: - what is selected

enum AskKind: String, Sendable, CaseIterable {
    case folder, image, pdf, document, spreadsheet, presentation, text, audio, video, archive, other

    /// The name of a folder that gathers this kind.
    var folderName: String {
        switch self {
        case .folder: String(localized: "Folders")
        case .image: String(localized: "Images")
        case .pdf: "PDF"
        case .document: String(localized: "Documents")
        case .spreadsheet: String(localized: "Spreadsheets")
        case .presentation: String(localized: "Presentations")
        case .text: String(localized: "Text")
        case .audio: String(localized: "Audio")
        case .video: String(localized: "Video")
        case .archive: String(localized: "Archives")
        case .other: String(localized: "Other")
        }
    }

    static func of(ext: String, isDir: Bool) -> AskKind {
        if isDir { return .folder }
        switch ext {
        case "pdf": return .pdf
        case "doc", "docx", "odt", "rtf", "pages": return .document
        case "xls", "xlsx", "csv", "numbers", "ods", "tsv": return .spreadsheet
        case "ppt", "pptx", "key", "odp": return .presentation
        case "txt", "md", "markdown", "log": return .text
        case "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "dmg", "iso": return .archive
        default: break
        }
        if let t = UTType(filenameExtension: ext) {
            if t.conforms(to: .image) { return .image }
            if t.conforms(to: .audio) { return .audio }
            if t.conforms(to: .movie) || t.conforms(to: .video) { return .video }
            if t.conforms(to: .archive) { return .archive }
            if t.conforms(to: .plainText) || t.conforms(to: .sourceCode) { return .text }
        }
        return .other
    }
}

struct AskItem: Sendable, Equatable {
    let url: URL
    let isDir: Bool
    let size: Int64
    let created: Date?
    let modified: Date?
    /// The date a picture was taken (EXIF), when it was read.
    var taken: Date?

    var name: String { url.lastPathComponent }
    var ext: String { isDir ? "" : url.pathExtension.lowercased() }
    var kind: AskKind { AskKind.of(ext: ext, isDir: isDir) }

    static func load(_ url: URL) -> AskItem {
        let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])
        // a package (an .app) is one file with an extension, not a folder
        return AskItem(url: url, isDir: (v?.isDirectory ?? false) && !(v?.isPackage ?? false), size: Int64(v?.fileSize ?? 0), created: v?.creationDate, modified: v?.contentModificationDate)
    }

    /// The date for "date taken": that, else created, else modified; `source` is which one it was.
    func date(_ pick: AskDateSource) -> (Date, AskDateSource)? {
        switch pick {
        case .taken: if let t = taken { return (t, .taken) }
        case .created: if let c = created { return (c, .created) }
        case .modified: if let m = modified { return (m, .modified) }
        case .best: break
        }
        if let t = taken { return (t, .taken) }
        if let c = created { return (c, .created) }
        if let m = modified { return (m, .modified) }
        return nil
    }
}

enum AskDateSource: String, Sendable {
    case taken, created, modified, best

    /// "Rename by date taken": the whole sentence, for languages that change the words.
    var renameLabel: String {
        switch self {
        case .taken: String(localized: "Rename by date taken")
        case .created: String(localized: "Rename by date created")
        case .modified: String(localized: "Rename by date modified")
        case .best: String(localized: "Rename by date")
        }
    }

    var addLabel: String {
        switch self {
        case .taken: String(localized: "Add the date taken to the names")
        case .created: String(localized: "Add the date created to the names")
        case .modified: String(localized: "Add the date modified to the names")
        case .best: String(localized: "Add the date to the names")
        }
    }

    var title: String {
        switch self {
        case .taken: String(localized: "date taken")
        case .created: String(localized: "date created")
        case .modified: String(localized: "date modified")
        case .best: String(localized: "date")
        }
    }
}

// MARK: - proposals and plans

/// One step as asked for, before it is checked: what a rule or the model said. `kind` is free text on purpose, so
/// a step the app does not do (a delete) reaches the validator and is turned down there, in the plan.
struct AskProposal: Sendable, Equatable {
    /// "rename", "move", "tag"; anything else is refused.
    var kind: String
    /// The item: its name in the folder (or its whole path).
    var item: String
    /// The new name; the folder to move into (relative to the folder the items are in); the tags, one per line.
    var value: String
}

/// One selected item in a plan: what it becomes.
struct AskRow: Sendable, Equatable {
    let item: AskItem
    var newName: String
    /// The folder it moves into, relative to the folder it is in; nil: it stays.
    var folder: String?
    var addTags: [String] = []
    /// Why this row is left out; nil: it will be done.
    var problem: String?

    var renames: Bool { newName != item.name }
    var changes: Bool { renames || folder != nil || !addTags.isEmpty }
    var runnable: Bool { changes && problem == nil }
}

struct AskRefusal: Sendable, Equatable {
    let text: String
    let reason: String
}

struct AskPlan: Sendable {
    enum Source: Sendable, Equatable {
        case rules
        case model
    }

    let base: URL
    var rows: [AskRow]
    /// Folders the plan makes, relative to `base`, parents first.
    var newFolders: [String]
    var summary: String
    var source: Source
    var notes: [String] = []
    var refused: [AskRefusal] = []

    var runnable: [AskRow] { rows.filter(\.runnable) }
    var skipped: [AskRow] { rows.filter { $0.changes && $0.problem != nil } }
    var unchanged: Int { rows.filter { !$0.changes }.count }
}

// MARK: - checking a plan

enum AskValidator {
    static let refusedKinds: Set<String> = ["delete", "remove", "trash", "erase", "overwrite", "replace", "rm", "unlink", "usun", "skasuj"]

    /// Turns what was proposed for `items` (all in `base`) into a plan, leaving out and saying why for whatever
    /// breaks a rule: an item that is not selected, a delete, a path that leaves the folder, a name that is taken.
    static func plan(_ proposals: [AskProposal], items: [AskItem], base: URL, summary: String, source: AskPlan.Source, notes: [String] = []) -> AskPlan {
        let fm = FileManager.default
        let baseDir = base.standardizedFileURL
        let byName = Dictionary(items.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let byPath = Dictionary(items.map { ($0.url.standardizedFileURL.path, $0) }, uniquingKeysWith: { a, _ in a })
        var rows = items.map { AskRow(item: $0, newName: $0.name) }
        var index: [String: Int] = [:]
        for (i, r) in rows.enumerated() { index[r.item.name] = i }
        var refused: [AskRefusal] = []
        var renamed = Set<Int>(), moved = Set<Int>()

        func describe(_ p: AskProposal) -> String {
            // a delete the rules read out of a request has no item: it is named for what it is
            if refusedKinds.contains(p.kind.lowercased()), p.item == "*" { return String(localized: "Deleting") }
            return switch p.kind.lowercased() {
            case "rename": "\(p.item) → \(p.value)"
            case "move": "\(p.item) → \(p.value)/"
            case "tag": "\(p.item) + \(p.value.replacingOccurrences(of: "\n", with: ", "))"
            default: "\(p.kind) \(p.item)"
            }
        }

        for p in proposals {
            let kind = p.kind.lowercased().trimmingCharacters(in: .whitespaces)
            if refusedKinds.contains(kind) {
                refused.append(AskRefusal(text: describe(p), reason: String(localized: "Ask never deletes or overwrites anything.")))
                continue
            }
            guard ["rename", "move", "tag"].contains(kind) else {
                refused.append(AskRefusal(text: describe(p), reason: String(localized: "Ask can only rename, move into folders and tag.")))
                continue
            }
            guard let item = byName[p.item] ?? byPath[URL(fileURLWithPath: p.item).standardizedFileURL.path], let i = index[item.name] else {
                refused.append(AskRefusal(text: describe(p), reason: String(localized: "Not one of the selected items.")))
                continue
            }
            switch kind {
            case "rename":
                if renamed.contains(i) {
                    refused.append(AskRefusal(text: describe(p), reason: String(localized: "This item already has a new name in the plan.")))
                    continue
                }
                let name = p.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if let bad = nameProblem(name) {
                    refused.append(AskRefusal(text: describe(p), reason: bad))
                    continue
                }
                renamed.insert(i)
                rows[i].newName = name
            case "move":
                if moved.contains(i) {
                    refused.append(AskRefusal(text: describe(p), reason: String(localized: "This item already has a folder in the plan.")))
                    continue
                }
                switch folderProblem(p.value, base: baseDir) {
                case .failure(let bad):
                    refused.append(AskRefusal(text: describe(p), reason: bad.message))
                case .success(let rel):
                    if rel.isEmpty { continue }
                    // a folder cannot be put inside itself
                    let dest = baseDir.appendingPathComponent(rel).standardizedFileURL.path
                    if item.isDir, dest == item.url.standardizedFileURL.path || dest.hasPrefix(item.url.standardizedFileURL.path + "/") {
                        refused.append(AskRefusal(text: describe(p), reason: String(localized: "A folder can’t be put inside itself.")))
                        continue
                    }
                    moved.insert(i)
                    rows[i].folder = rel
                }
            default:
                let tags = p.value.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard !tags.isEmpty, tags.allSatisfy({ $0.count <= 60 && !$0.contains(",") }) else {
                    refused.append(AskRefusal(text: describe(p), reason: String(localized: "Not a usable tag name.")))
                    continue
                }
                for t in tags where !rows[i].addTags.contains(t) { rows[i].addTags.append(t) }
            }
        }

        // names the Rust core finds wrong (reserved characters, too long, ending in a dot)
        let renaming = rows.indices.filter { rows[$0].renames }
        if !renaming.isEmpty {
            let problems = renameCheck(old: renaming.map { rows[$0].item.name }, new: renaming.map { rows[$0].newName }, existing: [])
            for (k, i) in renaming.enumerated() {
                if let p = problems[k], p != .duplicate, p != .exists { rows[i].problem = BulkRenameSheet.message(p) }
            }
        }

        // where each item ends up, and that no two share a place or take one that is in use; a row left out
        // frees nothing, so this is repeated until no row is newly left out
        var again = true
        while again {
            again = false
            // a folder the plan moves into must stay what it is: not one the plan itself renames or moves, and not a file
            let changing = Set(rows.filter { $0.problem == nil && ($0.renames || $0.folder != nil) }.map { $0.item.name.lowercased() })
            for i in rows.indices where rows[i].problem == nil {
                guard let rel = rows[i].folder else { continue }
                if let first = rel.split(separator: "/").first, changing.contains(first.lowercased()) {
                    rows[i].problem = String(localized: "The folder it goes into is moved or renamed in this plan.")
                    again = true
                    continue
                }
                var path = ""
                for comp in rel.split(separator: "/") {
                    path += (path.isEmpty ? "" : "/") + comp
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: baseDir.appendingPathComponent(path).path, isDirectory: &isDir) {
                        if !isDir.boolValue {
                            rows[i].problem = String(localized: "There is a file where the folder should be.")
                            again = true
                            break
                        }
                    } else {
                        break
                    }
                }
            }
            var finalPaths: [String: Int] = [:]
            let leaving = Set(rows.filter { $0.problem == nil && ($0.renames || $0.folder != nil) }.map { $0.item.url.standardizedFileURL.path })
            for i in rows.indices where rows[i].problem == nil && (rows[i].renames || rows[i].folder != nil) {
                let dir = rows[i].folder.map { baseDir.appendingPathComponent($0, isDirectory: true) } ?? baseDir
                let dest = dir.appendingPathComponent(rows[i].newName).standardizedFileURL.path
                if let other = finalPaths[dest.lowercased()], other != i {
                    rows[i].problem = String(localized: "Another item gets the same name here.")
                    again = true
                } else if dest != rows[i].item.url.standardizedFileURL.path, exists(dest, fm), !leaving.contains(dest), !sameFileCaseChange(dest, rows[i].item.url.standardizedFileURL.path) {
                    rows[i].problem = String(localized: "An item with this name is already there.")
                    again = true
                } else {
                    finalPaths[dest.lowercased()] = i
                }
            }
        }

        // folders the plan makes: the ones that are not there, parents before children
        var made: [String] = []
        for r in rows where r.runnable {
            guard let rel = r.folder else { continue }
            var path = ""
            for comp in rel.split(separator: "/") {
                path += (path.isEmpty ? "" : "/") + comp
                var isDir: ObjCBool = false
                let full = baseDir.appendingPathComponent(path).path
                if !fm.fileExists(atPath: full, isDirectory: &isDir), !made.contains(path) {
                    made.append(path)
                }
            }
        }
        // a folder none of the runnable rows needs (its row was left out above) is not made
        let needed = Set(rows.filter(\.runnable).compactMap(\.folder).flatMap { rel -> [String] in
            var out: [String] = [], path = ""
            for c in rel.split(separator: "/") { path += (path.isEmpty ? "" : "/") + c; out.append(path) }
            return out
        })
        made = made.filter(needed.contains)
        return AskPlan(base: baseDir, rows: rows, newFolders: made, summary: summary, source: source, notes: notes, refused: refused)
    }

    private static func exists(_ path: String, _ fm: FileManager) -> Bool {
        fm.fileExists(atPath: path) || (try? fm.destinationOfSymbolicLink(atPath: path)) != nil
    }

    /// A change of case only ("a.txt" → "A.txt") on a case-insensitive disk is the same file.
    private static func sameFileCaseChange(_ dest: String, _ source: String) -> Bool { dest.lowercased() == source.lowercased() }

    /// What is wrong with a new name as text (the Rust core checks the rest), or nil.
    static func nameProblem(_ name: String) -> String? {
        if name.isEmpty { return String(localized: "The name would be empty.") }
        if name.contains("/") || name.contains("\0") || name == "." || name == ".." { return String(localized: "A name can’t contain “/”.") }
        return nil
    }

    struct FolderProblem: Error { let message: String }

    /// A folder path as the plan may use it: relative to `base`, plain names only, and not leaving `base` through a
    /// link that is already there. Success gives it cleaned ("a//b/" → "a/b").
    static func folderProblem(_ path: String, base: URL) -> Result<String, FolderProblem> {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") { return .failure(FolderProblem(message: String(localized: "A folder outside this one is not allowed."))) }
        let comps = trimmed.split(separator: "/", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
        for c in comps {
            if c == ".." || c == "." || c.isEmpty || c.contains("\0") || c.contains(":") { return .failure(FolderProblem(message: String(localized: "A folder outside this one is not allowed."))) }
            if let bad = nameProblem(c) { return .failure(FolderProblem(message: bad)) }
        }
        // links that exist already must stay inside the folder
        let root = base.resolvingSymlinksInPath().path
        var current = base
        for c in comps {
            current.appendPathComponent(c)
            if FileManager.default.fileExists(atPath: current.path) {
                let real = current.resolvingSymlinksInPath().path
                if real != root, !real.hasPrefix(root + "/") { return .failure(FolderProblem(message: String(localized: "A folder outside this one is not allowed."))) }
            }
        }
        return .success(comps.joined(separator: "/"))
    }
}

// MARK: - running a plan

enum AskExecutor {
    struct Failure: LocalizedError {
        let underlying: Error
        /// What undoes the part that was done, when some was.
        let undo: FileOp?
        var errorDescription: String? {
            underlying.localizedDescription + (undo == nil ? "\n" + String(localized: "Nothing was changed.") : "\n" + String(localized: "Part of the plan was done; ⌘Z takes it back."))
        }
    }

    /// Does the runnable rows of `plan`: makes the folders, moves into them (under the new name), renames the rest in
    /// place (in an order that never overwrites), then tags. Returns what undoes it all, and how many items were changed. Checks the
    /// plan again against the disk first. Call it off the main thread.
    nonisolated static func run(_ plan: AskPlan) throws -> (undo: FileOp, changed: Int) {
        let fm = FileManager.default
        let base = plan.base
        // the disk may have changed since the plan was shown: a plan is run only if it still holds
        let again = AskValidator.plan(plan.runnable.flatMap { r -> [AskProposal] in
            var out: [AskProposal] = []
            if r.renames { out.append(AskProposal(kind: "rename", item: r.item.name, value: r.newName)) }
            if let f = r.folder { out.append(AskProposal(kind: "move", item: r.item.name, value: f)) }
            if !r.addTags.isEmpty { out.append(AskProposal(kind: "tag", item: r.item.name, value: r.addTags.joined(separator: "\n"))) }
            return out
        }, items: plan.runnable.map(\.item), base: base, summary: plan.summary, source: plan.source)
        guard again.refused.isEmpty, again.skipped.isEmpty else {
            throw Failure(underlying: FileOps.Failure(message: String(localized: "The folder changed since the plan was made. Ask again.")), undo: nil)
        }
        let rows = again.runnable
        var inverses: [FileOp] = []
        func fail(_ error: Error) -> Failure { Failure(underlying: error, undo: inverses.isEmpty ? nil : .group(inverses.reversed())) }

        // 1. the folders (undone by removing them again, and only when they are empty by then)
        var made: [URL] = []
        for rel in again.newFolders {
            let u = base.appendingPathComponent(rel, isDirectory: true)
            do {
                try fm.createDirectory(at: u, withIntermediateDirectories: false)
                made.append(u)
                inverses.append(.removeEmpty([u]))
            } catch { throw fail(error) }
        }
        // 2. into folders, straight to the name they get there; each move is recorded as it happens, so a failure
        // part way leaves exactly the moves that were made to be undone
        for r in rows {
            guard let f = r.folder else { continue }
            let move = (from: base.appendingPathComponent(r.item.name), to: base.appendingPathComponent(f, isDirectory: true).appendingPathComponent(r.newName))
            do { inverses.append(try FileOp.moves([move]).perform()) } catch { throw fail(error) }
        }
        // 3. names, in place, for the items that stay (after the moves: a name they left may be taken now)
        let renames = rows.filter { $0.folder == nil && $0.renames }.map { (from: $0.item.name, to: $0.newName) }
        if !renames.isEmpty {
            do { inverses.append(try RenameRunner.run(renames, in: base)) } catch let e as RenameFailure {
                if let u = e.undo { inverses.append(u) }
                throw fail(e.underlying)
            } catch { throw fail(error) }
        }
        // 4. tags, on the items where they now are
        let tagList = rows.compactMap { r -> (url: URL, tags: [String])? in
            guard !r.addTags.isEmpty else { return nil }
            let place = (r.folder.map { base.appendingPathComponent($0, isDirectory: true) } ?? base).appendingPathComponent(r.newName)
            let have = (try? place.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
            return (url: place, tags: have + r.addTags.filter { !have.contains($0) })
        }
        if !tagList.isEmpty {
            do { inverses.append(try FileOp.tags(tagList).perform()) } catch { throw fail(error) }
        }
        let n = rows.count
        Log.record(.move, n == 1 ? "Ask: changed “\(rows[0].item.name)”" : "Ask: changed \(n) items in \(base.lastPathComponent)")
        return (.group(inverses.reversed()), n)
    }
}
