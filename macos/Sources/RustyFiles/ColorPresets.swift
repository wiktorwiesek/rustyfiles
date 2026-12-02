import AppKit

/// The seventeen colour themes Strata Files ships (Graphite, Blue, Green, Purple, Sand, Teal, Rose, Amber, Slate, Sage,
/// Coral, Plum, Ice, Midnight, Catppuccin, Dracula, Tokyo Night), each in a light and a dark look, as predefined
/// themes of Settings › Themes. The colours come from Strata's theme files (MIT, Sources/Strata/App/Themes/*.json):
/// a seed colour with a tint strength and a lightness shift, from which the surfaces are derived (the derivation is
/// adapted from Strata's `ThemeRGB.surface`), or, for the three published schemes, every surface stated outright.
/// The rest of rustyfiles' palette (text, hover, borders, the danger colour) is worked out here so that text stays
/// readable on every surface: `ensureContrast` nudges a colour until it is.
enum ColorPresets {
    /// A published scheme's surfaces for one look, as "#RRGGBB".
    struct Stated {
        let content, sidebar, inspector, preview, chrome, alternatingRow, selection, accent: String
    }

    struct Preset {
        let name: String
        let seed: (r: Double, g: Double, b: Double)
        let tint: Double
        let lightShift: Double
        let darkShift: Double
        var light: Stated? = nil
        var dark: Stated? = nil
    }

    static let all: [Preset] = [
        Preset(name: "Graphite", seed: (0.39, 0.39, 0.39), tint: 1, lightShift: 0, darkShift: 0),
        Preset(name: "Blue", seed: (0.38, 0.44, 0.67), tint: 1, lightShift: 0, darkShift: 0),
        Preset(name: "Green", seed: (0.46, 0.65, 0.32), tint: 1, lightShift: 0, darkShift: 0),
        Preset(name: "Purple", seed: (0.5, 0.33, 0.67), tint: 1, lightShift: 0, darkShift: 0),
        Preset(name: "Sand", seed: (0.69, 0.43, 0.19), tint: 1, lightShift: 0, darkShift: 0),
        Preset(name: "Teal", seed: (0.28, 0.52, 0.54), tint: 1, lightShift: 0, darkShift: 0),
        Preset(name: "Rose", seed: (0.74, 0.34, 0.37), tint: 1, lightShift: 0, darkShift: 0),
        Preset(name: "Amber", seed: (0.72, 0.56, 0.16), tint: 1, lightShift: 0, darkShift: 0),
        Preset(name: "Slate", seed: (0.39, 0.46, 0.55), tint: 0.25, lightShift: 0, darkShift: -0.04),
        Preset(name: "Sage", seed: (0.43, 0.57, 0.47), tint: 0.45, lightShift: 0, darkShift: 0),
        Preset(name: "Coral", seed: (0.8, 0.43, 0.34), tint: 0.75, lightShift: 0, darkShift: 0),
        Preset(name: "Plum", seed: (0.57, 0.34, 0.52), tint: 0.7, lightShift: 0, darkShift: 0),
        Preset(name: "Ice", seed: (0.27, 0.55, 0.66), tint: 0.55, lightShift: 0.02, darkShift: 0),
        Preset(name: "Midnight", seed: (0.22, 0.31, 0.5), tint: 1.05, lightShift: 0.02, darkShift: -0.11),
        Preset(
            name: "Catppuccin", seed: (0.533, 0.224, 0.937), tint: 1, lightShift: 0, darkShift: 0,
            light: Stated(content: "#eff1f5", sidebar: "#e6e9ef", inspector: "#e6e9ef", preview: "#eff1f5", chrome: "#ccd0da", alternatingRow: "#e6e9ef", selection: "#d8c9f4", accent: "#702fc5"),
            dark: Stated(content: "#1e1e2e", sidebar: "#181825", inspector: "#181825", preview: "#11111b", chrome: "#313244", alternatingRow: "#181825", selection: "#5b4e74", accent: "#cba6f7")),
        Preset(
            name: "Dracula", seed: (1, 0.475, 0.776), tint: 1, lightShift: 0, darkShift: 0,
            light: Stated(content: "#fffbeb", sidebar: "#ece9df", inspector: "#ece9df", preview: "#fffbeb", chrome: "#dedccf", alternatingRow: "#ece9df", selection: "#ebc8c8", accent: "#a3144d"),
            dark: Stated(content: "#282a36", sidebar: "#21222c", inspector: "#21222c", preview: "#191a21", chrome: "#343746", alternatingRow: "#21222c", selection: "#734668", accent: "#ff79c6")),
        Preset(
            name: "Tokyo Night", seed: (0.478, 0.635, 0.969), tint: 1, lightShift: 0, darkShift: 0,
            light: Stated(content: "#e1e2e7", sidebar: "#d0d5e3", inspector: "#d0d5e3", preview: "#e1e2e7", chrome: "#c4c8da", alternatingRow: "#d0d5e3", selection: "#b7c1e3", accent: "#1d5095"),
            dark: Stated(content: "#1a1b26", sidebar: "#16161e", inspector: "#16161e", preview: "#0c0e14", chrome: "#292e42", alternatingRow: "#16161e", selection: "#283457", accent: "#7aa2f7")),
    ]

    static func isPreset(_ name: String) -> Bool { all.contains { $0.name == name } }

    /// The preset's name as the interface words it (the names are listed here so the translation tables can have them).
    static func title(_ name: String) -> String {
        switch name {
        case "Graphite": String(localized: "Graphite")
        case "Blue": String(localized: "Blue")
        case "Green": String(localized: "Green")
        case "Purple": String(localized: "Purple")
        case "Sand": String(localized: "Sand")
        case "Teal": String(localized: "Teal")
        case "Rose": String(localized: "Rose")
        case "Amber": String(localized: "Amber")
        case "Slate": String(localized: "Slate")
        case "Sage": String(localized: "Sage")
        case "Coral": String(localized: "Coral")
        case "Plum": String(localized: "Plum")
        case "Ice": String(localized: "Ice")
        case "Midnight": String(localized: "Midnight")
        default: name
        }
    }

    // MARK: derivation

    /// The surfaces of one look.
    struct Surfaces {
        var content, sidebar, inspector, preview, chrome, alternatingRow, selection, accent: RGBA
    }

    private enum Role { case content, sidebar, inspector, preview, chrome, alternatingRow }

    /// A surface from the seed's hue (Strata's `ThemeRGB.surface`): a level of lightness at a saturation that follows the
    /// tint strength; a grey seed stays grey.
    private static func surface(_ role: Role, seed s: (r: Double, g: Double, b: Double), dark: Bool, tint: Double, shift: Double) -> RGBA {
        let mx = max(s.r, s.g, s.b), mn = min(s.r, s.g, s.b)
        let chroma = mx - mn
        var hue = 0.0
        if chroma > 0.0001 {
            if mx == s.r { hue = ((s.g - s.b) / chroma).truncatingRemainder(dividingBy: 6) }
            else if mx == s.g { hue = (s.b - s.r) / chroma + 2 }
            else { hue = (s.r - s.g) / chroma + 4 }
            hue /= 6
            if hue < 0 { hue += 1 }
        }
        let saturation = chroma < 0.025 ? 0 : (dark ? 0.33 : 0.40) * tint
        var level: Double
        switch role {
        case .content: level = dark ? 0.29 : 0.92
        case .sidebar, .inspector: level = dark ? 0.31 : 0.86
        case .preview: level = dark ? 0.26 : 0.94
        case .chrome: level = dark ? 0.33 : 0.82
        case .alternatingRow: level = dark ? 0.31 : 0.90
        }
        if dark, chroma < 0.025 { level -= 0.10 }
        level = min(max(level + shift, 0), 1)
        let c = (1 - abs(2 * level - 1)) * saturation
        let x = c * (1 - abs((hue * 6).truncatingRemainder(dividingBy: 2) - 1))
        let m = level - c / 2
        let rgb: (Double, Double, Double)
        switch hue * 6 {
        case ..<1: rgb = (c, x, 0)
        case ..<2: rgb = (x, c, 0)
        case ..<3: rgb = (0, c, x)
        case ..<4: rgb = (0, x, c)
        case ..<5: rgb = (x, 0, c)
        default: rgb = (c, 0, x)
        }
        func byte(_ v: Double) -> UInt8 { UInt8(min(max((v * 255).rounded(), 0), 255)) }
        return RGBA(r: byte(rgb.0 + m), g: byte(rgb.1 + m), b: byte(rgb.2 + m))
    }

    private static func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }

    /// Strata's selection colour: the seed darkened until its luminance is at most 0.12, so light text reads on it.
    private static func darkened(_ s: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
        var c = s
        while 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b) > 0.12 { c = (c.r * 0.94, c.g * 0.94, c.b * 0.94) }
        return c
    }

    private static func rgba(_ s: (r: Double, g: Double, b: Double)) -> RGBA {
        func byte(_ v: Double) -> UInt8 { UInt8(min(max((v * 255).rounded(), 0), 255)) }
        return RGBA(r: byte(s.r), g: byte(s.g), b: byte(s.b))
    }

    /// The surfaces, the selection and the accent of a preset in one look.
    static func surfaces(_ p: Preset, dark: Bool) -> Surfaces {
        if let st = dark ? p.dark : p.light {
            func c(_ h: String) -> RGBA { RGBA(hex: h) ?? RGBA(r: 128, g: 128, b: 128) }
            return Surfaces(content: c(st.content), sidebar: c(st.sidebar), inspector: c(st.inspector), preview: c(st.preview),
                            chrome: c(st.chrome), alternatingRow: c(st.alternatingRow), selection: c(st.selection), accent: c(st.accent))
        }
        let shift = dark ? p.darkShift : p.lightShift
        func s(_ r: Role) -> RGBA { surface(r, seed: p.seed, dark: dark, tint: p.tint, shift: shift) }
        let chrome = s(.chrome)
        let deep = darkened(p.seed)
        let selection = dark ? rgba(deep) : chrome.mixed(with: RGBA(r: 0, g: 0, b: 0), 0.08)
        // Strata draws the dark accent almost white (a 0.9 lift); a lighter lift keeps the seed's colour in it
        let accent = dark
            ? rgba((p.seed.r + (1 - p.seed.r) * 0.35, p.seed.g + (1 - p.seed.g) * 0.35, p.seed.b + (1 - p.seed.b) * 0.35))
            : rgba((deep.r * 0.8, deep.g * 0.8, deep.b * 0.8))
        return Surfaces(content: s(.content), sidebar: s(.sidebar), inspector: s(.inspector), preview: s(.preview), chrome: chrome,
                        alternatingRow: s(.alternatingRow), selection: selection, accent: accent)
    }

    /// `c` moved towards white (or black) until it has `minimum` contrast on every one of `backgrounds`.
    static func ensureContrast(_ c: RGBA, on backgrounds: [RGBA], minimum: Double, lighten: Bool) -> RGBA {
        var out = c
        let target = lighten ? RGBA(r: 255, g: 255, b: 255) : RGBA(r: 0, g: 0, b: 0)
        for _ in 0..<40 {
            if backgrounds.allSatisfy({ RGBA.contrast(out, $0) >= minimum }) { return out }
            out = out.mixed(with: target, 0.06)
        }
        return out
    }

    /// The theme file of a preset: every key of both looks.
    static func file(_ p: Preset) -> ThemeFile {
        var file = ThemeFile(dark: look(p, dark: true), light: look(p, dark: false))
        file.tintable = true
        return file
    }

    private static func look(_ p: Preset, dark: Bool) -> [ThemeKey: RGBA] {
        let s = surfaces(p, dark: dark)
        let window = s.sidebar, content = s.content, bar = s.inspector
        let card = dark ? s.chrome : s.preview
        let tile = s.alternatingRow, tileHover = s.chrome, tabActive = s.content
        // text over every surface it may stand on (the hover and pressed washes included)
        let ink = dark ? RGBA(r: 255, g: 255, b: 255) : RGBA(r: 0, g: 0, b: 0)
        let hover = RGBA(r: ink.r, g: ink.g, b: ink.b, a: dark ? 0x14 : 0x0C)
        let pressed = RGBA(r: ink.r, g: ink.g, b: ink.b, a: dark ? 0x22 : 0x18)
        let under = [window, content, card, bar, tile, tileHover, tabActive, s.selection, hover.over(content), pressed.over(content)]
        func text(_ hex: String, _ minimum: Double) -> RGBA {
            ensureContrast(RGBA(hex: hex)!, on: under, minimum: minimum, lighten: dark)
        }
        let primary = text(dark ? "#F4F4F6" : "#1A1A1C", 7)
        let secondary = text(dark ? "#CCCCD2" : "#48484D", 4.6)
        let tertiary = ensureContrast(RGBA(hex: dark ? "#A2A2AA" : "#66666C")!, on: under, minimum: 3.2, lighten: dark)
        // the accent stands on the surfaces (not on the selection, which it only edges): 3:1 for the text on them is enough
        let accent = ensureContrast(s.accent, on: [window, content, card, bar, tile, tileHover, tabActive], minimum: 3.1, lighten: dark)
        let onAccent = [RGBA(hex: "#101012")!, RGBA(hex: "#FFFFFF")!].max { RGBA.contrast($0, accent) < RGBA.contrast($1, accent) }!
        let danger = ensureContrast(RGBA(hex: dark ? "#FF99A4" : "#C42B1C")!, on: [window, content, card, bar, tile, tileHover], minimum: 3.3, lighten: dark)
        return [
            .windowBg: window, .titlebarBg: window, .sidebarBg: window, .contentBg: content, .cardBg: card, .barBg: bar,
            .tileBg: tile, .tileHover: tileHover,
            .border: RGBA(r: ink.r, g: ink.g, b: ink.b, a: dark ? 0x26 : 0x24), .divider: RGBA(r: ink.r, g: ink.g, b: ink.b, a: dark ? 0x1C : 0x1A),
            .text: primary, .textSecondary: secondary, .textTertiary: tertiary,
            .accent: accent, .accentText: onAccent, .hover: hover, .pressed: pressed,
            .selection: s.selection, .selectionBorder: accent, .tabActive: tabActive, .danger: danger,
        ]
    }
}

extension RGBA {
    /// This colour with `fraction` of `other` mixed in (both opaque).
    func mixed(with other: RGBA, _ fraction: Double) -> RGBA {
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8(min(max((Double(a) * (1 - fraction) + Double(b) * fraction).rounded(), 0), 255)) }
        return RGBA(r: mix(r, other.r), g: mix(g, other.g), b: mix(b, other.b), a: a)
    }
}

extension AppSettings {
    /// Settings › Themes › Tint the window: a colour theme colours the window, the sidebar and the lists; off, only
    /// the accent and the selection take its colour.
    static var themeTint: Bool {
        get { UserDefaults.standard.object(forKey: "themeTint") == nil ? true : UserDefaults.standard.bool(forKey: "themeTint") }
        set {
            UserDefaults.standard.set(newValue, forKey: "themeTint")
            apply()
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "themeTint"])
        }
    }
}
