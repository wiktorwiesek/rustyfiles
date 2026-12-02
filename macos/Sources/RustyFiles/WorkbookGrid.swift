import Foundation

/// A spreadsheet's saved values: .xlsx / .xlsm (Office Open XML) and .ods (OpenDocument), read from the zip
/// with XMLParser. Formulas are not calculated: what the file stored is shown, dates as dates.
protocol WorkbookReader: AnyObject, Sendable {
    var sheetNames: [String] { get }
    func grid(_ sheet: Int) throws -> MemoryGrid
}

enum Workbook {
    nonisolated static func open(_ url: URL) throws -> WorkbookReader {
        let zip = try ZipArchive(url: url)
        if url.pathExtension.lowercased() == "ods" { return try ODSWorkbook(zip: zip) }
        return try XLSXWorkbook(zip: zip)
    }
}

/// A closure-driven XMLParserDelegate: just enough to walk the simple, regular XML of workbooks.
final class XMLWalker: NSObject, XMLParserDelegate {
    var start: (String, [String: String]) -> Void = { _, _ in }
    var end: (String) -> Void = { _ in }
    var text: (String) -> Void = { _ in }
    private weak var parser: XMLParser?

    func run(_ data: Data) {
        let p = XMLParser(data: data)
        p.delegate = self
        p.shouldResolveExternalEntities = false
        parser = p
        p.parse()
    }

    func stop() { parser?.abortParsing() }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) { start(name, attributes) }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { end(name) }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text(string) }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text(String(decoding: CDATABlock, as: UTF8.self)) }
}

private func finish(_ rows: [[String]], note: String?) -> MemoryGrid {
    let width = min(rows.reduce(0) { max($0, $1.count) }, PreviewLimits.columns)
    return MemoryGrid(columns: (0..<max(width, 1)).map(WorkbookColumn.letters), rows: rows, note: note)
}

private func clip(_ s: String) -> String { s.utf8.count > PreviewLimits.cellBytes ? String(s.prefix(PreviewLimits.cellBytes)) : s }

// MARK: xlsx

final class XLSXWorkbook: WorkbookReader, @unchecked Sendable {
    private let zip: ZipArchive
    private(set) var sheetNames: [String] = []
    private var sheetPaths: [String] = []
    private var shared: [String] = []
    private var dateStyles = Set<Int>()

    nonisolated init(zip: ZipArchive) throws {
        self.zip = zip
        let book = try zip.read(named: "xl/workbook.xml", limit: 4 << 20)
        let rels = try zip.read(named: "xl/_rels/workbook.xml.rels", limit: 4 << 20)
        var targets: [String: String] = [:]
        let rw = XMLWalker()
        rw.start = { name, a in if name == "Relationship", let id = a["Id"], let t = a["Target"] { targets[id] = t } }
        rw.run(rels)
        let bw = XMLWalker()
        bw.start = { [unowned self] name, a in
            guard name == "sheet", let id = a["r:id"], let target = targets[id] else { return }
            sheetNames.append(a["name"] ?? "")
            // targets are relative to xl/, or absolute from the zip's root
            sheetPaths.append(target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target)
        }
        bw.run(book)
        guard !sheetNames.isEmpty else { throw PreviewReadError.corrupt(String(localized: "The workbook has no worksheets.")) }
        if let data = try? zip.read(named: "xl/sharedStrings.xml", limit: 96 << 20) { readShared(data) }
        if let data = try? zip.read(named: "xl/styles.xml", limit: 8 << 20) { readStyles(data) }
    }

    private func readShared(_ data: Data) {
        let w = XMLWalker()
        var inItem = false, inText = false, phonetic = 0
        var current = ""
        w.start = { [unowned self] name, _ in
            switch name {
            case "si": inItem = true; current = ""
            case "rPh": phonetic += 1
            case "t": inText = inItem && phonetic == 0
            default: break
            }
            _ = self
        }
        w.text = { s in if inText { current += s } }
        w.end = { [unowned self] name in
            switch name {
            case "t": inText = false
            case "rPh": phonetic -= 1
            case "si": inItem = false; shared.append(clip(current))
            default: break
            }
        }
        w.run(data)
    }

    private func readStyles(_ data: Data) {
        var formats: [Int: String] = [:]
        var inXfs = false
        var index = 0
        let w = XMLWalker()
        w.start = { [unowned self] name, a in
            switch name {
            case "numFmt": if let id = a["numFmtId"].flatMap(Int.init), let code = a["formatCode"] { formats[id] = code }
            case "cellXfs": inXfs = true
            case "xf" where inXfs:
                if let id = a["numFmtId"].flatMap(Int.init), Self.isDate(id, formats[id]) { dateStyles.insert(index) }
                index += 1
            default: break
            }
        }
        w.end = { name in if name == "cellXfs" { inXfs = false } }
        w.run(data)
    }

    nonisolated static func isDate(_ id: Int, _ code: String?) -> Bool {
        if (14...22).contains(id) || (27...36).contains(id) || (45...47).contains(id) || (50...58).contains(id) { return true }
        guard var c = code?.lowercased(), id >= 164 else { return false }
        // quoted text, [colour] and [h] sections and escaped letters are not date fields
        c = c.replacingOccurrences(of: "\"[^\"]*\"", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\[[^\\]]*\\]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\\\.", with: "", options: .regularExpression)
        return c.contains { "ydhs".contains($0) } && !c.contains("general")
    }

    func grid(_ sheet: Int) throws -> MemoryGrid {
        guard sheet >= 0, sheet < sheetPaths.count, let entry = zip.entry(named: sheetPaths[sheet]) else {
            throw PreviewReadError.corrupt(String(localized: "The worksheet is missing from the file."))
        }
        let (data, truncated) = try zip.read(entry, limit: PreviewLimits.sheetXMLBytes, allowTruncated: true)
        var rows: [[String]] = []
        var row: [String] = []
        var rowNumber = 0
        var column = 0
        var type = "", styleIndex = 0
        var value = "", inlineText = ""
        var inValue = false, inInline = false
        var cut = truncated
        let w = XMLWalker()
        w.start = { [unowned w] name, a in
            switch name {
            case "row":
                row = []
                column = 0
                if let r = a["r"].flatMap(Int.init), r > rowNumber + 1 {
                    // empty rows between: kept as empty lines, up to a few thousand
                    for _ in 0..<min(r - rowNumber - 1, 5000) where rows.count < PreviewLimits.sheetRows { rows.append([]) }
                }
            case "c":
                type = a["t"] ?? ""
                styleIndex = a["s"].flatMap(Int.init) ?? 0
                value = ""
                inlineText = ""
                if let ref = a["r"] { column = WorkbookColumn.index(of: Substring(ref)) }
            case "v": inValue = true
            case "is": inInline = true
            default: break
            }
            _ = w
        }
        w.text = { s in
            if inValue { value += s } else if inInline { inlineText += s }
        }
        w.end = { [unowned self, unowned w] name in
            switch name {
            case "v": inValue = false
            case "is": inInline = false
            case "c":
                guard column < PreviewLimits.columns else { column += 1; return }
                let text = display(type: type, value: value, inline: inlineText, style: styleIndex)
                if !text.isEmpty {
                    while row.count < column { row.append("") }
                    row.append(clip(text))
                }
                column += 1
            case "row":
                rows.append(row)
                rowNumber = rows.count
                if rows.count >= PreviewLimits.sheetRows { cut = true; w.stop() }
            default: break
            }
        }
        w.run(data)
        // a sheet cut in the middle leaves a half row: it was never closed, so it is not in `rows`
        let count = PreviewLimits.sheetRows
        let note = cut ? String(localized: "Only the first \(count) rows (at most) of this sheet are shown.") : nil
        return finish(rows, note: note)
    }

    private func display(type: String, value: String, inline: String, style: Int) -> String {
        switch type {
        case "s": return Int(value).flatMap { $0 >= 0 && $0 < shared.count ? shared[$0] : nil } ?? ""
        case "inlineStr": return inline
        case "str", "e": return value
        case "b": return value == "1" ? "TRUE" : "FALSE"
        default:
            guard let d = Double(value) else { return value }
            if dateStyles.contains(style) { return Self.date(serial: d) }
            return Self.number(d)
        }
    }

    nonisolated static func number(_ d: Double) -> String {
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        return String(format: "%.15g", d)
    }

    /// An Excel serial date (1900 system): "2024-03-01", "2024-03-01 13:30:00", or "13:30:00" for a time alone.
    nonisolated static func date(serial: Double) -> String {
        guard serial.isFinite, serial >= 0, serial < 2_958_466 else { return number(serial) }
        var days = Int(serial.rounded(.down))
        let seconds = Int(((serial - Double(days)) * 86400).rounded())
        let time = String(format: "%02d:%02d:%02d", seconds / 3600 % 24, seconds / 60 % 60, seconds % 60)
        if days == 0 { return time }
        // the 1900 system counts a 29 February 1900 that never was: before serial 61 the dates are one day later
        if days < 61 { days += 1 }
        let (y, m, d) = civil(daysSince1899_12_30: days)
        let day = String(format: "%04d-%02d-%02d", y, m, d)
        return seconds == 0 ? day : day + " " + time
    }

    /// The calendar date `days` after 1899-12-30 (Howard Hinnant's days-to-civil).
    nonisolated static func civil(daysSince1899_12_30 days: Int) -> (Int, Int, Int) {
        let z = days - 25_569 + 719_468  // days since 1970-01-01 → since 0000-03-01
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (m <= 2 ? y + 1 : y, m, d)
    }
}

// MARK: ods

final class ODSWorkbook: WorkbookReader, @unchecked Sendable {
    private(set) var sheetNames: [String] = []
    private var sheets: [MemoryGrid] = []

    nonisolated init(zip: ZipArchive) throws {
        let data = try zip.read(named: "content.xml", limit: PreviewLimits.sheetXMLBytes)
        var rows: [[String]] = []
        var row: [String] = []
        var cell = ""
        var inParagraph = 0
        var paragraphs = 0
        var cellRepeat = 1, rowRepeat = 1
        var cellValue: String?
        var cellType = ""
        var tableDepth = 0
        var budget = 5_000_000
        var cut = false
        let w = XMLWalker()
        func finishSheet() {
            // trailing empty rows are the sheet's unused area
            while let last = rows.last, last.isEmpty { rows.removeLast() }
            let count = PreviewLimits.sheetRows
            sheets.append(finish(rows, note: cut ? String(localized: "Only the first \(count) rows (at most) of this sheet are shown.") : nil))
            rows = []
            cut = false
        }
        w.start = { [unowned self] name, a in
            switch name {
            case "table:table":
                tableDepth += 1
                if tableDepth == 1 { sheetNames.append(a["table:name"] ?? "") }
            case "table:table-row":
                row = []
                rowRepeat = min(max(a["table:number-rows-repeated"].flatMap(Int.init) ?? 1, 1), 1_048_576)
            case "table:table-cell", "table:covered-table-cell":
                cell = ""
                paragraphs = 0
                cellRepeat = min(max(a["table:number-columns-repeated"].flatMap(Int.init) ?? 1, 1), 16_384)
                cellType = a["office:value-type"] ?? ""
                cellValue = a["office:string-value"] ?? a["office:date-value"] ?? a["office:time-value"] ?? a["office:value"] ?? a["office:boolean-value"]
            case "text:p":
                inParagraph += 1
                if inParagraph == 1 {
                    if paragraphs > 0 { cell += "\n" }
                    paragraphs += 1
                }
            case "text:s": if inParagraph > 0 { cell += " " }
            case "text:tab": if inParagraph > 0 { cell += "\t" }
            case "text:line-break": if inParagraph > 0 { cell += "\n" }
            default: break
            }
        }
        w.text = { s in if inParagraph > 0 { cell += s } }
        w.end = { [unowned w] name in
            switch name {
            case "text:p": inParagraph -= 1
            case "table:table-cell", "table:covered-table-cell":
                var text = cell.isEmpty ? (cellType == "string" || cellValue == nil ? "" : cellValue ?? "") : cell
                if text.isEmpty, let v = cellValue, cellType == "float", let d = Double(v) { text = XLSXWorkbook.number(d) }
                if text.isEmpty {
                    // empty cells, repeated a million times at the end of a row, only move on
                    row.append(contentsOf: [String](repeating: "", count: max(0, min(cellRepeat, PreviewLimits.columns - row.count))))
                } else {
                    for _ in 0..<min(cellRepeat, 100) { row.append(clip(text)) }
                    budget -= min(cellRepeat, 100)
                }
                if row.count > PreviewLimits.columns { row.removeLast(row.count - PreviewLimits.columns) }
            case "table:table-row":
                while let last = row.last, last.isEmpty { row.removeLast() }
                let times = row.isEmpty ? min(rowRepeat, 50) : min(rowRepeat, 100)
                for _ in 0..<times where rows.count < PreviewLimits.sheetRows { rows.append(row) }
                if rows.count >= PreviewLimits.sheetRows { cut = true }
                budget -= row.count * times
                if budget < 0 { cut = true; w.stop() }
            case "table:table":
                tableDepth -= 1
                if tableDepth == 0 { finishSheet() }
            default: break
            }
        }
        w.run(data)
        guard !sheets.isEmpty else { throw PreviewReadError.corrupt(String(localized: "The workbook has no worksheets.")) }
        if sheets.count < sheetNames.count { sheetNames.removeLast(sheetNames.count - sheets.count) }
    }

    func grid(_ sheet: Int) throws -> MemoryGrid {
        guard sheet >= 0, sheet < sheets.count else { throw PreviewReadError.unsupported }
        return sheets[sheet]
    }
}
