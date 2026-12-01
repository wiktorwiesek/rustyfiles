import AVFoundation
import AppKit
import CoreServices
import ImageIO
import UniformTypeIdentifiers

// The rule engine of the bulk rename (Multi-Rename): a list of rules, applied one after the
// other to every name. Pure and fast (it runs on every keystroke); what is wrong with the
// result (invalid characters, two items with one name, a name already taken) is rf-core's
// `renameCheck`. The window is BulkRename.swift.

enum RenameRuleKind: String, Codable, CaseIterable, Sendable {
    case changeCase, replace, addText, addDate, addSequence, metadata, pattern

    var title: String {
        switch self {
        case .changeCase: String(localized: "Change case")
        case .replace: String(localized: "Replace text")
        case .addText: String(localized: "Add text")
        case .addDate: String(localized: "Add date")
        case .addSequence: String(localized: "Add sequence number")
        case .metadata: String(localized: "Add metadata")
        case .pattern: String(localized: "Name from a pattern")
        }
    }
}

/// What a rule works on: the name without its extension, the extension, or the whole name.
enum RenameTarget: String, Codable, Sendable { case name, ext, both }

enum RenameCase: String, Codable, Sendable { case lower, upper, title, sentence }

/// Where an added value goes: at either end, or after `offset` characters counted from the
/// start or back from the end (beyond the length it lands at that end).
enum RenamePosition: String, Codable, Sendable { case start, end, fromStart, fromEnd }

enum RenameDateSource: String, Codable, Sendable { case modified, created, current, taken }

/// The metadata fields of a file a rule can take (the ones ForkLift 4.7.1 offers).
enum RenameMeta: String, Codable, CaseIterable, Sendable {
    case title, contentCreated, dimensions, deviceModel, dateTaken, fNumber, exposureTime, focalLength, iso, authors, album, trackNumber, year

    var title: String {
        switch self {
        case .title: String(localized: "Title")
        case .contentCreated: String(localized: "Content creation date")
        case .dimensions: String(localized: "Dimensions")
        case .deviceModel: String(localized: "Device model")
        case .dateTaken: String(localized: "Date taken")
        case .fNumber: String(localized: "F number")
        case .exposureTime: String(localized: "Exposure time")
        case .focalLength: String(localized: "Focal length")
        case .iso: String(localized: "ISO speed")
        case .authors: String(localized: "Authors")
        case .album: String(localized: "Album")
        case .trackNumber: String(localized: "Track number")
        case .year: String(localized: "Year recorded")
        }
    }

    var isDate: Bool { self == .contentCreated || self == .dateTaken }
}

enum RenameMetaValue: Equatable, Sendable {
    case text(String)
    case date(Date)
}

/// One rule. All the settings of every kind live here (a kind reads only its own), and a
/// setting missing from a saved preset takes its default, so presets stay readable when a
/// setting is added later.
struct RenameRule: Codable, Equatable, Sendable {
    var kind: RenameRuleKind = .replace
    var target: RenameTarget = .name
    // Change case
    var caseStyle: RenameCase = .title
    // Replace text
    var find = ""
    var replacement = ""
    var matchCase = false
    var regex = false
    // Add text
    var text = ""
    // Where text, a date, a number or metadata goes
    var position: RenamePosition = .end
    var offset = 0
    /// Put between an added date / number / metadata value and the name it joins.
    var separator = "_"
    // Add date (and metadata dates)
    var dateSource: RenameDateSource = .modified
    var dateFormat = "yyyy-MM-dd"
    // Add sequence number, and the pattern's counter
    var start = 1
    var step = 1
    var digits = 0
    // Add metadata
    var meta: RenameMeta = .dateTaken
    // Name from a pattern
    var pattern = "{name}_{n:02}"

    init() {}

    /// A fresh rule of `kind` with the settings that suit it.
    init(_ kind: RenameRuleKind) {
        self.kind = kind
        switch kind {
        case .addText: position = .start
        case .addDate, .metadata: position = .start
        case .addSequence:
            position = .end
            digits = 2
        default: break
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, target, caseStyle, find, replacement, matchCase, regex, text, position, offset, separator
        case dateSource, dateFormat, start, step, digits, meta, pattern
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        kind = (try? c.decodeIfPresent(RenameRuleKind.self, forKey: .kind)) ?? kind
        target = (try? c.decodeIfPresent(RenameTarget.self, forKey: .target)) ?? target
        caseStyle = (try? c.decodeIfPresent(RenameCase.self, forKey: .caseStyle)) ?? caseStyle
        find = (try? c.decodeIfPresent(String.self, forKey: .find)) ?? find
        replacement = (try? c.decodeIfPresent(String.self, forKey: .replacement)) ?? replacement
        matchCase = (try? c.decodeIfPresent(Bool.self, forKey: .matchCase)) ?? matchCase
        regex = (try? c.decodeIfPresent(Bool.self, forKey: .regex)) ?? regex
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? text
        position = (try? c.decodeIfPresent(RenamePosition.self, forKey: .position)) ?? position
        offset = (try? c.decodeIfPresent(Int.self, forKey: .offset)) ?? offset
        separator = (try? c.decodeIfPresent(String.self, forKey: .separator)) ?? separator
        dateSource = (try? c.decodeIfPresent(RenameDateSource.self, forKey: .dateSource)) ?? dateSource
        dateFormat = (try? c.decodeIfPresent(String.self, forKey: .dateFormat)) ?? dateFormat
        start = (try? c.decodeIfPresent(Int.self, forKey: .start)) ?? start
        step = (try? c.decodeIfPresent(Int.self, forKey: .step)) ?? step
        digits = (try? c.decodeIfPresent(Int.self, forKey: .digits)) ?? digits
        meta = (try? c.decodeIfPresent(RenameMeta.self, forKey: .meta)) ?? meta
        pattern = (try? c.decodeIfPresent(String.self, forKey: .pattern)) ?? pattern
    }

    /// Needs the files' metadata read (Spotlight, ImageIO, AVFoundation) before it can work.
    var needsMetadata: Bool { kind == .metadata || (kind == .addDate && dateSource == .taken) }
}

/// What the engine knows of one file.
struct RenameFile: Sendable {
    var name: String
    var isDir: Bool
    var modified: Date?
    var created: Date?
    var meta: [RenameMeta: RenameMetaValue] = [:]
}

/// What "now", the time zone and the language are, so a test can fix them.
struct RenameContext: Sendable {
    var now = Date()
    var timeZone = TimeZone.current
    var locale = Locale.current
    /// Turkish letter rules (İ / ı) for the case rules.
    var turkish = false
}

struct RenameComputation: Sendable {
    /// The new names, in the files' order.
    var names: [String]
    /// Rule index → what is wrong with the rule itself (a regular expression that does not compile).
    var errors: [Int: String]
    /// Rule index → how many files had no value for it (no date taken, no title…); those files are left alone by that rule.
    var missing: [Int: Int]
}

enum RenameEngine {
    /// "photo.tar.gz" → ("photo.tar", "gz"). A leading dot (".gitignore"), a trailing one and
    /// a folder have no extension.
    static func split(_ name: String, isDir: Bool) -> (stem: String, ext: String) {
        if isDir { return (name, "") }
        guard let i = name.lastIndex(of: "."), i != name.startIndex else { return (name, "") }
        let ext = name[name.index(after: i)...]
        if ext.isEmpty { return (name, "") }
        return (String(name[..<i]), String(ext))
    }

    private struct Parts {
        var stem: String
        var ext: String
        var joined: String { ext.isEmpty ? stem : stem + "." + ext }
    }

    /// A rule with what is built once for all the files (the regular expression, the date format).
    private struct Prepared {
        let rule: RenameRule
        var regex: NSRegularExpression?
        var formatter: DateFormatter?
        var error: String?
    }

    static func compute(files: [RenameFile], rules: [RenameRule], context: RenameContext = RenameContext()) -> RenameComputation {
        var errors: [Int: String] = [:]
        let prepared: [Prepared] = rules.enumerated().map { i, rule in
            var p = Prepared(rule: rule)
            if rule.kind == .replace, !rule.find.isEmpty {
                let pattern = rule.regex ? rule.find : NSRegularExpression.escapedPattern(for: rule.find)
                do {
                    p.regex = try NSRegularExpression(pattern: pattern, options: rule.matchCase ? [] : [.caseInsensitive])
                } catch {
                    p.error = String(localized: "Not a valid regular expression")
                    errors[i] = p.error
                }
            }
            if rule.kind == .addDate || (rule.kind == .metadata && rule.meta.isDate) {
                p.formatter = formatter(rule.dateFormat, context)
            }
            return p
        }
        // one formatter for every {date} of the pattern rules, not one per file
        let dayFormatter = rules.contains { $0.kind == .pattern } ? formatter("yyyy-MM-dd", context) : nil
        var missing: [Int: Int] = [:]
        var names: [String] = []
        names.reserveCapacity(files.count)
        for (index, file) in files.enumerated() {
            let s = split(file.name, isDir: file.isDir)
            var parts = Parts(stem: s.stem, ext: s.ext)
            for (r, p) in prepared.enumerated() where p.error == nil {
                apply(p, to: &parts, file: file, index: index, context: context, day: dayFormatter, missing: &missing[r, default: 0])
            }
            names.append(parts.joined)
        }
        missing = missing.filter { $0.value > 0 }
        return RenameComputation(names: names, errors: errors, missing: missing)
    }

    // MARK: rules

    /// Applies one rule; false when the file had no value for it (counted in `missing`).
    @discardableResult
    private static func apply(_ p: Prepared, to parts: inout Parts, file: RenameFile, index: Int, context: RenameContext, day: DateFormatter?, missing: inout Int) -> Bool {
        let rule = p.rule
        switch rule.kind {
        case .changeCase:
            changeCase(rule, &parts, context)
        case .replace:
            guard let re = p.regex else { return true }
            let template = rule.regex ? rule.replacement : NSRegularExpression.escapedTemplate(for: rule.replacement)
            func sub(_ s: String) -> String {
                re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
            }
            switch rule.target {
            case .name: parts.stem = sub(parts.stem)
            case .ext: parts.ext = sub(parts.ext)
            case .both:
                let s = split(sub(parts.joined), isDir: file.isDir)
                parts = Parts(stem: s.stem, ext: s.ext)
            }
        case .addText:
            switch rule.target {
            case .ext:
                // a folder has no extension to add to
                if !file.isDir { parts.ext = insert(rule.text, into: parts.ext, rule, separator: "") }
            default: parts.stem = insert(rule.text, into: parts.stem, rule, separator: "")
            }
        case .addDate:
            let date: Date?
            switch rule.dateSource {
            case .modified: date = file.modified
            case .created: date = file.created
            case .current: date = context.now
            case .taken: if case .date(let d)? = file.meta[.dateTaken] { date = d } else { date = nil }
            }
            guard let date, let f = p.formatter, !rule.dateFormat.isEmpty else {
                missing += 1
                return false
            }
            parts.stem = insert(f.string(from: date), into: parts.stem, rule, separator: rule.separator)
        case .addSequence:
            let n = rule.start &+ rule.step &* index
            parts.stem = insert(padded(n, rule.digits), into: parts.stem, rule, separator: rule.separator)
        case .metadata:
            guard let value = metaText(file.meta[rule.meta], rule, p.formatter) else {
                missing += 1
                return false
            }
            parts.stem = insert(value, into: parts.stem, rule, separator: rule.separator)
        case .pattern:
            let n = rule.start &+ rule.step &* index
            let whole = rule.target == .both
            let body = expand(rule.pattern, n: n, name: whole ? parts.joined : parts.stem, ext: parts.ext, file: file, context: context, day: day)
            if whole {
                let s = split(body, isDir: file.isDir)
                parts = Parts(stem: s.stem, ext: s.ext)
            } else {
                parts.stem = body
            }
        }
        return true
    }

    private static func changeCase(_ rule: RenameRule, _ parts: inout Parts, _ context: RenameContext) {
        let tr: Locale? = context.turkish ? Locale(identifier: "tr") : nil
        func lower(_ s: String) -> String { tr.map { s.lowercased(with: $0) } ?? s.lowercased() }
        func upper(_ s: String) -> String { tr.map { s.uppercased(with: $0) } ?? s.uppercased() }
        func transform(_ s: String) -> String {
            switch rule.caseStyle {
            case .lower: return lower(s)
            case .upper: return upper(s)
            case .title:
                // a word is a run of letters, digits and apostrophes: "don't" stays one word
                var out = ""
                var inWord = false
                for c in s {
                    let isWord = c.isLetter || c.isNumber || c == "'" || c == "’"
                    let t = String(c)
                    out += isWord ? (inWord ? lower(t) : upper(t)) : t
                    inWord = isWord
                }
                return out
            case .sentence:
                guard let first = s.first else { return s }
                return upper(String(first)) + lower(String(s.dropFirst()))
            }
        }
        // the extension is never cased with the language's rules: ".AVI" becomes ".avi", not ".avı"
        func ext(_ s: String) -> String { rule.caseStyle == .upper ? s.uppercased() : s.lowercased() }
        switch rule.target {
        case .name: parts.stem = transform(parts.stem)
        case .ext: parts.ext = transform(parts.ext)
        case .both:
            parts.stem = transform(parts.stem)
            parts.ext = ext(parts.ext)
        }
    }

    /// `value` put into `s` where the rule says. The separator goes only between the value and
    /// text that is really beside it, so nothing dangles when the name is empty or the value
    /// lands at an edge.
    static func insert(_ value: String, into s: String, _ rule: RenameRule, separator: String) -> String {
        if value.isEmpty { return s }
        let chars = Array(s)
        let n = chars.count
        let at: Int
        switch rule.position {
        case .start: at = 0
        case .end: at = n
        case .fromStart: at = min(max(rule.offset, 0), n)
        case .fromEnd: at = n - min(max(rule.offset, 0), n)
        }
        let left = String(chars[..<at]), right = String(chars[at...])
        return left + (left.isEmpty ? "" : separator) + value + (right.isEmpty ? "" : separator) + right
    }

    private static func padded(_ n: Int, _ digits: Int) -> String {
        let w = min(max(digits, 0), 18)
        // magnitude: abs(Int.min) would trap
        let body = String(n.magnitude)
        let zeros = String(repeating: "0", count: max(0, w - body.count))
        return (n < 0 ? "-" : "") + zeros + body
    }

    // MARK: dates and metadata values

    static func formatter(_ format: String, _ context: RenameContext) -> DateFormatter {
        let f = DateFormatter()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = context.timeZone
        f.calendar = cal
        f.locale = context.locale
        f.timeZone = context.timeZone
        f.dateFormat = format
        return f
    }

    /// Characters a name cannot have, in text that comes from inside a file (a title, an album).
    private static let unsafeInName = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)

    private static func metaText(_ value: RenameMetaValue?, _ rule: RenameRule, _ f: DateFormatter?) -> String? {
        switch value {
        case .date(let d)?:
            guard let f, !rule.dateFormat.isEmpty else { return nil }
            return f.string(from: d)
        case .text(let t)?:
            let clean = t.components(separatedBy: unsafeInName).joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : clean
        case nil: return nil
        }
    }

    // MARK: pattern

    /// `{name}` `{ext}` `{n}` `{n:03}` `{date}` (modified) `{created}` `{today}`; an unknown
    /// word in braces is kept as typed, so a typo shows in the result instead of vanishing.
    private static func expand(_ pattern: String, n: Int, name: String, ext: String, file: RenameFile, context: RenameContext, day formatter: DateFormatter?) -> String {
        var out = ""
        var rest = pattern[...]
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            let after = rest[rest.index(after: open)...]
            guard let close = after.firstIndex(of: "}") else {
                out += rest[open...]
                return out
            }
            let tok = String(after[..<close])
            func day(_ d: Date?) -> String? { d.flatMap { d in formatter?.string(from: d) } }
            var text: String?
            switch tok {
            case "name": text = name
            case "ext": text = ext
            case "date": text = day(file.modified)
            case "created": text = day(file.created)
            case "today": text = day(context.now)
            case "n": text = String(n)
            default:
                if tok.hasPrefix("n:"), let w = Int(tok.dropFirst(2)) { text = padded(n, w) }
            }
            out += text ?? "{\(tok)}"
            rest = after[after.index(after: close)...]
        }
        return out + rest
    }
}

// MARK: - reading the metadata

/// The metadata of a file: ImageIO for pictures, AVFoundation for audio and video, Spotlight
/// for what those do not give (and for documents). Reads the file itself first, so a file the
/// index has not seen yet still has its values.
enum RenameMetadata {
    static func load(_ url: URL) async -> [RenameMeta: RenameMetaValue] {
        var out: [RenameMeta: RenameMetaValue] = [:]
        func put(_ k: RenameMeta, _ v: RenameMetaValue?) { if out[k] == nil, let v { out[k] = v } }
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType

        if type?.conforms(to: .image) ?? true { image(url, put) }
        if let type, type.conforms(to: .audiovisualContent) { await media(url, put) }
        spotlight(url, put)
        return out
    }

    private static func number(_ x: Any?) -> Double? { (x as? NSNumber)?.doubleValue }

    private static func text(_ x: Any?) -> RenameMetaValue? {
        guard let s = (x as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return .text(s)
    }

    private static func dimensions(_ w: Double?, _ h: Double?) -> RenameMetaValue? {
        guard let w, let h, w > 0, h > 0 else { return nil }
        return .text("\(Int(w))x\(Int(h))")
    }

    private static func exposure(_ t: Double?) -> RenameMetaValue? {
        guard let t, t > 0 else { return nil }
        // 1/250 s has a slash, which a name cannot have
        return .text(t < 1 ? "1-\(Int((1 / t).rounded()))s" : "\(trim(t))s")
    }

    private static func trim(_ d: Double) -> String { d == d.rounded() ? String(Int(d)) : String(format: "%.1f", d) }

    // EXIF writes "2025:06:28 14:03:09" with no zone: it is the local time of the camera's clock
    private static let exifDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    private static func image(_ url: URL, _ put: (RenameMeta, RenameMetaValue?) -> Void) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        put(.dimensions, dimensions(number(props[kCGImagePropertyPixelWidth]), number(props[kCGImagePropertyPixelHeight])))
        put(.deviceModel, text(tiff[kCGImagePropertyTIFFModel]))
        put(.authors, text(tiff[kCGImagePropertyTIFFArtist]))
        if let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String, let d = exifDate.date(from: s) {
            put(.dateTaken, .date(d))
            put(.contentCreated, .date(d))
        }
        if let n = number(exif[kCGImagePropertyExifFNumber]) { put(.fNumber, .text("f" + trim(n))) }
        put(.exposureTime, exposure(number(exif[kCGImagePropertyExifExposureTime])))
        if let n = number(exif[kCGImagePropertyExifFocalLength]) { put(.focalLength, .text(trim(n) + "mm")) }
        if let n = number(((exif[kCGImagePropertyExifISOSpeedRatings] as? [Any]) ?? []).first) { put(.iso, .text("ISO" + String(Int(n)))) }
    }

    private static func media(_ url: URL, _ put: (RenameMeta, RenameMetaValue?) -> Void) async {
        let asset = AVURLAsset(url: url)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
            let (size, tf) = try? await track.load(.naturalSize, .preferredTransform)
        {
            // a clip shot upright is stored sideways: the transform tells
            let r = CGRect(origin: .zero, size: size).applying(tf)
            put(.dimensions, dimensions(abs(r.width), abs(r.height)))
        }
        guard let items = try? await asset.load(.metadata) else { return }
        for item in items {
            guard let id = item.identifier else { continue }
            let s = try? await item.load(.stringValue)
            switch id {
            case .commonIdentifierTitle, .id3MetadataTitleDescription, .iTunesMetadataSongName:
                put(.title, text(s))
            case .commonIdentifierArtist, .id3MetadataLeadPerformer, .iTunesMetadataArtist, .commonIdentifierAuthor:
                put(.authors, text(s))
            case .commonIdentifierAlbumName, .id3MetadataAlbumTitle, .iTunesMetadataAlbum:
                put(.album, text(s))
            case .id3MetadataTrackNumber:
                // "3/12"
                if let n = s.flatMap({ Int($0.split(separator: "/").first ?? "") }) { put(.trackNumber, .text(String(format: "%02d", n))) }
            case .iTunesMetadataTrackNumber:
                // trkn: two zero bytes, the track as 16 bits, then the total
                if let d = try? await item.load(.dataValue), d.count >= 4 { put(.trackNumber, .text(String(format: "%02d", Int(d[2]) << 8 | Int(d[3])))) }
            case .id3MetadataYear, .id3MetadataRecordingTime, .iTunesMetadataReleaseDate:
                if let y = s.flatMap({ Int($0.prefix(4)) }) { put(.year, .text(String(y))) }
            case .commonIdentifierCreationDate, .quickTimeMetadataCreationDate:
                if let d = try? await item.load(.dateValue) {
                    put(.dateTaken, .date(d))
                    put(.contentCreated, .date(d))
                }
            default: break
            }
        }
    }

    private static func spotlight(_ url: URL, _ put: (RenameMeta, RenameMetaValue?) -> Void) {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else { return }
        func attr(_ k: CFString) -> Any? { MDItemCopyAttribute(item, k) }
        // for a file with no title of its own Spotlight answers with the file's name
        if let t = attr(kMDItemTitle) as? String, t != url.lastPathComponent, t != url.deletingPathExtension().lastPathComponent { put(.title, text(t)) }
        if let d = attr(kMDItemContentCreationDate) as? Date { put(.contentCreated, .date(d)) }
        put(.dimensions, dimensions(number(attr(kMDItemPixelWidth)), number(attr(kMDItemPixelHeight))))
        put(.deviceModel, text(attr(kMDItemAcquisitionModel)))
        if let n = number(attr(kMDItemFNumber)) { put(.fNumber, .text("f" + trim(n))) }
        put(.exposureTime, exposure(number(attr(kMDItemExposureTimeSeconds))))
        if let n = number(attr(kMDItemFocalLength)) { put(.focalLength, .text(trim(n) + "mm")) }
        if let n = number(attr(kMDItemISOSpeed)) { put(.iso, .text("ISO" + String(Int(n)))) }
        if let a = attr(kMDItemAuthors) as? [String], !a.isEmpty { put(.authors, text(a.joined(separator: ", "))) }
        put(.album, text(attr(kMDItemAlbum)))
        if let n = number(attr(kMDItemAudioTrackNumber)) { put(.trackNumber, .text(String(format: "%02d", Int(n)))) }
        if let n = number(attr(kMDItemRecordingYear)) { put(.year, .text(String(Int(n)))) }
    }
}

// MARK: - presets

struct RenamePreset: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var name: String
    var rules: [RenameRule]
}

/// The saved rule lists ("Rename with preset"), in the user defaults.
struct RenamePresetStore {
    var defaults: UserDefaults = .standard
    private let key = "renamePresets"

    static let shared = RenamePresetStore()

    /// The stored list entry by entry: the presets that read, and the entries that do not (kept
    /// as they are, so one bad entry never costs the others). nil: what is stored is not a list
    /// at all.
    private func stored() -> (good: [RenamePreset], unreadable: [Any])? {
        guard let data = defaults.data(forKey: key) else { return ([], []) }
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        var good: [RenamePreset] = []
        var bad: [Any] = []
        for entry in list {
            if JSONSerialization.isValidJSONObject(entry), let d = try? JSONSerialization.data(withJSONObject: entry),
                let p = try? JSONDecoder().decode(RenamePreset.self, from: d)
            {
                good.append(p)
            } else {
                bad.append(entry)
            }
        }
        return (good, bad)
    }

    var all: [RenamePreset] { stored()?.good ?? [] }

    private let noticeKey = "renamePresetsResetNotice"

    /// True once after a save found the stored presets unreadable and started a new list (the
    /// old value is kept under another key): the window tells the user then.
    func takeResetNotice() -> Bool {
        let was = defaults.bool(forKey: noticeKey)
        defaults.removeObject(forKey: noticeKey)
        return was
    }

    /// Writes `list` back with the unreadable entries still in it. A stored value that is not a
    /// list at all is first kept under another key, then a new list starts.
    private func write(_ list: [RenamePreset]) {
        var unreadable: [Any] = []
        if let current = stored() {
            unreadable = current.unreadable
        } else if let raw = defaults.data(forKey: key) {
            var backup = "\(key).unreadable"
            if defaults.object(forKey: backup) != nil { backup += ".\(Int(Date().timeIntervalSince1970))" }
            defaults.set(raw, forKey: backup)
            defaults.set(true, forKey: noticeKey)
        }
        guard let data = try? JSONEncoder().encode(list), let objects = try? JSONSerialization.jsonObject(with: data) as? [Any],
            let out = try? JSONSerialization.data(withJSONObject: objects + unreadable)
        else { return }
        defaults.set(out, forKey: key)
    }

    /// Saves `rules` as `name`; a preset of that name (case aside) is replaced.
    @discardableResult
    func save(name: String, rules: [RenameRule]) -> RenamePreset {
        var list = all
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = list.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            list[i].rules = rules
            write(list)
            return list[i]
        }
        let p = RenamePreset(name: clean, rules: rules)
        write(list + [p])
        return p
    }

    func rename(_ id: UUID, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        var list = all
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].name = clean
        write(list)
    }

    func delete(_ id: UUID) {
        let list = all
        if list.contains(where: { $0.id == id }) { write(list.filter { $0.id != id }) }
    }
}

// MARK: - doing the renames

/// A rename that failed part-way. By then it has put back what it had done; `undo` is only
/// there when some item could not be put back (⌘Z then puts it back).
struct RenameFailure: LocalizedError {
    let underlying: Error
    let undo: FileOp?
    var errorDescription: String? {
        underlying.localizedDescription + "\n"
            + (undo == nil ? String(localized: "Nothing was renamed.") : String(localized: "Some items could not be put back under their old names; ⌘Z puts them back."))
    }
}

enum RenameRunner {
    /// Renames `pairs` (names in `dir`) in an order that never overwrites (a name another item
    /// still has goes through a temporary one first) and returns what undoes them all. If a step
    /// fails, the steps already done are taken back, so no item is left under a temporary
    /// `.rf-rename-…` name. `move` does one rename (the file manager's, unless a test says otherwise).
    static func run(_ pairs: [(from: String, to: String)], in dir: URL, move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }) throws -> FileOp {
        let steps = renamePlan(pairs: pairs.map { RenameStep(from: $0.from, to: $0.to) })
        var done: [(from: URL, to: URL)] = []
        for s in steps {
            let from = dir.appendingPathComponent(s.from), to = dir.appendingPathComponent(s.to)
            do {
                try move(from, to)
                done.append((from: from, to: to))
            } catch {
                // back, the last step first; a step that will not go back stays for ⌘Z
                var stuck: [(from: URL, to: URL)] = []
                for d in done.reversed() {
                    do { try move(d.to, d.from) } catch { stuck.append(d) }
                }
                throw RenameFailure(underlying: error, undo: stuck.isEmpty ? nil : .moves(stuck.map { (from: $0.to, to: $0.from) }))
            }
        }
        return .moves(done.reversed().map { (from: $0.to, to: $0.from) })
    }
}
