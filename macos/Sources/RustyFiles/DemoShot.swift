import AppKit
import ScreenCaptureKit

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
