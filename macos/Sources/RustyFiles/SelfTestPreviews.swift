import AppKit
import Compression
import SQLite3
import WebKit

/// Development aid (RF_SELFTEST): the rich previews' parsers and limits, run on files made in the scratch folder:
/// CSV quoting, paging of a file too big to hold, workbooks, SQLite paging and its read-only guarantees,
/// JSON5 / JSONC, subtitles, Markdown, highlighting, books, and the offline web view.
@MainActor
enum PreviewsSelfTest {
    typealias Check = (Bool, String) -> Void

    /// Runs the main loop until `condition` holds or `seconds` pass.
    static func wait(_ seconds: Double = 5, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }

    // MARK: zip fixtures

    private static func crc32(_ data: Data) -> UInt32 {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            table[i] = c
        }
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    /// A zip made by hand: entries are stored, or deflated when `deflate` is set.
    static func makeZip(_ files: [(String, Data)], deflate: Bool = true) -> Data {
        var out = Data(), central = Data()
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }
        func le32(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255), UInt8(v >> 16 & 255), UInt8(v >> 24 & 255)] }
        for (name, body) in files {
            var packed = body
            var method = 0
            if deflate, body.count > 20 {
                var buffer = Data(count: body.count + 1024)
                let n = buffer.withUnsafeMutableBytes { dst in
                    body.withUnsafeBytes { src in
                        compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count, src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
                    }
                }
                if n > 0, n < body.count { packed = buffer.prefix(n); method = 8 }
            }
            let nameBytes = Array(name.utf8)
            let offset = out.count
            let crc = Int(crc32(body))
            out.append(contentsOf: le32(0x0403_4B50) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0x21) + le32(crc) + le32(packed.count) + le32(body.count) + le16(nameBytes.count) + le16(0) + nameBytes)
            out.append(packed)
            central.append(contentsOf: le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0x21) + le32(crc) + le32(packed.count) + le32(body.count) + le16(nameBytes.count) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(offset) + nameBytes)
        }
        let dirOffset = out.count
        out.append(central)
        out.append(contentsOf: le32(0x0605_4B50) + le16(0) + le16(0) + le16(files.count) + le16(files.count) + le32(central.count) + le32(dirOffset) + le16(0))
        return out
    }

    // MARK: run

    static func run(in root: URL, check: Check) {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("previews")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        kinds(check)
        csv(dir, check)
        bigCSV(dir, check)
        gridView(dir, check)
        workbooks(dir, check)
        sqlite(dir, check)
        json(check)
        subtitles(check)
        markdown(check)
        syntax(check)
        book(dir, check)
        fonts(check)
        web(dir, check)
        QuickLookSelfTest.run(in: dir, check: check)
        HostileSelfTest.run(in: dir, check: check)
    }

    private static func kinds(_ check: Check) {
        func k(_ n: String) -> RichKind? { RichPreview.kind(of: URL(fileURLWithPath: "/x/" + n)) }
        check(k("a.csv") == .delimited(0) && k("a.TSV") == .delimited(9) && k("a.psv") == .delimited(0x7C), "CSV, TSV and PSV are tables")
        check(k("a.xlsx") == .workbook && k("a.ods") == .workbook && k("a.sqlite") == .sqlite && k("a.srt") == .subtitles, "workbooks, databases and subtitles have previews")
        check(k("README.md") == .markdown && k("a.html") == .html && k("a.jsonl") == .jsonLines && k("a.json5") == .json, "Markdown, HTML, JSON Lines and JSON5 are told apart")
        check(k("Dockerfile") == .code(.dockerfile) && k("a.swift") == .code(.swift) && k("a.yml") == .code(.yaml) && k("a.rs") == .code(.rust), "code is told by extension or by name")
        check(k("a.png") == nil && k("a.pdf") == nil && k("a.txt") == nil && k("a.mp4") == nil, "pictures, PDFs, plain text and video are left to Quick Look")
    }

    // MARK: CSV

    private static func rows(_ text: String, delimiter: UInt8 = 0x2C, encoding: DelimitedText.Encoding = .utf8) -> [[String]] {
        Data(text.utf8).withUnsafeBytes { DelimitedText.parse($0.bindMemory(to: UInt8.self), from: 0, delimiter: delimiter, encoding: encoding, maxRows: 1000, atEnd: true).rows }
    }

    private static func csv(_ dir: URL, _ check: Check) {
        check(rows("a,b,c\n1,2,3\n") == [["a", "b", "c"], ["1", "2", "3"]], "CSV: plain rows")
        check(rows("a,\"b,c\",d\n") == [["a", "b,c", "d"]], "CSV: a comma inside quotes stays in the cell")
        check(rows("\"say \"\"hi\"\"\",x\n") == [["say \"hi\"", "x"]], "CSV: doubled quotes are one quote")
        check(rows("\"two\nlines\",x\r\ny,z\r\n") == [["two\nlines", "x"], ["y", "z"]], "CSV: a line break inside quotes, CRLF between rows")
        check(rows("a,b\n\n\nc,d") == [["a", "b"], ["c", "d"]], "CSV: blank lines are skipped, a last row needs no line break")
        check(rows("a,,c\n,,\n") == [["a", "", "c"], ["", "", ""]], "CSV: empty cells are kept")
        check(rows("a;b\n1;2\n", delimiter: 0x3B) == [["a", "b"], ["1", "2"]] && rows("a|b\n", delimiter: 0x7C) == [["a", "b"]], "CSV: other delimiters")
        // an unterminated quote at the end of a block is not a row yet (a streamed page reads on); at the end of the file it is
        let open = Data("a,b\n\"never closed,1\n".utf8)
        open.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            let mid = DelimitedText.parse(b, from: 0, delimiter: 0x2C, encoding: .utf8, maxRows: 10, atEnd: false)
            check(mid.rows == [["a", "b"]] && mid.next == 4, "CSV: a row cut by the end of a block is left for the next block")
            let end = DelimitedText.parse(b, from: 0, delimiter: 0x2C, encoding: .utf8, maxRows: 10, atEnd: true)
            check(end.rows.count == 2, "CSV: at the end of the file the open quote is taken as it is")
        }
        // Windows-1250 (a Polish export): ł is 0xB3
        let polish = dir.appendingPathComponent("pl.csv")
        try? "imię;miasto\nZbłota;x\n".data(using: .windowsCP1250)?.write(to: polish)
        if let g = try? DelimitedGrid(url: polish, delimiter: 0), let p = try? g.page(GridQuery()) {
            check(g.columns == ["imię", "miasto"] && p.rows.contains(["Zbłota", "x"]), "CSV: a Windows-1250 file is read as Polish text, and ';' is found as the delimiter")
        } else { check(false, "CSV: a Windows-1250 file opens") }
        // a UTF-8 BOM and a UTF-16 file
        let bom = dir.appendingPathComponent("bom.csv")
        try? (Data([0xEF, 0xBB, 0xBF]) + Data("nazwa,ilość\nśruba,5\n".utf8)).write(to: bom)
        check((try? DelimitedGrid(url: bom, delimiter: 0))?.columns == ["nazwa", "ilość"], "CSV: the byte order mark is not part of the first name")
        let u16 = dir.appendingPathComponent("u16.csv")
        try? (Data([0xFF, 0xFE]) + ("x,y\n1,2\n".data(using: .utf16LittleEndian) ?? Data())).write(to: u16)
        check((try? DelimitedGrid(url: u16, delimiter: 0))?.columns == ["x", "y"], "CSV: a UTF-16 file is read")
        // sort, find, paging over a file read whole
        var text = "id,name,score\n"
        for i in 1...2500 { text += "\(i),item \(i % 7 == 0 ? "seven" : "x")\(i),\(2500 - i)\n" }
        let mid = dir.appendingPathComponent("mid.csv")
        try? text.write(to: mid, atomically: true, encoding: .utf8)
        guard let g = try? DelimitedGrid(url: mid, delimiter: 0) else { return check(false, "CSV: a file opens") }
        check(g.coversEverything, "CSV: a small file is read whole, so sorting covers all of it")
        var q = GridQuery()
        let p0 = try? g.page(q)
        check(p0?.rows.count == 1000 && p0?.total == 2500 && p0?.hasMore == true && p0?.numbers.first == 1, "CSV: 2500 rows page as 1000 + 1000 + 500")
        q.page = 2
        let p2 = try? g.page(q)
        check(p2?.rows.count == 500 && p2?.hasMore == false && p2?.numbers.first == 2001 && p2?.rows.first?.first == "2001", "CSV: the last page has the rest, numbered on")
        q.page = 0
        q.sortColumn = 2
        q.ascending = true
        check((try? g.page(q))?.rows.first?.first == "2500", "CSV: sorting a number column is numeric, over the whole file")
        q.sortColumn = 0
        q.ascending = false
        check((try? g.page(q))?.rows.first?.first == "2500", "CSV: descending")
        q.sortColumn = 1
        q.ascending = true
        check((try? g.page(q))?.rows.first?.dropFirst().first == "item seven1001", "CSV: a text column sorts as text")
        q.sortColumn = nil
        q.find = "SEVEN"
        let f = try? g.page(q)
        check(f?.total == 357 && f?.rows.allSatisfy { $0[1].contains("seven") } == true, "CSV: Find ignores case and covers all rows (357 of 2500)")
        q.find = "zzz-not-there"
        check((try? g.page(q))?.rows.isEmpty == true, "CSV: Find with no match is an empty page")
    }

    /// A file over the whole-file limit is paged from disk; every row comes once, in order.
    private static func bigCSV(_ dir: URL, _ check: Check) {
        let url = dir.appendingPathComponent("big.csv")
        let rowsCount = 330_000
        var text = "id,text,quoted\n"
        text.reserveCapacity(40 << 20)
        for i in 1...rowsCount { text += "\(i),some longer cell text to take up room in the row number \(i),\"quoted, with comma \(i)\"\n" }
        try? text.write(to: url, atomically: false, encoding: .utf8)
        let size = (try? fm_size(url)) ?? 0
        guard size > PreviewLimits.wholeFileBytes, let g = try? DelimitedGrid(url: url, delimiter: 0) else { return check(false, "big CSV: opens (\(size) bytes)") }
        check(!g.coversEverything && g.note != nil, "big CSV: a file over \(PreviewLimits.wholeFileBytes >> 20) MB is paged from the disk, and says that sorting covers the page")
        let start = Date()
        var q = GridQuery()
        var seen = 0, ordered = true, pages = 0, lastEstimate = 0
        while true {
            guard let p = try? g.page(q) else { return check(false, "big CSV: page \(q.page) reads") }
            for (i, r) in p.rows.enumerated() where r.first != String(seen + i + 1) || p.numbers[i] != seen + i + 1 { ordered = false }
            seen += p.rows.count
            pages += 1
            lastEstimate = p.estimate ?? 0
            if !p.hasMore { break }
            q.page += 1
        }
        let seconds = Date().timeIntervalSince(start)
        check(seen == rowsCount && ordered, "big CSV: \(pages) pages hold every one of \(rowsCount) rows once, in order, quoted commas intact")
        check(abs(lastEstimate - rowsCount) < rowsCount / 6, "big CSV: the row estimate is within 15% (\(lastEstimate))")
        print(String(format: "     big CSV: %d MB walked page by page in %.2f s", size >> 20, seconds))
        q = GridQuery(page: 3)
        q.sortColumn = 0
        q.ascending = false
        check((try? g.page(q))?.rows.first?.first == "4000", "big CSV: sorting acts on the page on screen")
        try? FileManager.default.removeItem(at: url)
    }

    private static func fm_size(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    /// The table view itself: loads off the main thread, sorts by a header, finds, and copies a rectangle as TSV.
    private static func gridView(_ dir: URL, _ check: Check) {
        let url = dir.appendingPathComponent("view.csv")
        try? "name,qty,note\nbeta,2,\"x, y\"\nalpha,10,z\ngamma,1,\n".write(to: url, atomically: true, encoding: .utf8)
        let view = GridPreviewView(titles: [""]) { _ in try DelimitedGrid(url: url, delimiter: 0) }
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 300)
        view.load(0)
        check(wait { view.shownRows.count == 3 }, "table view: rows arrive from the background queue")
        check(view.columnTitles == ["name", "qty", "note"], "table view: the header row gives the column names")
        view.demoSort(column: 0)
        check(wait { view.shownRows.first?.first == "alpha" }, "table view: sorting by a column")
        view.demoSort(column: 1)
        check(wait { view.shownRows.first?[1] == "1" && view.shownRows.last?[1] == "10" }, "table view: numbers sort as numbers (1, 2, 10)")
        view.demoFind("ALPHA")
        check(wait { view.shownRows.count == 1 }, "table view: Find narrows the rows")
        view.demoFind("")
        _ = wait { view.shownRows.count == 3 }
        view.demoSelect((0, 1), (1, 2))
        check(view.selectedTextForTest == "gamma\t1\nbeta\t2", "table view: a rectangle of cells copies as tab-separated lines: \(view.selectedTextForTest ?? "nil")")
    }

    // MARK: workbooks

    private static func workbooks(_ dir: URL, _ check: Check) {
        let ns = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""
        let files: [(String, Data)] = [
            ("[Content_Types].xml", Data("<Types/>".utf8)),
            ("xl/workbook.xml", Data("<workbook \(ns) xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets><sheet name=\"Dane\" sheetId=\"1\" r:id=\"rId1\"/><sheet name=\"Inne\" sheetId=\"2\" r:id=\"rId2\"/></sheets></workbook>".utf8)),
            ("xl/_rels/workbook.xml.rels", Data("<Relationships><Relationship Id=\"rId1\" Type=\"x/worksheet\" Target=\"worksheets/sheet1.xml\"/><Relationship Id=\"rId2\" Type=\"x/worksheet\" Target=\"/xl/worksheets/sheet2.xml\"/></Relationships>".utf8)),
            ("xl/sharedStrings.xml", Data("<sst \(ns)><si><t>Nazwa</t></si><si><r><t>Zażółć </t></r><r><rPr/><t>gęślą</t></r></si><si><t>Data</t><rPh><t>PHONETIC</t></rPh></si></sst>".utf8)),
            ("xl/styles.xml", Data("<styleSheet \(ns)><numFmts count=\"1\"><numFmt numFmtId=\"164\" formatCode=\"dd/mm/yyyy\"/></numFmts><cellXfs count=\"3\"><xf numFmtId=\"0\"/><xf numFmtId=\"14\"/><xf numFmtId=\"164\"/></cellXfs></styleSheet>".utf8)),
            ("xl/worksheets/sheet1.xml", Data("""
                <worksheet \(ns)><sheetData>
                <row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>2</v></c></row>
                <row r="2"><c r="A2" t="s"><v>1</v></c><c r="B2"><v>3.5</v></c><c r="C2" s="1"><v>45352</v></c></row>
                <row r="4"><c r="A4" t="b"><v>1</v></c><c r="B4"><v>0.30000000000000004</v></c><c r="C4" s="2"><v>45352.5</v></c><c r="D4" t="inlineStr"><is><t>wprost</t></is></c><c r="E4" t="e"><v>#DIV/0!</v></c></row>
                </sheetData></worksheet>
                """.utf8)),
            ("xl/worksheets/sheet2.xml", Data("<worksheet \(ns)><sheetData><row r=\"1\"><c r=\"A1\"><v>42</v></c></row></sheetData></worksheet>".utf8)),
        ]
        let xlsx = dir.appendingPathComponent("book.xlsx")
        try? Self.makeZip(files).write(to: xlsx)
        do {
            let book = try Workbook.open(xlsx)
            check(book.sheetNames == ["Dane", "Inne"], "xlsx: worksheet names, in order")
            let g = try book.grid(0)
            let p = try g.page(GridQuery())
            check(p.rows.first == ["Nazwa", "", "Data"], "xlsx: shared strings (the phonetic run is not text)")
            check(p.rows.count > 1 && p.rows[1] == ["Zażółć gęślą", "3.5", "2024-03-01"], "xlsx: rich-text runs join, a date style makes a date: \(p.rows.count > 1 ? p.rows[1].joined(separator: "|") : "-")")
            check(p.rows.count == 4 && p.rows[2].isEmpty, "xlsx: a skipped row is an empty line")
            check(p.rows.last == ["TRUE", "0.3", "01/03/2024", "wprost", "#DIV/0!"] || p.rows.last == ["TRUE", "0.3", "2024-03-01 12:00:00", "wprost", "#DIV/0!"],
                  "xlsx: booleans, rounded floats, custom date formats, inline strings and errors: \(p.rows.last?.joined(separator: "|") ?? "-")")
            check(g.columns == ["A", "B", "C", "D", "E"], "xlsx: columns are lettered like a spreadsheet")
            check(try book.grid(1).page(GridQuery()).rows == [["42"]], "xlsx: the second sheet (an absolute relationship target)")
        } catch { check(false, "xlsx opens: \(error)") }
        check(XLSXWorkbook.date(serial: 61) == "1900-03-01" && XLSXWorkbook.date(serial: 1) == "1900-01-01" && XLSXWorkbook.date(serial: 25569) == "1970-01-01" && XLSXWorkbook.date(serial: 0.75) == "18:00:00", "xlsx: date serials, including the 1900 leap-year quirk")

        let ods = dir.appendingPathComponent("book.ods")
        let content = """
            <office:document-content xmlns:office="o" xmlns:table="t" xmlns:text="x"><office:body><office:spreadsheet>
            <table:table table:name="Arkusz1">
             <table:table-row><table:table-cell office:value-type="string"><text:p>Imię</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="3.5"><text:p>3,50</text:p></table:table-cell></table:table-row>
             <table:table-row table:number-rows-repeated="2"><table:table-cell table:number-columns-repeated="2" office:value-type="string"><text:p>dwa</text:p></table:table-cell></table:table-row>
             <table:table-row table:number-rows-repeated="1048000"><table:table-cell table:number-columns-repeated="1024"/></table:table-row>
            </table:table>
            <table:table table:name="Drugi"><table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p><text:p>b</text:p></table:table-cell></table:table-row></table:table>
            </office:spreadsheet></office:body></office:document-content>
            """
        try? Self.makeZip([("mimetype", Data("application/vnd.oasis.opendocument.spreadsheet".utf8)), ("content.xml", Data(content.utf8))]).write(to: ods)
        do {
            let book = try Workbook.open(ods)
            check(book.sheetNames == ["Arkusz1", "Drugi"], "ods: sheet names")
            let p = try book.grid(0).page(GridQuery())
            check(p.rows == [["Imię", "3,50"], ["dwa", "dwa"], ["dwa", "dwa"]], "ods: shown values, repeated cells and rows, and a million empty rows at the end cost nothing: \(p.rows)")
            check(try book.grid(1).page(GridQuery()).rows == [["a\nb"]], "ods: several paragraphs in one cell")
        } catch { check(false, "ods opens: \(error)") }
        // a real zip made by the system's zip tool, deflated
        let folder = dir.appendingPathComponent("zipsrc")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let long = String(repeating: "Lorem ipsum dolor sit amet. ", count: 2000)
        try? long.write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let real = dir.appendingPathComponent("real.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.currentDirectoryURL = folder
        proc.arguments = ["-q", real.path, "a.txt"]
        try? proc.run()
        proc.waitUntilExit()
        if let z = try? ZipArchive(url: real), let e = z.entry(named: "a.txt") {
            check(e.method == 8 && (try? z.read(e, limit: 1 << 20).data) == Data(long.utf8), "zip: an entry deflated by the system's zip tool is read back exactly")
            check((try? z.read(e, limit: 100)) == nil && (try? z.read(e, limit: 100, allowTruncated: true))?.data.count == 100, "zip: an entry over the caller's limit is refused, or cut when asked")
        } else { check(false, "zip: the system's archive opens") }
        check((try? ZipArchive(data: Data("not a zip at all, not a zip at all".utf8))) == nil, "zip: a file that isn't one is refused")
    }

    // MARK: SQLite

    private static func sqlite(_ dir: URL, _ check: Check) {
        let url = dir.appendingPathComponent("data.sqlite")
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        let setup = #"""
            CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT, price REAL, photo BLOB, note TEXT);
            CREATE TABLE "odd ""name"""(a);
            CREATE VIEW cheap AS SELECT id, name FROM items WHERE price < 5;
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2500)
              INSERT INTO items SELECT i, CASE WHEN i % 10 = 0 THEN '100% sure_' || i ELSE 'thing ' || i END, (i % 50) + 0.5, CASE WHEN i = 1 THEN zeroblob(2048) END, CASE WHEN i = 2 THEN NULL ELSE 'zażółć ' || i END FROM n;
            """#
        sqlite3_exec(db, setup, nil, nil, nil)
        sqlite3_close(db)
        let before = (try? Data(contentsOf: url)) ?? Data()
        do {
            let d = try SQLiteDatabase(url: url)
            let c = try SQLiteDatabase(url: url)
            let tables = d.tables()
            check(tables.map(\.name) == ["items", "odd \"name\"", "cheap"] && tables.last?.isView == true, "SQLite: tables first, then views, quoting in names survives: \(tables.map(\.name))")
            let g = SQLiteGrid(db: d, counter: c, table: "items")
            check(g.columns == ["id", "name", "price", "photo", "note"], "SQLite: column names")
            var q = GridQuery()
            let p0 = try g.page(q)
            check(p0.rows.count == 1000 && p0.hasMore && p0.total == nil, "SQLite: a page of 1000 rows, more to come, the count not known with it")
            check(p0.rows[0][3].hasPrefix("‹") && p0.rows[1][4] == "NULL" && p0.rows[0][2] == "1.5", "SQLite: a blob is named, NULL shows as NULL, a real keeps its digits")
            q.page = 2
            let p2 = try g.page(q)
            check(p2.rows.count == 500 && !p2.hasMore && p2.total == 2500 && p2.rows[0][0] == "2001", "SQLite: LIMIT / OFFSET paging reaches the last 500 rows and knows the total")
            q.page = 0
            q.sortColumn = 2
            q.ascending = false
            check(try g.page(q).rows[0][2] == "49.5", "SQLite: ORDER BY a real column, descending")
            q.sortColumn = nil
            q.find = "100%"
            let f = try g.page(q)
            check(f.rows.count == 250 && f.rows.allSatisfy { $0[1].contains("100%") }, "SQLite: Find treats % and _ as plain characters (250 of 2500)")
            check(g.count(find: "100%", cancelled: { false }) == 250 && g.count(find: "", cancelled: { false }) == 2500, "SQLite: the row count, for all rows and for a Find, on its own connection")
            q.find = "ZAŻÓŁĆ 77"
            check(try g.page(q).rows.first?[0] == "77", "SQLite: Find ignores case, Polish letters included (ZAŻÓŁĆ finds zażółć)")
            let view = SQLiteGrid(db: d, counter: c, table: "cheap")
            check(view.columns == ["id", "name"] && ((try? view.page(GridQuery()))?.rows.count ?? 0) > 0, "SQLite: a view is a table too")
            check(!d.probeWrite(), "SQLite: a write is refused (read-only, immutable, only SELECT is authorized)")
        } catch { check(false, "SQLite opens: \(error)") }
        let after = (try? Data(contentsOf: url)) ?? Data()
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("data.sqlite-") }
        check(before == after && leftovers.isEmpty, "SQLite: the file is byte for byte the same after, and no journal or WAL file appeared")
        let fake = dir.appendingPathComponent("fake.db")
        try? Data("this is not a database at all, only text, long enough to look like a header".utf8).write(to: fake)
        var unsupported = false
        do { _ = try SQLiteDatabase(url: fake) } catch PreviewReadError.unsupported { unsupported = true } catch {}
        check(unsupported, "SQLite: a .db that is not SQLite is reported as unsupported, so Quick Look takes over")
        // a path with characters that matter in a URI
        let odd = dir.appendingPathComponent("a?b#c%d.sqlite")
        try? FileManager.default.copyItem(at: url, to: odd)
        check((try? SQLiteDatabase(url: odd))?.tables().count == 3, "SQLite: ? # and % in the file's path open")
    }

    // MARK: JSON

    private static func format(_ text: String, truncated: Bool = false) -> (String, String?) {
        Data(text.utf8).withUnsafeBytes { JSONFormat.format($0.bindMemory(to: UInt8.self), truncated: truncated) }
    }

    private static func json(_ check: Check) {
        let strict = format("{\"a\":1,\"b\":[1,2,{\"c\":null}],\"d\":{},\"e\":[]}")
        check(strict.0 == "{\n  \"a\": 1,\n  \"b\": [\n    1,\n    2,\n    {\n      \"c\": null\n    }\n  ],\n  \"d\": {},\n  \"e\": []\n}" && strict.1 == nil, "JSON: minified text is indented, empty {} and [] stay whole")
        let five = format("{a:1,// note\n b:'x',c:[1,2,],d:0xFF,e:+Infinity,/* in */f:NaN,}")
        check(five.0.contains("a: 1,") && five.0.contains("// note") && five.0.contains("b: 'x',") && five.0.contains("d: 0xFF") && five.0.contains("e: +Infinity") && five.0.contains("/* in */ f: NaN") && five.1 == nil,
              "JSON5: unquoted keys, single quotes, comments, hex, Infinity and trailing commas keep their spelling: \(five.0.replacingOccurrences(of: "\n", with: "⏎"))")
        let jsonc = format("// config\n{\n  // a comment\n  \"x\": [1, 2], /* tail */\n  \"y\": \"a // not a comment\"\n}\n")
        check(jsonc.0.contains("// config") && jsonc.0.contains("\"a // not a comment\"") && jsonc.0.contains("/* tail */"), "JSONC: comments stay, and // inside a string is not one")
        check(format("{\"a\": [1, 2}").1 != nil && format("{\"a\": \"open").1 != nil && format("{\"a\": 1").1 != nil && format("{\"a\": 1", truncated: true).1 == nil, "JSON: mismatched brackets, an open string or a missing bracket are reported (not for a cut file)")
        check(format("\u{FEFF}[1]").0 == "[\n  1\n]" || format("[1]").0 == "[\n  1\n]", "JSON: an array")
        // JSON Lines
        let line = Data("{\"id\":7,\"name\":\"Zofia \\\"Z\\\" \\u0142\",\"tags\":[\"a\",\"b\"],\"nested\":{\"x\":1}}".utf8)
        let fields = line.withUnsafeBytes { JSONFormat.fields(of: $0.bindMemory(to: UInt8.self)) }
        check(fields?.map(\.key) == ["id", "name", "tags", "nested"] && fields?[0].value == "7" && fields?[1].value == "Zofia \"Z\" ł" && fields?[2].value == "[\"a\",\"b\"]" && fields?[3].value == "{\"x\":1}",
              "JSON Lines: keys in written order, strings unescaped, nested values kept as text: \(String(describing: fields))")
        check(Data("[1,2]".utf8).withUnsafeBytes { JSONFormat.fields(of: $0.bindMemory(to: UInt8.self)) } == nil, "JSON Lines: a line that is not an object has no fields")
    }

    // MARK: subtitles, Markdown, highlighting

    private static func subtitles(_ check: Check) {
        let srt = "1\r\n00:00:01,000 --> 00:00:04,500\r\nHello <i>there</i>\r\nsecond line\r\n\r\n2\r\n00:01:00,250 --> 00:01:02,000\r\nBye\r\n"
        check(SubtitleParser.parse(srt) == [["1", "00:00:01.000", "00:00:04.500", "Hello there ⏎ second line"], ["2", "00:01:00.250", "00:01:02.000", "Bye"]], "SRT: cues with times, tags stripped, lines joined")
        let vtt = "WEBVTT\n\nNOTE a comment\n\nintro\n00:01.000 --> 00:03.000 align:start\nZażółć\n\n00:04.000 --> 00:05.000\nDwa\n"
        let rows = SubtitleParser.parse(vtt)
        check(rows.count == 2 && rows[0][1] == "00:01.000" && rows[0][2] == "00:03.000" && rows[0][3] == "Zażółć" && rows[1][0] == "2", "VTT: header and notes skipped, cue ids and settings ignored")
    }

    private static func markdown(_ check: Check) {
        let md = """
            # Title
            Some *emphasis*, **bold**, `code <b>` and a [link](http://x.invalid/a?b=1&c=2).
            <script>alert(1)</script>

            - one
              - nested
            - [x] done
            1. first
            2. second

            | a | b |
            |:--|--:|
            | 1 | 2 |

            ```mermaid
            graph TD; A-->B;
            ```
            > quote

            ---
            """
        let html = MarkdownHTML.render(md)
        check(html.contains("<h1>Title</h1>") && html.contains("<em>emphasis</em>") && html.contains("<strong>bold</strong>") && html.contains("<code>code &lt;b&gt;</code>"), "Markdown: headings, emphasis and code spans")
        check(!html.contains("<script>") && html.contains("&lt;script&gt;"), "Markdown: raw HTML is shown as text, never passed on")
        check(!html.contains("href=") && html.contains("class=\"link\""), "Markdown: links are shown but have no address to follow")
        check(html.contains("<ul><li>one<ul><li>nested</li></ul></li><li class=\"task\">☑ done</li></ul>"), "Markdown: nested and task lists: \(html.range(of: "<ul>").map { String(html[$0.lowerBound...].prefix(120)) } ?? "-")")
        check(html.contains("<ol><li>first</li><li>second</li></ol>"), "Markdown: an ordered list")
        check(html.contains("<th style=\"text-align:left\">a</th>") && html.contains("<td style=\"text-align:right\">2</td>"), "Markdown: a table with column alignment")
        check(html.contains("<span class=\"lang\">mermaid</span><code>graph TD; A--&gt;B;</code>"), "Markdown: a Mermaid block stays code")
        check(html.contains("<blockquote><p>quote</p></blockquote>") && html.contains("<hr>"), "Markdown: quote and rule")
        check(MarkdownHTML.page(body: "x").contains("default-src 'none'"), "Markdown: the page forbids loading anything")
    }

    private static func tokens(_ text: String, _ lang: CodeLanguage) -> [(String, SyntaxToken)] {
        let u = Array(text.utf16)
        return SyntaxHighlighter.spans(text, language: lang).map { (String(decoding: u[$0.location..<$0.location + $0.length], as: UTF16.self), $0.token) }
    }

    private static func syntax(_ check: Check) {
        let swift = tokens("let x = \"a // b\" // tail\nstruct Foo { var n = 42 }", .swift)
        check(swift.contains { $0 == ("let", .keyword) } && swift.contains { $0 == ("\"a // b\"", .string) } && swift.contains { $0 == ("// tail", .comment) } && swift.contains { $0 == ("Foo", .type) } && swift.contains { $0 == ("42", .number) }, "highlight: Swift keywords, strings with // inside, comments, types, numbers")
        let py = tokens("def f(x):  # c\n    return '''doc\nmore'''", .python)
        check(py.contains { $0 == ("def", .keyword) } && py.contains { $0 == ("# c", .comment) } && py.contains { $0.1 == .string && $0.0.hasPrefix("'''doc") }, "highlight: Python comment and triple-quoted string")
        let sh = tokens("echo \"$HOME\" # x\nX=${A:-b} $#", .shell)
        check(sh.contains { $0 == ("# x", .comment) } && sh.contains { $0 == ("${A:-b}", .attribute) }, "highlight: shell comments and variables, and $# is not a comment")
        let js = tokens("const a = `t ${b}`; /* c */ x = 1.5e3;", .javascript)
        check(js.contains { $0 == ("const", .keyword) } && js.contains { $0 == ("/* c */", .comment) } && js.contains { $0 == ("1.5e3", .number) }, "highlight: JavaScript")
        let json = tokens("{\"k\": \"v\", \"n\": -3, \"t\": true}", .json)
        check(json.contains { $0 == ("\"k\"", .key) } && json.contains { $0 == ("\"v\"", .string) } && json.contains { $0 == ("-3", .number) } && json.contains { $0 == ("true", .keyword) }, "highlight: JSON keys apart from string values")
        let yaml = tokens("name: x  # c\nlist:\n  - key: \"v\"\n", .yaml)
        check(yaml.contains { $0 == ("name", .key) } && yaml.contains { $0 == ("key", .key) } && yaml.contains { $0 == ("# c", .comment) }, "highlight: YAML keys and comments")
        let toml = tokens("[server]\nport = 8080\n", .toml)
        check(toml.contains { $0 == ("[server]", .tag) } && toml.contains { $0 == ("port", .key) } && toml.contains { $0 == ("8080", .number) }, "highlight: TOML section and key")
        let xml = tokens("<a href=\"x\"><!-- c --><b/></a>", .xml)
        check(xml.contains { $0 == ("href", .attribute) } && xml.contains { $0 == ("\"x\"", .string) } && xml.contains { $0 == ("<!-- c -->", .comment) }, "highlight: XML tags, attributes, strings and comments")
        let docker = tokens("FROM alpine\nrun echo hi # x", .dockerfile)
        check(docker.contains { $0 == ("FROM", .keyword) } && docker.contains { $0 == ("run", .keyword) }, "highlight: Dockerfile instructions")
        let c = tokens("#include <x.h>\nint main() { return 0; }", .c)
        check(c.contains { $0.1 == .keyword && $0.0.hasPrefix("#include") } && c.contains { $0 == ("return", .keyword) }, "highlight: C directive and keywords")
        let md = tokens("# Head\n```\ncode\n```\n- item `x`", .markdown)
        check(md.contains { $0 == ("# Head", .keyword) } && md.contains { $0 == ("code", .string) } && md.contains { $0 == ("`x`", .string) }, "highlight: Markdown source")
        // a minified single line of 100 000 characters is cut, and still highlighted quickly
        let long = String(repeating: "var a=1;", count: 12_500)
        let start = Date()
        let prepared = PreparedCode.make(long, language: .javascript, note: nil)
        check(prepared.text.length == PreviewLimits.lineLength + 1 && prepared.note != nil && Date().timeIntervalSince(start) < 1, "highlight: a 100 000 character line is cut at \(PreviewLimits.lineLength) with a note")
        let big = String(repeating: "let value = \"text\" // comment 123\n", count: 28_000)
        let t0 = Date()
        let many = PreparedCode.make(big, language: .swift, note: nil)
        let dt = Date().timeIntervalSince(t0)
        check(many.lineStarts.count == 28_001 && dt < 3, "highlight: 1 MB of Swift is coloured in \(String(format: "%.2f", dt)) s")
        print(String(format: "     1 MB of Swift coloured in %.2f s", dt))
    }

    // MARK: books and fonts

    private static func book(_ dir: URL, _ check: Check) {
        let files: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>".utf8)),
            ("OEBPS/content.opf", Data("<package><metadata><dc:title>Moja książka</dc:title></metadata><manifest><item id=\"c1\" href=\"text/one.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"c2\" href=\"text/two%20x.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"nav\" href=\"nav.xhtml\" properties=\"nav\" media-type=\"application/xhtml+xml\"/></manifest><spine><itemref idref=\"c1\"/><itemref idref=\"c2\"/></spine></package>".utf8)),
            ("OEBPS/nav.xhtml", Data("<html><body><nav><ol><li><a href=\"text/one.xhtml\">Początek</a></li><li><a href=\"text/two%20x.xhtml#s\">Dalej</a></li></ol></nav></body></html>".utf8)),
            ("OEBPS/text/one.xhtml", Data("<html><body><p>Rozdział pierwszy</p></body></html>".utf8)),
            ("OEBPS/text/two x.xhtml", Data("<html><body><p>Rozdział drugi</p></body></html>".utf8)),
        ]
        let url = dir.appendingPathComponent("book.epub")
        try? Self.makeZip(files).write(to: url)
        if let b = try? EPUBBook(url: url) {
            check(b.title == "Moja książka" && b.spine == ["OEBPS/text/one.xhtml", "OEBPS/text/two x.xhtml"], "EPUB: title, and chapters in reading order (a %20 in a path is resolved)")
            check(b.chapterTitle(0) == "Początek" && b.chapterTitle(1) == "Dalej", "EPUB: chapter titles come from the navigation document")
        } else { check(false, "EPUB opens") }
        let cbz = dir.appendingPathComponent("comic.cbz")
        try? Self.makeZip([("10.png", Data("x".utf8)), ("2.png", Data("x".utf8)), ("__MACOSX/2.png", Data("x".utf8)), ("notes.txt", Data("x".utf8))], deflate: false).write(to: cbz)
        check((try? ZipArchive(url: cbz))?.entries.count == 4, "CBZ: the zip lists its pages")
    }

    private static func fonts(_ check: Check) {
        let candidates = ["/System/Library/Fonts/Supplemental/Arial.ttf", "/System/Library/Fonts/Supplemental/Georgia.ttf", "/System/Library/Fonts/Helvetica.ttc"]
        if let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            let d = CTFontManagerCreateFontDescriptorsFromURL(URL(fileURLWithPath: path) as CFURL) as? [CTFontDescriptor]
            check((d?.count ?? 0) >= 1, "fonts: a font file gives its faces without installing it (\(d?.count ?? 0) in \((path as NSString).lastPathComponent))")
            if let first = d?.first {
                let f = CTFontCreateWithFontDescriptor(first, 20, nil)
                check(CTFontGetGlyphCount(f) > 100, "fonts: the glyph count is read (\(CTFontGetGlyphCount(f)))")
            }
            // a WOFF wrapped by hand around the same tables is unwrapped to a font CoreText reads
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), path.hasSuffix(".ttf"), data.count < 8 << 20, let woff = makeWOFF(data) {
                let sfnt = WOFF.sfnt(woff)
                let desc = sfnt.flatMap { CTFontManagerCreateFontDescriptorsFromData($0 as CFData) as? [CTFontDescriptor] }
                check((desc?.count ?? 0) == 1, "fonts: a WOFF file is unwrapped to its font")
            }
        }
    }

    /// A WOFF 1 file holding the tables of a TrueType font, each compressed as WOFF asks (zlib).
    private static func makeWOFF(_ ttf: Data) -> Data? {
        func u16(_ o: Int) -> Int { Int(ttf[o]) << 8 | Int(ttf[o + 1]) }
        func u32(_ o: Int) -> Int { u16(o) << 16 | u16(o + 2) }
        let count = u16(4)
        guard count > 0, count < 64 else { return nil }
        var tables: [(tag: Int, sum: Int, body: Data, packed: Data)] = []
        for i in 0..<count {
            let e = 12 + i * 16
            let off = u32(e + 8), len = u32(e + 12)
            guard off + len <= ttf.count else { return nil }
            let body = ttf.subdata(in: off..<off + len)
            var packed = body
            var buffer = Data(count: len + 1024)
            let n = buffer.withUnsafeMutableBytes { dst in
                body.withUnsafeBytes { src in compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count, src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB) }
            }
            // zlib wraps raw deflate in a two-byte header and a checksum
            if n > 0, n + 6 < len { packed = Data([0x78, 0x9C]) + buffer.prefix(n) + Data([0, 0, 0, 0]) }
            tables.append((u32(e), u32(e + 4), body, packed))
        }
        var out = Data()
        func put32(_ v: Int) { out.append(contentsOf: [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
        func put16(_ v: Int) { out.append(contentsOf: [UInt8(v >> 8 & 255), UInt8(v & 255)]) }
        put32(0x774F_4646)
        put32(u32(0))
        put32(0)
        put16(count)
        put16(0)
        put32(0)
        out.append(Data(count: 44 - out.count))
        var offset = 44 + count * 20
        for t in tables {
            put32(t.tag)
            put32(offset)
            put32(t.packed.count)
            put32(t.body.count)
            put32(t.sum)
            offset += (t.packed.count + 3) & ~3
        }
        for t in tables {
            out.append(t.packed)
            out.append(Data(count: (4 - t.packed.count % 4) % 4))
        }
        return out
    }

    // MARK: offline web

    private static func web(_ dir: URL, _ check: Check) {
        OfflineWebView.rulesStore = dir.appendingPathComponent("webrules")
        let view = OfflineWebView()
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        var title: String?
        var finished = false
        view.onFinish = { finished = true }
        view.load(html: "<html><head><title>start</title></head><body><script>document.title='script ran'</script><p id=p>text</p></body></html>")
        _ = wait(10) { finished }
        view.web.evaluateJavaScript("document.documentElement.outerHTML") { r, e in title = (r as? String) ?? "none \(String(describing: e))"; }
        _ = wait(5) { title != nil }
        title = nil
        view.web.evaluateJavaScript("document.title") { r, _ in title = (r as? String) ?? "none" }
        _ = wait(5) { title != nil }
        // the page's own scripts must not run: its title stays what the markup says
        check(finished && title == "start", "web view: a page's scripts do not run (title is \(title ?? "?"))")
        window.contentView = nil
        view.teardown()
    }
}
