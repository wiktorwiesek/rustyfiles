import Foundation

/// What the table preview asks of a source: one page of rows, in an order, among the rows that contain a text.
struct GridQuery: Equatable {
    var page = 0
    var size = PreviewLimits.pageRows
    var sortColumn: Int?
    var ascending = true
    var find = ""
}

struct GridPage {
    var rows: [[String]]
    /// Each row's number in the file or table (the rows shown may be a selection and a different order).
    var numbers: [Int]
    /// How many rows match, when it is known (nil: not known yet, or not known at all).
    var total: Int?
    /// A rough count for a file too big to count (shown as "about …").
    var estimate: Int?
    var hasMore: Bool
}

/// A table of text cells that is read a page at a time, always from a background queue, one request at a time.
protocol GridSource: AnyObject {
    var columns: [String] { get }
    /// Whether sorting and Find cover every row (false: only the page on screen).
    var coversEverything: Bool { get }
    /// A sentence about what is not shown (a file cut at its limit), or nil.
    var note: String? { get }
    func page(_ query: GridQuery) throws -> GridPage
    /// The number of rows that match `find`, for a source that can't say with each page; nil when unknown or `cancelled`.
    func count(find: String, cancelled: () -> Bool) -> Int?
}

extension GridSource {
    func count(find: String, cancelled: () -> Bool) -> Int? { nil }
}

/// Whether `needle` (lowercase UTF-8) occurs in `hay`.
@inline(__always)
func rowContains(_ hay: String, _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty else { return true }
    var h = hay
    return h.withUTF8 { buf in
        guard buf.count >= needle.count else { return false }
        return needle.withUnsafeBytes { n in memmem(buf.baseAddress, buf.count, n.baseAddress, n.count) != nil }
    }
}

/// Every row in memory: sorting and Find cover all of them.
final class MemoryGrid: GridSource {
    let columns: [String]
    private let rows: [[String]]
    let note: String?
    let coversEverything = true
    private var haystack: [String]?
    private var cached: (key: String, order: [Int])?

    init(columns: [String], rows: [[String]], note: String? = nil) {
        self.columns = columns
        self.rows = rows
        self.note = note
    }

    var rowCount: Int { rows.count }

    private func matching(_ find: String) -> [Int] {
        let needle = Array(find.lowercased().utf8)
        if needle.isEmpty { return Array(rows.indices) }
        if haystack == nil { haystack = rows.map { $0.joined(separator: "\u{1}").lowercased() } }
        var out: [Int] = []
        for (i, h) in haystack!.enumerated() where rowContains(h, needle) { out.append(i) }
        return out
    }

    func page(_ q: GridQuery) throws -> GridPage {
        let key = "\(q.find)\u{0}\(q.sortColumn ?? -1)\u{0}\(q.ascending)"
        let order: [Int]
        if let c = cached, c.key == key {
            order = c.order
        } else {
            var o = matching(q.find)
            if let col = q.sortColumn, col < columns.count { o = Self.sorted(o, rows: rows, column: col, ascending: q.ascending) }
            cached = (key, o)
            order = o
        }
        let from = min(q.page * q.size, order.count), to = min(from + q.size, order.count)
        let slice = order[from..<to]
        return GridPage(rows: slice.map { rows[$0] }, numbers: slice.map { $0 + 1 }, total: order.count, estimate: nil, hasMore: to < order.count)
    }

    /// Numbers before text in a column that is mostly numbers; otherwise text order ignoring case. Empty cells go last either way.
    static func sorted(_ indices: [Int], rows: [[String]], column: Int, ascending: Bool) -> [Int] {
        func cell(_ r: Int) -> String { column < rows[r].count ? rows[r][column] : "" }
        var numeric = 0, filled = 0
        var numbers = [Double?](repeating: nil, count: rows.count)
        for i in indices {
            let s = cell(i)
            if s.isEmpty { continue }
            filled += 1
            if let d = Double(s.replacingOccurrences(of: ",", with: ".")), d.isFinite {
                numbers[i] = d
                numeric += 1
            }
        }
        let byNumber = filled > 0 && numeric * 10 >= filled * 9
        var empty: [Int] = [], full: [Int] = []
        for i in indices { if cell(i).isEmpty { empty.append(i) } else { full.append(i) } }
        if byNumber {
            // a text cell in a numeric column sorts as the smallest number
            full.sort { a, b in
                let x = numbers[a] ?? -Double.infinity, y = numbers[b] ?? -Double.infinity
                return ascending ? x < y : x > y
            }
        } else {
            var keys = [String](repeating: "", count: rows.count)
            for i in full { keys[i] = cell(i).lowercased() }
            full.sort { a, b in ascending ? keys[a] < keys[b] : keys[a] > keys[b] }
        }
        return full + empty
    }
}

// MARK: delimited text

enum DelimitedText {
    enum Encoding { case utf8, cp1250 }

    /// The rows of `buffer` from `start`: at most `maxRows`; `next` is where the first row not returned begins.
    /// A row cut off by the end of the buffer is left out unless `atEnd` says the buffer is all there is.
    nonisolated static func parse(
        _ buffer: UnsafeBufferPointer<UInt8>, from start: Int, delimiter: UInt8, encoding: Encoding, maxRows: Int, atEnd: Bool
    ) -> (rows: [[String]], next: Int, reachedEnd: Bool) {
        var rows: [[String]] = []
        var pos = start
        let n = buffer.count
        var field: [UInt8] = []
        field.reserveCapacity(256)
        func text() -> String {
            switch encoding {
            case .utf8: return String(decoding: field, as: UTF8.self)
            case .cp1250: return String(data: Data(field), encoding: .windowsCP1250) ?? String(decoding: field, as: UTF8.self)
            }
        }
        rowLoop: while pos < n, rows.count < maxRows {
            let rowStart = pos
            var fields: [String] = []
            var onlyEmpty = true
            fieldLoop: while true {
                field.removeAll(keepingCapacity: true)
                if pos < n, buffer[pos] == 0x22 {
                    pos += 1
                    quote: while true {
                        if pos >= n {
                            // inside quotes at the end of what was read
                            if !atEnd { pos = rowStart; break rowLoop }
                            break quote
                        }
                        let b = buffer[pos]
                        if b == 0x22 {
                            if pos + 1 < n, buffer[pos + 1] == 0x22 {
                                if field.count < PreviewLimits.cellBytes { field.append(0x22) }
                                pos += 2
                                continue
                            }
                            pos += 1
                            break quote
                        }
                        if field.count < PreviewLimits.cellBytes { field.append(b) }
                        pos += 1
                    }
                }
                // up to the delimiter or the end of the line (text after a closing quote is kept as it is)
                var endOfRow = false
                while true {
                    if pos >= n {
                        // a row that may go on in the next block is not finished
                        if !atEnd { pos = rowStart; break rowLoop }
                        endOfRow = true
                        break
                    }
                    let b = buffer[pos]
                    if b == delimiter { pos += 1; break }
                    if b == 0x0A { pos += 1; endOfRow = true; break }
                    if b == 0x0D {
                        pos += 1
                        if pos < n, buffer[pos] == 0x0A { pos += 1 }
                        endOfRow = true
                        break
                    }
                    if field.count < PreviewLimits.cellBytes { field.append(b) }
                    pos += 1
                }
                if !field.isEmpty { onlyEmpty = false }
                if fields.count < PreviewLimits.columns { fields.append(text()) }
                if endOfRow { break fieldLoop }
            }
            // a blank line is not a row
            if fields.count == 1, onlyEmpty { continue }
            rows.append(fields)
        }
        return (rows, pos, pos >= n && atEnd)
    }

    /// The delimiter used most in the first lines of a ".csv" (a comma, a semicolon, a tab or a bar), outside quotes.
    nonisolated static func sniff(_ buffer: UnsafeBufferPointer<UInt8>) -> UInt8 {
        var counts: [UInt8: Int] = [0x2C: 0, 0x3B: 0, 0x09: 0, 0x7C: 0]
        var quoted = false
        var lines = 0
        for b in buffer.prefix(64 * 1024) {
            if b == 0x22 { quoted.toggle() }
            if quoted { continue }
            if b == 0x0A { lines += 1; if lines >= 5 { break } }
            if counts[b] != nil { counts[b]! += 1 }
        }
        return counts.max { a, b in a.value == b.value ? a.key > b.key : a.value < b.value }.flatMap { $0.value > 0 ? $0.key : nil } ?? 0x2C
    }

    /// Whether the bytes are valid UTF-8 (a block cut inside a character still counts).
    nonisolated static func isUTF8(_ buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        var d = Data(buffer.prefix(256 * 1024))
        if String(data: d, encoding: .utf8) != nil { return true }
        for drop in 1...3 where d.count > drop {
            d.removeLast()
            if String(data: d, encoding: .utf8) != nil { return true }
        }
        return false
    }
}

/// A CSV, TSV or PSV file. Up to `wholeFileBytes` it is read whole and held in memory; a bigger file is
/// paged straight from the disk by byte offset, so the 200 MB one costs a page of memory, not a file.
final class DelimitedGrid: GridSource {
    private let url: URL
    private let delimiter: UInt8
    private let encoding: DelimitedText.Encoding
    private let whole: MemoryGrid?
    private(set) var columns: [String] = []
    private let size: Int64
    private var offsets: [UInt64] = []
    private var headerEnd: UInt64 = 0
    private var bytesPerRow: Double = 0
    let coversEverything: Bool
    private(set) var note: String?

    /// `delimiter` 0 means a ".csv": the delimiter is guessed from the first lines.
    init(url: URL, delimiter given: UInt8) throws {
        self.url = url
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        size = Int64((try? handle.seekToEnd()) ?? 0)
        try handle.seek(toOffset: 0)
        let head = try handle.read(upToCount: 1 << 20) ?? Data()
        var bom = 0
        if head.starts(with: [0xEF, 0xBB, 0xBF]) { bom = 3 }
        let utf16 = head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF])
        if size <= Int64(PreviewLimits.wholeFileBytes) {
            var bytes = try Data(contentsOf: url, options: .mappedIfSafe)
            if utf16 { bytes = Data(PreviewText.decode(bytes).utf8) }
            let (rows, delim, enc) = bytes.withUnsafeBytes { raw -> ([[String]], UInt8, DelimitedText.Encoding) in
                let all = raw.bindMemory(to: UInt8.self)
                let d = given == 0 ? DelimitedText.sniff(all) : given
                let e: DelimitedText.Encoding = DelimitedText.isUTF8(all) ? .utf8 : .cp1250
                let parsed = DelimitedText.parse(all, from: all.count >= 3 && all[0] == 0xEF && all[1] == 0xBB && all[2] == 0xBF ? 3 : 0,
                                                 delimiter: d, encoding: e, maxRows: PreviewLimits.wholeFileRows + 1, atEnd: true)
                return (parsed.rows, d, e)
            }
            delimiter = delim
            encoding = enc
            guard let header = rows.first else { throw PreviewReadError.corrupt(String(localized: "The file is empty.")) }
            let width = max(header.count, rows.prefix(2000).map(\.count).max() ?? 0)
            let cols = Self.names(header, width: width)
            columns = cols
            var body = Array(rows.dropFirst())
            let cut = body.count > PreviewLimits.wholeFileRows
            if cut { body.removeLast(body.count - PreviewLimits.wholeFileRows) }
            let count = PreviewLimits.wholeFileRows
            let cutNote = cut ? String(localized: "Only the first \(count) rows are shown.") : nil
            whole = MemoryGrid(columns: cols, rows: body, note: cutNote)
            coversEverything = true
            note = cutNote
            return
        }
        // too big to hold: the first block tells the delimiter, the encoding and the header
        if utf16 { throw PreviewReadError.unsupported }
        let (d, e, rows, next) = head.withUnsafeBytes { raw -> (UInt8, DelimitedText.Encoding, [[String]], Int) in
            let all = raw.bindMemory(to: UInt8.self)
            let d = given == 0 ? DelimitedText.sniff(all) : given
            let e: DelimitedText.Encoding = DelimitedText.isUTF8(all) ? .utf8 : .cp1250
            let parsed = DelimitedText.parse(all, from: bom, delimiter: d, encoding: e, maxRows: 1, atEnd: false)
            return (d, e, parsed.rows, parsed.next)
        }
        delimiter = d
        encoding = e
        guard let header = rows.first else { throw PreviewReadError.corrupt(String(localized: "The first line is too long to preview.")) }
        columns = Self.names(header, width: header.count)
        headerEnd = UInt64(next)
        offsets = [headerEnd]
        whole = nil
        coversEverything = false
        note = String(localized: "The file is big: it is read a page at a time, so sorting and Find cover the page on screen.")
    }

    /// Empty header cells get a letter of their own, like a spreadsheet's.
    private static func names(_ header: [String], width: Int) -> [String] {
        (0..<width).map { i in
            let h = i < header.count ? header[i] : ""
            return h.isEmpty ? WorkbookColumn.letters(i) : h
        }
    }

    func page(_ q: GridQuery) throws -> GridPage {
        if let whole { return try whole.page(q) }
        guard q.page < offsets.count else { throw PreviewReadError.corrupt(String(localized: "That page isn’t read yet.")) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let start = offsets[q.page]
        var block = 1 << 20
        var result: (rows: [[String]], next: Int, reachedEnd: Bool) = ([], 0, true)
        var atEnd = false
        while true {
            try handle.seek(toOffset: start)
            let data = try handle.read(upToCount: block) ?? Data()
            atEnd = start + UInt64(data.count) >= UInt64(size)
            result = data.withUnsafeBytes { raw in
                DelimitedText.parse(raw.bindMemory(to: UInt8.self), from: 0, delimiter: delimiter, encoding: encoding, maxRows: q.size, atEnd: atEnd)
            }
            // a page that did not fill from a block that was not all of the file: read more, up to the page limit
            if result.rows.count < q.size, !atEnd, block < PreviewLimits.pageBytes {
                block = min(block * 4, PreviewLimits.pageBytes)
                continue
            }
            break
        }
        let consumed = start + UInt64(result.next)
        if result.rows.isEmpty, !atEnd { throw PreviewReadError.tooLarge }
        let hasMore = consumed < UInt64(size) && !result.rows.isEmpty
        if hasMore, q.page + 1 == offsets.count { offsets.append(consumed) }
        if q.page == 0, !result.rows.isEmpty { bytesPerRow = Double(consumed - start) / Double(result.rows.count) }
        var rows = result.rows
        var numbers = (0..<rows.count).map { q.page * q.size + $0 + 1 }
        // Find and sort act on this page only
        if !q.find.isEmpty {
            let needle = Array(q.find.lowercased().utf8)
            let keep = rows.indices.filter { rowContains(rows[$0].joined(separator: "\u{1}").lowercased(), needle) }
            numbers = keep.map { numbers[$0] }
            rows = keep.map { rows[$0] }
        }
        if let col = q.sortColumn, col < columns.count {
            let order = MemoryGrid.sorted(Array(rows.indices), rows: rows, column: col, ascending: q.ascending)
            numbers = order.map { numbers[$0] }
            rows = order.map { rows[$0] }
        }
        let estimate = bytesPerRow > 0 ? Int(Double(size - Int64(headerEnd)) / bytesPerRow) : nil
        return GridPage(rows: rows, numbers: numbers, total: hasMore ? nil : q.page * q.size + result.rows.count, estimate: estimate, hasMore: hasMore)
    }
}

enum WorkbookColumn {
    /// 0 → A, 25 → Z, 26 → AA.
    static func letters(_ index: Int) -> String {
        var n = index + 1
        var s = ""
        while n > 0 {
            let r = (n - 1) % 26
            s = String(UnicodeScalar(UInt8(65 + r))) + s
            n = (n - 1) / 26
        }
        return s
    }

    /// "B3" → 1; letters only count ("$B$3" too).
    static func index(of ref: Substring) -> Int {
        var n = 0
        for c in ref.utf8 {
            if c >= 65 && c <= 90 { n = n * 26 + Int(c - 64) } else if c >= 97 && c <= 122 { n = n * 26 + Int(c - 96) } else if c == 36 { continue } else { break }
            // far past any column that is kept: stop before the number can overflow
            if n > 1_000_000 { return 1_000_000 }
        }
        return max(n - 1, 0)
    }

    /// "B3" → 3 (1-based), 0 when there is no number.
    static func row(of ref: Substring) -> Int {
        Int(ref.drop { !$0.isNumber }) ?? 0
    }
}

// MARK: subtitles

enum SubtitleParser {
    /// Cues of an .srt or .vtt as rows: number, start, end, text.
    nonisolated static func parse(_ text: String, limit: Int = PreviewLimits.listRows) -> [[String]] {
        var rows: [[String]] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        var i = 0
        while i < lines.count, rows.count < limit {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            guard let arrow = line.range(of: "-->") else { i += 1; continue }
            let start = String(line[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
            // WebVTT may add cue settings after the end time
            let tail = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            let end = String(tail.split(separator: " ").first ?? "")
            var cue: [Substring] = []
            var j = i + 1
            while j < lines.count, !lines[j].trimmingCharacters(in: .whitespaces).isEmpty {
                cue.append(lines[j])
                j += 1
            }
            let body = cue.joined(separator: " ⏎ ")
            rows.append([String(rows.count + 1), start.replacingOccurrences(of: ",", with: "."), end.replacingOccurrences(of: ",", with: "."), stripTags(body)])
            i = j
        }
        return rows
    }

    private nonisolated static func stripTags(_ s: String) -> String {
        guard s.contains("<") else { return s }
        var out = ""
        var inTag = false
        for c in s {
            if c == "<" { inTag = true } else if c == ">" && inTag { inTag = false } else if !inTag { out.append(c) }
        }
        return out
    }
}
