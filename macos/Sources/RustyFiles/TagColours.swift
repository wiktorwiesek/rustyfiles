import AppKit

/// Sorting by the Tags column. Tag names are compared alphabetically, whatever order they were put on in; the
/// lists compare name by name, so untagged items come first when ascending. Equal lists fall back to the name,
/// and folders stay first when Folders first is on. Order rules as in Strata Files' tag sort (MIT).
enum TagSort {
    struct Row {
        let name: String
        let isDir: Bool
        let tags: [String]
    }

    /// The rows' new order: the indices into `rows`, first row first.
    static func order(_ rows: [Row], ascending: Bool, foldersFirst: Bool) -> [Int] {
        let sorted = rows.map { $0.tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
        func compare(_ a: [String], _ b: [String]) -> ComparisonResult {
            for (x, y) in zip(a, b) {
                let r = x.localizedStandardCompare(y)
                if r != .orderedSame { return r }
            }
            return a.count == b.count ? .orderedSame : (a.count < b.count ? .orderedAscending : .orderedDescending)
        }
        return rows.indices.sorted { i, j in
            if foldersFirst, rows[i].isDir != rows[j].isDir { return rows[i].isDir }
            var r = compare(sorted[i], sorted[j])
            if !ascending, r != .orderedSame { r = r == .orderedAscending ? .orderedDescending : .orderedAscending }
            if r != .orderedSame { return r == .orderedAscending }
            let byName = rows[i].name.localizedStandardCompare(rows[j].name)
            return byName == .orderedSame ? i < j : byName == .orderedAscending
        }
    }
}

/// Settings › Files › Show tag colours: the dots in a tag's colour beside an item's name (the Finder way:
/// small, overlapping, at most three). Tags without a colour show nothing.
@MainActor
enum TagDots {
    static let diameter: CGFloat = 9
    /// Distance from one dot's left edge to the next: they overlap.
    static let step: CGFloat = 6
    static let most = 3

    private static var byName: [String: NSColor]?
    private static var watching = false

    /// The colour of each tag name, from the tag list Settings › Tags keeps (read again when it changes).
    private static func colours() -> [String: NSColor] {
        if !watching {
            watching = true
            NotificationCenter.default.addObserver(forName: .rfSettingsChanged, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { if AppSettings.changedKey(note) == "tagList" { byName = nil } }
            }
        }
        if let byName { return byName }
        var map: [String: NSColor] = [:]
        for t in TagStore.all { if let c = TagStore.color(t.color) { map[t.name] = c } }
        byName = map
        return map
    }

    /// The dots for an item's tags: their colours in the tags' order, no colour twice, at most three.
    static func colours(for names: [String]) -> [NSColor] {
        guard !names.isEmpty else { return [] }
        let map = colours()
        var out: [NSColor] = []
        for n in names {
            guard let c = map[n], !out.contains(c) else { continue }
            out.append(c)
            if out.count == most { break }
        }
        return out
    }

    static func width(_ count: Int) -> CGFloat { count == 0 ? 0 : diameter + step * CGFloat(count - 1) }

    /// The dots starting at `origin.x`, centred on `origin.y` (drawn in the current view, flipped or not).
    static func draw(_ dots: [NSColor], from origin: NSPoint) {
        // the last one is drawn first, so the first lies on top, as in Finder
        for (i, c) in dots.enumerated().reversed() {
            let r = NSRect(x: origin.x + CGFloat(i) * step, y: origin.y - diameter / 2, width: diameter, height: diameter)
            c.setFill()
            let dot = NSBezierPath(ovalIn: r)
            dot.fill()
            NSColor.windowBackgroundColor.withAlphaComponent(0.8).setStroke()
            dot.lineWidth = 1
            dot.stroke()
        }
    }

    /// Dots on a tile (a flipped view): at its top left, or at the right end of a List / Cards line.
    static func draw(_ dots: [NSColor], in bounds: NSRect, style: ViewMode) {
        guard !dots.isEmpty else { return }
        switch style {
        case .list, .cards: draw(dots, from: NSPoint(x: bounds.maxX - 10 - width(dots.count), y: bounds.midY))
        default: draw(dots, from: NSPoint(x: bounds.minX + 8, y: bounds.minY + 10))
        }
    }
}
