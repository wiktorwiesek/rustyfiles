import AppKit
import ScreenCaptureKit
import WebKit

/// Development aid (RF_SHOT=<png>[,<seconds>]): after a while the first window (or the one titled RF_SHOT_TITLE, or "modal" for the open dialog)
/// is written to the PNG as the window server draws it, glass and an open menu included, and the app quits.
/// Only the app's own windows are asked for.
@MainActor
enum DemoShot {
    static func schedule() {
        let env = ProcessInfo.processInfo.environment
        guard let spec = env["RF_SHOT"] else { return }
        let parts = spec.split(separator: ",").map(String.init)
        let delay = parts.count > 1 ? Double(parts[1]) ?? 3 : 3
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { capture(to: parts[0], title: env["RF_SHOT_TITLE"]) }
        }
        // .common: the timer also runs while a menu is open
        RunLoop.main.add(timer, forMode: .common)
        // a web view paints only in a window nothing covers: the app comes to the front first
        let front = Timer(timeInterval: max(delay - 2, 0.5), repeats: true) { _ in
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                AppDelegate.shared.controllers.first?.window?.orderFrontRegardless()
                if QuickLookPanel.shared.isVisible { QuickLookPanel.shared.orderFrontRegardless() }
            }
        }
        RunLoop.main.add(front, forMode: .common)
    }

    /// Development aid (RF_SHOT_INPROC=<png>[,<seconds>]): the window drawn by AppKit into the PNG, for when the screen is
    /// locked and nothing can be captured. Web views are drawn from their own snapshots; glass and remote views are not.
    static func scheduleInProcess() {
        let env = ProcessInfo.processInfo.environment
        guard let spec = env["RF_SHOT_INPROC"] else { return }
        let parts = spec.split(separator: ",").map(String.init)
        let delay = parts.count > 1 ? Double(parts[1]) ?? 3 : 3
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { renderInProcess(to: parts[0], title: env["RF_SHOT_TITLE"]) }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func renderInProcess(to path: String, title: String?) {
        let windows = NSApp.windows.filter { $0.isVisible }
        let target = title.flatMap { t in windows.first { $0.title == t } } ?? AppDelegate.shared.controllers.first?.window
        guard let view = target?.contentView else { exit(2) }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(3) }
        view.cacheDisplay(in: view.bounds, to: rep)
        let base = NSImage(size: view.bounds.size)
        base.addRepresentation(rep)
        func webs(_ v: NSView) -> [WKWebView] { (v as? WKWebView).map { [$0] } ?? v.subviews.flatMap(webs) }
        let found = webs(view).filter { !$0.isHiddenOrHasHiddenAncestor }
        var snaps: [(NSRect, NSImage)] = []
        let group = DispatchGroup()
        for w in found {
            group.enter()
            w.takeSnapshot(with: nil) { image, _ in
                if let image {
                    var r = view.convert(w.bounds, from: w)
                    // the image is drawn bottom-up: a flipped window view counts from the top
                    if view.isFlipped { r.origin.y = view.bounds.height - r.maxY }
                    snaps.append((r, image))
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated {
                let out = NSImage(size: view.bounds.size)
                out.lockFocus()
                base.draw(in: NSRect(origin: .zero, size: view.bounds.size))
                for (rect, image) in snaps { image.draw(in: rect) }
                out.unlockFocus()
                if let tiff = out.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                }
                exit(0)
            }
        }
    }

    private static func capture(to path: String, title: String?) {
        let windows = NSApp.windows.filter { $0.isVisible }
        // RF_SHOT_TITLE=modal: the dialog that is open (an alert has no title to find it by)
        let target = title == "modal" ? NSApp.modalWindow : title.flatMap { t in windows.first { $0.title == t } } ?? AppDelegate.shared.controllers.first?.window
        guard let target, let screen = target.screen ?? NSScreen.screens.first else { exit(2) }
        let windowID = CGWindowID(target.windowNumber)
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let scale = screen.backingScaleFactor
        let debug = ProcessInfo.processInfo.environment["RF_SHOT_DEBUG"] != nil
        // off the main thread: an open menu keeps the main queue from running
        let modal = title == "modal"
        Task.detached { await shoot(windowID, displayID, scale, path, debug, modal: modal) }
    }

    private nonisolated static func shoot(_ windowID: CGWindowID, _ displayID: CGDirectDisplayID?, _ scale: CGFloat, _ path: String, _ debug: Bool, modal: Bool) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let own = content.windows.filter { $0.owningApplication?.processID == getpid() }
            // (the window server lists a dialog under its own number: the newest window is the dialog)
            guard let main = modal ? own.max(by: { $0.windowID < $1.windowID }) : own.first(where: { $0.windowID == windowID }),
                let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first
            else { exit(5) }
            if debug { for w in own { print("window", w.windowID, "layer", w.windowLayer, w.frame, w.title ?? "") } }
            // the target and what is open over it (a menu), in the display's coordinates: top left origin, points
            var rect = main.frame
            for w in own where w.windowLayer > main.windowLayer { rect = rect.union(w.frame) }
            let config = SCStreamConfiguration()
            config.sourceRect = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            config.width = Int(rect.width * scale)
            config.height = Int(rect.height * scale)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, including: own), configuration: config)
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            exit(0)
        } catch {
            print("RF_SHOT failed:", error)
            exit(3)
        }
    }
}
