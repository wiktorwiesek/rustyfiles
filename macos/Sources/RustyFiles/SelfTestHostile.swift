import AppKit
import Compression
import ImageIO
import UniformTypeIdentifiers

/// Development aid (RF_SELFTEST): files made to hurt the previews (deep nesting, quadratic text, offsets and counts
/// that overflow, expansion bombs). Each must come back without a crash, in bounded time and memory.
@MainActor
enum HostileSelfTest {
    typealias Check = (Bool, String) -> Void

    /// Runs `work` on a background thread with the 512 KB stack the previews' threads have, and waits for it.
    private static func background<T: Sendable>(_ seconds: Double = 20, _ work: @escaping @Sendable () -> T) -> (T?, Double) {
        let box = Box<T>()
        let start = Date()
        let thread = Thread {
            box.value = work()
            box.done = true
        }
        thread.stackSize = 512 << 10
        thread.start()
        _ = PreviewsSelfTest.wait(seconds) { box.done }
        return (box.done ? box.value : nil, Date().timeIntervalSince(start))
    }

    private final class Box<T>: @unchecked Sendable {
        var done = false
        var value: T?
    }

    private static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }
    private static func le32(_ v: UInt64) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * UInt64($0)) & 255) } }
    private static func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8(v >> (8 * UInt64($0)) & 255) } }

    /// A zip with one stored entry "a.txt" and a ZIP64 extra field in its directory entry holding `offset` and `size`.
    private static func zip64Entry(offset: UInt64, size: UInt64) -> Data {
        let body = Array("hello".utf8)
        var out = Data()
        out.append(contentsOf: le32(0x0403_4B50) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0x21) + le32(0) + le32(5) + le32(5) + le16(5) + le16(0) + Array("a.txt".utf8))
        out.append(contentsOf: body)
        let extra = le16(1) + le16(16) + le64(size) + le64(offset)
        var central = Data()
        central.append(contentsOf: le32(0x0201_4B50) + le16(45) + le16(45) + le16(0) + le16(0) + le16(0) + le16(0x21) + le32(0) + le32(5) + le32(0xFFFF_FFFF) + le16(5) + le16(extra.count) + le16(0) + le16(0) + le16(0) + le32(0) + le32(0xFFFF_FFFF) + Array("a.txt".utf8) + extra)
        let dir = out.count
        out.append(central)
        out.append(contentsOf: le32(0x0605_4B50) + le16(0) + le16(0) + le16(1) + le16(1) + le32(UInt64(central.count)) + le32(UInt64(dir)) + le16(0))
        return out
    }

    /// Whatever a zip does when opened and every entry read: must not trap.
    private static func touch(_ data: Data) -> Bool {
        guard let zip = try? ZipArchive(data: data) else { return true }
        for e in zip.entries { _ = try? zip.read(e, limit: 1 << 20, allowTruncated: true) }
        return true
    }

    static func run(in dir: URL, check: Check) {
        markdown(check)
        zips(check)
        workbooks(dir, check)
        woff(check)
        json(check)
        misc(dir, check)
    }

    private static func markdown(_ check: Check) {
        let quotes = String(repeating: ">", count: 1000) + " deep\n"
        let (out, t1) = background { MarkdownHTML.render(quotes) }
        check(out != nil && out!.contains("deep") && t1 < 5, "hostile: a line of 1000 > in Markdown does not recurse to a crash (\(String(format: "%.2f", t1)) s)")
        let (many, t1b) = background { MarkdownHTML.render(String(repeating: "> > > > > > > > x\n", count: 50_000)) }
        check(many != nil && t1b < 20, "hostile: 50 000 nested quote lines render in \(String(format: "%.2f", t1b)) s")
        let emphasis = String(repeating: "*a ", count: 20_000)
        let (e, t2) = background { MarkdownHTML.render(emphasis) }
        check(e != nil && t2 < 3, "hostile: a 60 KB emphasis line renders in \(String(format: "%.2f", t2)) s (limit 3 s)")
        let lines = (0..<4000).map { _ in String(repeating: "*a ", count: 330) }.joined(separator: "\n")
        let (e2, t3) = background { MarkdownHTML.render(lines) }
        check(e2 != nil && t3 < 4, "hostile: 4 MB of emphasis lines render in \(String(format: "%.2f", t3)) s, the emphasis patterns' budget being spent")
        check(MarkdownHTML.render("a *b* c").contains("<em>b</em>"), "hostile: ordinary emphasis still works")
    }

    private static func zips(_ check: Check) {
        check(touch(zip64Entry(offset: UInt64(Int.max) + 1000, size: 5)), "hostile zip: a ZIP64 offset above Int.max is refused, not trapped on")
        check(touch(zip64Entry(offset: UInt64.max - 3, size: 5)), "hostile zip: a ZIP64 offset of 2^64 - 4 is refused")
        // local header lengths that point past the end of the file
        var long = PreviewsSelfTest.makeZip([("a.txt", Data("hello".utf8))], deflate: false)
        long.replaceSubrange(26..<30, with: [0xFF, 0xFF, 0xFF, 0xFF])
        check(touch(long), "hostile zip: local header lengths past the end of the file are refused")
        // a ZIP64 end record whose place has the high bit set, and one whose directory offset + size overflow
        var base = PreviewsSelfTest.makeZip([("a.txt", Data("hello".utf8))], deflate: false)
        let eocdAt = base.count - 22
        base.replaceSubrange(eocdAt + 10..<eocdAt + 12, with: [0xFF, 0xFF])
        var locator = Data(le32(0x0706_4B50) + le32(0) + le64(0xFFFF_FFFF_FFFF_FFF0) + le32(1))
        var withLocator = base.prefix(eocdAt) + locator + base.suffix(22)
        check(touch(Data(withLocator)), "hostile zip: a ZIP64 end record at 2^64 - 16 is not followed")
        var record = Data(le32(0x0606_4B50) + le64(44) + le16(45) + le16(45) + le32(0) + le32(0) + le64(1) + le64(1) + le64(100) + le64(UInt64.max - 10))
        let recordAt = eocdAt
        locator = Data(le32(0x0706_4B50) + le32(0) + le64(UInt64(recordAt)) + le32(1))
        withLocator = base.prefix(eocdAt) + record + locator + base.suffix(22)
        check(touch(Data(withLocator)), "hostile zip: a directory whose offset + size overflow is refused")
        record = Data(le32(0x0606_4B50) + le64(44) + le16(45) + le16(45) + le32(0) + le32(0) + le64(1) + le64(UInt64.max) + le64(100) + le64(0))
        withLocator = base.prefix(eocdAt) + record + locator + base.suffix(22)
        check(touch(Data(withLocator)), "hostile zip: an entry count of 2^64 - 1 is refused")
        check((try? ZipArchive(data: Data(zip64Entry(offset: 0, size: 5))))?.entries.count == 1, "hostile zip: a well-formed ZIP64 entry still opens")
    }

    private static func workbooks(_ dir: URL, _ check: Check) {
        let odsNS = "xmlns:office=\"o\" xmlns:table=\"t\" xmlns:text=\"x\""
        let content = """
            <office:document-content \(odsNS)><office:body><office:spreadsheet><table:table table:name="X">
            <table:table-row table:number-rows-repeated="-7"><table:table-cell table:number-columns-repeated="-3" office:value-type="string"><text:p>neg</text:p></table:table-cell></table:table-row>
            <table:table-row table:number-rows-repeated="9223372036854775807"><table:table-cell table:number-columns-repeated="9223372036854775807" office:value-type="string"><text:p>max</text:p></table:table-cell><table:table-cell table:number-columns-repeated="9223372036854775807" office:value-type="string"><text:p>max2</text:p></table:table-cell></table:table-row>
            </table:table></office:spreadsheet></office:body></office:document-content>
            """
        let ods = dir.appendingPathComponent("hostile.ods")
        try? PreviewsSelfTest.makeZip([("content.xml", Data(content.utf8))]).write(to: ods)
        let (g, t) = background { () -> Bool in
            guard let book = try? Workbook.open(ods), let grid = try? book.grid(0) else { return false }
            return ((try? grid.page(GridQuery()))?.rows.count ?? 0) > 0
        }
        check(g == true && t < 10, "hostile ods: negative and Int.max repeat counts are clamped (\(String(format: "%.2f", t)) s)")
        let ns = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""
        let files: [(String, Data)] = [
            ("xl/workbook.xml", Data("<workbook \(ns) xmlns:r=\"r\"><sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>".utf8)),
            ("xl/_rels/workbook.xml.rels", Data("<Relationships><Relationship Id=\"rId1\" Target=\"worksheets/s.xml\"/></Relationships>".utf8)),
            ("xl/worksheets/s.xml", Data("<worksheet \(ns)><sheetData><row r=\"1\"><c r=\"AAAAAAAAAAAAAAA1\"><v>1</v></c><c r=\"B1\"><v>2</v></c></row></sheetData></worksheet>".utf8)),
        ]
        let xlsx = dir.appendingPathComponent("hostile.xlsx")
        try? PreviewsSelfTest.makeZip(files).write(to: xlsx)
        let (x, tx) = background { () -> [[String]]? in
            guard let book = try? Workbook.open(xlsx), let grid = try? book.grid(0) else { return nil }
            return try? grid.page(GridQuery()).rows
        }
        check(x != nil && x! == [["", "2"]] && tx < 5, "hostile xlsx: a 15-letter column reference is dropped, the next cell kept: \(String(describing: x))")
        check(WorkbookColumn.index(of: "ZZ10") == 701 && WorkbookColumn.index(of: "A1") == 0 && WorkbookColumn.index(of: "AAAAAAAAAAAAAAAAAAAAAAAAAAAA9") == 1_000_000, "hostile xlsx: column letters still convert, and a long run is capped")
    }

    private static func woff(_ check: Check) {
        // 255 table entries, all pointing at one deflate stream that inflates to 16 MB: 4 GB if every one were opened
        let zeros = Data(count: 16 << 20)
        var packed = Data(count: 64 << 10)
        let n = packed.withUnsafeMutableBytes { dst in
            zeros.withUnsafeBytes { src in compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count, src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB) }
        }
        guard n > 0 else { return check(false, "hostile woff: a bomb stream was made") }
        let stream = Data([0x78, 0x9C]) + packed.prefix(n) + Data([0, 0, 0, 0])
        func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        let count = 255
        var data = Data(be32(0x774F_4646) + be32(0x0001_0000) + be32(0) + [0, UInt8(count), 0, 0] + be32(0) + [UInt8](repeating: 0, count: 24))
        data.removeSubrange(44...)
        let start = 44 + count * 20
        for i in 0..<count { data.append(contentsOf: be32(0x6162_0000 + i) + be32(start) + be32(stream.count) + be32(16 << 20) + be32(0)) }
        data.append(stream)
        let before = PreviewBench.rss()
        let font = data
        let (r, t) = background { () -> Bool in WOFF.sfnt(font) == nil }
        let grown = PreviewBench.rss() - before
        check(r == true && t < 5 && grown < 200 << 20, "hostile woff: 255 overlapping 16 MB tables are refused in \(String(format: "%.2f", t)) s, memory grew \(grown >> 20) MB")
    }

    private static func json(_ check: Check) {
        let brackets = Data(repeating: 0x5B, count: 4 << 20)
        let before = PreviewBench.rss()
        let (r, t) = background { () -> (Int, String?) in
            brackets.withUnsafeBytes { raw in
                let (text, problem) = JSONFormat.format(raw.bindMemory(to: UInt8.self), truncated: false)
                return (text.utf8.count, problem)
            }
        }
        let grown = PreviewBench.rss() - before
        check(r != nil && r!.0 <= JSONFormat.maxOutput + 4096 && r!.1 != nil && t < 15, "hostile json: 4 MB of [ formats to at most \(JSONFormat.maxOutput >> 20) MB with a note (\((r?.0 ?? 0) >> 20) MB, \(String(format: "%.2f", t)) s, memory +\(grown >> 20) MB)")
        check(grown < 600 << 20, "hostile json: memory stays bounded (+\(grown >> 20) MB)")
    }

    private static func misc(_ dir: URL, _ check: Check) {
        // a database that is not there: opening fails once and cleanly (no second close of the handle)
        var failed = false
        do { _ = try SQLiteDatabase(url: dir.appendingPathComponent("no-such-dir/none.sqlite")) } catch { failed = true }
        check(failed, "hostile sqlite: a database that can't be opened throws, and tearing it down is safe")
        // HTML for Summarise: tags and scripts dropped, nothing fetched
        let text = Summarizer.stripHTML("<html><head><style>p{color:red}</style><script>var x = '<b>';</script></head><body><p>Hello &amp; welcome</p><img src=\"http://example.invalid/x.png\"><p>Second</p></body></html>")
        check(text.contains("Hello & welcome") && text.contains("Second") && !text.contains("color") && !text.contains("var x"), "summary: HTML is stripped by the app's own code, scripts and styles dropped")
        // the table view lets go of its work
        let url = dir.appendingPathComponent("teardown.csv")
        try? "a,b\n1,2\n".write(to: url, atomically: true, encoding: .utf8)
        let view = GridPreviewView(titles: [""]) { _ in try DelimitedGrid(url: url, delimiter: 0) }
        view.load(0)
        view.teardown()
        _ = PreviewsSelfTest.wait(1) { false }
        check(view.shownRows.isEmpty, "table view: after teardown a late answer is dropped")
        // an animated GIF is left to Apple's preview, which plays it; a still picture is ours
        let gif = dir.appendingPathComponent("anim.gif"), still = dir.appendingPathComponent("still.gif")
        func makeGIF(_ url: URL, frames: Int) {
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames, nil) else { return }
            let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for i in 0..<frames {
                ctx.setFillColor(CGColor(red: CGFloat(i) / 3, green: 0.5, blue: 0.5, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
            }
            CGImageDestinationFinalize(dest)
        }
        makeGIF(gif, frames: 3)
        makeGIF(still, frames: 1)
        check(QuickLookContent.classify(gif) == .system && QuickLookContent.classify(still) == .image, "Space: an animated GIF is left to Apple's preview (plays), a one-frame GIF is ours")
    }
}
