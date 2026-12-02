import AppKit
import Compression

/// Covers of books for the icon views: an EPUB's cover image (named in its package file) and a comic book's first page
/// (CBZ). Both are zip files, so a small zip reader finds the one image and nothing else is read or unpacked.
/// Which entry is the cover follows Strata Files' book covers (MIT).
enum BookCover {
    static let extensions: Set<String> = ["epub", "cbz"]

    /// The cover's image data, nil when the book has none (or is not a zip we can read). Books that are only in the
    /// cloud (no content here) are not opened: opening one would download it.
    static func imageData(for url: URL) -> Data? {
        guard !isDataless(url), let zip = ZipArchive(url: url) else { return nil }
        defer { zip.close() }
        let ext = url.pathExtension.lowercased()
        if ext == "cbz" { return comicPage(in: zip) }
        guard ext == "epub" else { return nil }
        return epubCover(in: zip)
    }

    /// A File Provider / iCloud placeholder: its flags say the content is not on this Mac.
    static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 || info.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// The covers are read on a queue of their own, two at a time: reading a book can wait on a slow disk, and must not hold
    /// up the Swift concurrency pool the app's other jobs run on.
    static let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "rf-book-covers"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .utility
        return q
    }()

    private static func comicPage(in zip: ZipArchive) -> Data? {
        guard let name = firstPage(zip.entries.map(\.name)), let entry = zip.entry(named: name) else { return nil }
        return zip.contents(of: entry, limit: ZipArchive.imageLimit)
    }

    private static func epubCover(in zip: ZipArchive) -> Data? {
        func xml(_ name: String) -> String? {
            zip.entry(named: name).flatMap { zip.contents(of: $0, limit: ZipArchive.xmlLimit) }.map { String(decoding: $0, as: UTF8.self) }
        }
        guard let container = xml("META-INF/container.xml"), let opfPath = opfPath(inContainer: container), let opf = xml(opfPath),
            let cover = coverPath(inPackage: opf, at: opfPath), let entry = zip.entry(named: cover)
        else { return nil }
        return zip.contents(of: entry, limit: ZipArchive.imageLimit)
    }

    // MARK: pure parts (the self-test checks them)

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "bmp", "tif", "tiff", "heic"]

    private static func isImage(_ name: String) -> Bool { imageExtensions.contains((name as NSString).pathExtension.lowercased()) }

    /// A comic's first page: the first image by name, numbers in their order (page 2 before page 10), folders and
    /// macOS' own `__MACOSX` files left out.
    static func firstPage(_ names: [String]) -> String? {
        names.filter { isImage($0) && !$0.hasPrefix("__MACOSX/") && !($0 as NSString).lastPathComponent.hasPrefix(".") }
            .min { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The package file's path from META-INF/container.xml (`<rootfile full-path="OEBPS/content.opf" …>`).
    static func opfPath(inContainer xml: String) -> String? {
        for tag in tags("rootfile", in: xml) { if let p = attributes(of: tag)["full-path"], !p.isEmpty { return p } }
        return nil
    }

    /// The cover image's path (from the archive's root) in a package file: the manifest item the cover `<meta>` names,
    /// else the item marked `cover-image`, else an image whose name says cover.
    static func coverPath(inPackage opf: String, at opfPath: String) -> String? {
        var items: [[String: String]] = []
        for tag in tags("item", in: opf) { items.append(attributes(of: tag)) }
        func path(_ href: String) -> String {
            let dir = (opfPath as NSString).deletingLastPathComponent
            let decoded = href.removingPercentEncoding ?? href
            // the path from the archive's root, with "." and ".." resolved
            var parts: [Substring] = []
            for p in (dir.isEmpty ? decoded : dir + "/" + decoded).split(separator: "/") {
                if p == "." { continue }
                if p == "..", !parts.isEmpty { parts.removeLast() } else { parts.append(p) }
            }
            return parts.joined(separator: "/")
        }
        for tag in tags("meta", in: opf) {
            let a = attributes(of: tag)
            if a["name"] == "cover", let id = a["content"], let item = items.first(where: { $0["id"] == id }), let href = item["href"] { return path(href) }
        }
        if let item = items.first(where: { ($0["properties"] ?? "").split(separator: " ").contains("cover-image") }), let href = item["href"] { return path(href) }
        let named = items.first {
            guard let href = $0["href"], isImage(href) else { return false }
            return (($0["id"] ?? "") + " " + href).range(of: "cover", options: .caseInsensitive) != nil
        }
        return named?["href"].map(path)
    }

    private static func tags(_ name: String, in xml: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "<\(name)\\b[^>]*>", options: [.caseInsensitive]) else { return [] }
        let ns = xml as NSString
        return re.matches(in: xml, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    private static func attributes(of tag: String) -> [String: String] {
        guard let re = try? NSRegularExpression(pattern: "([A-Za-z_:][-A-Za-z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')") else { return [:] }
        let ns = tag as NSString
        var out: [String: String] = [:]
        for m in re.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1))
            let value = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ns.substring(with: m.range(at: 3))
            out[key] = value
        }
        return out
    }
}

/// Just enough of the zip format to read one file out of an archive: the central directory's entries, stored or
/// deflated. The file is never mapped (a share that drops or a disk pulled out would fault the pages): the end
/// record, the directory and each entry wanted are read with seek and read. Zip64 and encrypted archives are not
/// read (nil), so a book that uses them keeps its icon.
struct ZipArchive {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let size: Int
        let headerOffset: Int
    }

    /// The most an entry of each kind may unpack to; a bigger claim is a malformed (or hostile) archive.
    static let xmlLimit = 1 << 20
    static let imageLimit = 32 << 20

    private let handle: FileHandle
    private let fileSize: Int
    let entries: [Entry]

    init?(url: URL) {
        guard let h = try? FileHandle(forReadingFrom: url), let end = try? h.seekToEnd(), end > 22, end < 1 << 40 else { return nil }
        handle = h
        fileSize = Int(end)
        // the end-of-central-directory record is within the last 64 KB + 22 bytes
        let tailStart = max(0, fileSize - 22 - 65_535)
        guard let tail = Self.read(h, at: tailStart, count: fileSize - tailStart), tail.count > 21 else {
            try? h.close()
            return nil
        }
        func u16(_ d: Data, _ o: Int) -> Int { Int(d[d.startIndex + o]) | Int(d[d.startIndex + o + 1]) << 8 }
        func u32(_ d: Data, _ o: Int) -> Int { u16(d, o) | u16(d, o + 2) << 16 }
        var eocd = -1
        var o = tail.count - 22
        while o >= 0 {
            if u32(tail, o) == 0x0605_4B50 { eocd = o; break }
            o -= 1
        }
        guard eocd >= 0 else { try? h.close(); return nil }
        let count = u16(tail, eocd + 10), size = u32(tail, eocd + 12), directory = u32(tail, eocd + 16)
        // a directory that claims more than a few MB is not a book's
        guard count != 0xFFFF, directory != 0xFFFF_FFFF, directory < fileSize, size <= 16 << 20,
            let dir = Self.read(h, at: directory, count: min(size, fileSize - directory))
        else { try? h.close(); return nil }
        var list: [Entry] = []
        var p = 0
        for _ in 0..<count {
            guard p + 46 <= dir.count, u32(dir, p) == 0x0201_4B50 else { try? h.close(); return nil }
            let flags = u16(dir, p + 8), method = u16(dir, p + 10)
            let compressed = u32(dir, p + 20), usize = u32(dir, p + 24)
            let nameLength = u16(dir, p + 28), extra = u16(dir, p + 30), comment = u16(dir, p + 32)
            let header = u32(dir, p + 42)
            guard p + 46 + nameLength <= dir.count else { try? h.close(); return nil }
            let nameBytes = dir[(dir.startIndex + p + 46)..<(dir.startIndex + p + 46 + nameLength)]
            // encrypted entries (bit 0) are skipped
            if flags & 1 == 0 { list.append(Entry(name: String(decoding: nameBytes, as: UTF8.self), method: UInt16(method), compressedSize: compressed, size: usize, headerOffset: header)) }
            p += 46 + nameLength + extra + comment
        }
        entries = list
    }

    func close() { try? handle.close() }

    private static func read(_ h: FileHandle, at offset: Int, count: Int) -> Data? {
        guard count >= 0, (try? h.seek(toOffset: UInt64(offset))) != nil else { return nil }
        guard let d = try? h.read(upToCount: count), d.count == count else { return nil }
        return d
    }

    func entry(named name: String) -> Entry? { entries.first { $0.name == name } }

    /// The file's bytes: nil for a method other than stored / deflate, a bad offset, or more than `limit` once unpacked.
    func contents(of e: Entry, limit: Int) -> Data? {
        guard e.size <= limit, e.compressedSize <= limit, e.headerOffset + 30 <= fileSize,
            let local = Self.read(handle, at: e.headerOffset, count: 30)
        else { return nil }
        let nameLength = Int(local[local.startIndex + 26]) | Int(local[local.startIndex + 27]) << 8
        let extra = Int(local[local.startIndex + 28]) | Int(local[local.startIndex + 29]) << 8
        let start = e.headerOffset + 30 + nameLength + extra
        guard start + e.compressedSize <= fileSize, let body = Self.read(handle, at: start, count: e.compressedSize) else { return nil }
        switch e.method {
        case 0:
            // stored: the two sizes are the same, or the entry is malformed
            return e.compressedSize == e.size ? body : nil
        case 8:
            guard e.size > 0 else { return Data() }
            var out = Data(count: e.size)
            let n = body.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    // Apple's COMPRESSION_ZLIB is the raw deflate stream a zip holds
                    compression_decode_buffer(
                        dst.bindMemory(to: UInt8.self).baseAddress!, e.size, src.bindMemory(to: UInt8.self).baseAddress!, e.compressedSize, nil, COMPRESSION_ZLIB)
                }
            }
            return n == e.size ? out : nil
        default: return nil
        }
    }
}
