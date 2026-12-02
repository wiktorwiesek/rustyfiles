import Foundation
import SQLite3

/// A SQLite database opened to look at: read-only and immutable (nothing is written, not even a journal,
/// and the file is never locked), with an authorizer that lets only SELECT through. A table or a view is
/// paged with LIMIT and OFFSET, sorted with ORDER BY and searched with LIKE, so a database of any size costs
/// a page of memory.
final class SQLiteDatabase: @unchecked Sendable {
    struct Table {
        var name: String
        var isView: Bool
    }

    private var db: OpaquePointer?
    private let cancel = CancelFlag()

    /// A flag the progress handler reads, so a count that is no longer wanted stops.
    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return on }
            set { lock.lock(); on = newValue; lock.unlock() }
        }
    }

    init(url: URL) throws {
        // the path goes in a "file:" URI: "?" and "#" in it would end the path
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%")
        let encoded = url.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? url.path
        let uri = "file:\(encoded)?immutable=1&mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            let why = db.map { String(cString: sqlite3_errmsg($0)) } ?? ""
            sqlite3_close(db)
            db = nil
            throw PreviewReadError.corrupt(why)
        }
        sqlite3_exec(db, "PRAGMA query_only=1", nil, nil, nil)
        // Find: LIKE only ignores the case of ASCII letters, so the search is a function that does it for every letter
        sqlite3_create_function_v2(db, "rf_has", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { ctx, _, args in
            guard let args, let a = sqlite3_value_text(args[0]), let b = sqlite3_value_text(args[1]) else { return sqlite3_result_int(ctx, 0) }
            let hay = UnsafeBufferPointer(start: a, count: Int(sqlite3_value_bytes(args[0])))
            let needle = UnsafeBufferPointer(start: b, count: Int(sqlite3_value_bytes(args[1])))
            var found = false
            if hay.allSatisfy({ $0 < 0x80 }) {
                // plain ASCII: compare bytes, folding A-Z
                let n = needle.count
                if n == 0 { found = true } else if hay.count >= n {
                    outer: for i in 0...(hay.count - n) {
                        for k in 0..<n {
                            var c = hay[i + k]
                            if c >= 65, c <= 90 { c += 32 }
                            if c != needle[k] { continue outer }
                        }
                        found = true
                        break
                    }
                }
            } else {
                found = String(decoding: hay, as: UTF8.self).lowercased().contains(String(decoding: needle, as: UTF8.self))
            }
            sqlite3_result_int(ctx, found ? 1 : 0)
        }, nil, nil, nil)
        // only reading: SELECT, reading a column, and functions
        sqlite3_set_authorizer(db, { _, action, _, _, _, _ in
            switch action {
            case SQLITE_SELECT, SQLITE_READ, SQLITE_FUNCTION, SQLITE_RECURSIVE: return SQLITE_OK
            default: return SQLITE_DENY
            }
        }, nil)
        // a file that is not a database fails at the first query
        guard sqlite3_exec(db, "SELECT count(*) FROM sqlite_master", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw PreviewReadError.unsupported
        }
        let flag = cancel
        sqlite3_progress_handler(db, 20_000, { ctx in
            Unmanaged<CancelFlag>.fromOpaque(ctx!).takeUnretainedValue().value ? 1 : 0
        }, Unmanaged.passUnretained(flag).toOpaque())
    }

    deinit { sqlite3_close(db) }

    /// Whether a write goes through; it never does (for the self-test).
    func probeWrite() -> Bool { sqlite3_exec(db, "CREATE TABLE probe_rf(x)", nil, nil, nil) == SQLITE_OK }

    func stop() { cancel.value = true }
    func resume() { cancel.value = false }

    private static func quote(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    func tables() -> [Table] {
        var out: [Table] = []
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name, type FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY type ASC, name", -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        while sqlite3_step(st) == SQLITE_ROW {
            out.append(Table(name: String(cString: sqlite3_column_text(st, 0)), isView: String(cString: sqlite3_column_text(st, 1)) == "view"))
        }
        return out
    }

    func columns(of table: String) -> [String] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT * FROM \(Self.quote(table)) LIMIT 0", -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        return (0..<Int(min(sqlite3_column_count(st), Int32(PreviewLimits.columns)))).map { String(cString: sqlite3_column_name(st, Int32($0))) }
    }

    private func whereClause(_ columns: [String], find: String) -> String {
        guard !find.isEmpty else { return "" }
        // the first columns only: a hundred-column table would make a statement of its own
        let parts = columns.prefix(48).map { "rf_has(\(Self.quote($0)), ?1)" }
        return " WHERE " + parts.joined(separator: " OR ")
    }

    /// What is bound to the search: the text, lowercased, which `rf_has` looks for.
    private static func pattern(_ find: String) -> String { find.lowercased() }

    func count(table: String, columns: [String], find: String) -> Int? {
        var st: OpaquePointer?
        let sql = "SELECT count(*) FROM \(Self.quote(table))" + whereClause(columns, find: find)
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        if !find.isEmpty { sqlite3_bind_text(st, 1, Self.pattern(find), -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        guard sqlite3_step(st) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(st, 0))
    }

    /// `size` rows from row `offset` in the order asked for; each value as text.
    func rows(table: String, columns: [String], offset: Int, size: Int, sort: Int?, ascending: Bool, find: String) throws -> [[String]] {
        resume()
        var sql = "SELECT * FROM \(Self.quote(table))" + whereClause(columns, find: find)
        if let sort, sort < columns.count { sql += " ORDER BY \(Self.quote(columns[sort])) \(ascending ? "ASC" : "DESC")" }
        sql += " LIMIT \(size) OFFSET \(offset)"
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw PreviewReadError.corrupt(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(st) }
        if !find.isEmpty { sqlite3_bind_text(st, 1, Self.pattern(find), -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        var out: [[String]] = []
        let width = Int(min(sqlite3_column_count(st), Int32(PreviewLimits.columns)))
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw PreviewReadError.corrupt(String(cString: sqlite3_errmsg(db))) }
            var row: [String] = []
            row.reserveCapacity(width)
            for c in 0..<width {
                let i = Int32(c)
                switch sqlite3_column_type(st, i) {
                case SQLITE_NULL: row.append("NULL")
                case SQLITE_INTEGER: row.append(String(sqlite3_column_int64(st, i)))
                case SQLITE_FLOAT: row.append(String(format: "%.15g", sqlite3_column_double(st, i)))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(st, i))
                    let bytes = Int64(n)
                    row.append("‹" + String(localized: "binary") + ", " + PreviewText.bytes(bytes) + "›")
                default:
                    let n = Int(sqlite3_column_bytes(st, i))
                    if let p = sqlite3_column_text(st, i) {
                        row.append(String(decoding: UnsafeBufferPointer(start: p, count: min(n, PreviewLimits.cellBytes)), as: UTF8.self))
                    } else { row.append("") }
                }
            }
            out.append(row)
        }
        return out
    }
}

/// One table or view of a database as a grid.
final class SQLiteGrid: GridSource {
    private let db: SQLiteDatabase
    private let counter: SQLiteDatabase
    private let table: String
    let columns: [String]
    let coversEverything = true
    let note: String? = nil

    init(db: SQLiteDatabase, counter: SQLiteDatabase, table: String) {
        self.db = db
        self.counter = counter
        self.table = table
        columns = db.columns(of: table)
    }

    /// A newer request makes the one running (a Find over millions of rows) stop at its next step.
    func cancelPage() { db.stop() }

    func page(_ q: GridQuery) throws -> GridPage {
        let rows = try db.rows(table: table, columns: columns, offset: q.page * q.size, size: q.size + 1, sort: q.sortColumn, ascending: q.ascending, find: q.find)
        let more = rows.count > q.size
        let shown = Array(rows.prefix(q.size))
        // without a Find the row numbers are the rows' places; with one they are only a count within the matches
        let numbers = (0..<shown.count).map { q.page * q.size + $0 + 1 }
        return GridPage(rows: shown, numbers: numbers, total: more ? nil : q.page * q.size + shown.count, estimate: nil, hasMore: more)
    }

    func count(find: String, cancelled: () -> Bool) -> Int? {
        counter.resume()
        return counter.count(table: table, columns: columns, find: find)
    }

    /// Stops a count that is running.
    func stopCounting() { counter.stop() }
}
