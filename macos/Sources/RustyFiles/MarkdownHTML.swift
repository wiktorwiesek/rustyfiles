import Foundation

/// Markdown to HTML for the offline preview: headings, paragraphs, emphasis, lists (nested, task lists), block
/// quotes, tables, fenced code, rules, links and images. Raw HTML in the text is shown as text, never passed on,
/// links are shown but do nothing, and images are named, not loaded. Mermaid diagrams and LaTeX stay as the
/// code and text they are written in.
enum MarkdownHTML {
    nonisolated static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 16)
        for c in s {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(c)
            }
        }
        return out
    }

    /// The whole page: styles that follow the system's light and dark, and a policy that allows nothing to load.
    nonisolated static func page(body: String, extraStyle: String = "") -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:;">
        <style>
        :root { color-scheme: light dark; }
        body { font: 13px/1.55 -apple-system, "SF Pro Text", sans-serif; margin: 14px 16px 24px; color: CanvasText; background: Canvas; word-wrap: break-word; overflow-wrap: anywhere; }
        h1, h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.2em 0 .5em; }
        h1 { font-size: 1.7em; border-bottom: 1px solid rgba(128,128,128,.35); padding-bottom: .25em; }
        h2 { font-size: 1.4em; border-bottom: 1px solid rgba(128,128,128,.25); padding-bottom: .2em; }
        h3 { font-size: 1.15em; } h4, h5, h6 { font-size: 1em; }
        p, ul, ol, blockquote, pre, table { margin: 0 0 .9em; }
        ul, ol { padding-left: 1.6em; } li { margin: .15em 0; } li > ul, li > ol { margin: .15em 0 .15em; }
        code, pre { font: 12px/1.45 ui-monospace, "SF Mono", Menlo, monospace; }
        code { background: rgba(128,128,128,.18); padding: .1em .35em; border-radius: 4px; }
        pre { background: rgba(128,128,128,.14); padding: .7em .9em; border-radius: 6px; overflow-x: auto; white-space: pre; }
        pre code { background: none; padding: 0; }
        .lang { float: right; font: 10px -apple-system, sans-serif; opacity: .55; text-transform: uppercase; }
        blockquote { border-left: 3px solid rgba(128,128,128,.5); padding: 0 1em; opacity: .8; margin-left: 0; }
        table { border-collapse: collapse; display: block; overflow-x: auto; max-width: 100%; }
        th, td { border: 1px solid rgba(128,128,128,.4); padding: .3em .7em; vertical-align: top; }
        th { background: rgba(128,128,128,.15); }
        hr { border: 0; border-top: 1px solid rgba(128,128,128,.4); margin: 1.2em 0; }
        .link { color: LinkText; text-decoration: underline; text-decoration-color: rgba(128,128,128,.5); }
        .img { opacity: .7; font-style: italic; }
        .task { list-style: none; margin-left: -1.3em; }
        .note { opacity: .6; font-size: 11px; }
        \(extraStyle)
        </style></head><body>\(body)</body></html>
        """
    }

    // MARK: blocks

    /// How much text may go through the emphasis patterns in one render, and the longest piece that may: the patterns
    /// are quadratic on hostile lines, so past these limits text is only escaped.
    private final class Budget { var left = 100_000 }
    private nonisolated static let maxFormatted = 1_000
    private nonisolated static let maxQuoteDepth = 12
    private nonisolated static let budgetKey = "rf.markdown.budget"

    nonisolated static func render(_ markdown: String) -> String {
        Thread.current.threadDictionary[budgetKey] = Budget()
        defer { Thread.current.threadDictionary.removeObject(forKey: budgetKey) }
        var text = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var out = ""
        // front matter: shown as code
        if text.hasPrefix("---\n"), let end = text.range(of: "\n---\n", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
            out += "<pre><code>" + escape(String(text[text.index(text.startIndex, offsetBy: 4)..<end.lowerBound])) + "</code></pre>"
            text = String(text[end.upperBound...])
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return out + blocks(lines, depth: 0)
    }

    private nonisolated static func blocks(_ lines: [String], depth: Int) -> String {
        var out = ""
        var i = 0
        func indentOf(_ s: String) -> Int {
            var n = 0
            for c in s { if c == " " { n += 1 } else if c == "\t" { n += 4 } else { break } }
            return n
        }
        func isBlank(_ s: String) -> Bool { s.allSatisfy { $0 == " " || $0 == "\t" } }
        func fence(_ s: String) -> (String, Int, String)? {
            let t = s.drop { $0 == " " }
            guard indentOf(s) < 4 else { return nil }
            for mark in ["```", "~~~"] where t.hasPrefix(mark) {
                let ch = mark.first!
                let run = t.prefix { $0 == ch }.count
                return (String(ch), run, String(t.dropFirst(run)).trimmingCharacters(in: .whitespaces))
            }
            return nil
        }
        func listMarker(_ s: String) -> (indent: Int, ordered: Bool, start: Int, text: String)? {
            let ind = indentOf(s)
            let t = s.drop { $0 == " " || $0 == "\t" }
            if let f = t.first, "-*+".contains(f), t.dropFirst().first == " " {
                // "---" and "***" rules are not items
                return (ind, false, 1, String(t.dropFirst(2)))
            }
            let digits = t.prefix { $0.isNumber }
            if !digits.isEmpty, digits.count < 10, t.dropFirst(digits.count).first == "." || t.dropFirst(digits.count).first == ")", t.dropFirst(digits.count + 1).first == " " {
                return (ind, true, Int(digits) ?? 1, String(t.dropFirst(digits.count + 2)))
            }
            return nil
        }
        func isRule(_ s: String) -> Bool {
            let t = s.filter { $0 != " " }
            guard t.count >= 3, let f = t.first, "-*_".contains(f) else { return false }
            return t.allSatisfy { $0 == f }
        }
        func tableCells(_ s: String) -> [String] {
            var t = s.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|") { t.removeFirst() }
            if t.hasSuffix("|") { t.removeLast() }
            var cells: [String] = []
            var cur = ""
            var escaped = false
            for c in t {
                if escaped { cur.append(c); escaped = false; continue }
                if c == "\\" { escaped = true; continue }
                if c == "|" { cells.append(cur); cur = ""; continue }
                cur.append(c)
            }
            cells.append(cur)
            return cells.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        func isTableRule(_ s: String) -> Bool {
            let c = tableCells(s)
            return !c.isEmpty && c.allSatisfy { x in !x.isEmpty && x.allSatisfy { $0 == "-" || $0 == ":" } && x.contains("-") }
        }
        while i < lines.count {
            let line = lines[i]
            if isBlank(line) { i += 1; continue }
            if let (ch, run, info) = fence(line) {
                var code: [String] = []
                i += 1
                while i < lines.count {
                    if let (c2, r2, rest) = fence(lines[i]), c2 == ch, r2 >= run, rest.isEmpty { break }
                    code.append(lines[i])
                    i += 1
                }
                i += 1
                let lang = info.split(separator: " ").first.map(String.init) ?? ""
                out += "<pre>" + (lang.isEmpty ? "" : "<span class=\"lang\">\(escape(lang))</span>") + "<code>" + escape(code.joined(separator: "\n")) + "</code></pre>"
                continue
            }
            let t = line.drop { $0 == " " }
            if indentOf(line) < 4, t.first == "#" {
                let level = t.prefix { $0 == "#" }.count
                if level <= 6, t.dropFirst(level).first == " " || t.count == level {
                    var body = String(t.dropFirst(level)).trimmingCharacters(in: .whitespaces)
                    while body.hasSuffix("#") { body.removeLast() }
                    out += "<h\(level)>" + inline(body.trimmingCharacters(in: .whitespaces)) + "</h\(level)>"
                    i += 1
                    continue
                }
            }
            if isRule(line), indentOf(line) < 4 { out += "<hr>"; i += 1; continue }
            if t.first == ">", depth < maxQuoteDepth {
                var quote: [String] = []
                while i < lines.count, !isBlank(lines[i]) {
                    var s = lines[i].drop { $0 == " " }
                    if s.first == ">" { s = s.dropFirst(); if s.first == " " { s = s.dropFirst() } }
                    quote.append(String(s))
                    i += 1
                }
                out += "<blockquote>" + blocks(quote, depth: depth + 1) + "</blockquote>"
                continue
            }
            if i + 1 < lines.count, line.contains("|"), isTableRule(lines[i + 1]) {
                let header = tableCells(line)
                let aligns = tableCells(lines[i + 1]).map { c -> String in
                    if c.hasPrefix(":"), c.hasSuffix(":") { return "center" }
                    return c.hasSuffix(":") ? "right" : (c.hasPrefix(":") ? "left" : "")
                }
                func cell(_ tag: String, _ text: String, _ col: Int) -> String {
                    let a = col < aligns.count && !aligns[col].isEmpty ? " style=\"text-align:\(aligns[col])\"" : ""
                    return "<\(tag)\(a)>" + inline(text) + "</\(tag)>"
                }
                out += "<table><thead><tr>" + header.enumerated().map { cell("th", $1, $0) }.joined() + "</tr></thead><tbody>"
                i += 2
                while i < lines.count, !isBlank(lines[i]), lines[i].contains("|") {
                    out += "<tr>" + tableCells(lines[i]).enumerated().map { cell("td", $1, $0) }.joined() + "</tr>"
                    i += 1
                }
                out += "</tbody></table>"
                continue
            }
            if listMarker(line) != nil, !isRule(line) {
                var items: [(indent: Int, ordered: Bool, start: Int, text: String)] = []
                while i < lines.count {
                    let l = lines[i]
                    if isBlank(l) {
                        // a blank line continues the list only when the next line is an item or indented under it
                        if i + 1 < lines.count, listMarker(lines[i + 1]) != nil || (indentOf(lines[i + 1]) >= 2 && !items.isEmpty) { i += 1; continue }
                        break
                    }
                    if let m = listMarker(l), !isRule(l) { items.append(m); i += 1; continue }
                    if indentOf(l) >= 2, !items.isEmpty {
                        items[items.count - 1].text += "\n" + l.trimmingCharacters(in: .whitespaces)
                        i += 1
                        continue
                    }
                    break
                }
                out += list(items)
                continue
            }
            // setext headings and plain paragraphs
            var para: [String] = [line]
            i += 1
            while i < lines.count, !isBlank(lines[i]) {
                let l = lines[i]
                if fence(l) != nil || l.drop(while: { $0 == " " }).first == "#" || l.drop(while: { $0 == " " }).first == ">" || (listMarker(l) != nil && !isRule(l)) || isRule(l) && !l.allSatisfy({ $0 == "-" || $0 == "=" || $0 == " " }) { break }
                if l.allSatisfy({ $0 == "=" }) || (l.allSatisfy { $0 == "-" } && !l.isEmpty) {
                    let level = l.first == "=" ? 1 : 2
                    out += "<h\(level)>" + inline(para.joined(separator: " ")) + "</h\(level)>"
                    para = []
                    i += 1
                    break
                }
                if i + 1 < lines.count, l.contains("|"), isTableRule(lines[i + 1]) { break }
                para.append(l)
                i += 1
            }
            if !para.isEmpty {
                out += "<p>" + para.map { inline($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: "<br>") + "</p>"
            }
        }
        return out
    }

    private nonisolated static func list(_ items: [(indent: Int, ordered: Bool, start: Int, text: String)]) -> String {
        var out = ""
        var stack: [(indent: Int, ordered: Bool)] = []
        for item in items {
            while let top = stack.last, item.indent < top.indent {
                out += top.ordered ? "</li></ol>" : "</li></ul>"
                stack.removeLast()
            }
            if let top = stack.last, item.indent == top.indent, top.ordered != item.ordered {
                // a different kind of list at the same level starts a new one
                out += top.ordered ? "</li></ol>" : "</li></ul>"
                stack.removeLast()
            }
            if let top = stack.last, item.indent == top.indent {
                out += "</li>"
            } else if stack.isEmpty || item.indent > stack.last!.indent {
                out += item.ordered ? "<ol\(item.start != 1 ? " start=\"\(item.start)\"" : "")>" : "<ul>"
                stack.append((item.indent, item.ordered))
            }
            var text = item.text
            var klass = ""
            if text.hasPrefix("[ ] ") || text.hasPrefix("[x] ") || text.hasPrefix("[X] ") {
                klass = " class=\"task\""
                text = (text.hasPrefix("[ ]") ? "☐ " : "☑ ") + text.dropFirst(4)
            }
            out += "<li\(klass)>" + text.split(separator: "\n", omittingEmptySubsequences: false).map { inline(String($0)) }.joined(separator: "<br>")
        }
        for top in stack.reversed() { out += top.ordered ? "</li></ol>" : "</li></ul>" }
        return out
    }

    // MARK: inline

    private nonisolated static let patterns: [(NSRegularExpression, String)] = {
        func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
        return [
            (re("!\\[([^\\]]*)\\]\\(([^)\\s]*)[^)]*\\)"), "<span class=\"img\">🖼 $1</span>"),
            (re("\\[([^\\]]+)\\]\\(([^)\\s]*)[^)]*\\)"), "<span class=\"link\" title=\"$2\">$1</span>"),
            (re("\\*\\*(.+?)\\*\\*"), "<strong>$1</strong>"),
            (re("(?<![\\w])__(.+?)__(?![\\w])"), "<strong>$1</strong>"),
            (re("(?<![\\w*])\\*(?!\\s)(.+?)(?<!\\s)\\*(?![\\w*])"), "<em>$1</em>"),
            (re("(?<![\\w])_(?!\\s)(.+?)(?<!\\s)_(?![\\w])"), "<em>$1</em>"),
            (re("~~(.+?)~~"), "<del>$1</del>"),
        ]
    }()

    nonisolated static func inline(_ s: String) -> String {
        // code spans first: what is in them is not formatted
        var out = ""
        var rest = Substring(s)
        while let open = rest.firstIndex(of: "`") {
            let run = rest[open...].prefix { $0 == "`" }
            let after = rest[open...].dropFirst(run.count)
            if let close = after.range(of: String(run)) {
                out += format(String(rest[..<open]))
                out += "<code>" + escape(String(after[..<close.lowerBound])) + "</code>"
                rest = after[close.upperBound...]
                continue
            }
            break
        }
        return out + format(String(rest))
    }

    private nonisolated static func format(_ s: String) -> String {
        guard !s.isEmpty else { return "" }
        var t = escape(s)
        let budget = Thread.current.threadDictionary[budgetKey] as? Budget
        guard s.utf16.count <= maxFormatted, (budget?.left ?? Int.max) >= s.utf16.count else { return t }
        budget?.left -= s.utf16.count
        for (re, template) in patterns {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: template)
        }
        return t
    }
}
