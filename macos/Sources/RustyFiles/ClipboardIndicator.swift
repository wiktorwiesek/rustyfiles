import AppKit

extension Notification.Name {
    /// What is on the clipboard changed (here or in another app): the indicators in the status bars follow.
    static let rfClipboardChanged = Notification.Name("rustyfiles.clipboardChanged")
}

/// Files on the clipboard, as the status bar's indicator tells them: how many, and whether they were cut here
/// (a paste moves them) or copied (here or in another app, e.g. Finder). Idea from Strata Files' clipboard indicator (MIT).
struct ClipboardInfo: Equatable {
    var count: Int
    var isCut: Bool

    /// "Copied: 3 items", "Cut: 1 item".
    var title: String {
        switch (isCut, count) {
        case (true, 1): String(localized: "Cut: 1 item")
        case (true, _): String(localized: "Cut: \(count) items")
        case (false, 1): String(localized: "Copied: 1 item")
        case (false, _): String(localized: "Copied: \(count) items")
        }
    }

    /// What `pasteboard` holds: nil unless it holds file URLs. `cutChangeCount` is the pasteboard's change count at the
    /// time of the last cut made here: a pasteboard still at it holds that cut.
    static func read(from pasteboard: NSPasteboard, cutChangeCount: Int?) -> ClipboardInfo? {
        guard pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]),
            let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty
        else { return nil }
        return ClipboardInfo(count: urls.count, isCut: cutChangeCount == pasteboard.changeCount)
    }
}

/// Watches the general pasteboard: another app can put files on it without telling anyone, so its change count is
/// looked at once a second (a read of a number; the files are read only when it changed).
@MainActor
final class ClipboardMonitor {
    static let shared = ClipboardMonitor()

    private(set) var info: ClipboardInfo?
    private var seen: Int
    private var timer: Timer?

    private init() {
        seen = NSPasteboard.general.changeCount
        info = Clipboard.info
        let t = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { ClipboardMonitor.shared.look() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Development aid (RF_DEMO_CLIPBOARD): the indicators say this, whatever the pasteboard holds.
    func demo(_ shown: ClipboardInfo?) {
        info = shown
        NotificationCenter.default.post(name: .rfClipboardChanged, object: nil)
    }

    /// Reads the clipboard again when it changed (or `force`d); tells the status bars if what it holds is not what they showed.
    func look(force: Bool = false) {
        let count = NSPasteboard.general.changeCount
        guard force || count != seen else { return }
        seen = count
        let now = Clipboard.info
        guard now != info else { return }
        info = now
        NotificationCenter.default.post(name: .rfClipboardChanged, object: nil)
    }
}

extension FileListController {
    /// The indicator's menu: Paste here, Move here (files that were copied), Clear.
    func clipboardMenu(from view: NSView, at rect: NSRect) {
        guard let info = ClipboardMonitor.shared.info else { return }
        let b = MenuBuilder()
        let here = folder != nil && url?.isFileURL == true
        b.add(String(localized: "Paste"), "clipboard-paste", key: "v", enabled: here) { [weak self] in self?.pasteItems() }
        if !info.isCut {
            b.add(String(localized: "Move here"), "folder-input", enabled: here && archive == nil) { [weak self] in self?.pasteItems(asMove: true) }
        }
        b.separator()
        b.add(String(localized: "Clear clipboard"), "x") { Clipboard.clear() }
        b.done().popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.minY - 4), in: view)
    }
}
