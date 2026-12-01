import AppKit
import ImageIO
import UniformTypeIdentifiers

/// The bulk rename's checks for RF_SELFTEST (called from SelfTest): the rule engine on fixed
/// dates, conflict detection, presets, the metadata of a picture made here, and a real rename
/// in the scratch folder with its undo.
@MainActor
enum RenameSelfTest {
    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ v: T) { value = v }
    }

    static func run(root: URL, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        // 2026-07-28 14:05:09 UTC, and "now" a day later, in a zone and a language that never change
        var c = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(identifier: "UTC"), year: 2026, month: 7, day: 28, hour: 14, minute: 5, second: 9)
        let modified = c.date!
        c.day = 20
        c.hour = 8
        let created = c.date!
        c.day = 29
        let now = c.date!
        var ctx = RenameContext()
        ctx.now = now
        ctx.timeZone = TimeZone(identifier: "UTC")!
        ctx.locale = Locale(identifier: "en_US_POSIX")

        func file(_ name: String, dir: Bool = false, meta: [RenameMeta: RenameMetaValue] = [:]) -> RenameFile {
            RenameFile(name: name, isDir: dir, modified: modified, created: created, meta: meta)
        }
        func names(_ files: [RenameFile], _ rules: [RenameRule]) -> [String] { RenameEngine.compute(files: files, rules: rules, context: ctx).names }
        func one(_ name: String, _ rule: RenameRule, dir: Bool = false) -> String { names([file(name, dir: dir)], [rule])[0] }
        func rule(_ kind: RenameRuleKind, _ set: (inout RenameRule) -> Void = { _ in }) -> RenameRule {
            var r = RenameRule(kind)
            set(&r)
            return r
        }

        // change case: four kinds, on the name, the extension or both
        let split = RenameEngine.split("photo.tar.gz", isDir: false)
        check(split.stem == "photo.tar" && split.ext == "gz" && RenameEngine.split(".gitignore", isDir: false).ext.isEmpty && RenameEngine.split("v1.2", isDir: true).ext.isEmpty, "the extension is what follows the last dot; a dotfile and a folder have none")
        check(one("IMG_001 FOO.JPG", rule(.changeCase) { $0.caseStyle = .lower }) == "img_001 foo.JPG", "lowercase touches the name only")
        check(one("img foo.jpg", rule(.changeCase) { $0.caseStyle = .upper; $0.target = .ext }) == "img foo.JPG", "UPPERCASE on the extension only")
        check(one("hELLO wORLD-foo.TXT", rule(.changeCase) { $0.caseStyle = .title; $0.target = .both }) == "Hello World-Foo.txt", "Title Case on both leaves the extension lowercase")
        check(one("don't stop 3d.png", rule(.changeCase) { $0.caseStyle = .title }) == "Don't Stop 3d.png", "Title Case keeps an apostrophe inside its word")
        check(one("hELLO wORLD.TXT", rule(.changeCase) { $0.caseStyle = .sentence; $0.target = .both }) == "Hello world.txt", "Sentence case: first letter up, the rest down")
        var turkish = ctx
        turkish.turkish = true
        check(RenameEngine.compute(files: [file("irmak.AVI")], rules: [rule(.changeCase) { $0.caseStyle = .upper; $0.target = .both }], context: turkish).names[0] == "İRMAK.AVI", "Turkish uppercase has the dotted İ, the extension stays plain")

        // replace text: plain, case, regular expressions with groups, extension, both
        check(one("IMG_1 img_2.jpg", rule(.replace) { $0.find = "img"; $0.replacement = "P" }) == "P_1 P_2.jpg", "replace ignores case by default")
        check(one("IMG_1 img_2.jpg", rule(.replace) { $0.find = "img"; $0.replacement = "P"; $0.matchCase = true }) == "IMG_1 P_2.jpg", "replace can match case")
        check(one("2026-07.txt", rule(.replace) { $0.find = "(\\d+)-(\\d+)"; $0.replacement = "$2-$1"; $0.regex = true }) == "07-2026.txt", "a regular expression replaces with $1 groups")
        check(one("a.b.txt", rule(.replace) { $0.find = "."; $0.replacement = "$1" }) == "a$1b.txt", "without regular expressions, $1 and the dot are plain text")
        check(one("photo.jpeg", rule(.replace) { $0.find = "jpeg"; $0.replacement = "jpg"; $0.target = .ext }) == "photo.jpg", "replace in the extension")
        check(one("jpeg.jpeg", rule(.replace) { $0.find = "jpeg"; $0.replacement = "x"; $0.target = .both }) == "x.x", "replace in name and extension")
        check(one("a b.txt", rule(.replace) { $0.find = ""; $0.replacement = "x" }) == "a b.txt", "an empty search changes nothing")
        let bad = RenameEngine.compute(files: [file("a.txt")], rules: [rule(.replace) { $0.find = "(["; $0.regex = true }], context: ctx)
        check(bad.errors[0] != nil && bad.names == ["a.txt"], "a regular expression that does not compile is reported and changes nothing")

        // add text: both ends, a position, beyond the length, from the end, the extension
        func text(_ pos: RenamePosition, _ n: Int = 0, target: RenameTarget = .name, dir: Bool = false) -> String {
            one("abcdef.txt", rule(.addText) { $0.text = "X"; $0.position = pos; $0.offset = n; $0.target = target }, dir: dir)
        }
        check(text(.start) == "Xabcdef.txt" && text(.end) == "abcdefX.txt", "add text at the beginning and at the end")
        check(text(.fromStart, 3) == "abcXdef.txt" && text(.fromEnd, 2) == "abcdXef.txt", "add text at a position from either end")
        check(text(.fromStart, 99) == "abcdefX.txt" && text(.fromEnd, 99) == "Xabcdef.txt" && text(.fromStart, -4) == "Xabcdef.txt", "a position beyond the length lands at that end")
        check(text(.end, target: .ext) == "abcdef.txtX" && text(.end, target: .ext, dir: true) == "abcdef.txt", "add text to the extension; a folder has none")
        check(one("noext", rule(.addText) { $0.text = "md"; $0.target = .ext }) == "noext.md", "text added to a missing extension makes one")
        check(one("é.txt", rule(.addText) { $0.text = "-"; $0.position = .fromStart; $0.offset = 1 }) == "é-.txt", "positions count characters, not bytes")

        // add date: modified, created, current, formats, positions, taken from metadata
        func date(_ src: RenameDateSource, _ fmt: String, _ pos: RenamePosition = .start, sep: String = "_", at: Int = 1, meta: [RenameMeta: RenameMetaValue] = [:], name: String = "photo.jpg") -> String {
            names([file(name, meta: meta)], [rule(.addDate) { $0.dateSource = src; $0.dateFormat = fmt; $0.position = pos; $0.offset = at; $0.separator = sep }])[0]
        }
        check(date(.modified, "yyyy-MM-dd") == "2026-07-28_photo.jpg", "add the modification date at the beginning")
        check(date(.created, "dd.MM.yyyy", .end, sep: "-") == "photo-20.07.2026.jpg", "add the creation date at the end")
        check(date(.current, "yyyyMMdd_HHmmss") == "20260729_080509_photo.jpg", "add the current date with a custom format")
        check(date(.modified, "yyyy-MM-dd HH.mm.ss", .fromStart, sep: "", name: "ab.jpg") == "a2026-07-28 14.05.09b.jpg", "a date in the middle, no separator")
        check(date(.modified, "yyyy", .fromStart, sep: "_", name: "ab.jpg") == "a_2026_b.jpg", "the separator goes on both sides of a date in the middle")
        let taken = Calendar(identifier: .gregorian).date(from: DateComponents(timeZone: TimeZone(identifier: "UTC"), year: 2025, month: 6, day: 28, hour: 9, minute: 30))!
        check(date(.taken, "yyyy-MM-dd", meta: [.dateTaken: .date(taken)]) == "2025-06-28_photo.jpg", "add the date the photo was taken")
        let missingTaken = RenameEngine.compute(files: [file("a.jpg"), file("b.jpg", meta: [.dateTaken: .date(taken)])], rules: [rule(.addDate) { $0.dateSource = .taken }], context: ctx)
        check(missingTaken.names == ["a.jpg", "2025-06-28_b.jpg"] && missingTaken.missing[0] == 1, "a file with no date taken keeps its name and is counted")

        // add sequence number: start, step, padding, position
        func seq(_ pos: RenamePosition, start: Int = 1, step: Int = 1, digits: Int = 0, n: Int = 0) -> [String] {
            names(["a.txt", "b.txt", "c.txt"].map { file($0) }, [rule(.addSequence) { $0.position = pos; $0.start = start; $0.step = step; $0.digits = digits; $0.offset = n }])
        }
        check(seq(.end, start: 5, step: 5, digits: 3) == ["a_005.txt", "b_010.txt", "c_015.txt"], "sequence numbers with start, step and zero padding")
        check(seq(.start) == ["1_a.txt", "2_b.txt", "3_c.txt"], "sequence numbers without padding, at the beginning")
        check(seq(.fromStart, digits: 2, n: 1) == names(["a.txt", "b.txt", "c.txt"].map { file($0) }, [rule(.addSequence) { $0.position = .end; $0.digits = 2 }]), "a position beyond a one-letter name is the end")
        check(seq(.end, start: 2, step: -1, digits: 2) == ["a_02.txt", "b_01.txt", "c_00.txt"] && seq(.end, start: 0, step: -2, digits: 2)[2] == "c_-04.txt", "a counting-down sequence, with a sign for negatives")

        check(names([file("a.txt")], [rule(.addSequence) { $0.start = Int.min; $0.digits = 2; $0.position = .end }]) == ["a_-9223372036854775808.txt"], "a sequence number of Int.min does not crash")
        check(names([file("a.txt"), file("b.txt")], [rule(.addSequence) { $0.start = Int.max; $0.step = Int.max; $0.position = .end }]).count == 2, "a sequence that overflows wraps instead of crashing")
        check(names([file("a.txt")], [rule(.pattern) { $0.pattern = "{n:99}"; $0.start = Int.min }]).count == 1, "a pattern counter of Int.min does not crash")

        // metadata values: text is made safe for a name, dates take the format
        let meta: [RenameMeta: RenameMetaValue] = [.title: .text("AC/DC: Live?"), .dimensions: .text("4032x3024"), .contentCreated: .date(taken)]
        check(names([file("t.mp3", meta: meta)], [rule(.metadata) { $0.meta = .title; $0.position = .end }]) == ["t_AC-DC- Live-.mp3"], "a title from metadata loses the characters a name cannot have")
        check(names([file("t.mp3", meta: meta)], [rule(.metadata) { $0.meta = .contentCreated; $0.dateFormat = "yyyy" }]) == ["2025_t.mp3"], "a date field of the metadata takes the date format")
        let noMeta = RenameEngine.compute(files: [file("t.mp3")], rules: [rule(.metadata) { $0.meta = .album }], context: ctx)
        check(noMeta.names == ["t.mp3"] && noMeta.missing[0] == 1, "a missing metadata value leaves the name alone")

        // name from a pattern
        check(names(["a.txt", "b.txt"].map { file($0) }, [rule(.pattern) { $0.pattern = "Trip {n:03} {date} {foo}"; $0.start = 7 }]) == ["Trip 007 2026-07-28 {foo}.txt", "Trip 008 2026-07-28 {foo}.txt"], "a pattern with counter, date and an unknown word kept as typed")
        check(one("a.TXT", rule(.pattern) { $0.pattern = "{name}-{ext}"; $0.target = .both }) == "a.TXT-TXT", "a pattern on the whole name")

        // the order matters: rules run one after the other
        let replaceSpaces = rule(.replace) { $0.find = " "; $0.replacement = "_" }
        let upper = rule(.changeCase) { $0.caseStyle = .upper }
        let tail = rule(.addText) { $0.text = "-x"; $0.position = .end }
        let a = one("a b.txt", replaceSpaces)
        check(names([file("a b.txt")], [replaceSpaces, upper, tail]) == ["A_B-x.txt"] && names([file("a b.txt")], [tail, upper, replaceSpaces]) == ["A_B-X.txt"] && a == "a_b.txt", "rules apply in order")
        check(names([file("a.txt")], []) == ["a.txt"], "no rules, no change")

        // conflicts: invalid characters, two items one name, a name taken in the folder
        let problems = renameCheck(old: ["bad?.txt", "x", "y", "p", "q"], new: ["bad?.txt", "y:z", "k", "k", "taken.txt"], existing: ["Taken.TXT"])
        check(problems[0] == nil, "an unchanged name is not judged on its characters")
        check(problems[1] == .invalidChars, "a new name with a forbidden character is a conflict")
        check(problems[2] == .duplicate && problems[3] == .duplicate, "two items with the same new name are both conflicts")
        check(problems[4] == .exists, "a name already in the folder (any case) is a conflict")
        check(renameCheck(old: ["a"], new: [""], existing: [])[0] == .empty && renameCheck(old: ["a"], new: ["a "], existing: [])[0] == .trailingDotSpace, "an empty name and one ending in a space are conflicts")

        // presets: saved, replaced by name, renamed, deleted, and read back with settings missing
        let suite = "com.rustyfiles.selftest.rename.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = RenamePresetStore(defaults: defaults)
        let first = store.save(name: "Photos", rules: [replaceSpaces, tail])
        store.save(name: "photos", rules: [upper])
        check(store.all.count == 1 && store.all[0].rules == [upper] && store.all[0].id == first.id, "saving under a name taken replaces that preset")
        let second = store.save(name: "Music", rules: [replaceSpaces, rule(.addSequence) { $0.digits = 3 }, rule(.metadata) { $0.meta = .iso }])
        store.rename(first.id, to: "Pictures")
        check(store.all.map(\.name) == ["Pictures", "Music"] && store.all[1].rules.count == 3 && store.all[1].rules[2].meta == .iso, "presets are renamed and keep their rules")
        store.delete(second.id)
        check(store.all.map(\.name) == ["Pictures"], "a preset is deleted")
        let old = try? JSONDecoder().decode(RenameRule.self, from: Data(#"{"kind":"addText","text":"x","future":1}"#.utf8))
        check(old?.kind == .addText && old?.text == "x" && old?.position == .end && old?.separator == "_", "a saved rule missing settings reads back with defaults")
        // one entry that does not read costs the others nothing, and is not dropped by a save
        let good = (try? JSONEncoder().encode(store.all)) ?? Data()
        var raw = (try? JSONSerialization.jsonObject(with: good) as? [Any]) ?? []
        raw.insert(["name": 5, "rules": "junk"] as [String: Any], at: 0)
        defaults.set(try? JSONSerialization.data(withJSONObject: raw), forKey: "renamePresets")
        check(store.all.map(\.name) == ["Pictures"], "a preset entry that does not read is skipped, the others stay")
        store.save(name: "Docs", rules: [tail])
        let after = (defaults.data(forKey: "renamePresets").flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] }) ?? []
        check(store.all.map(\.name) == ["Pictures", "Docs"] && after.count == 3, "saving keeps the entry that did not read (\(after.count) stored)")
        let garbage = Data("not a list".utf8)
        defaults.set(garbage, forKey: "renamePresets")
        store.delete(first.id)
        check(defaults.data(forKey: "renamePresets") == garbage && !store.takeResetNotice(), "deleting from an unreadable list changes nothing")
        let fresh = store.save(name: "X", rules: [tail])
        check(defaults.data(forKey: "renamePresets.unreadable") == garbage && store.all.map(\.id) == [fresh.id], "an unreadable stored value is kept under another key and a new list starts")
        check(store.takeResetNotice() && !store.takeResetNotice(), "the user is told once")
        defaults.set(garbage, forKey: "renamePresets")
        store.save(name: "Y", rules: [tail])
        check(defaults.data(forKey: "renamePresets.unreadable") == garbage && defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("renamePresets.unreadable.") }.count == 1, "a second bad value does not replace the first backup")
        // the suite leaves nothing behind: the domain, and the plist cfprefsd may still write for it
        defaults.removePersistentDomain(forName: suite)
        defaults.synchronize()
        let plist = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(suite).plist")
        try? fm.removeItem(at: plist)

        // metadata of a real picture (EXIF made here), read the way the window reads it
        let dir = root.appendingPathComponent("rename")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let jpg = dir.appendingPathComponent("IMG_0001.jpg")
        let exifProps: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2025:06:28 14:03:09", kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifExposureTime: 0.004,
                kCGImagePropertyExifFocalLength: 50, kCGImagePropertyExifISOSpeedRatings: [100],
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "TestCam X1"] as [CFString: Any],
        ]
        if let gc = CGContext(data: nil, width: 8, height: 6, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let image = gc.makeImage(), let dest = CGImageDestinationCreateWithURL(jpg as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        {
            CGImageDestinationAddImage(dest, image, exifProps as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        let box = Box<[RenameMeta: RenameMetaValue]>([:])
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await RenameMetadata.load(jpg)
            sem.signal()
        }
        sem.wait()
        let m = box.value
        check(m[.dimensions] == .text("8x6") && m[.deviceModel] == .text("TestCam X1") && m[.fNumber] == .text("f2.8") && m[.exposureTime] == .text("1-250s"), "a picture's size, camera, aperture and exposure are read")
        check(m[.focalLength] == .text("50mm") && m[.iso] == .text("ISO100"), "its focal length and ISO are read")
        var local = ctx
        local.timeZone = .current
        let shot = RenameEngine.compute(files: [file("IMG_0001.jpg", meta: m)], rules: [rule(.addDate) { $0.dateSource = .taken; $0.dateFormat = "yyyyMMdd_HHmmss" }, rule(.metadata) { $0.meta = .deviceModel; $0.position = .end }], context: local).names
        check(shot == ["20250628_140309_IMG_0001_TestCam X1.jpg"], "the date taken and the camera name the picture (\(shot))")

        // a real rename in the scratch folder: a swap, a case change, one undo step for all of it
        let um = FileUndo.shared.manager
        let work = dir.appendingPathComponent("work")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        for (n, body) in [("1.txt", "one"), ("2.txt", "two"), ("Photo.TXT", "three")] { try? body.write(to: work.appendingPathComponent(n), atomically: true, encoding: .utf8) }
        let existing = (try? fm.contentsOfDirectory(atPath: work.path)) ?? []
        let old3 = ["1.txt", "2.txt", "Photo.TXT"]
        // 1.txt <-> 2.txt through two rules: "1" -> "9", "2" -> "1", "9" -> "2"; Photo.TXT -> photo.txt
        let rules3 = [
            rule(.replace) { $0.find = "1"; $0.replacement = "9" }, rule(.replace) { $0.find = "2"; $0.replacement = "1" }, rule(.replace) { $0.find = "9"; $0.replacement = "2" },
            rule(.changeCase) { $0.caseStyle = .lower; $0.target = .both },
        ]
        let new3 = RenameEngine.compute(files: old3.map { file($0) }, rules: rules3, context: ctx).names
        let judged = renameCheck(old: old3, new: new3, existing: existing.filter { !old3.contains($0) })
        check(new3 == ["2.txt", "1.txt", "photo.txt"] && judged.allSatisfy { $0 == nil }, "a swap of two names and a case change are not conflicts (\(new3))")
        let pairs = zip(old3, new3).filter { $0 != $1 }.map { (from: $0, to: $1) }
        do {
            let undo = try RenameRunner.run(pairs, in: work)
            FileUndo.shared.record(undo, title: "Bulk Rename")
            func read(_ n: String) -> String? { try? String(contentsOf: work.appendingPathComponent(n), encoding: .utf8) }
            let listed = ((try? fm.contentsOfDirectory(atPath: work.path)) ?? []).sorted()
            check(read("2.txt") == "one" && read("1.txt") == "two" && listed == ["1.txt", "2.txt", "photo.txt"], "the rename swaps the files and leaves no temporary name (\(listed))")
            check(um.undoMenuItemTitle.contains("Bulk Rename"), "Edit says what undo does (\(um.undoMenuItemTitle))")
            um.undo()
            let back = ((try? fm.contentsOfDirectory(atPath: work.path)) ?? []).sorted()
            check(read("1.txt") == "one" && read("2.txt") == "two" && read("Photo.TXT") == "three" && back == ["1.txt", "2.txt", "Photo.TXT"], "one ⌘Z takes the whole rename back (\(back))")
            um.redo()
            check(read("2.txt") == "one" && read("photo.txt") == "three", "redo does it again")
            um.undo()
        } catch {
            check(false, "the real rename ran: \(error)")
        }

        // a rename that fails part-way is taken back: nothing under a temporary name, nothing renamed
        let fail = dir.appendingPathComponent("fail")
        try? fm.createDirectory(at: fail, withIntermediateDirectories: true)
        for (n, body) in [("a.txt", "A"), ("b.txt", "B"), ("c.txt", "C")] { try? body.write(to: fail.appendingPathComponent(n), atomically: true, encoding: .utf8) }
        let rotate = [(from: "a.txt", to: "b.txt"), (from: "b.txt", to: "c.txt"), (from: "c.txt", to: "a.txt")]
        for failingStep in 1...6 {
            var calls = 0
            // the failing call is the one in the plan; the calls that take steps back all succeed
            let mover: (URL, URL) throws -> Void = { from, to in
                calls += 1
                if calls == failingStep { throw CocoaError(.fileWriteNoPermission) }
                try fm.moveItem(at: from, to: to)
            }
            var failed = false
            do { _ = try RenameRunner.run(rotate, in: fail, move: mover) } catch let e as RenameFailure { failed = e.undo == nil } catch {}
            let left = ((try? fm.contentsOfDirectory(atPath: fail.path)) ?? []).sorted()
            func body(_ n: String) -> String? { try? String(contentsOf: fail.appendingPathComponent(n), encoding: .utf8) }
            check(failed && left == ["a.txt", "b.txt", "c.txt"] && body("a.txt") == "A" && body("b.txt") == "B" && body("c.txt") == "C", "a rename failing at step \(failingStep) is taken back whole, no temporary names (\(left))")
        }
        // a step that will not go back stays undoable
        var calls = 0
        let stubborn: (URL, URL) throws -> Void = { from, to in
            calls += 1
            if calls == 3 || calls == 4 { throw CocoaError(.fileWriteNoPermission) }
            try fm.moveItem(at: from, to: to)
        }
        var undoLeft: FileOp?
        do { _ = try RenameRunner.run(rotate, in: fail, move: stubborn) } catch let e as RenameFailure { undoLeft = e.undo } catch {}
        if let undoLeft { _ = try? undoLeft.perform() }
        let healed = ((try? fm.contentsOfDirectory(atPath: fail.path)) ?? []).sorted()
        check(undoLeft != nil && healed == ["a.txt", "b.txt", "c.txt"], "what could not be put back is handed over as an undo, and it works (\(healed))")
    }
}
