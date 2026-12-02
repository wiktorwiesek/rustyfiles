import AppKit

/// Spring-loaded folders: a drag that rests on a folder (a row, a tile, a sidebar entry) or on a tab opens it, so
/// files can be dropped deeper without letting go. Settings › Files › Spring-loaded folders turns it on and sets
/// the delay.
///
/// The drop targets say which target the pointer is on at each drag update (nil over anything else) and when the
/// drag leaves, ends or is cancelled with Escape. Once the pointer has stayed on one target for the delay, it opens.
/// After that the pointer has to move before anything springs again, so a pointer at rest does not keep diving
/// into whatever lands under it. Idea and the "pointer must move" rule from Strata Files' SpringLoader (MIT).
@MainActor
final class SpringLoader<Target: Hashable> {
    /// Seconds to rest on a target; whether springing is on at all.
    var delay: () -> TimeInterval = { AppSettings.springDelay }
    var enabled: () -> Bool = { AppSettings.springLoading }
    /// Where the pointer is (screen coordinates), and whether the mouse button of the drag is still down.
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }
    var dragging: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }

    private let open: (Target) -> Void
    /// Whether the pointer is still on the target (the drag may have moved on without telling).
    private let stillOver: (Target) -> Bool
    /// The target the countdown is running for.
    private(set) var target: Target?
    private var timer: Timer?
    /// Where the pointer was when a target last opened.
    private var openedAt: NSPoint?

    init(open: @escaping (Target) -> Void, stillOver: @escaping (Target) -> Bool) {
        self.open = open
        self.stillOver = stillOver
    }

    /// The target under the pointer, or nil.
    func hover(_ new: Target?) {
        if let openedAt {
            let now = pointer()
            guard hypot(now.x - openedAt.x, now.y - openedAt.y) > 4 else { return }
            self.openedAt = nil
        }
        guard new != target else { return }
        stop()
        guard let new, enabled() else { return }
        target = new
        // a drag runs the run loop in event-tracking mode: a timer in the default mode would wait the drag out
        let t = Timer(timeInterval: max(delay(), 0), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.fire() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// The drag left, ended, was cancelled or dropped.
    func cancel() {
        stop()
        openedAt = nil
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        target = nil
    }

    private func fire() {
        guard let t = target else { return stop() }
        stop()
        // a drag that ended without telling (or a pointer that left) opens nothing
        guard dragging(), stillOver(t) else { return }
        openedAt = pointer()
        open(t)
    }
}

extension AppSettings {
    /// Settings › Files › Spring-loaded folders.
    static var springLoading: Bool {
        get { UserDefaults.standard.object(forKey: "springLoading") == nil ? true : UserDefaults.standard.bool(forKey: "springLoading") }
        set {
            UserDefaults.standard.set(newValue, forKey: "springLoading")
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "springLoading"])
        }
    }

    /// How long a drag rests on a folder before it opens, in seconds.
    static var springDelay: TimeInterval {
        get {
            guard UserDefaults.standard.object(forKey: "springDelay") != nil else { return 0.8 }
            return min(max(UserDefaults.standard.double(forKey: "springDelay"), 0.2), 3)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "springDelay")
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "springDelay"])
        }
    }

    /// Settings › Files › Show tag colours: dots in the tags' colours beside the names.
    static var tagDots: Bool {
        get { UserDefaults.standard.object(forKey: "tagDots") == nil ? true : UserDefaults.standard.bool(forKey: "tagDots") }
        set {
            UserDefaults.standard.set(newValue, forKey: "tagDots")
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "tagDots"])
        }
    }
}
