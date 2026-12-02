import Foundation

/// A lexer for JSON and its relaxed forms: JSONC (comments, trailing commas) and JSON5 (single quotes,
/// unquoted keys, hex numbers, Infinity and NaN, line continuations). It only splits text into pieces; what
/// is formatted keeps its own spelling, so nothing a person wrote in a comment or a quote changes.
struct JSONLexer {
    enum Kind { case open, close, comma, colon, string, lineComment, blockComment, word }

    struct Token {
        var kind: Kind
        var range: Range<Int>
        /// A line break came between the previous token and this one.
        var newlineBefore: Bool
        /// A string or a block comment that the text ended inside of.
        var unterminated = false
    }

    private let b: UnsafeBufferPointer<UInt8>
    private var i = 0

    init(_ buffer: UnsafeBufferPointer<UInt8>) { b = buffer }

    mutating func next() -> Token? {
        var newline = false
        while i < b.count {
            let c = b[i]
            if c == 0x0A || c == 0x0D { newline = true; i += 1 } else if c == 0x20 || c == 0x09 { i += 1 } else if c == 0xEF, i + 2 < b.count, b[i + 1] == 0xBB, b[i + 2] == 0xBF { i += 3 } else { break }
        }
        guard i < b.count else { return nil }
        let start = i
        let c = b[i]
        func make(_ k: Kind, unterminated: Bool = false) -> Token { Token(kind: k, range: start..<i, newlineBefore: newline, unterminated: unterminated) }
        switch c {
        case 0x7B, 0x5B: i += 1; return make(.open)
        case 0x7D, 0x5D: i += 1; return make(.close)
        case 0x2C: i += 1; return make(.comma)
        case 0x3A: i += 1; return make(.colon)
        case 0x22, 0x27:
            i += 1
            while i < b.count {
                let d = b[i]
                if d == 0x5C { i += 2; continue }
                if d == c { i += 1; return make(.string) }
                // a bare line break ends a string that is not JSON5-continued
                if d == 0x0A { break }
                i += 1
            }
            i = min(i, b.count)
            return make(.string, unterminated: true)
        case 0x2F where i + 1 < b.count && b[i + 1] == 0x2F:
            while i < b.count, b[i] != 0x0A, b[i] != 0x0D { i += 1 }
            return make(.lineComment)
        case 0x2F where i + 1 < b.count && b[i + 1] == 0x2A:
            i += 2
            while i + 1 < b.count {
                if b[i] == 0x2A, b[i + 1] == 0x2F { i += 2; return make(.blockComment) }
                i += 1
            }
            i = b.count
            return make(.blockComment, unterminated: true)
        default:
            while i < b.count {
                let d = b[i]
                if d == 0x20 || d == 0x09 || d == 0x0A || d == 0x0D || d == 0x2C || d == 0x3A || d == 0x7B || d == 0x7D || d == 0x5B || d == 0x5D || d == 0x22 || d == 0x27 { break }
                if d == 0x2F, i + 1 < b.count, b[i + 1] == 0x2F || b[i + 1] == 0x2A { break }
                i += 1
            }
            if i == start { i += 1 }
            return make(.word)
        }
    }
}

enum JSONFormat {
    nonisolated static let maxOutput = 12 << 20

    /// `bytes` re-indented with two spaces; `problem` says what is wrong with the text, if anything
    /// (the formatted text is still returned, as far as it could be made).
    nonisolated static func format(_ bytes: UnsafeBufferPointer<UInt8>, truncated: Bool) -> (text: String, problem: String?) {
        var lexer = JSONLexer(bytes)
        var tokens: [JSONLexer.Token] = []
        var tooMany = false
        while let t = lexer.next() {
            tokens.append(t)
            if tokens.count >= 1_500_000 { tooMany = true; break }
        }
        var out = [UInt8]()
        out.reserveCapacity(bytes.count + bytes.count / 4)
        var depth = 0
        var lineStart = true
        var problem: String? = tooMany ? String(localized: "Only the first part is formatted: the rest is too large.") : nil
        var stack: [UInt8] = []
        func indent() { out.append(contentsOf: [UInt8](repeating: 0x20, count: min(depth, 64) * 2)) }
        func newline() {
            if !lineStart { out.append(0x0A) }
            lineStart = true
        }
        func put(_ r: Range<Int>) {
            if lineStart { indent(); lineStart = false }
            out.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[r]))
        }
        func space() { if !lineStart, let last = out.last, last != 0x20 { out.append(0x20) } }
        var previous: JSONLexer.Kind?
        var k = 0
        while k < tokens.count {
            // deeply nested input makes far more output than input: the formatting stops at a bound
            if out.count > maxOutput {
                problem = problem ?? String(localized: "Only the first part is formatted: the rest is too large.")
                break
            }
            let t = tokens[k]
            switch t.kind {
            case .open:
                if previous == .word || previous == .string || previous == .close { space() }
                put(t.range)
                let opener = bytes[t.range.lowerBound]
                // an empty object or array stays on one line
                if k + 1 < tokens.count, tokens[k + 1].kind == .close {
                    put(tokens[k + 1].range)
                    k += 1
                    previous = .close
                } else {
                    stack.append(opener)
                    depth += 1
                    newline()
                    previous = .open
                }
            case .close:
                if let top = stack.popLast() {
                    let want: UInt8 = top == 0x7B ? 0x7D : 0x5D
                    if bytes[t.range.lowerBound] != want, problem == nil { problem = String(localized: "The brackets don’t match.") }
                } else if problem == nil {
                    problem = String(localized: "There is a closing bracket with no opening one.")
                }
                depth = max(depth - 1, 0)
                newline()
                put(t.range)
                previous = .close
            case .comma:
                put(t.range)
                // a comment on the same line stays beside the comma
                if k + 1 < tokens.count, tokens[k + 1].kind == .lineComment, !tokens[k + 1].newlineBefore {
                    previous = .comma
                } else {
                    newline()
                    previous = .comma
                }
            case .colon:
                put(t.range)
                out.append(0x20)
                previous = .colon
            case .string, .word:
                if t.unterminated, problem == nil { problem = String(localized: "A string is not closed.") }
                if previous == .string || previous == .word || previous == .close { newline() }
                if previous == .blockComment { space() }
                put(t.range)
                previous = t.kind
            case .lineComment:
                if t.newlineBefore || lineStart { newline() } else { space() }
                put(t.range)
                newline()
                previous = .lineComment
            case .blockComment:
                if t.newlineBefore { newline() } else { space() }
                put(t.range)
                if t.newlineBefore { newline() }
                previous = .blockComment
            }
            k += 1
        }
        if !stack.isEmpty, problem == nil, !truncated { problem = String(localized: "A bracket is never closed.") }
        return (String(decoding: out, as: UTF8.self), problem)
    }

    /// The text of a JSON string token, quotes taken off and escapes resolved.
    nonisolated static func unquote(_ raw: UnsafeBufferPointer<UInt8>) -> String {
        guard raw.count >= 2 else { return String(decoding: raw, as: UTF8.self) }
        var out = [UInt8]()
        out.reserveCapacity(raw.count)
        var i = 1
        let end = raw.last == raw.first ? raw.count - 1 : raw.count
        func hex(_ at: Int) -> UInt32? {
            guard at + 4 <= end else { return nil }
            var v: UInt32 = 0
            for k in 0..<4 {
                let c = raw[at + k]
                let d: UInt32
                switch c {
                case 0x30...0x39: d = UInt32(c - 0x30)
                case 0x41...0x46: d = UInt32(c - 0x41 + 10)
                case 0x61...0x66: d = UInt32(c - 0x61 + 10)
                default: return nil
                }
                v = v * 16 + d
            }
            return v
        }
        func append(_ scalar: UInt32) {
            out.append(contentsOf: Array(String(UnicodeScalar(scalar) ?? "\u{FFFD}").utf8))
        }
        while i < end {
            let c = raw[i]
            guard c == 0x5C, i + 1 < end else { out.append(c); i += 1; continue }
            let e = raw[i + 1]
            i += 2
            switch e {
            case 0x6E: out.append(0x0A)
            case 0x74: out.append(0x09)
            case 0x72: out.append(0x0D)
            case 0x62: out.append(0x08)
            case 0x66: out.append(0x0C)
            case 0x0A: break
            case 0x75:
                if let u = hex(i) {
                    i += 4
                    if (0xD800..<0xDC00).contains(u), i + 6 <= end, raw[i] == 0x5C, raw[i + 1] == 0x75, let low = hex(i + 2), (0xDC00..<0xE000).contains(low) {
                        i += 6
                        append(0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00))
                    } else {
                        append(u)
                    }
                } else { out.append(0x75) }
            default: out.append(e)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The top-level fields of one line holding a JSON object, in the order written: a name and the value as text
    /// (a string without its quotes, anything else as it was written). nil when the line is not an object.
    nonisolated static func fields(of line: UnsafeBufferPointer<UInt8>) -> [(key: String, value: String)]? {
        var lexer = JSONLexer(line)
        guard let first = lexer.next(), first.kind == .open, line[first.range.lowerBound] == 0x7B else { return nil }
        var result: [(String, String)] = []
        var depth = 1
        var key: String?
        var valueStart: Int?
        var valueEnd = 0
        var onlyString: Range<Int>?
        var count = 0
        func finish() {
            guard let k = key, let s = valueStart else { return }
            let text: String
            if let r = onlyString, count == 1 { text = unquote(UnsafeBufferPointer(rebasing: line[r])) } else {
                text = String(decoding: UnsafeBufferPointer(rebasing: line[s..<valueEnd]), as: UTF8.self)
            }
            result.append((k, text))
            key = nil
            valueStart = nil
            onlyString = nil
            count = 0
        }
        var expectingKey = true
        while let t = lexer.next() {
            switch t.kind {
            case .open:
                if depth >= 1, key != nil { if valueStart == nil { valueStart = t.range.lowerBound }; count += 2 }
                depth += 1
                valueEnd = t.range.upperBound
            case .close:
                depth -= 1
                if depth == 0 { finish(); return result }
                valueEnd = t.range.upperBound
            case .comma where depth == 1:
                finish()
                expectingKey = true
            case .colon where depth == 1 && key != nil:
                expectingKey = false
            case .string where depth == 1 && expectingKey:
                key = unquote(UnsafeBufferPointer(rebasing: line[t.range]))
            case .word where depth == 1 && expectingKey:
                key = String(decoding: UnsafeBufferPointer(rebasing: line[t.range]), as: UTF8.self)
            case .lineComment, .blockComment: break
            default:
                if key != nil, !expectingKey {
                    if valueStart == nil { valueStart = t.range.lowerBound }
                    if t.kind == .string, count == 0 { onlyString = t.range }
                    count += 1
                    valueEnd = t.range.upperBound
                }
            }
        }
        return nil
    }
}

/// A JSON Lines file: one row per line, with the keys of the first objects as columns.
enum JSONLinesGrid {
    nonisolated static func make(url: URL) throws -> MemoryGrid {
        let prefix = try PreviewText.readPrefix(url, limit: PreviewLimits.listBytes)
        guard PreviewText.looksLikeText(prefix.data) else { throw PreviewReadError.unsupported }
        var lines: [(Int, Int)] = []
        var cut = prefix.truncated
        var rawRows: [[(key: String, value: String)]?] = []
        var texts: [String] = []
        prefix.data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            var start = 0
            let n = b.count
            while start < n {
                var end = start
                while end < n, b[end] != 0x0A { end += 1 }
                // the last line of a cut file may be half a line
                if end == n, prefix.truncated { cut = true; break }
                var e = end
                if e > start, b[e - 1] == 0x0D { e -= 1 }
                if e > start { lines.append((start, e)) }
                start = end + 1
                if lines.count >= PreviewLimits.listRows { cut = true; break }
            }
            for (s, e) in lines {
                let slice = UnsafeBufferPointer(rebasing: b[s..<e])
                rawRows.append(JSONFormat.fields(of: slice))
                texts.append(String(decoding: slice.prefix(PreviewLimits.cellBytes), as: UTF8.self))
            }
        }
        // the keys, in the order first seen among the first rows
        var keys: [String] = []
        var seen = Set<String>()
        for fields in rawRows.prefix(300) {
            for f in fields ?? [] where !seen.contains(f.key) && keys.count < 24 {
                seen.insert(f.key)
                keys.append(f.key)
            }
        }
        var note: String?
        if cut {
            let count = lines.count
            note = String(localized: "Only the first \(count) lines are shown.")
        }
        if keys.isEmpty {
            return MemoryGrid(columns: [String(localized: "Line")], rows: texts.map { [$0] }, note: note)
        }
        let index = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, $0) })
        var rows: [[String]] = []
        rows.reserveCapacity(rawRows.count)
        for (i, fields) in rawRows.enumerated() {
            guard let fields else { rows.append([String](repeating: "", count: keys.count - 1) + [texts[i]]); continue }
            var row = [String](repeating: "", count: keys.count)
            for f in fields { if let c = index[f.key] { row[c] = String(f.value.prefix(PreviewLimits.cellBytes)).replacingOccurrences(of: "\n", with: " ") } }
            rows.append(row)
        }
        return MemoryGrid(columns: keys, rows: rows, note: note)
    }
}
