import AppKit

/// Development aid (RF_SELFTEST): Finder comments, quick text edit saving, and folder item counts,
/// run for real on files in the self-test's scratch folder.
@MainActor
enum PreviewMetaSelfTest {
    static func run(in root: URL, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("previewmeta")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // Finder comments: written as Finder writes them, read back, removed by emptying
        let f = dir.appendingPathComponent("commented.txt")
        try? "x".write(to: f, atomically: true, encoding: .utf8)
        check(FinderComment.read(path: f.path) == nil, "a new file has no comment")
        let note = "Zażółć gęślą jaźń\nsecond line"
        do { try FinderComment.write(note, path: f.path) } catch { check(false, "a comment is written: \(error)") }
        check(FinderComment.read(path: f.path) == note, "a comment reads back with its Polish letters and line break")
        var raw = [UInt8](repeating: 0, count: 4096)
        let n = getxattr(f.path, FinderComment.attribute, &raw, raw.count, 0, 0)
        check(n > 8 && String(decoding: raw.prefix(8), as: UTF8.self) == "bplist00", "the comment is a binary property list in kMDItemFinderComment")
        check((try? PropertyListSerialization.propertyList(from: Data(raw.prefix(n)), options: [], format: nil)) as? String == note, "the attribute holds the text as a plain string")
        try? FinderComment.write("", path: f.path)
        check(FinderComment.read(path: f.path) == nil && getxattr(f.path, FinderComment.attribute, nil, 0, 0, 0) < 0, "an emptied comment removes the attribute")
        let folder = dir.appendingPathComponent("a folder")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FinderComment.write("for the folder", path: folder.path)
        check(FinderComment.read(path: folder.path) == "for the folder", "a folder takes a comment too")
        check(SpotlightProps.read(dir, [.comments])["a folder"]?[.comments] == "for the folder", "the Comments column reads it")
        // the comment field writes on Return and puts back what can't be written
        let field = CommentField(url: f)
        field.stringValue = "  typed  "
        field.commit()
        check(FinderComment.read(path: f.path) == "typed", "the comment field writes the trimmed text")

        // quick edit: UTF-8, LF
        let utf8 = dir.appendingPathComponent("plain.swift")
        try? Data("let a = 1\nlet b = 2\n".utf8).write(to: utf8)
        check(TextFile.availability(utf8) == .editable, "a source file can be edited")
        if var t = try? TextFile.load(utf8) {
            check(t.encoding == .utf8 && t.newline == .lf && t.bom.isEmpty, "UTF-8 with LF is recognised")
            try? t.save(t.text + "let c = 3\n", to: utf8)
            check((try? String(contentsOf: utf8, encoding: .utf8)) == "let a = 1\nlet b = 2\nlet c = 3\n", "a UTF-8 file is saved as UTF-8 with LF")
        } else { check(false, "a UTF-8 file loads") }

        // UTF-16 with a byte order mark and CRLF, with permissions, an attribute, a comment and a creation date
        let u16 = dir.appendingPathComponent("wide.txt")
        let original = Data([0xFF, 0xFE]) + ("Zażółć\r\ngęślą\r\n".data(using: .utf16LittleEndian) ?? Data())
        try? original.write(to: u16)
        chmod(u16.path, 0o640)
        setxattr(u16.path, "com.rustyfiles.selftest", "kept", 4, 0, 0)
        try? FinderComment.write("stays", path: u16.path)
        var was = stat()
        stat(u16.path, &was)
        Thread.sleep(forTimeInterval: 1.1)
        if var t = try? TextFile.load(u16) {
            check(t.encoding == .utf16LittleEndian && t.newline == .crlf && t.bom == [0xFF, 0xFE], "UTF-16 LE with a BOM and CRLF is recognised")
            check(t.text == "Zażółć\ngęślą\n", "the editor sees plain line breaks")
            check(t.bytes(of: t.text) == original, "unchanged text gives the same bytes back")
            try? t.save("Zażółć\ngęślą\nnowa\n", to: u16)
            let saved = (try? Data(contentsOf: u16)) ?? Data()
            let want = Data([0xFF, 0xFE]) + ("Zażółć\r\ngęślą\r\nnowa\r\n".data(using: .utf16LittleEndian) ?? Data())
            check(saved == want, "a UTF-16 file is saved as UTF-16 with its BOM and CRLF")
        } else { check(false, "a UTF-16 file loads") }
        var st = stat()
        stat(u16.path, &st)
        check(st.st_mode & 0o777 == 0o640, "saving keeps the file's permissions")
        var attr = [UInt8](repeating: 0, count: 16)
        let got = getxattr(u16.path, "com.rustyfiles.selftest", &attr, attr.count, 0, 0)
        check(got == 4 && String(decoding: attr.prefix(4), as: UTF8.self) == "kept", "saving keeps extended attributes")
        check(FinderComment.read(path: u16.path) == "stays", "saving keeps the Finder comment")
        check(was.st_birthtimespec.tv_sec == st.st_birthtimespec.tv_sec && was.st_birthtimespec.tv_nsec == st.st_birthtimespec.tv_nsec, "saving keeps the creation date")
        check(st.st_mtimespec.tv_sec > was.st_mtimespec.tv_sec, "saving updates the modified date")
        check(((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).allSatisfy { !$0.contains(".rf-") }, "no temporary file is left beside it")

        // pasted text brings its own line breaks: all become the file's kind
        if let t = try? TextFile.load(u16) {
            check(t.bytes(of: "a\r\nb\rc\nd") == Data([0xFF, 0xFE]) + ("a\r\nb\r\nc\r\nd".data(using: .utf16LittleEndian) ?? Data()), "pasted CRLF and CR become the file's CRLF, not CR CR LF")
        }
        if let t = try? TextFile.load(utf8) {
            check(t.bytes(of: "a\r\nb\rc\n") == Data("a\nb\nc\n".utf8), "pasted CRLF in an LF file becomes LF")
        }

        // changed on disk since it was read: the stamp tells; saving here makes the file known again
        let shared = dir.appendingPathComponent("shared.txt")
        try? Data("one\n".utf8).write(to: shared)
        if var t = try? TextFile.load(shared) {
            check(TextFile.stamp(of: shared) == t.stamp, "a file just read has the stamp it was read with")
            try? Data("changed elsewhere\n".utf8).write(to: shared)
            check(TextFile.stamp(of: shared) != t.stamp, "a file changed by another app is noticed")
            try? t.save("mine\n", to: shared)
            check(TextFile.stamp(of: shared) == t.stamp, "after saving here the file is the one we know")
            let ref = FileIdentity(path: shared.path)
            let moved = dir.appendingPathComponent("moved.txt")
            try? fm.moveItem(at: shared, to: moved)
            check(TextFile.stamp(of: shared) == nil, "a file that is gone has no stamp")
            check(TextFile.currentLocation(of: ref)?.lastPathComponent == "moved.txt", "a renamed file is followed")
            try? fm.removeItem(at: moved)
            check(TextFile.currentLocation(of: ref) == nil, "a deleted file is not found")
            check(TextFile.isInTrash(URL(fileURLWithPath: "/Users/x/.Trash/a.txt")) && TextFile.isInTrash(URL(fileURLWithPath: "/Volumes/D/.Trashes/501/a.txt"))
                && !TextFile.isInTrash(URL(fileURLWithPath: "/Users/x/Trash/a.txt")), "files in a Trash folder are recognised")
        } else { check(false, "a file to be changed elsewhere loads") }

        // a name near the 255-byte limit still saves, with the temporary name short
        let longName = String(repeating: "a", count: 246) + ".txt"
        let long = dir.appendingPathComponent(longName)
        check(longName.utf8.count == 250, "the long name is 250 bytes")
        try? Data("x\n".utf8).write(to: long)
        chmod(long.path, 0o600)
        if var t = try? TextFile.load(long) {
            do { try t.save("y\n", to: long) } catch { check(false, "a 250-byte name saves: \(error)") }
            check((try? String(contentsOf: long, encoding: .utf8)) == "y\n", "a file with a 250-byte name is saved")
            var lst = stat()
            stat(long.path, &lst)
            check(lst.st_mode & 0o777 == 0o600, "and keeps its permissions")
        } else { check(false, "a long-named file loads") }

        // a hard link: the other name sees the new text, the link count stays
        let linked = dir.appendingPathComponent("linked.txt"), other = dir.appendingPathComponent("linked-too.txt")
        try? Data("old\n".utf8).write(to: linked)
        link(linked.path, other.path)
        if var t = try? TextFile.load(linked) {
            try? t.save("new text that is longer\n", to: linked)
            var a = stat(), b = stat()
            stat(linked.path, &a)
            stat(other.path, &b)
            check(a.st_ino == b.st_ino && a.st_nlink == 2, "saving a hard-linked file keeps both names on one file")
            check((try? String(contentsOf: other, encoding: .utf8)) == "new text that is longer\n", "the other hard link sees the new text")
            try? t.save("short\n", to: linked)
            check((try? Data(contentsOf: other)) == Data("short\n".utf8), "a shorter text leaves nothing of the old one")
        } else { check(false, "a hard-linked file loads") }

        // the date added survives a save (a replacement file would get today's)
        let dated = dir.appendingPathComponent("dated.txt")
        try? Data("d\n".utf8).write(to: dated)
        let past = timespec(tv_sec: 1_600_000_000, tv_nsec: 0)
        if let now = FileTimes.read(dated.path) {
            check(FileTimes.write((created: past, added: past), to: dated.path), "the date added can be set")
            _ = now
            if var t = try? TextFile.load(dated) {
                try? t.save("dd\n", to: dated)
                let after = FileTimes.read(dated.path)
                check(after?.added.tv_sec == past.tv_sec, "saving keeps the date added")
                check(after?.created.tv_sec == past.tv_sec, "and the creation date")
            } else { check(false, "a dated file loads") }
        } else { check(false, "the date added can be read") }

        // "Save as New File": the file is gone, the text is written as a new one (never over a file that came back)
        let gone = dir.appendingPathComponent("gone.txt")
        try? Data("before\n".utf8).write(to: gone)
        if var t = try? TextFile.load(gone) {
            try? fm.removeItem(at: gone)
            do { try t.save("brought back\n", to: gone) } catch { check(false, "a missing file is created: \(error)") }
            check((try? String(contentsOf: gone, encoding: .utf8)) == "brought back\n", "saving a file that is gone creates it with the text")
            var gst = stat()
            stat(gone.path, &gst)
            let mask = umask(0)
            umask(mask)
            check(gst.st_mode & 0o777 == 0o666 & ~mode_t(mask), "the new file has the mode a new file gets")
            check(TextFile.stamp(of: gone) == t.stamp, "the new file is the one saved here")
            check(((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).allSatisfy { !$0.hasPrefix(".rf-") }, "creating leaves no temporary file")
            // the exclusive create: a file that is there is not written over by it
            check((try? AtomicSave.create(Data("x".utf8), gone.path)) == nil, "the create path refuses a file that exists")
        } else { check(false, "a file to be removed loads") }

        // Revert while a save is out: the save's number can't match the text read afterwards
        let editor = PreviewTextEditor(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        editor.load("a", monospaced: true)
        editor.demoAppend("b")
        let inFlight = editor.revision
        check(editor.isDirty, "typing makes the editor dirty")
        editor.load("a", monospaced: true)
        editor.demoAppend("c")
        editor.markSaved(revision: inFlight)
        check(editor.isDirty, "a save begun before a Revert does not mark the new text as saved")
        editor.markSaved(revision: editor.revision)
        check(!editor.isDirty, "a save that covers the text marks it saved")

        // a single-byte file, a file that can't hold what was typed, and what is not editable
        let legacy = dir.appendingPathComponent("legacy.txt")
        let legacyBytes = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])
        try? legacyBytes.write(to: legacy)
        if let t = try? TextFile.load(legacy) {
            check(t.encoding != .utf8 && t.bytes(of: t.text) == legacyBytes, "a single-byte file keeps its encoding (\(t.encodingName))")
            check(t.bytes(of: t.text + "Ω") == nil, "text its encoding can't hold is refused, not mangled")
        } else { check(false, "a single-byte file loads") }
        let binary = dir.appendingPathComponent("blob.txt")
        try? Data([0x41, 0x00, 0x42]).write(to: binary)
        check((try? TextFile.load(binary)) == nil, "a file with zero bytes is not opened as text")
        let bom8 = dir.appendingPathComponent("bom.txt")
        try? (Data([0xEF, 0xBB, 0xBF]) + Data("a\r\nb".utf8)).write(to: bom8)
        if let t = try? TextFile.load(bom8) {
            check(t.encodingName == "UTF-8 (BOM)" && t.bytes(of: "a\nb\nc") == Data([0xEF, 0xBB, 0xBF]) + Data("a\r\nb\r\nc".utf8), "a UTF-8 BOM and CRLF come back")
        } else { check(false, "a UTF-8 file with a BOM loads") }
        let mixed = dir.appendingPathComponent("mixed.txt")
        try? Data("a\r\nb\nc\r\n".utf8).write(to: mixed)
        if let t = try? TextFile.load(mixed) { check(t.newline == .crlf && t.mixedNewlines, "mixed line endings are noticed") } else { check(false, "a mixed file loads") }

        let image = dir.appendingPathComponent("pic.png")
        try? Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]).write(to: image)
        check(TextFile.availability(image) == .notText, "a picture is not offered for editing")
        check(TextFile.availability(folder) == .notText, "a folder is not offered for editing")
        let makefile = dir.appendingPathComponent("Makefile")
        try? Data("all:\n\techo hi\n".utf8).write(to: makefile)
        check(TextFile.availability(makefile) == .editable, "a Makefile (no extension) can be edited")
        let program = dir.appendingPathComponent("program")
        try? Data([0xCF, 0xFA, 0xED, 0xFE, 0, 0, 0, 0]).write(to: program)
        check(TextFile.availability(program) == .notText, "a binary without an extension is not offered")
        let locked = dir.appendingPathComponent("readonly.txt")
        try? Data("x".utf8).write(to: locked)
        chmod(locked.path, 0o444)
        if case .blocked(let why) = TextFile.availability(locked) { check(!why.isEmpty, "a read-only file says why it can't be edited") } else { check(false, "a read-only file is blocked") }
        let big = dir.appendingPathComponent("big.log")
        try? Data(repeating: 0x61, count: TextFile.limit + 1).write(to: big)
        if case .blocked = TextFile.availability(big) { check(true, "a file over 5 MB is not opened") } else { check(false, "a file over 5 MB is blocked") }
        check((try? TextFile.load(big)) == nil, "a file over 5 MB does not load")

        // items inside a folder: every level, hidden ones too, the folder itself not counted
        let tree = dir.appendingPathComponent("tree")
        try? fm.createDirectory(at: tree.appendingPathComponent("sub/deep"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: tree.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try? Data("1".utf8).write(to: tree.appendingPathComponent("a.txt"))
        try? Data("22".utf8).write(to: tree.appendingPathComponent(".hidden"))
        try? Data("333".utf8).write(to: tree.appendingPathComponent("sub/b.txt"))
        try? Data("4444".utf8).write(to: tree.appendingPathComponent("sub/deep/c.txt"))
        let one = PropertiesWindow.tally([tree]) { _ in true }
        check(one.files == 4 && one.dirs == 3 && one.files + one.dirs == 7 && one.bytes == 10, "a folder counts 4 files and 3 folders inside it (7 items, 10 bytes)")
        let two = PropertiesWindow.tally([tree, tree.appendingPathComponent("a.txt")]) { _ in true }
        check(two.files == 5 && two.dirs == 4, "several items count the chosen folder too")
    }
}
