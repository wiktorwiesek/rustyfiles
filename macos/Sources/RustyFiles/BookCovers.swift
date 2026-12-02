import AppKit
import Compression

/// Covers of books for the icon views: an EPUB's cover image (named in its package file) and a comic book's first page
/// (CBZ). Both are zip files, so a small zip reader finds the one image and nothing else is read or unpacked.
/// Which entry is the cover follows Strata Files' book covers (MIT).
enum BookCover {
    static let extensions: Set<String> = ["epub", "cbz"]
    /// The most an entry may unpack to: a package file or container.xml, and the cover or page image. A bigger claim is no book's.
    static let xmlLimit = 1 << 20
    static let imageLimit = 32 << 20

    /// The cover's image data, nil when the book has none (or is not a zip we can read). Books that are only in the
    /// cloud (no content here) are not opened: opening one would download it.
    static func imageData(for url: URL) -> Data? {
        guard !isDataless(url), let zip = try? ZipArchive(url: url) else { return nil }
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
        return (try? zip.read(entry, limit: imageLimit))?.data
    }

    private static func epubCover(in zip: ZipArchive) -> Data? {
        func xml(_ name: String) -> String? {
            zip.entry(named: name).flatMap { try? zip.read($0, limit: xmlLimit).data }.map { String(decoding: $0, as: UTF8.self) }
        }
        guard let container = xml("META-INF/container.xml"), let opfPath = opfPath(inContainer: container), let opf = xml(opfPath),
            let cover = coverPath(inPackage: opf, at: opfPath), let entry = zip.entry(named: cover)
        else { return nil }
        return (try? zip.read(entry, limit: imageLimit))?.data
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
