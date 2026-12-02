import AppKit

// MARK: - colours

/// A colour as a theme file writes it: #RRGGBB or #RRGGBBAA, in sRGB.
struct RGBA: Equatable {
    var r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255

    /// "#RRGGBB" or "#RRGGBBAA" (the # is optional).
    init?(hex: String) {
        let t = hex.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard t.count == 6 || t.count == 8, let v = UInt32(t, radix: 16) else { return nil }
        if t.count == 6 {
            (r, g, b) = (UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF))
        } else {
            (r, g, b, a) = (UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF))
        }
    }

    init(_ c: NSColor) {
        let s = c.usingColorSpace(.sRGB) ?? c
        func byte(_ v: CGFloat) -> UInt8 { UInt8(min(max((v * 255).rounded(), 0), 255)) }
        (r, g, b, a) = (byte(s.redComponent), byte(s.greenComponent), byte(s.blueComponent), byte(s.alphaComponent))
    }

    var hex: String {
        a == 255 ? String(format: "#%02X%02X%02X", r, g, b) : String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: CGFloat(a) / 255)
    }

    /// This colour laid over an opaque `background` (what the eye gets).
    func over(_ background: RGBA) -> RGBA {
        let k = Double(a) / 255
        func mix(_ f: UInt8, _ g: UInt8) -> UInt8 { UInt8((Double(f) * k + Double(g) * (1 - k)).rounded()) }
        return RGBA(r: mix(r, background.r), g: mix(g, background.g), b: mix(b, background.b), a: 255)
    }

    init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) { (self.r, self.g, self.b, self.a) = (r, g, b, a) }

    /// WCAG relative luminance.
    var luminance: Double {
        func lin(_ v: UInt8) -> Double {
            let c = Double(v) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// WCAG contrast ratio of two opaque colours (1…21).
    static func contrast(_ x: RGBA, _ y: RGBA) -> Double {
        let (hi, lo) = (max(x.luminance, y.luminance), min(x.luminance, y.luminance))
        return (hi + 0.05) / (lo + 0.05)
    }
}

// MARK: - the theme file

/// The palette's colours a theme can set: the keys of the Windows app's theme.toml
/// (docs/themes.md), in the order that file lists them.
enum ThemeKey: String, CaseIterable {
    case windowBg = "window_bg", titlebarBg = "titlebar_bg", sidebarBg = "sidebar_bg", contentBg = "content_bg"
    case cardBg = "card_bg", barBg = "bar_bg", tileBg = "tile_bg", tileHover = "tile_hover"
    case border, divider, text, textSecondary = "text_secondary", textTertiary = "text_tertiary"
    case accent, accentText = "accent_text", hover, pressed, selection, selectionBorder = "selection_border"
    case tabActive = "tab_active", danger

    /// What the colour is for, in the editor.
    var title: String {
        switch self {
        case .windowBg: String(localized: "Window")
        case .titlebarBg: String(localized: "Title bar")
        case .sidebarBg: String(localized: "Sidebar")
        case .contentBg: String(localized: "File list")
        case .cardBg: String(localized: "Cards and menus")
        case .barBg: String(localized: "Command and status bars")
        case .tileBg: String(localized: "Tiles")
        case .tileHover: String(localized: "Tile under the pointer")
        case .border: String(localized: "Borders")
        case .divider: String(localized: "Dividers")
        case .text: String(localized: "Text")
        case .textSecondary: String(localized: "Secondary text")
        case .textTertiary: String(localized: "Faint text")
        case .accent: String(localized: "Accent")
        case .accentText: String(localized: "Text on the accent")
        case .hover: String(localized: "Item under the pointer")
        case .pressed: String(localized: "Item pressed")
        case .selection: String(localized: "Selected row")
        case .selectionBorder: String(localized: "Selected row edge")
        case .tabActive: String(localized: "Active tab")
        case .danger: String(localized: "Warnings")
        }
    }
}

/// A theme's colours for the dark and the light look (a theme may have only one of them; a colour
/// it leaves out keeps the app's own), and its theme.toml text. Format (docs/themes.md):
///
///     [dark]
///     accent = "#88C0D0"
///     [light]
///     accent = "#5E81AC"
struct ThemeFile: Equatable {
    var dark: [ThemeKey: RGBA] = [:]
    var light: [ThemeKey: RGBA] = [:]
    /// One of the colour presets (ColorPresets): Settings › Themes › Tint the window decides how much of it applies.
    /// Not part of what makes two themes equal, and not written to a theme.toml.
    var tintable = false

    static func == (a: ThemeFile, b: ThemeFile) -> Bool { a.dark == b.dark && a.light == b.light }

    subscript(dark isDark: Bool) -> [ThemeKey: RGBA] {
        get { isDark ? dark : light }
        set { if isDark { dark = newValue } else { light = newValue } }
    }

    /// Reads theme.toml text, as far as the Windows app's `toml` crate would for these files: the
    /// `[dark]` and `[light]` tables (a comment may follow the header), `key = "#RRGGBB[AA]"` lines
    /// with a basic or a literal ('…') string, and dotted keys (`dark.accent = …`) outside a table.
    /// Comments, unknown keys and values that are not colours are skipped.
    static func parse(_ text: String) -> ThemeFile {
        var file = ThemeFile()
        var section: Bool?
        var inTable = false
        func look(_ name: String) -> Bool? {
            switch name.trimmingCharacters(in: .whitespaces).lowercased() {
            case "dark": true
            case "light": false
            default: nil
            }
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                let name = line.dropFirst().prefix { $0 != "]" }
                section = look(String(name))
                inTable = true
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            var key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var isDark = section
            if !inTable, let dot = key.firstIndex(of: ".") {
                isDark = look(String(key[..<dot]))
                key = key[key.index(after: dot)...].trimmingCharacters(in: .whitespaces)
            }
            guard let isDark else { continue }
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "\"" || quote == "'" {
                value.removeFirst()
                value = String(value.prefix { $0 != quote })
            } else {
                value = String(value.prefix { !$0.isWhitespace && $0 != "#" })
            }
            if let k = ThemeKey(rawValue: key), let c = RGBA(hex: value) { file[dark: isDark][k] = c }
        }
        return file
    }

    /// theme.toml text for this theme: the dark table, then the light one, keys in the usual order.
    func serialised(title: String? = nil) -> String {
        var out = ""
        if let title { out += "# \(title): a rustyfiles theme. Colours are #RRGGBB or #RRGGBBAA; a colour left out keeps the app's own.\n" }
        for (isDark, table) in [(true, dark), (false, light)] where !table.isEmpty {
            if !out.isEmpty { out += "\n" }
            out += isDark ? "[dark]\n" : "[light]\n"
            for k in ThemeKey.allCases { if let c = table[k] { out += "\(k.rawValue) = \"\(c.hex)\"\n" } }
        }
        return out
    }

    /// `original` (a theme.toml text) with this theme's colours in it: lines of colours that did not change
    /// stay as they are, changed ones get the new value (a comment after it stays), colours this theme
    /// no longer has are dropped, new ones go at the end of their table. Comments, unknown keys and
    /// unknown tables are kept.
    func rewriting(_ original: String) -> String {
        var out: [String] = []
        var section: Bool?
        var inTable = false
        // the last line of each look's table (its header or a colour in it), and of its dotted keys
        var lastInTable: [Bool: Int] = [:], lastDotted: [Bool: Int] = [:]
        var seen = Set<String>()
        func look(_ name: String) -> Bool? {
            switch name.trimmingCharacters(in: .whitespaces).lowercased() {
            case "dark": true
            case "light": false
            default: nil
            }
        }
        for raw in original.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { out.append(raw); continue }
            if line.hasPrefix("[") {
                section = look(String(line.dropFirst().prefix { $0 != "]" }))
                inTable = true
                out.append(raw)
                if let s = section { lastInTable[s] = out.count - 1 }
                continue
            }
            guard let eq = raw.firstIndex(of: "=") else { out.append(raw); continue }
            var key = raw[..<eq].trimmingCharacters(in: .whitespaces)
            var isDark = section
            var dotted = false
            if !inTable, let dot = key.firstIndex(of: ".") {
                isDark = look(String(key[..<dot]))
                key = key[key.index(after: dot)...].trimmingCharacters(in: .whitespaces)
                dotted = true
            }
            guard let isDark, let k = ThemeKey(rawValue: key), seen.insert("\(isDark)\(k.rawValue)").inserted else { out.append(raw); continue }
            // the value and what follows it (a comment)
            let after = raw[raw.index(after: eq)...]
            let lead = after.prefix { $0 == " " || $0 == "\t" }
            let body = after.dropFirst(lead.count)
            var valueEnd = body.endIndex
            if let quote = body.first, quote == "\"" || quote == "'" {
                if let close = body.dropFirst().firstIndex(of: quote) { valueEnd = body.index(after: close) }
            } else {
                valueEnd = body.firstIndex { $0 == " " || $0 == "\t" || $0 == "#" } ?? body.endIndex
            }
            let old = RGBA(hex: String(body[..<valueEnd]).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
            switch self[dark: isDark][k] {
            case nil:
                // a value that was not a colour is not ours to drop
                if old == nil { out.append(raw) }
                else { continue }
            case let new?:
                if new == old {
                    out.append(raw)
                } else {
                    out.append(String(raw[..<eq]) + "=" + (lead.isEmpty ? " " : String(lead)) + "\"\(new.hex)\"" + String(body[valueEnd...]))
                }
            }
            if dotted { lastDotted[isDark] = out.count - 1 } else { lastInTable[isDark] = out.count - 1 }
        }
        for isDark in [true, false] {
            let missing = ThemeKey.allCases.filter { self[dark: isDark][$0] != nil && !seen.contains("\(isDark)\($0.rawValue)") }
            guard !missing.isEmpty else { continue }
            let name = isDark ? "dark" : "light"
            if let at = lastInTable[isDark] {
                out.insert(contentsOf: missing.map { "\($0.rawValue) = \"\(self[dark: isDark][$0]!.hex)\"" }, at: at + 1)
                // the other table's recorded places move down with the insertion
                for (t, i) in lastInTable where i > at { lastInTable[t] = i + missing.count }
                for (t, i) in lastDotted where i > at { lastDotted[t] = i + missing.count }
            } else if let at = lastDotted[isDark] {
                out.insert(contentsOf: missing.map { "\(name).\($0.rawValue) = \"\(self[dark: isDark][$0]!.hex)\"" }, at: at + 1)
                for (t, i) in lastInTable where i > at { lastInTable[t] = i + missing.count }
                for (t, i) in lastDotted where i > at && t != isDark { lastDotted[t] = i + missing.count }
            } else {
                while let last = out.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.removeLast() }
                if !out.isEmpty { out.append("") }
                out.append("[\(name)]")
                out += missing.map { "\($0.rawValue) = \"\(self[dark: isDark][$0]!.hex)\"" }
                lastInTable[isDark] = out.count - 1
                out.append("")
            }
        }
        return out.joined(separator: "\n")
    }

    var isEmpty: Bool { dark.isEmpty && light.isEmpty }
}

// MARK: - the themes folder

/// The themes the app knows: the ones that come with it, and the folders of the themes folder
/// (`<name>/theme.toml`). The chosen one's colours go over the app's own in `Palette`.
@MainActor
enum ThemeStore {
    struct Entry {
        /// What Settings keeps: "builtin:<name>", or the custom theme's folder name.
        let id: String
        let name: String
        let builtin: Bool
        let file: ThemeFile

        var title: String {
            guard builtin else { return name }
            return name == "High contrast" ? String(localized: "High contrast") : ColorPresets.title(name)
        }
    }

    /// ~/Library/Application Support/rustyfiles/themes (RF_THEMES_DIR, for development, is another).
    static var folder: URL {
        if let dir = ProcessInfo.processInfo.environment["RF_THEMES_DIR"] { return URL(fileURLWithPath: dir, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("rustyfiles/themes", isDirectory: true)
    }

    static func builtins() -> [Entry] {
        BuiltinThemes.all.map { Entry(id: "builtin:" + $0.name, name: $0.name, builtin: true, file: .parse($0.toml)) }
            + ColorPresets.all.map { Entry(id: "builtin:" + $0.name, name: $0.name, builtin: true, file: ColorPresets.file($0)) }
    }

    /// The folders of the themes folder that hold a theme.toml with at least one colour.
    static func custom() -> [Entry] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return dirs.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.compactMap { dir in
            guard let text = try? String(contentsOf: dir.appendingPathComponent("theme.toml"), encoding: .utf8) else { return nil }
            let file = ThemeFile.parse(text)
            return file.isEmpty ? nil : Entry(id: dir.lastPathComponent, name: dir.lastPathComponent, builtin: false, file: file)
        }
    }

    static func all() -> [Entry] { builtins() + custom() }

    /// One theme by its id, read alone (the palette asks every time its colours are made again).
    static func entry(_ id: String) -> Entry? {
        if id.isEmpty { return nil }
        if id.hasPrefix("builtin:") {
            if let toml = BuiltinThemes.all.first(where: { "builtin:" + $0.name == id }) {
                return Entry(id: id, name: toml.name, builtin: true, file: .parse(toml.toml))
            }
            return ColorPresets.all.first { "builtin:" + $0.name == id }.map { Entry(id: id, name: $0.name, builtin: true, file: ColorPresets.file($0)) }
        }
        let dir = folder.appendingPathComponent(id, isDirectory: true)
        guard let text = try? String(contentsOf: dir.appendingPathComponent("theme.toml"), encoding: .utf8) else { return nil }
        let file = ThemeFile.parse(text)
        return file.isEmpty ? nil : Entry(id: id, name: id, builtin: false, file: file)
    }

    /// Settings › Themes: the theme editor's work in progress, shown live in every window.
    static var preview: ThemeFile? {
        didSet {
            guard preview != oldValue else { return }
            AppSettings.apply()
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "themePreview"])
        }
    }

    /// The look (dark or light) the editor is showing: the window takes it while the preview runs.
    static var previewLook: Bool?

    /// The theme in force: the editor's preview, else the one Settings chose; nil is the app's own look.
    static var active: ThemeFile? { preview ?? entry(AppSettings.themeFolder)?.file }

    /// What of the theme in force applies in one look: all of it, or for a colour preset with Tint the window off,
    /// only the accent and the selection.
    static func applied(_ theme: [ThemeKey: RGBA], of file: ThemeFile) -> [ThemeKey: RGBA] {
        guard file.tintable, !AppSettings.themeTint else { return theme }
        let kept: Set<ThemeKey> = [.accent, .accentText, .selection, .selectionBorder]
        return theme.filter { kept.contains($0.key) }
    }

    /// A theme with only a dark (or only a light) table asks for that look, so it is never drawn
    /// half in the app's own colours; with both, the system's (or the Theme setting's) look stays.
    static var forcedAppearance: NSAppearance? {
        guard let t = active else { return nil }
        if t.light.isEmpty && !t.dark.isEmpty { return NSAppearance(named: .darkAqua) }
        if t.dark.isEmpty && !t.light.isEmpty { return NSAppearance(named: .aqua) }
        return nil
    }

    /// The app's own colours as theme keys, every surface opaque: what a new theme starts from.
    static func baseColours(dark: Bool) -> [ThemeKey: RGBA] {
        let p = Palette.standard(dark: dark)
        var out: [ThemeKey: RGBA] = [:]
        for k in ThemeKey.allCases {
            var c = RGBA(p.colour(k))
            // the defaults are washes over glass; a theme's big surfaces are solid colours
            if [.windowBg, .titlebarBg, .sidebarBg, .contentBg, .barBg].contains(k) { c.a = 255 }
            out[k] = c
        }
        return out
    }

    /// The app's own colours as a theme with both looks: what a new theme starts from.
    static func appColours() -> ThemeFile {
        ThemeFile(dark: baseColours(dark: true), light: baseColours(dark: false))
    }

    /// A folder name that is free in the themes folder: `name`, else `name 2`, `name 3`…
    /// Taken is what is on disk: the file system may not tell "Nord" from "nord", and a folder
    /// whose theme.toml can't be read is still somebody's.
    static func freeName(_ name: String) -> String {
        func taken(_ n: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(n).path) }
        guard taken(name) else { return name }
        var n = 2
        while taken("\(name) \(n)") { n += 1 }
        return "\(name) \(n)"
    }

    /// Renames a custom theme's folder. A change of letter case only goes through a temporary name,
    /// as a case-insensitive file system sees the same folder under both.
    static func rename(_ id: String, to name: String) throws {
        let fm = FileManager.default
        let from = folder.appendingPathComponent(id, isDirectory: true), to = folder.appendingPathComponent(name, isDirectory: true)
        if id.lowercased() == name.lowercased() {
            // a different folder that already has the new name (case-sensitive volumes) is not ours to replace
            if fm.fileExists(atPath: to.path) {
                let a = try? from.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
                let b = try? to.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
                guard let a, let b, a.isEqual(b) else { throw CocoaError(.fileWriteFileExists) }
            }
            let temp = folder.appendingPathComponent(".rename-" + UUID().uuidString, isDirectory: true)
            try fm.moveItem(at: from, to: temp)
            do {
                try fm.moveItem(at: temp, to: to)
            } catch {
                try? fm.moveItem(at: temp, to: from)
                throw error
            }
        } else {
            try fm.moveItem(at: from, to: to)
        }
    }

    /// A theme's name as a folder name: no slashes or colons, no dots at the start.
    static func folderName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\")
        let clean = name.components(separatedBy: bad).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        return String(clean.drop { $0 == "." })
    }

    /// Writes `<themes folder>/<name>/theme.toml`.
    @discardableResult
    static func save(_ file: ThemeFile, name: String) throws -> String {
        let dir = folder.appendingPathComponent(folderName(name), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // a theme file that is there is changed where the colours changed, its comments and other keys kept
        let target = dir.appendingPathComponent("theme.toml")
        let text = (try? String(contentsOf: target, encoding: .utf8)).map { file.rewriting($0) } ?? file.serialised(title: name)
        try text.write(to: target, atomically: true, encoding: .utf8)
        return dir.lastPathComponent
    }

    /// Moves a custom theme's folder to the Trash.
    static func delete(_ id: String) {
        let dir = folder.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.trashItem(at: dir, resultingItemURL: nil)
        if AppSettings.themeFolder == id { AppSettings.themeFolder = "" }
    }

    /// The themes folder in a window of its own, made first when it isn't there yet.
    static func openFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}

extension AppSettings {
    /// Settings › Themes: the chosen theme's id (a `ThemeStore.Entry.id`); "" is the app's own look.
    static var themeFolder: String {
        get { UserDefaults.standard.string(forKey: "themeFolder") ?? "" }
        set {
            UserDefaults.standard.set(newValue.isEmpty ? nil : newValue, forKey: "themeFolder")
            apply()
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "themeFolder"])
        }
    }
}

/// The themes that come with the app, as theme.toml text: the same keys and format as the Windows app's
/// theme folders (docs/themes.md), so one can be copied into the themes folder and edited. The self-test
/// (RF_SELFTEST) checks the contrast of every text colour of every theme.
enum BuiltinThemes {
    static let all: [(name: String, toml: String)] = [
        ("Solarized", #"""
        # Solarized: Ethan Schoonover's Solarized with the greys lifted a little, so small text stays readable.

        [dark]
        window_bg = "#073642"
        titlebar_bg = "#073642"
        sidebar_bg = "#073642"
        content_bg = "#002B36"
        card_bg = "#073642"
        bar_bg = "#073642"
        tile_bg = "#073642"
        tile_hover = "#586E7555"
        border = "#586E7566"
        divider = "#586E7544"
        text = "#B0BDBD"
        text_secondary = "#9EADAD"
        text_tertiary = "#7F9498"
        accent = "#2F9BE6"
        accent_text = "#00212B"
        hover = "#93A1A118"
        pressed = "#93A1A12A"
        selection = "#268BD230"
        selection_border = "#268BD2"
        tab_active = "#002B36"
        danger = "#F0605D"

        [light]
        window_bg = "#EEE8D5"
        titlebar_bg = "#EEE8D5"
        sidebar_bg = "#EEE8D5"
        content_bg = "#FDF6E3"
        card_bg = "#EEE8D5"
        bar_bg = "#EEE8D5"
        tile_bg = "#EEE8D5"
        tile_hover = "#93A1A144"
        border = "#93A1A177"
        divider = "#93A1A155"
        text = "#3E555D"
        text_secondary = "#4B6068"
        text_tertiary = "#62767C"
        accent = "#1B6FAD"
        accent_text = "#FDF6E3"
        hover = "#586E7516"
        pressed = "#586E7528"
        selection = "#268BD22A"
        selection_border = "#268BD2"
        tab_active = "#FDF6E3"
        danger = "#C42A27"
        """#),
        ("Nord", #"""
        # Nord: Arctic Ice Studio's Nord: Polar Night for dark, Snow Storm for light.

        [dark]
        window_bg = "#2E3440"
        titlebar_bg = "#2E3440"
        sidebar_bg = "#2B303B"
        content_bg = "#3B4252"
        card_bg = "#434C5E"
        bar_bg = "#3B4252"
        tile_bg = "#434C5E"
        tile_hover = "#4C566A"
        border = "#4C566A"
        divider = "#4C566A99"
        text = "#ECEFF4"
        text_secondary = "#D8DEE9"
        text_tertiary = "#A9B4C8"
        accent = "#88C0D0"
        accent_text = "#2E3440"
        hover = "#ECEFF410"
        pressed = "#ECEFF41C"
        selection = "#88C0D030"
        selection_border = "#88C0D0"
        tab_active = "#3B4252"
        danger = "#E5848D"

        [light]
        window_bg = "#E5E9F0"
        titlebar_bg = "#E5E9F0"
        sidebar_bg = "#E5E9F0"
        content_bg = "#ECEFF4"
        card_bg = "#F6F8FB"
        bar_bg = "#E5E9F0"
        tile_bg = "#E5E9F0"
        tile_hover = "#D8DEE9"
        border = "#C5CCDA"
        divider = "#D0D6E2"
        text = "#2E3440"
        text_secondary = "#434C5E"
        text_tertiary = "#5B667A"
        accent = "#4C6F9B"
        accent_text = "#FFFFFF"
        hover = "#2E344010"
        pressed = "#2E34401C"
        selection = "#5E81AC2E"
        selection_border = "#5E81AC"
        tab_active = "#ECEFF4"
        danger = "#A3424C"
        """#),
        ("High contrast", #"""
        # High contrast: Black on white and white on black, strong lines, a bold accent.

        [dark]
        window_bg = "#000000"
        titlebar_bg = "#000000"
        sidebar_bg = "#000000"
        content_bg = "#000000"
        card_bg = "#1A1A1A"
        bar_bg = "#0D0D0D"
        tile_bg = "#1A1A1A"
        tile_hover = "#333333"
        border = "#FFFFFFB3"
        divider = "#FFFFFF66"
        text = "#FFFFFF"
        text_secondary = "#F0F0F0"
        text_tertiary = "#C8C8C8"
        accent = "#FFD60A"
        accent_text = "#000000"
        hover = "#FFFFFF26"
        pressed = "#FFFFFF40"
        selection = "#FFD60A40"
        selection_border = "#FFD60A"
        tab_active = "#2A2A2A"
        danger = "#FF7A7A"

        [light]
        window_bg = "#FFFFFF"
        titlebar_bg = "#FFFFFF"
        sidebar_bg = "#FFFFFF"
        content_bg = "#FFFFFF"
        card_bg = "#F2F2F2"
        bar_bg = "#F7F7F7"
        tile_bg = "#F2F2F2"
        tile_hover = "#E0E0E0"
        border = "#000000B3"
        divider = "#00000080"
        text = "#000000"
        text_secondary = "#141414"
        text_tertiary = "#3D3D3D"
        accent = "#0A3FCC"
        accent_text = "#FFFFFF"
        hover = "#00000018"
        pressed = "#00000030"
        selection = "#0A3FCC30"
        selection_border = "#0A3FCC"
        tab_active = "#E6E6E6"
        danger = "#B00020"
        """#),
        ("Polar Night", #"""
        # Polar Night: Cold blue-grey, dark only: the look of ForkLift's Polar Night theme.

        [dark]
        window_bg = "#1D2129"
        titlebar_bg = "#1D2129"
        sidebar_bg = "#191C23"
        content_bg = "#232832"
        card_bg = "#2B313D"
        bar_bg = "#232832"
        tile_bg = "#2B313D"
        tile_hover = "#353C4A"
        border = "#3A4251"
        divider = "#2F3643"
        text = "#E5E9F0"
        text_secondary = "#B4BDCD"
        text_tertiary = "#8E99AD"
        accent = "#6BA8FF"
        accent_text = "#0F1218"
        hover = "#FFFFFF0F"
        pressed = "#FFFFFF1A"
        selection = "#6BA8FF2E"
        selection_border = "#6BA8FF"
        tab_active = "#2B313D"
        danger = "#FF8A8A"
        """#),
    ]
}
