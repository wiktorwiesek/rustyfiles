import AppKit

/// What a stretch of source text is, for colouring.
enum SyntaxToken: UInt8 {
    case keyword, string, comment, number, type, attribute, key, tag, plain
}

/// A small tokenizer per family of languages: C-like, hash-comment, SQL, CSS, JSON, XML, YAML / TOML / INI,
/// Dockerfile, Markdown. It finds comments, strings, numbers, keywords, types, attributes and keys; it does
/// not parse, so it never fails, and it runs over a bounded amount of text on a background queue.
enum SyntaxHighlighter {
    struct Span {
        var location: Int
        var length: Int
        var token: SyntaxToken
    }

    private struct Rules {
        var lineComments: [String] = []
        var block: (String, String)?
        var quotes: [UInt16] = [0x22, 0x27]
        var triple = false
        var keywords: Set<String> = []
        var caseInsensitive = false
        /// A word that begins with a capital letter is a type.
        var capsTypes = true
        /// `@name` and `#[name]`-style markers.
        var at = true
        /// A line that begins with `#` is a directive (C preprocessor).
        var directives = false
        /// `$name` and `${name}` in shell.
        var dollar = false
        /// Words may contain `-` (CSS, shell options are left alone).
        var dashWords = false
    }

    private static func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }

    private static let rules: [CodeLanguage: Rules] = {
        var r: [CodeLanguage: Rules] = [:]
        let cLike = Rules(lineComments: ["//"], block: ("/*", "*/"))
        func c(_ kw: String, tweak: (inout Rules) -> Void = { _ in }) -> Rules {
            var x = cLike
            x.keywords = words(kw)
            tweak(&x)
            return x
        }
        r[.swift] = c("""
            associatedtype actor async await break case catch class continue default defer deinit do else enum extension fallthrough false \
            fileprivate for func guard if import in indirect init inout internal is let nil nonisolated open operator override private \
            protocol public repeat rethrows return self Self static struct subscript super switch throw throws true try typealias var \
            weak where while some any lazy mutating final convenience required unowned willSet didSet get set
            """) { $0.triple = true; $0.quotes = [0x22] }
        r[.rust] = c("""
            as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref \
            return self Self static struct super trait true type unsafe use where while macro_rules union
            """) { $0.quotes = [0x22] }
        r[.go] = c("""
            break case chan const continue default defer else fallthrough for func go goto if import interface map package range return \
            select struct switch type var true false nil iota
            """) { $0.quotes = [0x22, 0x27, 0x60] }
        r[.c] = c("""
            auto break case char const continue default do double else enum extern float for goto if inline int long register restrict \
            return short signed sizeof static struct switch typedef union unsigned void volatile while NULL true false bool nil self \
            @interface @implementation @end @property @protocol
            """) { $0.directives = true; $0.capsTypes = false; $0.at = true }
        r[.cpp] = c("""
            alignas auto bool break case catch char class const constexpr continue decltype default delete do double else enum explicit \
            extern false final float for friend goto if inline int long mutable namespace new noexcept nullptr operator override private \
            protected public register return short signed sizeof static struct switch template this throw true try typedef typename union \
            unsigned using virtual void volatile while NULL nil self @interface @implementation @end
            """) { $0.directives = true; $0.capsTypes = false }
        r[.java] = c("""
            abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally \
            float for goto if implements import instanceof int interface long native new null package private protected public return \
            short static strictfp super switch synchronized this throw throws transient true false try void volatile while var record
            """)
        r[.kotlin] = c("""
            abstract as break by catch class companion const constructor continue crossinline data do else enum false final finally for fun \
            if import in infix init inline inner interface internal is lateinit noinline null object open operator out override package \
            private protected public reified return sealed super suspend this throw true try typealias val var vararg when where while
            """) { $0.triple = true; $0.quotes = [0x22] }
        r[.csharp] = c("""
            abstract as base bool break byte case catch char checked class const continue decimal default delegate do double else enum \
            event explicit extern false finally fixed float for foreach goto if implicit in int interface internal is lock long namespace \
            new null object operator out override params private protected public readonly ref return sbyte sealed short sizeof static \
            string struct switch this throw true try typeof uint ulong unchecked unsafe ushort using var virtual void volatile while async await
            """) { $0.directives = true }
        let js = """
            async await break case catch class const continue debugger default delete do else export extends false finally for from function \
            if import in instanceof let new null of return static super switch this throw true try typeof undefined var void while with yield \
            interface type enum implements namespace declare readonly abstract private protected public as is keyof
            """
        r[.javascript] = c(js) { $0.quotes = [0x22, 0x27, 0x60]; $0.at = true }
        r[.typescript] = c(js) { $0.quotes = [0x22, 0x27, 0x60] }
        r[.php] = c("""
            abstract and array as break callable case catch class clone const continue declare default do echo else elseif empty enddeclare \
            endfor endforeach endif endswitch endwhile extends final finally fn for foreach function global if implements include \
            include_once instanceof interface isset list namespace new null or print private protected public require require_once \
            return static switch throw trait true false try unset use var while yield
            """) { $0.lineComments = ["//", "#"]; $0.dollar = true }
        let hashBase = Rules(lineComments: ["#"])
        r[.python] = { var x = hashBase
            x.triple = true
            x.keywords = words("""
                False None True and as assert async await break class continue def del elif else except finally for from global if import in \
                is lambda nonlocal not or pass raise return try while with yield self cls match case
                """)
            return x }()
        r[.shell] = { var x = hashBase
            x.dollar = true
            x.capsTypes = false
            x.at = false
            x.keywords = words("""
                if then else elif fi for while until do done case esac in function select time return exit break continue export local \
                readonly declare unset shift source alias echo cd set eval exec trap test
                """)
            return x }()
        r[.ruby] = { var x = hashBase
            x.keywords = words("""
                BEGIN END alias and begin break case class def defined? do else elsif end ensure false for if in module next nil not or \
                redo rescue retry return self super then true undef unless until when while yield require require_relative attr_accessor \
                attr_reader attr_writer puts
                """)
            return x }()
        r[.perl] = { var x = hashBase
            x.dollar = true
            x.capsTypes = false
            x.keywords = words("my our local sub if elsif else unless while until for foreach return use no package require last next redo die print")
            return x }()
        r[.lua] = { var x = Rules(lineComments: ["--"], block: ("--[[", "]]"))
            x.capsTypes = false
            x.keywords = words("and break do else elseif end false for function goto if in local nil not or repeat return then true until while")
            return x }()
        r[.sql] = { var x = Rules(lineComments: ["--"], block: ("/*", "*/"))
            x.caseInsensitive = true
            x.capsTypes = false
            x.at = false
            x.quotes = [0x27, 0x22, 0x60]
            x.keywords = words("""
                select from where and or not in is null as join inner outer left right full cross on group by order having limit offset \
                insert into values update set delete create table view index drop alter add column primary key foreign references unique \
                default check constraint distinct union all exists between like case when then else end asc desc begin commit rollback \
                transaction pragma with recursive trigger if replace
                """)
            return x }()
        r[.css] = { var x = Rules(block: ("/*", "*/"))
            x.capsTypes = false
            x.dashWords = true
            x.keywords = words("important")
            return x }()
        r[.yaml] = { var x = hashBase
            x.capsTypes = false
            x.at = false
            x.keywords = words("true false null yes no on off True False Null ~")
            return x }()
        r[.toml] = { var x = hashBase
            x.capsTypes = false
            x.at = false
            x.triple = true
            x.keywords = words("true false inf nan")
            return x }()
        r[.ini] = { var x = Rules(lineComments: ["#", ";"])
            x.capsTypes = false
            x.at = false
            x.keywords = words("true false yes no on off")
            return x }()
        r[.json] = { var x = Rules(lineComments: ["//"], block: ("/*", "*/"))
            x.capsTypes = false
            x.at = false
            x.keywords = words("true false null Infinity NaN")
            return x }()
        r[.dockerfile] = { var x = hashBase
            x.capsTypes = false
            x.at = false
            x.dollar = true
            return x }()
        r[.makefile] = { var x = hashBase
            x.capsTypes = false
            x.dollar = true
            x.at = false
            x.keywords = words("ifeq ifneq ifdef ifndef else endif include define endef export override")
            return x }()
        return r
    }()

    private static let dockerInstructions = words("""
        FROM RUN CMD LABEL MAINTAINER EXPOSE ENV ADD COPY ENTRYPOINT VOLUME USER WORKDIR ARG ONBUILD STOPSIGNAL HEALTHCHECK SHELL AS
        """)

    // MARK: entry

    /// The coloured stretches of `text`, in order. Anything not in a span is plain.
    nonisolated static func spans(_ text: String, language: CodeLanguage) -> [Span] {
        let u = Array(text.utf16)
        switch language {
        case .xml: return xml(u)
        case .markdown: return markdown(u)
        case .plain: return []
        default: break
        }
        guard let rule = rules[language] else { return [] }
        return generic(u, rule, language)
    }

    @inline(__always) private static func isIdentStart(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c > 127 }
    @inline(__always) private static func isIdent(_ c: UInt16) -> Bool { isIdentStart(c) || (c >= 48 && c <= 57) }
    @inline(__always) private static func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }

    private static func matches(_ u: [UInt16], _ at: Int, _ s: [UInt16]) -> Bool {
        guard at + s.count <= u.count else { return false }
        for k in 0..<s.count where u[at + k] != s[k] { return false }
        return true
    }

    private static func generic(_ u: [UInt16], _ r: Rules, _ language: CodeLanguage) -> [Span] {
        var out: [Span] = []
        let n = u.count
        let lineComments = r.lineComments.map { Array($0.utf16) }
        let blockOpen = r.block.map { Array($0.0.utf16) }, blockClose = r.block.map { Array($0.1.utf16) }
        var i = 0
        var lineStart = true
        let keyed = language == .yaml || language == .toml || language == .ini
        let json = language == .json
        func add(_ s: Int, _ e: Int, _ t: SyntaxToken) { if e > s { out.append(Span(location: s, length: e - s, token: t)) } }
        func lineEnd(_ from: Int) -> Int {
            var j = from
            while j < n, u[j] != 10 { j += 1 }
            return j
        }
        func nextNonSpace(_ from: Int) -> UInt16 {
            var j = from
            while j < n, u[j] == 32 || u[j] == 9 { j += 1 }
            return j < n ? u[j] : 0
        }
        outer: while i < n {
            let c = u[i]
            if c == 10 { lineStart = true; i += 1; continue }
            if c == 32 || c == 9 || c == 13 { i += 1; continue }
            let atLineStart = lineStart
            lineStart = false
            // Dockerfile: the instruction at the start of a line
            if language == .dockerfile, atLineStart, isIdentStart(c) {
                var j = i
                while j < n, isIdent(u[j]) { j += 1 }
                if dockerInstructions.contains(String(decoding: u[i..<j], as: UTF16.self).uppercased()) {
                    add(i, j, .keyword)
                    i = j
                    continue
                }
            }
            // YAML / TOML / INI: a key at the start of a line, and [section] headers
            if keyed, atLineStart {
                if c == 0x5B, language != .yaml {
                    let e = lineEnd(i)
                    var close = i + 1
                    while close < e, u[close] != 0x5D { close += 1 }
                    if close < e { add(i, close + 1, .tag); i = close + 1; continue }
                }
                var j = i
                if language == .yaml, c == 0x2D, i + 1 < n, u[i + 1] == 32 {
                    j = i + 2
                    while j < n, u[j] == 32 { j += 1 }
                }
                let e = lineEnd(j)
                var k = j
                if k < e, u[k] == 0x22 || u[k] == 0x27 {
                    let q = u[k]
                    k += 1
                    while k < e, u[k] != q { k += 1 }
                    k = min(k + 1, e)
                } else {
                    while k < e, u[k] != 0x3A, u[k] != 0x3D, u[k] != 0x23 { k += 1 }
                }
                if k < e, u[k] == (language == .yaml ? 0x3A : 0x3D) || (language != .yaml && u[k] == 0x3A), k > j,
                    language != .yaml || k + 1 >= e || u[k + 1] == 32 || u[k + 1] == 13
                {
                    var end = k
                    while end > j, u[end - 1] == 32 { end -= 1 }
                    add(j, end, .key)
                    i = k + 1
                    continue
                }
            }
            if r.directives, atLineStart, c == 0x23 {
                add(i, lineEnd(i), .keyword)
                i = lineEnd(i)
                continue
            }
            for lc in lineComments where matches(u, i, lc) {
                // a "#" right after a word in shell ($#, ${#x}) is not a comment
                if lc == [0x23], i > 0, isIdent(u[i - 1]) || u[i - 1] == 0x24 || u[i - 1] == 0x7B { continue }
                let e = lineEnd(i)
                add(i, e, .comment)
                i = e
                continue outer
            }
            if let bo = blockOpen, let bc = blockClose, matches(u, i, bo) {
                var j = i + bo.count
                while j < n, !matches(u, j, bc) { j += 1 }
                j = min(j + bc.count, n)
                add(i, j, .comment)
                i = j
                continue
            }
            if r.quotes.contains(c) {
                // a quote right after a word is an apostrophe or a prime, except in JSON / SQL
                if c == 0x27, i > 0, isIdent(u[i - 1]), !json, language != .sql, language != .python, language != .shell, language != .ruby, language != .javascript, language != .typescript { i += 1; continue }
                var j = i + 1
                var multiline = c == 0x60
                if r.triple, matches(u, i, [c, c, c]) {
                    j = i + 3
                    while j < n, !matches(u, j, [c, c, c]) { j += u[j] == 0x5C ? 2 : 1 }
                    j = min(j + 3, n)
                    add(i, j, .string)
                    i = j
                    continue
                }
                if language == .shell || language == .dockerfile || language == .makefile || language == .ruby || language == .perl { multiline = true }
                while j < n {
                    let d = u[j]
                    if d == 0x5C, c != 0x27 || (language != .shell && language != .sql) { j += 2; continue }
                    if d == c { j += 1; break }
                    if d == 10, !multiline { break }
                    j += 1
                }
                j = min(j, n)
                // JSON: a string followed by a colon is a key
                add(i, j, json && nextNonSpace(j) == 0x3A ? .key : .string)
                i = j
                continue
            }
            if isDigit(c) || (c == 0x2E && i + 1 < n && isDigit(u[i + 1])) || (c == 0x2D && json && i + 1 < n && isDigit(u[i + 1])) {
                var j = i + 1
                while j < n, isIdent(u[j]) || u[j] == 0x2E { j += 1 }
                add(i, j, .number)
                i = j
                continue
            }
            if r.dollar, c == 0x24 {
                var j = i + 1
                if j < n, u[j] == 0x7B {
                    while j < n, u[j] != 0x7D, u[j] != 10 { j += 1 }
                    j = min(j + 1, n)
                } else {
                    while j < n, isIdent(u[j]) || u[j] == 0x3F || u[j] == 0x40 || u[j] == 0x23 { j += 1 }
                }
                if j > i + 1 { add(i, j, .attribute); i = j; continue }
            }
            if r.at, c == 0x40, i + 1 < n, isIdentStart(u[i + 1]) {
                var j = i + 1
                while j < n, isIdent(u[j]) || u[j] == 0x2E { j += 1 }
                let word = String(decoding: u[i..<j], as: UTF16.self)
                add(i, j, r.keywords.contains(word) ? .keyword : .attribute)
                i = j
                continue
            }
            if isIdentStart(c) || (r.dashWords && c == 0x2D) {
                var j = i + 1
                while j < n, isIdent(u[j]) || (r.dashWords && u[j] == 0x2D) { j += 1 }
                let word = String(decoding: u[i..<j], as: UTF16.self)
                let hit = r.caseInsensitive ? r.keywords.contains(word.lowercased()) : r.keywords.contains(word)
                if hit {
                    add(i, j, .keyword)
                } else if r.capsTypes, c >= 65, c <= 90, word.utf16.count > 1, word.utf16.contains(where: { $0 >= 97 && $0 <= 122 }) {
                    add(i, j, .type)
                } else if language == .css, nextNonSpace(j) == 0x3A {
                    // a property in a block ("color: red"); a selector such as "a:hover" reads the same, and that is fine
                    add(i, j, .key)
                }
                i = j
                continue
            }
            if language == .css, c == 0x23 {
                var j = i + 1
                while j < n, isIdent(u[j]) { j += 1 }
                add(i, j, .number)
                i = j
                continue
            }
            i += 1
        }
        return out
    }

    private static func xml(_ u: [UInt16]) -> [Span] {
        var out: [Span] = []
        let n = u.count
        var i = 0
        func add(_ s: Int, _ e: Int, _ t: SyntaxToken) { if e > s { out.append(Span(location: s, length: e - s, token: t)) } }
        let commentOpen = Array("<!--".utf16), commentClose = Array("-->".utf16)
        let cdataOpen = Array("<![CDATA[".utf16), cdataClose = Array("]]>".utf16)
        while i < n {
            if u[i] != 0x3C { i += 1; continue }
            if matches(u, i, commentOpen) {
                var j = i + 4
                while j < n, !matches(u, j, commentClose) { j += 1 }
                j = min(j + 3, n)
                add(i, j, .comment)
                i = j
                continue
            }
            if matches(u, i, cdataOpen) {
                var j = i + 9
                while j < n, !matches(u, j, cdataClose) { j += 1 }
                j = min(j + 3, n)
                add(i, j, .string)
                i = j
                continue
            }
            // the tag: "<", an optional "/", "?" or "!", the name, attributes, ">"
            var j = i + 1
            if j < n, u[j] == 0x2F || u[j] == 0x3F || u[j] == 0x21 { j += 1 }
            let nameStart = j
            while j < n, isIdent(u[j]) || u[j] == 0x2D || u[j] == 0x3A || u[j] == 0x2E { j += 1 }
            add(i, j, .tag)
            _ = nameStart
            while j < n, u[j] != 0x3E {
                let c = u[j]
                if c == 0x22 || c == 0x27 {
                    var k = j + 1
                    while k < n, u[k] != c { k += 1 }
                    k = min(k + 1, n)
                    add(j, k, .string)
                    j = k
                } else if isIdentStart(c) {
                    var k = j + 1
                    while k < n, isIdent(u[k]) || u[k] == 0x2D || u[k] == 0x3A || u[k] == 0x2E { k += 1 }
                    add(j, k, .attribute)
                    j = k
                } else { j += 1 }
            }
            if j < n { add(j - (u[j - 1] == 0x2F ? 1 : 0), j + 1, .tag) }
            i = j + 1
        }
        return out
    }

    private static func markdown(_ u: [UInt16]) -> [Span] {
        var out: [Span] = []
        let n = u.count
        var i = 0
        var fenced = false
        func add(_ s: Int, _ e: Int, _ t: SyntaxToken) { if e > s { out.append(Span(location: s, length: e - s, token: t)) } }
        while i < n {
            var e = i
            while e < n, u[e] != 10 { e += 1 }
            var s = i
            while s < e, u[s] == 32 { s += 1 }
            if matches(u, s, [0x60, 0x60, 0x60]) || matches(u, s, [0x7E, 0x7E, 0x7E]) {
                add(i, e, .comment)
                fenced.toggle()
            } else if fenced {
                add(i, e, .string)
            } else if s < e, u[s] == 0x23 {
                add(i, e, .keyword)
            } else if s < e, u[s] == 0x3E {
                add(i, e, .comment)
            } else {
                var k = i
                if s < e, (u[s] == 0x2D || u[s] == 0x2A || u[s] == 0x2B) && s + 1 < e && u[s + 1] == 32 {
                    add(s, s + 1, .attribute)
                    k = s + 1
                }
                while k < e {
                    if u[k] == 0x60 {
                        var m = k + 1
                        while m < e, u[m] != 0x60 { m += 1 }
                        if m < e { add(k, m + 1, .string); k = m + 1; continue }
                    }
                    if u[k] == 0x5B {
                        var m = k + 1
                        while m < e, u[m] != 0x5D { m += 1 }
                        if m + 1 < e, u[m + 1] == 0x28 {
                            var p = m + 2
                            while p < e, u[p] != 0x29 { p += 1 }
                            if p < e { add(k, m + 1, .key); add(m + 1, p + 1, .number); k = p + 1; continue }
                        }
                    }
                    k += 1
                }
            }
            i = e + 1
        }
        return out
    }

    // MARK: colours

    static func colour(_ t: SyntaxToken) -> NSColor? {
        switch t {
        case .keyword: .systemPink
        case .string: .systemRed
        case .comment: .secondaryLabelColor
        case .number: .systemBlue
        case .type: .systemTeal
        case .attribute: .systemOrange
        case .key: .systemIndigo
        case .tag: .systemPurple
        case .plain: nil
        }
    }
}
