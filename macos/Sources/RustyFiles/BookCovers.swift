import AppKit
import Compression

/// Covers of books for the icon views: an EPUB's cover image (named in its package file) and a comic book's first page
/// (CBZ). Both are zip files, so a small zip reader finds the one image and nothing else is read or unpacked.
/// Which entry is the cover follows Strata Files' book covers (MIT).
enum BookCover {
    static let extensions: Set<String> = ["epub", "cbz"]

    /// The cover's image data, nil when the book has none (or is not a zip we can read).
    static func imageData(for url: URL) -> Data? {
        guard let zip = ZipArchive(url: url) else { return nil }
        let ext = url.pathExtension.lowercased()
        if ext == "cbz" { return comicPage(in: zip) }
        guard ext == "epub" else { return nil }
        return epubCover(in: zip)
    }

    private static func comicPage(in zip: ZipArchive) -> Data? {
        guard let name = firstPage(zip.entries.map(\.name)), let entry = zip.entry(named: name) else { return nil }
        return zip.contents(of: entry)
    }

    private static func epubCover(in zip: ZipArchive) -> Data? {
        guard let container = zip.entry(named: "META-INF/container.xml").flatMap(zip.contents(of:)).flatMap({ String(decoding: $0, as: UTF8.self) }),
            let opfPath = opfPath(inContainer: container), let opfEntry = zip.entry(named: opfPath),
            let opf = zip.contents(of: opfEntry).map({ String(decoding: $0, as: UTF8.self) }),
            let cover = coverPath(inPackage: opf, at: opfPath), let entry = zip.entry(named: cover)
        else { return nil }
        return zip.contents(of: entry)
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
/// deflated. Zip64 and encrypted archives are not read (nil), so a book that uses them keeps its icon.
struct ZipArchive {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let size: Int
        let headerOffset: Int
    }

    private let data: Data
    let entries: [Entry]

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count > 22 else { return nil }
        self.data = data
        func u16(_ o: Int) -> Int { Int(data[data.startIndex + o]) | Int(data[data.startIndex + o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        // the end-of-central-directory record is within the last 64 KB + 22 bytes
        var eocd = -1
        var o = data.count - 22
        while o >= max(0, data.count - 22 - 65_535) {
            if u32(o) == 0x0605_4B50 { eocd = o; break }
            o -= 1
        }
        guard eocd >= 0 else { return nil }
        let count = u16(eocd + 10), directory = u32(eocd + 16)
        guard count != 0xFFFF, directory != 0xFFFF_FFFF, directory < data.count else { return nil }
        var list: [Entry] = []
        var p = directory
        for _ in 0..<count {
            guard p + 46 <= data.count, u32(p) == 0x0201_4B50 else { return nil }
            let flags = u16(p + 8), method = u16(p + 10)
            let compressed = u32(p + 20), size = u32(p + 24)
            let nameLength = u16(p + 28), extra = u16(p + 30), comment = u16(p + 32)
            let header = u32(p + 42)
            guard p + 46 + nameLength <= data.count else { return nil }
            let nameBytes = data[(data.startIndex + p + 46)..<(data.startIndex + p + 46 + nameLength)]
            // encrypted entries (bit 0) are skipped
            if flags & 1 == 0 { list.append(Entry(name: String(decoding: nameBytes, as: UTF8.self), method: UInt16(method), compressedSize: compressed, size: size, headerOffset: header)) }
            p += 46 + nameLength + extra + comment
        }
        entries = list
    }

    func entry(named name: String) -> Entry? { entries.first { $0.name == name } }

    /// The file's bytes (nil for a method other than stored / deflate, a bad offset, or more than 64 MB).
    func contents(of e: Entry) -> Data? {
        guard e.size <= 64 << 20, e.headerOffset + 30 <= data.count else { return nil }
        func u16(_ o: Int) -> Int { Int(data[data.startIndex + o]) | Int(data[data.startIndex + o + 1]) << 8 }
        let nameLength = u16(e.headerOffset + 26), extra = u16(e.headerOffset + 28)
        let start = e.headerOffset + 30 + nameLength + extra
        guard start + e.compressedSize <= data.count else { return nil }
        let body = data[(data.startIndex + start)..<(data.startIndex + start + e.compressedSize)]
        switch e.method {
        case 0: return Data(body)
        case 8:
            guard e.size > 0 else { return Data() }
            var out = [UInt8](repeating: 0, count: e.size)
            let n = body.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    // Apple's COMPRESSION_ZLIB is the raw deflate stream a zip holds
                    compression_decode_buffer(
                        dst.bindMemory(to: UInt8.self).baseAddress!, e.size, src.bindMemory(to: UInt8.self).baseAddress!, e.compressedSize, nil, COMPRESSION_ZLIB)
                }
            }
            return n == e.size ? Data(out) : nil
        default: return nil
        }
    }
}
