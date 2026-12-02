import Foundation

/// The requests Ask answers by rule, in Polish and English, with no model: names from a date (taken, created or
/// modified) or a number, a prefix or a suffix, letter case, spaces, moving the items of one kind into a folder,
/// folders by kind, type or date, tags. Several can be in one sentence ("move the pdfs to Invoices and add the
/// prefix 2026-"). A request with a delete in it gets that part refused, in the plan, and the rest is done. Nothing
/// here touches the disk; it only says what should happen to the items it is given.
struct AskRulesResult: Sendable {
    var proposals: [AskProposal]
    var summary: String
    var notes: [String]
    /// Whether any item needs its date taken (EXIF) read first.
    var needsTaken: Bool
}

enum AskText {
    /// Lowercase, without accents, one character for each one: "Zdjęć" → "zdjec", so positions in the folded text
    /// are positions in the original.
    static func fold(_ s: String) -> String {
        String(s.map { ch -> Character in
            let lower = String(ch).lowercased()
            if lower == "ł" { return "l" }
            return lower.folding(options: .diacriticInsensitive, locale: nil).first ?? ch
        })
    }

    /// The part of `original` that sits where `range` is in its folded text.
    static func original(_ range: Range<String.Index>, folded: String, in original: String) -> String {
        let start = folded.distance(from: folded.startIndex, to: range.lowerBound)
        let end = folded.distance(from: folded.startIndex, to: range.upperBound)
        let a = original.index(original.startIndex, offsetBy: start, limitedBy: original.endIndex) ?? original.endIndex
        let b = original.index(original.startIndex, offsetBy: end, limitedBy: original.endIndex) ?? original.endIndex
        return String(original[a..<b])
    }

    /// The first match of `pattern` in `s`: the whole range and the groups' ranges.
    static func match(_ pattern: String, in s: String) -> (whole: Range<String.Index>, groups: [Range<String.Index>?])? {
        guard let re = try? NSRegularExpression(pattern: pattern), let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let whole = Range(m.range, in: s) else { return nil }
        return (whole, (1..<max(m.numberOfRanges, 1)).map { Range(m.range(at: $0), in: s) })
    }

    static func has(_ pattern: String, in s: String) -> Bool { match(pattern, in: s) != nil }

    private static let openQuotes: Set<Character> = ["\"", "“", "„", "«", "”"]
    private static let conjunctions = [" i ", " oraz ", " and ", ", ", " a potem ", " potem ", " then ", " a nastepnie ", " + "]

    /// A value typed in a sentence: what is in quotes, else the words up to the next "and" or comma.
    static func value(_ raw: String, folded: String? = nil) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = s.first else { return "" }
        if openQuotes.contains(first) {
            let rest = s.dropFirst()
            if let close = rest.firstIndex(where: { openQuotes.contains($0) || $0 == "”" || $0 == "“" }) { return String(rest[..<close]) }
            return String(rest)
        }
        let f = folded ?? fold(s)
        var cut = s.endIndex
        for c in conjunctions {
            if let r = f.range(of: c) {
                let at = s.index(s.startIndex, offsetBy: f.distance(from: f.startIndex, to: r.lowerBound), limitedBy: s.endIndex) ?? s.endIndex
                if at < cut { cut = at }
            }
        }
        s = String(s[..<cut])
        while let last = s.last, ".!?,;".contains(last), s.count > 1 { s.removeLast() }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum AskRules {
    // MARK: kinds of items a request can name

    private static let kindWords: [(AskKind?, [String])] = [
        (.image, ["zdjec", "obraz", "obrazk", "grafik", "foto", "fotk", "fotograf", "image", "photo", "picture", "pic"]),
        (.video, ["film", "wideo", "video", "movie", "nagrani"]),
        (.audio, ["muzyk", "audio", "piosenk", "utwor", "music", "song"]),
        (.document, ["dokument", "docs"]),
        (.spreadsheet, ["arkusz", "excel", "spreadsheet", "tabel"]),
        (.presentation, ["prezentacj", "presentation", "slide", "slajd"]),
        (.archive, ["archiw", "archive", "spakowan"]),
        (.text, ["tekst", "notatk", "text file", "notes"]),
        (.folder, ["folder", "katalog", "directories", "directory"]),
    ]

    /// Which items a phrase like "pdfy" or "the images" means: by extension when it names one the items have, else by kind.
    static func filter(_ phrase: String, items: [AskItem]) -> (test: @Sendable (AskItem) -> Bool, label: String)? {
        let words = phrase.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        var exts = Set<String>()
        let have = Set(items.map(\.ext))
        for w in words {
            if have.contains(w) { exts.insert(w) } else if w.hasSuffix("y") || w.hasSuffix("s") || w.hasSuffix("ow"), let base = [w.dropLast(), w.dropLast(2)].map(String.init).first(where: have.contains) { exts.insert(base) }
        }
        if !exts.isEmpty {
            let chosen = exts
            return ({ chosen.contains($0.ext) }, chosen.sorted().map { $0.uppercased() }.joined(separator: ", "))
        }
        var kinds = Set<AskKind>()
        for w in words {
            for (kind, stems) in kindWords where stems.contains(where: { w.hasPrefix($0) }) { if let kind { kinds.insert(kind) } }
        }
        guard !kinds.isEmpty else { return nil }
        let chosen = kinds
        return ({ chosen.contains($0.kind) }, chosen.map(\.folderName).sorted().joined(separator: ", "))
    }

    // MARK: the plan

    static func plan(for request: String, items: [AskItem], tags: [String] = [], calendar: Calendar = .current) -> AskRulesResult? {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !items.isEmpty else { return nil }
        let t = AskText.fold(text)
        var proposals: [AskProposal] = []
        var parts: [String] = []
        var notes: [String] = []
        var needsTaken = false
        func group(_ label: String) { parts.append(label) }

        // a delete is not something Ask does: it is put in the plan to be refused there
        let deleteWord = #"\b(usun|usunac|skasuj|skasowac|kasuj|wyrzuc|delete|remove|trash|erase|overwrite|nadpisz)\b"#
        let notDelete = #"^\s+(spacj\w*|spaces?|znak\w*|polskie|diakryt\w*|prefiks\w*|prefix\w*|sufiks\w*|suffix\w*|dat\w*|date\w*|numer\w*|tekst\w*|text|dash\w*|myslnik\w*|podkreslen\w*|underscore\w*)"#
        var deleting = false
        if let m = AskText.match(deleteWord, in: t) {
            let after = String(t[m.whole.upperBound...])
            deleting = AskText.match(notDelete, in: after) == nil
        }
        if deleting { proposals.append(AskProposal(kind: "delete", item: "*", value: "")) }

        // ---- folders: by kind, extension or date
        let sortWord = #"\b(pogrupuj|pogrupowac|posortuj|rozloz|rozdziel|rozsortuj|sortuj|group|sort|organi[sz]e|split|arrange)\b"#
        var grouped = false
        if AskText.has(sortWord, in: t), let key = AskText.match(#"\b(?:wedlug|wg|po|by|according to|na podstawie)\s+(typu|rodzaju|rozszerzen\w*|formatu|kind|type|extension|format|rok\w*|year|miesiac\w*|month|dni\w*|dzien|day|dat\w*|dacie)\b"#, in: t), let kr = key.groups[0] {
            let word = String(t[kr])
            let source = dateSource(t)
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.calendar = calendar
            fmt.timeZone = calendar.timeZone
            let dateFormat: String? = word.hasPrefix("rok") || word == "year" ? "yyyy" : word.hasPrefix("miesi") || word == "month" ? "yyyy-MM" : word.hasPrefix("dni") || word == "dzien" || word == "day" ? "yyyy-MM-dd" : word.hasPrefix("dat") || word == "date" ? "yyyy-MM" : nil
            if let dateFormat {
                fmt.dateFormat = dateFormat
                var missing = 0
                for it in items {
                    guard let (d, _) = it.date(source) else { missing += 1; continue }
                    proposals.append(AskProposal(kind: "move", item: it.name, value: fmt.string(from: d)))
                }
                needsTaken = needsTaken || source == .taken || source == .best
                if missing > 0 { let n = missing; notes.append(String(localized: "\(n) items have no date and stay where they are.")) }
                group(String(localized: "Group into folders by \(dateFormat == "yyyy" ? String(localized: "year") : dateFormat == "yyyy-MM" ? String(localized: "month") : String(localized: "day"))"))
            } else if word.hasPrefix("rozszerz") || word == "extension" || word == "format" || word == "formatu" {
                for it in items { proposals.append(AskProposal(kind: "move", item: it.name, value: it.ext.isEmpty ? AskKind.other.folderName : it.ext.uppercased())) }
                group(String(localized: "Group into folders by extension"))
            } else {
                for it in items { proposals.append(AskProposal(kind: "move", item: it.name, value: it.kind.folderName)) }
                group(String(localized: "Group into folders by kind"))
            }
            grouped = true
        }

        // ---- move into a named folder
        if !grouped, let m = AskText.match(#"\b(?:przenies\w*|przesun\w*|przemiesc\w*|wrzuc\w*|umiesc\w*|move|put|send|wloz\w*)\b(.*?)\b(?:do|to|into|in)\b\s+(?:(?:the|a|an)\s+)?(?:(?:folderu|folder|katalogu|katalog|directory|dir)\s+)?(?:(?:o nazwie|named|called|nazwanego)\s+)?(\S.*)$"#, in: t),
            m.groups.count == 2, let target = m.groups[1], let between = m.groups[0]
        {
            let folder = AskText.value(AskText.original(target, folded: t, in: text), folded: String(t[target]))
            if !folder.isEmpty {
                let phrase = String(t[between])
                let chosen = phrase.trimmingCharacters(in: .whitespaces).isEmpty ? nil : filter(phrase, items: items)
                let affected = chosen.map { f in items.filter(f.test) } ?? items
                for it in affected { proposals.append(AskProposal(kind: "move", item: it.name, value: folder)) }
                let left = items.count - affected.count
                if chosen != nil, left > 0 { let n = left; notes.append(String(localized: "\(n) other items stay where they are.")) }
                if chosen != nil, affected.isEmpty { notes.append(String(localized: "None of the selected items match.")) }
                let n = affected.count
                group(String(localized: "Move \(n) items into “\(folder)”"))
            }
        }

        // ---- names: each stage changes the stem; they run in the order below
        var stages: [(inout String, AskItem, Int) -> Void] = []
        var numberByDate: AskDateSource?
        // the items in the order of their names, which numbering follows
        let order = items.indices.sorted { items[$0].name.localizedStandardCompare(items[$1].name) == .orderedAscending }
        var position = [Int](repeating: 0, count: items.count)
        for (rank, i) in order.enumerated() { position[i] = rank }

        let dateWord = #"\b(dat[aeyuo]|dacie|date|dates|timestamp|znacznik\w* czasu)\b"#
        let renameIntent = #"\b(nazw\w*|zmien\w*|rename|name|nazwij|ponazywaj|ustaw|zamien|zastap|replace|change)\b"#
        let addIntent = #"\b(dodaj|doklej|dopisz|wstaw|add|append|prepend|insert|attach)\b"#
        if !grouped, AskText.has(dateWord, in: t), AskText.has(renameIntent, in: t) || AskText.has(addIntent, in: t) {
            let source = dateSource(t)
            let withTime = AskText.has(#"\b(godzin\w*|czas\w*|time|hh|minut\w*|sekund\w*)\b"#, in: t.replacingOccurrences(of: "znacznik czasu", with: ""))
            // "add the date" keeps the name; "rename by date" replaces it
            let adding = AskText.has(addIntent, in: t) && !AskText.has(#"\b(nazw\w* wedlug|wedlug dat\w*|by date|from (the )?date|na podstawie dat\w*|z dat\w*)\b"#, in: t)
            let atEnd = AskText.has(#"\b(na koncu|at the end|po nazwie|after the name|sufiks\w*|suffix\w*|przyrostek\w*|koncu nazwy)\b"#, in: t)
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.calendar = calendar
            fmt.timeZone = calendar.timeZone
            fmt.dateFormat = withTime ? "yyyy-MM-dd HH.mm.ss" : "yyyy-MM-dd"
            stages.append { stem, item, _ in
                guard let (d, _) = item.date(source) else { return }
                let s = fmt.string(from: d)
                stem = adding ? (atEnd ? stem + "_" + s : s + "_" + stem) : s
            }
            // a name made of the date alone can come twice: the later ones are numbered
            if !adding { numberByDate = source }
            needsTaken = needsTaken || source == .taken || source == .best
            let noDate = items.filter { $0.date(source) == nil }.count
            let fellBack = source == .best ? 0 : items.filter { $0.date(source).map { $0.1 != source } ?? false }.count
            if noDate > 0 { let n = noDate; notes.append(String(localized: "\(n) items have no date and keep their names.")) }
            if fellBack > 0 { let n = fellBack; notes.append(String(localized: "\(n) items have no \(source.title): another date was used.")) }
            let what = adding ? source.addLabel : source.renameLabel
            group(withTime ? what + " " + String(localized: "and time") : what)
        }

        // numbering: "Holiday 01", or the number before the name when there is no base
        if !grouped, AskText.has(#"\b(numeruj\w*|ponumeruj\w*|numerowa\w*|number\w*|sequence\w*|kolejn\w* numer\w*|numerami)\b"#, in: t) {
            var base: String?
            if let b = AskText.match(#"\b(?:jako|as|named|pod nazwa|nazwij(?: je)?|nazwa)\s+(\S.*)$"#, in: t), let g = b.groups[0] {
                base = AskText.value(AskText.original(g, folded: t, in: text), folded: String(t[g]))
            }
            let digits = max(2, String(items.count).count)
            let baseName = base
            stages.append { stem, _, index in
                let n = String(index + 1).leftPad(digits)
                stem = baseName.map { $0 + " " + n } ?? n + " " + stem
            }
            group(base.map { String(localized: "Number the items as “\($0)”") } ?? String(localized: "Number the items"))
        }

        // spaces
        if AskText.has(#"\b(spacj\w*|spacje|spaces?)\b"#, in: t) {
            var replacement: String?
            if AskText.has(#"\b(myslnik\w*|dash\w*|hyphen\w*|minus\w*)\b"#, in: t) {
                replacement = "-"
            } else if AskText.has(#"\b(podkreslni\w*|podkreslen\w*|underscore\w*)\b"#, in: t) {
                replacement = "_"
            } else if AskText.has(#"\b(usun\w*|remove|bez|delete|skasuj\w*)\b"#, in: t) {
                replacement = ""
            }
            if let r = replacement {
                stages.append { stem, _, _ in stem = stem.split(separator: " ", omittingEmptySubsequences: true).joined(separator: r) }
                group(r == "-" ? String(localized: "Spaces → dashes") : r == "_" ? String(localized: "Spaces → underscores") : String(localized: "Remove spaces"))
            }
        }

        // letter case
        if AskText.has(#"\b(wielkimi literami|duzymi literami|wielkie litery|duze litery|uppercase|upper case|capital letters|all caps)\b"#, in: t) {
            stages.append { stem, _, _ in stem = stem.uppercased() }
            group(String(localized: "Uppercase names"))
        } else if AskText.has(#"\b(malymi literami|male litery|lowercase|lower case|small letters)\b"#, in: t) {
            stages.append { stem, _, _ in stem = stem.lowercased() }
            group(String(localized: "Lowercase names"))
        } else if AskText.has(#"\b(z wielkiej litery|title case|capitali[sz]e\w*|kazde slowo|kapitalik\w*|each word)\b"#, in: t) {
            stages.append { stem, _, _ in stem = stem.capitalized }
            group(String(localized: "Capitalize each word"))
        }

        // prefix and suffix
        if let v = textValue(after: #"\b(?:prefiks\w*|prefix\w*|przedrostek|przedrostka|przedrostkiem)\b"#, or: [#"\bna poczatku nazwy\s+(\S.*)$"#, #"\bat the (?:start|beginning) of (?:the )?names?\s+(\S.*)$"#, #"\b(?:dodaj|add)\s+(\S.*?)\s+(?:na poczatku|at the (?:start|beginning)|before the name|przed nazwa)"#], t: t, original: text), !v.isEmpty {
            stages.append { stem, _, _ in stem = v + stem }
            group(String(localized: "Add the prefix “\(v)”"))
        }
        if let v = textValue(after: #"\b(?:sufiks\w*|suffix\w*|przyrostek|przyrostka|przyrostkiem)\b"#, or: [#"\bna koncu nazwy\s+(\S.*)$"#, #"\bat the end of (?:the )?names?\s+(\S.*)$"#, #"\b(?:dodaj|add)\s+(\S.*?)\s+(?:na koncu|at the end|po nazwie|after the name)"#], t: t, original: text), !v.isEmpty {
            stages.append { stem, _, _ in stem += v }
            group(String(localized: "Add the suffix “\(v)”"))
        }

        if !stages.isEmpty {
            var names: [Int: String] = [:]
            for i in items.indices {
                let it = items[i]
                let p = RenameEngine.split(it.name, isDir: it.isDir)
                var stem = p.stem
                for stage in stages { stage(&stem, it, position[i]) }
                names[i] = p.ext.isEmpty ? stem : stem + "." + p.ext
            }
            if let source = numberByDate {
                // several items on one date: the first keeps it, the others are numbered, in the order of their dates
                let byDate = items.indices.sorted { a, b in
                    let da = items[a].date(source)?.0 ?? .distantPast, db = items[b].date(source)?.0 ?? .distantPast
                    return da != db ? da < db : position[a] < position[b]
                }
                var seen: [String: Int] = [:]
                for i in byDate {
                    guard let n = names[i], n != items[i].name else { continue }
                    let count = (seen[n.lowercased()] ?? 0) + 1
                    seen[n.lowercased()] = count
                    if count > 1 {
                        let p = RenameEngine.split(n, isDir: items[i].isDir)
                        names[i] = p.ext.isEmpty ? p.stem + " " + String(count) : p.stem + " " + String(count) + "." + p.ext
                    }
                }
                if seen.values.contains(where: { $0 > 1 }) { notes.append(String(localized: "Items with the same date are numbered.")) }
            }
            for i in items.indices {
                guard let n = names[i], n != items[i].name else { continue }
                proposals.append(AskProposal(kind: "rename", item: items[i].name, value: n))
            }
        }

        // tags
        if let m = AskText.match(#"\b(?:otaguj|oznacz|taguj|tag|tagiem|etykiet\w*|label)\b((?:\s+(?:je|te|to|ich|them|these|it|all|as|jako|with|z|tagiem|tag|a|the|plik\w*|zdjec\w*|files?|items?|elementy))*)\s+(\S.*)$"#, in: t), let g = m.groups[1] {
            let v = AskText.value(AskText.original(g, folded: t, in: text), folded: String(t[g]))
            if !v.isEmpty {
                let known = tags.first { AskText.fold($0) == AskText.fold(v) }
                let tag = known ?? v
                for it in items { proposals.append(AskProposal(kind: "tag", item: it.name, value: tag)) }
                group(String(localized: "Tag the items “\(tag)”"))
            }
        }

        guard !parts.isEmpty || deleting else { return nil }
        return AskRulesResult(proposals: proposals, summary: parts.joined(separator: "; "), notes: notes, needsTaken: needsTaken)
    }

    // MARK: pieces

    private static func dateSource(_ t: String) -> AskDateSource {
        if AskText.has(#"\b(zrobieni\w*|wykonani\w*|taken|exif|zrobion\w*|nagrani\w*|shot|captured)\b"#, in: t) { return .taken }
        if AskText.has(#"\b(utworzeni\w*|stworzeni\w*|created|creation|powstani\w*)\b"#, in: t) { return .created }
        if AskText.has(#"\b(modyfikac\w*|zmiany|zmian|modified|modification|edycj\w*|zapisu)\b"#, in: t) { return .modified }
        return .best
    }

    /// The text of a prefix or a suffix: after the keyword, or by one of the other ways to say it.
    private static func textValue(after keyword: String, or others: [String], t: String, original: String) -> String? {
        for (n, pattern) in ([keyword + #"\s+(\S.*)$"#] + others).enumerated() {
            guard let m = AskText.match(pattern, in: t), let g = m.groups.last ?? nil else { continue }
            // "add the date at the end" is not a suffix called "the date"
            if n > 0, AskText.has(#"\b(dat[aeyuo]|dacie|date|dates|numer\w*|number\w*|spacj\w*|spaces?)\b"#, in: String(t[g])) { continue }
            return AskText.value(AskText.original(g, folded: t, in: original), folded: String(t[g]))
        }
        return nil
    }

    /// Requests worth offering for these items, in the interface's language (each is understood by the rules).
    static func suggestions(for items: [AskItem], year: Int = Calendar.current.component(.year, from: Date())) -> [String] {
        var out: [String] = []
        if items.contains(where: { $0.kind == .image }) { out.append(String(localized: "Rename by date taken")) }
        out.append(String(localized: "Add the prefix \(String(year))-"))
        if items.contains(where: { $0.ext == "pdf" }) { out.append(String(localized: "Move the PDFs to a folder Invoices")) }
        if Set(items.map(\.kind)).count > 1 { out.append(String(localized: "Group into folders by kind")) }
        if items.contains(where: { $0.name.contains(" ") }) { out.append(String(localized: "Lowercase names and replace spaces with dashes")) }
        return Array(out.prefix(4))
    }
}

private extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: "0", count: n - count) + self }
}
