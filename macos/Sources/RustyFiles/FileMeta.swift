import AppKit
import UniformTypeIdentifiers

/// A file's Finder comment. Spotlight keeps it as the extended attribute
/// `com.apple.metadata:kMDItemFinderComment`, a binary property list holding the text:
/// writing that attribute is what `mdls -name kMDItemFinderComment` and Spotlight searches see
/// (checked with `mdls` and `mdfind`). Whether Finder's Get Info shows a comment written this
/// way, or clears one it keeps itself, was not checked: that needs Finder scripting, which costs
/// an Automation permission prompt, so it is not used. Links are not followed: a comment on a
/// symlink stays on the symlink.
enum FinderComment {
    nonisolated static let attribute = "com.apple.metadata:kMDItemFinderComment"

    /// Sent after a comment is written, with the file's `URL` as the object and the new text
    /// (empty when removed) under "text", so a list showing the Comments column can follow.
    static let didChange = Notification.Name("rfFinderCommentDidChange")

    /// The comment, nil when there is none (or the attribute holds something else).
    nonisolated static func read(path: String) -> String? {
        let size = getxattr(path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        let got = getxattr(path, attribute, &bytes, size, 0, XATTR_NOFOLLOW)
        guard got > 0,
            let value = try? PropertyListSerialization.propertyList(from: Data(bytes.prefix(got)), options: [], format: nil) as? String
        else { return nil }
        return value.isEmpty ? nil : value
    }

    /// Writes `text` as the comment; empty text removes it, as clearing the field in Finder does.
    nonisolated static func write(_ text: String, path: String) throws {
        if text.isEmpty {
            if removexattr(path, attribute, XATTR_NOFOLLOW) != 0, errno != ENOATTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            return
        }
        let data = try PropertyListSerialization.data(fromPropertyList: text, format: .binary, options: 0)
        let done = data.withUnsafeBytes { setxattr(path, attribute, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        if done != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}

/// An editable one-or-more-line field for a file's comment: the text is written when editing
/// ends (Return, or leaving the field), ⌥Return starts a new line. A comment that cannot be
/// written is put back and the reason shown on the window.
@MainActor
final class CommentField: NSTextField, NSTextFieldDelegate {
    private(set) var url: URL
    private var saved: String
    /// Called while typing, so a container can make room for another line.
    var onResize: (() -> Void)?

    init(url: URL) {
        self.url = url
        saved = FinderComment.read(path: url.path) ?? ""
        super.init(frame: .zero)
        stringValue = saved
        font = Metrics.textXs
        placeholderString = String(localized: "Add a comment")
        bezelStyle = .roundedBezel
        isBezeled = true
        isEditable = true
        cell?.wraps = true
        cell?.isScrollable = false
        maximumNumberOfLines = 0
        lineBreakMode = .byWordWrapping
        delegate = self
        target = self
        action = #selector(commit)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Points the field at another file, without writing what was typed (call `commit` first).
    func show(_ url: URL) {
        self.url = url
        saved = FinderComment.read(path: url.path) ?? ""
        stringValue = saved
    }

    /// The file was renamed: the comment now belongs to `url`, what was typed stays.
    func retarget(_ url: URL) { self.url = url }

    /// Writes the comment if it differs from what the file has.
    @objc func commit() {
        let text = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != saved else { return }
        do {
            try FinderComment.write(text, path: url.path)
            saved = text
            stringValue = text
            NotificationCenter.default.post(name: FinderComment.didChange, object: url, userInfo: ["text": text])
        } catch {
            stringValue = saved
            if let window { NSAlert(error: error).beginSheetModal(for: window) }
        }
        onResize?()
    }

    func controlTextDidEndEditing(_ obj: Notification) { commit() }
    func controlTextDidChange(_ obj: Notification) { onResize?() }
}

/// A text file read for editing: its text with `\n` line breaks, and what it takes to write it
/// back as it was: the encoding (with its byte order mark if it had one) and the line endings.
struct TextFile {
    enum Newline: String {
        case lf = "\n", crlf = "\r\n", cr = "\r"
        var name: String {
            switch self {
            case .lf: "LF"
            case .crlf: "CRLF"
            case .cr: "CR"
            }
        }
    }

    /// The most that is opened for editing in the pane.
    static let limit = 5 * 1024 * 1024

    var text: String
    var encoding: String.Encoding
    var bom: [UInt8]
    var newline: Newline
    /// The file used more than one kind of line ending; saving makes them all `newline`.
    var mixedNewlines: Bool
    /// What the file was when read (and when last saved here): a different stamp means someone
    /// else changed it since.
    var stamp: Stamp?

    /// Which file, how big and when changed: enough to tell that a file is not the one that was read.
    struct Stamp: Equatable {
        var device: Int32
        var inode: UInt64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int

        init(_ st: stat) {
            device = st.st_dev
            inode = st.st_ino
            size = st.st_size
            seconds = st.st_mtimespec.tv_sec
            nanoseconds = st.st_mtimespec.tv_nsec
        }
    }

    /// The stamp of the file at `url` now; nil when there is no file.
    nonisolated static func stamp(of url: URL) -> Stamp? {
        var st = stat()
        return stat(url.path, &st) == 0 ? Stamp(st) : nil
    }

    /// Where the file opened for editing is now, following a rename or a move; nil when it is
    /// gone or sits in the Trash (an edit must not bring back what was thrown away).
    nonisolated static func currentLocation(of identity: FileIdentity?) -> URL? {
        guard let path = identity?.currentPath, !isInTrash(URL(fileURLWithPath: path)) else { return nil }
        return URL(fileURLWithPath: path)
    }

    nonisolated static func isInTrash(_ url: URL) -> Bool {
        url.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    var encodingName: String {
        switch encoding {
        case .utf8: bom.isEmpty ? "UTF-8" : "UTF-8 (BOM)"
        case .utf16LittleEndian: "UTF-16 LE"
        case .utf16BigEndian: "UTF-16 BE"
        case .utf32LittleEndian: "UTF-32 LE"
        case .utf32BigEndian: "UTF-32 BE"
        default: String.localizedName(of: encoding)
        }
    }

    struct Unreadable: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// What a file allows, found without reading all of it.
    enum Availability: Equatable {
        /// Not a text file: nothing to offer.
        case notText
        /// A text file that cannot be edited here, and why.
        case blocked(String)
        case editable
    }

    /// Whether `url` is text the pane can edit: a text or source code type (or a file whose type
    /// says nothing, like a Makefile or a dotfile, that looks like text), small enough, and
    /// writable.
    nonisolated static func availability(_ url: URL) -> Availability {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentTypeKey, .isWritableKey, .isUserImmutableKey, .volumeIsReadOnlyKey,
        ]
        guard let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true else { return .notText }
        let type = v.contentType
        var text = type?.conforms(to: .text) == true
        if !text {
            // types that say nothing (dotfiles, Makefile, LICENSE) or lists that may be plain XML
            let vague = type == nil || type?.isDynamic == true || type == .data || type == .unixExecutable
                || type?.conforms(to: .propertyList) == true || type?.conforms(to: .xml) == true
            guard vague, looksLikeText(url) else { return .notText }
            text = true
        }
        if let size = v.fileSize, size > limit {
            return .blocked(String(localized: "Too large to edit here (over 5 MB)."))
        }
        if v.volumeIsReadOnly == true { return .blocked(String(localized: "On a read-only disk.")) }
        if v.isUserImmutable == true { return .blocked(String(localized: "Locked: unlock it in Properties to edit.")) }
        if v.isWritable == false { return .blocked(String(localized: "Read only: its permissions don’t let you change it.")) }
        return .editable
    }

    /// The first bytes hold no zero byte and are text in UTF-8 (a character cut off at the end
    /// of the sample is allowed), UTF-16 or UTF-32 with a mark.
    nonisolated private static func looksLikeText(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 4096), !head.isEmpty else { return true }
        if split(head).mark != nil { return true }
        if head.contains(0) { return false }
        for cut in 0...min(3, head.count - 1) where String(data: head.dropLast(cut), encoding: .utf8) != nil { return true }
        return false
    }

    /// A byte order mark at the start, with the encoding it tells, and the bytes after it.
    nonisolated private static func split(_ data: Data) -> (mark: String.Encoding?, bytes: [UInt8], body: Data) {
        let b = [UInt8](data.prefix(4))
        func cut(_ n: Int, _ e: String.Encoding) -> (String.Encoding?, [UInt8], Data) { (e, Array(b.prefix(n)), data.dropFirst(n)) }
        if b.starts(with: [0xEF, 0xBB, 0xBF]) { return cut(3, .utf8) }
        if b.starts(with: [0xFF, 0xFE, 0, 0]) { return cut(4, .utf32LittleEndian) }
        if b.starts(with: [0, 0, 0xFE, 0xFF]) { return cut(4, .utf32BigEndian) }
        if b.starts(with: [0xFF, 0xFE]) { return cut(2, .utf16LittleEndian) }
        if b.starts(with: [0xFE, 0xFF]) { return cut(2, .utf16BigEndian) }
        return (nil, [], data)
    }

    /// Reads and decodes `url`. Throws `Unreadable` for what cannot be edited without
    /// changing the file's bytes in places the user never touched.
    nonisolated static func load(_ url: URL) throws -> TextFile {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var st = stat()
        let stamp = fstat(handle.fileDescriptor, &st) == 0 ? Stamp(st) : nil
        let data = try handle.readToEnd() ?? Data()
        guard data.count <= limit else { throw Unreadable(reason: String(localized: "Too large to edit here (over 5 MB).")) }
        let (mark, bom, body) = split(data)
        var encoding = mark ?? .utf8
        var decoded: String?
        if mark == nil {
            if body.contains(0) { throw Unreadable(reason: String(localized: "This file isn’t plain text.")) }
            decoded = String(data: body, encoding: .utf8)
            if decoded == nil {
                // an older single-byte encoding: let Foundation guess, never accepting a lossy reading
                var lossy = ObjCBool(false)
                var out: NSString?
                let guess = NSString.stringEncoding(
                    for: body, encodingOptions: [.suggestedEncodingsKey: [NSNumber(value: String.Encoding.windowsCP1250.rawValue), NSNumber(value: String.Encoding.windowsCP1252.rawValue)], .useOnlySuggestedEncodingsKey: false, .allowLossyKey: false],
                    convertedString: &out, usedLossyConversion: &lossy)
                if guess != 0, !lossy.boolValue, let out {
                    encoding = String.Encoding(rawValue: guess)
                    decoded = out as String
                }
            }
        } else {
            decoded = String(data: body, encoding: encoding)
        }
        guard let raw = decoded else { throw Unreadable(reason: String(localized: "Its text encoding isn’t one that can be edited here.")) }
        // the bytes must come back the same from the text, or saving would change the file
        guard Data(bom) + (raw.data(using: encoding) ?? Data()) == data else {
            throw Unreadable(reason: String(localized: "Its text encoding isn’t one that can be edited here."))
        }
        var crlf = 0, lf = 0, cr = 0
        var previous: UInt8 = 0
        for u in raw.utf8 {
            if u == 10 { if previous == 13 { crlf += 1; cr -= 1 } else { lf += 1 } } else if u == 13 { cr += 1 }
            previous = u
        }
        let newline: Newline = crlf > lf && crlf >= cr ? .crlf : cr > lf ? .cr : .lf
        let kinds = [crlf, lf, cr].filter { $0 > 0 }.count
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return TextFile(text: text, encoding: encoding, bom: bom, newline: newline, mixedNewlines: kinds > 1, stamp: stamp)
    }

    /// The bytes of `text` in the file's encoding and line endings; nil when it holds a character
    /// the encoding has no code for.
    func bytes(of text: String) -> Data? {
        // pasted text may bring its own breaks: all become "\n" first, then the file's own kind
        var lines = text
        if lines.utf8.contains(13) { lines = lines.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
        if newline != .lf { lines = lines.replacingOccurrences(of: "\n", with: newline.rawValue) }
        guard let body = lines.data(using: encoding) else { return nil }
        return Data(bom) + body
    }

    /// Writes `text` to `url`, in this file's encoding and line endings; the stamp becomes the
    /// saved file's.
    mutating func save(_ text: String, to url: URL) throws {
        guard let data = bytes(of: text) else {
            throw Unreadable(reason: String(localized: "Some characters can’t be saved in \(encodingName). Remove them and save again."))
        }
        try AtomicSave.write(data, to: url)
        stamp = Self.stamp(of: url)
    }
}

/// A file held by an open descriptor, which stays with the file when it is renamed or moved:
/// the system can say where it is now. The descriptor only watches (`O_EVTONLY`): it does not
/// keep a disk from being ejected.
final class FileIdentity: @unchecked Sendable {
    private let fd: Int32
    private let device: dev_t
    private let inode: ino_t

    init?(path: String) {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0 else { close(fd); return nil }
        self.fd = fd
        device = st.st_dev
        inode = st.st_ino
    }

    deinit { close(fd) }

    /// The file's path now, nil when no file by that identity is left there (deleted, or the
    /// name taken by another file).
    var currentPath: String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        let path = String(cString: buffer)
        var st = stat()
        guard stat(path, &st) == 0, st.st_dev == device, st.st_ino == inode else { return nil }
        return path
    }
}

/// The creation date and the date added of a file, which a replacement file has to inherit.
enum FileTimes {
    /// ATTR_CMN_CRTIME | ATTR_CMN_ADDEDTIME, in the order the system packs them.
    private nonisolated static var wanted: attrgroup_t { attrgroup_t(ATTR_CMN_CRTIME) | attrgroup_t(ATTR_CMN_ADDEDTIME) }

    nonisolated static func read(_ path: String) -> (created: timespec, added: timespec)? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = wanted
        var buffer = [UInt8](repeating: 0, count: 4 + 2 * MemoryLayout<timespec>.size)
        guard getattrlist(path, &list, &buffer, buffer.count, UInt32(FSOPT_NOFOLLOW)) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            (raw.loadUnaligned(fromByteOffset: 4, as: timespec.self), raw.loadUnaligned(fromByteOffset: 4 + MemoryLayout<timespec>.size, as: timespec.self))
        }
    }

    @discardableResult
    nonisolated static func write(_ times: (created: timespec, added: timespec), to path: String) -> Bool {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = wanted
        var buffer = [timespec](repeating: timespec(), count: 2)
        buffer[0] = times.created
        buffer[1] = times.added
        return setattrlist(path, &list, &buffer, 2 * MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)) == 0
    }
}

/// Replaces a file's contents without ever leaving it half written, and without changing what
/// the file is: the new bytes are written to a hidden file beside it, which gets the original's
/// permissions, flags, ACL, extended attributes (comments, tags, quarantine), creation date and
/// date added, and then takes its place in one `rename`.
///
/// That would change the file for someone, so it is not done for a file that belongs to another
/// user (the copy would be ours) or that has other hard links (they would keep the old text), nor
/// where the folder can't take a new file: those are written in place, which keeps the same
/// file but not the all-or-nothing: space is reserved first, the file is never cut short before
/// the new bytes are in, and it is flushed to disk at the end.
enum AtomicSave {
    nonisolated static func write(_ data: Data, to url: URL) throws {
        let target = url.resolvingSymlinksInPath().path
        var st = stat()
        guard stat(target, &st) == 0 else {
            // nothing there to keep or to replace: a new file (the one that was thrown away, brought back on request)
            if errno == ENOENT { return try create(data, target) }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        if st.st_uid != geteuid() || st.st_nlink > 1 { return try inPlace(data, target) }
        // short, so that a name near the limit still has room for it
        let temp = (target as NSString).deletingLastPathComponent + "/.rf-" + String(UUID().uuidString.prefix(12))
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            // only a folder we may not add files to sends us the other way; anything else is an error
            if errno == EACCES || errno == EPERM { return try inPlace(data, target) }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        var failure: Error?
        do {
            try writeAll(data, to: fd, at: 0)
            if fsync(fd) != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        } catch { failure = error }
        close(fd)
        if failure == nil {
            // ACL, mode / owner / flags, extended attributes: everything but the contents
            let kept = copyfile(target, temp, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_STAT | COPYFILE_XATTR))
            if kept != 0 {
                // what the file is could not be carried over: leave it where it is and write into it
                unlink(temp)
                return try inPlace(data, target)
            }
            if let times = FileTimes.read(target) { FileTimes.write(times, to: temp) }
            // modified now, as any save is
            utimes(temp, nil)
            if rename(temp, target) != 0 { failure = POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        if let failure {
            unlink(temp)
            throw failure
        }
    }

    /// A new file: exclusive, so a file that appeared meanwhile is never written over; mode as a
    /// new file gets it (0666 less the umask).
    nonisolated static func create(_ data: Data, _ path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o666)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        do {
            try writeAll(data, to: fd, at: 0)
            if fsync(fd) != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            close(fd)
        } catch {
            close(fd)
            unlink(path)
            throw error
        }
    }

    nonisolated private static func writeAll(_ data: Data, to fd: Int32, at start: Int) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = pwrite(fd, buffer.baseAddress! + offset, buffer.count - offset, off_t(start + offset))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                offset += n
            }
        }
    }

    /// Writes `data` to a hidden sibling of `path` and removes it again; throws only when the disk is full.
    nonisolated private static func proveRoom(for data: Data, besides path: String) throws {
        let probe = (path as NSString).deletingLastPathComponent + "/.rf-" + String(UUID().uuidString.prefix(12))
        let fd = open(probe, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return }
        defer {
            close(fd)
            unlink(probe)
        }
        do {
            try writeAll(data, to: fd, at: 0)
            if fsync(fd) != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        } catch let error as POSIXError where error.code == .ENOSPC || error.code == .EDQUOT {
            throw error
        } catch {}
    }

    nonisolated private static func inPlace(_ data: Data, _ path: String) throws {
        // Overwriting needs fresh blocks for the whole text where a volume keeps old ones (APFS with
        // snapshots), not only for the growth. So the whole text is written beside the file first:
        // if there is no room for that, nothing of the file has been touched. (A folder that can't
        // take the sibling is the usual reason to be here: then there is nothing to try.)
        try proveRoom(for: data, besides: path)
        let fd = open(path, O_WRONLY)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var st = stat()
        fstat(fd, &st)
        // room for the growth first, so a full disk is found before anything is touched
        let growth = Int64(data.count) - Int64(st.st_size)
        if growth > 0 {
            var store = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: off_t(growth), fst_bytesalloc: 0)
            if fcntl(fd, F_PREALLOCATE, &store) != 0, errno == ENOSPC || errno == EDQUOT { throw POSIXError(.init(rawValue: errno) ?? .ENOSPC) }
        }
        try writeAll(data, to: fd, at: 0)
        if ftruncate(fd, off_t(data.count)) != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        if fsync(fd) != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
