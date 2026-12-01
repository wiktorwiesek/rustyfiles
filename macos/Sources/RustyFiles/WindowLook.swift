import AppKit

// MARK: - dual pane arrangement

/// How the two panes of a dual pane lie: side by side, or one above the other.
enum PaneArrangement: String, CaseIterable {
    case sideBySide = "side"
    case stacked

    var title: String {
        switch self {
        case .sideBySide: String(localized: "Side by side")
        case .stacked: String(localized: "One above the other")
        }
    }

    /// The least a pane keeps along the split, so its bars and a few rows stay usable.
    var minimumExtent: CGFloat { self == .sideBySide ? 240 : 150 }
}

/// Where the panes, and the handle between them, are in the content area (a flipped view: y grows
/// downward, so the first pane is the left or the top one).
enum PaneGeometry {
    /// The gap between the panes: the handle that moves the split.
    static let gap: CGFloat = 6

    static func split(_ area: NSRect, _ a: PaneArrangement, share: CGFloat) -> (first: NSRect, second: NSRect, divider: NSRect) {
        let total = (a == .sideBySide ? area.width : area.height) - gap
        let first = floor(min(max(total * share, a.minimumExtent), total - a.minimumExtent))
        if a == .sideBySide {
            return (
                NSRect(x: area.minX, y: area.minY, width: first, height: area.height),
                NSRect(x: area.minX + first + gap, y: area.minY, width: area.width - first - gap, height: area.height),
                NSRect(x: area.minX + first, y: area.minY, width: gap, height: area.height))
        }
        return (
            NSRect(x: area.minX, y: area.minY, width: area.width, height: first),
            NSRect(x: area.minX, y: area.minY + first + gap, width: area.width, height: area.height - first - gap),
            NSRect(x: area.minX, y: area.minY + first, width: area.width, height: gap))
    }

    /// The first pane's share for a handle dragged to `pointer` (x or y in the area's view), kept
    /// between 15 % and 85 %.
    static func share(at pointer: CGFloat, in area: NSRect, _ a: PaneArrangement) -> CGFloat {
        let (start, length) = a == .sideBySide ? (area.minX, area.width) : (area.minY, area.height)
        return min(max((pointer - start - gap / 2) / (length - gap), 0.15), 0.85)
    }

    /// 0 for a point over the first pane, 1 over the second, nil elsewhere.
    static func pane(at p: NSPoint, first: NSRect, second: NSRect) -> Int? {
        first.contains(p) ? 0 : second.contains(p) ? 1 : nil
    }
}

// MARK: - mouse side buttons

enum MouseNav {
    /// What a mouse button asks: true Back, false Forward, nil nothing of ours. Button numbers are
    /// AppKit's (0 left, 1 right, 2 middle), so the thumb buttons 4 and 5 are 3 and 4.
    static func isBack(button: Int) -> Bool? {
        switch button {
        case 3: true
        case 4: false
        default: nil
        }
    }
}

// MARK: - sync browsing

/// Sync Browsing: while it is on, a move in one pane (into a folder, up, back) is repeated in the
/// other pane when that pane has the same folder to go to.
///
/// The panes keep an anchor, the pair of folders they last showed in step. A pane's new folder is
/// described relative to its own anchor (up so many folders, then down these names); the other
/// pane takes the same way from its own anchor. When that way does not exist there, the other
/// pane stays, the anchor stays, and the panes are out of step until a later move finds the
/// way again (going back to the anchor does).
enum SyncBrowsing {
    private static func names(_ url: URL) -> [String] { url.standardizedFileURL.pathComponents.filter { $0 != "/" } }

    /// The folder the other pane goes to when this pane moves from `anchor` to `new` and the other
    /// one's anchor is `otherAnchor`; nil when it has no such folder. Going up always has one. A move
    /// that goes up and then down again (a sibling, Back) also needs the other pane to be in a
    /// folder of the same name as the one this pane left.
    static func target(from anchor: URL, to new: URL, otherAnchor: URL, isFolder: (URL) -> Bool) -> URL? {
        let a = names(anchor), n = names(new), o = names(otherAnchor)
        var common = 0
        while common < min(a.count, n.count), a[common] == n[common] { common += 1 }
        let up = Array(a[common...]), down = Array(n[common...])
        guard o.count >= up.count else { return nil }
        if !up.isEmpty, !down.isEmpty, Array(o.suffix(up.count)) != up { return nil }
        let path = "/" + (o.dropLast(up.count) + down).joined(separator: "/")
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return isFolder(url) ? url : nil
    }

    static func isFolderOnDisk(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }
}

// MARK: - settings

extension AppSettings {
    private static var d: UserDefaults { .standard }

    private static func post(_ key: String) {
        NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": key])
    }

    /// View › Panes One Above the Other, Settings › Layout.
    static var paneArrangement: PaneArrangement {
        get { d.string(forKey: "paneArrangement").flatMap(PaneArrangement.init(rawValue:)) ?? .sideBySide }
        set {
            d.set(newValue.rawValue, forKey: "paneArrangement")
            post("paneArrangement")
        }
    }

    /// The first pane's share of a dual pane, kept for each arrangement (0.5: half each). The side by
    /// side one keeps the key it always had.
    static func paneShare(_ a: PaneArrangement) -> CGFloat {
        let v = d.double(forKey: a == .sideBySide ? "paneShare" : "paneShareStacked")
        return v > 0.1 && v < 0.9 ? v : 0.5
    }

    static func setPaneShare(_ v: CGFloat, _ a: PaneArrangement) {
        d.set(Double(v), forKey: a == .sideBySide ? "paneShare" : "paneShareStacked")
    }

    /// View › Sync Browsing: the other pane of a dual pane follows. Off unless asked for.
    static var syncBrowsing: Bool {
        get { d.bool(forKey: "syncBrowsing") }
        set {
            d.set(newValue, forKey: "syncBrowsing")
            post("syncBrowsing")
        }
    }
}

// MARK: - the indicator on the handle

/// A small round badge over the handle between the panes while Sync Browsing is on: a link when
/// the panes are in step, a broken one in orange when the other pane could not follow.
@MainActor
final class SyncBadge: FlippedView {
    static let size: CGFloat = 22

    var lost = false { didSet { if lost != oldValue { needsDisplay = true } } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        let r = bounds.insetBy(dx: 1, dy: 1)
        let disc = NSBezierPath(ovalIn: r)
        p.cardBg.setFill()
        disc.fill()
        (lost ? NSColor.systemOrange : p.border).setStroke()
        disc.lineWidth = 1
        disc.stroke()
        let colour = lost ? NSColor.systemOrange : p.accent
        Draw.icon("link", in: bounds, size: 12, color: colour)
        if lost {
            // a slash through the link
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: r.minX + 5, y: r.maxY - 5))
            slash.line(to: NSPoint(x: r.maxX - 5, y: r.minY + 5))
            slash.lineWidth = 1.5
            slash.lineCapStyle = .round
            colour.setStroke()
            slash.stroke()
        }
    }
}
