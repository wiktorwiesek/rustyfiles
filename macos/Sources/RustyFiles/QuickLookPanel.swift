import AppKit
import ImageIO
import QuickLookThumbnailing
import QuickLookUI
import UniformTypeIdentifiers

/// What the panel needs to know about the list that opened it: the selection, and the files around the one in focus.
struct QuickLookContext {
    var selection: [URL]
    /// The files shown in the filmstrip (the selection, or the neighbours of a single selected file) and which is in focus.
    var neighbours: [URL]
    var current: Int
}

/// Where a step by `delta` lands among `count` items, or nil when it would leave them.
enum QuickLookStepper {
    static func move(current: Int, count: Int, delta: Int) -> Int? {
        let target = current + delta
        return target >= 0 && target < count && target != current ? target : nil
    }
}

@MainActor
protocol QuickLookOwner: AnyObject {
    func quickLookContext() -> QuickLookContext
    /// An arrow key pressed in the panel: the list moves its selection, and the panel follows.
    /// Steps the focus by `delta` (-1 / +1): within the selection when several files are selected, else to the neighbouring row.
    func quickLookStep(delta: Int)
    /// A picture in the filmstrip was clicked.
    func quickLookChoose(_ url: URL)
    func quickLookUseSystem()
    func quickLookClosed()
}

/// What a file is shown with on Space.
enum QuickLookContent: Equatable {
    case folder, archive, rich(RichKind), image, audio, video, certificate, system

    static func classify(_ url: URL) -> QuickLookContent {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentTypeKey])
        if values?.isDirectory == true { return values?.isPackage == true ? .system : .folder }
        if let kind = RichPreview.kind(of: url) { return .rich(kind) }
        let ext = url.pathExtension.lowercased()
        if CertificateInfo.extensions.contains(ext) { return .certificate }
        if isArchive(path: url.path) { return .archive }
        if let type = values?.contentType ?? UTType(filenameExtension: ext) {
            if type.conforms(to: .image), !type.conforms(to: .pdf) {
                // an animated GIF, APNG or WebP: Apple's preview plays it, a still decode would show the first frame only
                if let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 1, type.conforms(to: .gif) || type.identifier.contains("png") || type.identifier.contains("webp") { return .system }
                return .image
            }
            if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
            if type.conforms(to: .audio) { return .audio }
        }
        return .system
    }
}

/// One item (or two pictures side by side) in the panel's body: the view that suits what the file is.
@MainActor
final class QuickLookStage: FlippedView {
    private(set) var content: NSView?
    private var stop: (() -> Void)?
    private(set) var shown: [URL] = []
    private(set) var kind: QuickLookContent?
    /// Where a folder's own listing previews its children.
    var onUseSystem: (() -> Void)?

    override func layout() {
        super.layout()
        content?.frame = bounds
    }

    func clear() {
        stop?()
        stop = nil
        content?.removeFromSuperview()
        content = nil
        shown = []
        kind = nil
    }

    private func install(_ view: NSView, stop: (() -> Void)? = nil) {
        self.stop?()
        content?.removeFromSuperview()
        content = view
        self.stop = stop
        view.frame = bounds
        addSubview(view)
    }

    func show(_ urls: [URL], compare: Bool = false) {
        guard urls != shown || compare != (content is ImageCompareView) else { return }
        clear()
        shown = urls
        guard let url = urls.first else { return }
        if compare, urls.count == 2 {
            kind = .image
            let v = ImageCompareView(frame: bounds)
            v.load(urls[0], urls[1])
            return install(v)
        }
        let k = QuickLookContent.classify(url)
        kind = k
        switch k {
        case .folder, .archive:
            let v = ListingView(frame: bounds)
            install(v) { [weak v] in v?.teardown() }
            v.load(url, archive: k == .archive)
        case .rich(let rich):
            let v = RichPreviewView(frame: bounds)
            v.onUnsupported = { [weak self] in self?.useSystem(url) }
            install(v) { [weak v] in v?.clear() }
            v.show(url, kind: rich)
        case .image:
            let v = ImagePreviewView(frame: bounds)
            v.onUnsupported = { [weak self] in self?.useSystem(url) }
            install(v) { [weak v] in v?.teardown() }
            v.load(url)
        case .audio, .video:
            let v = MediaPreviewView(frame: bounds)
            install(v) { [weak v] in v?.teardown() }
            v.load(url, isVideo: k == .video)
        case .certificate:
            let v = CertificateView(frame: bounds)
            v.onUnsupported = { [weak self] in self?.useSystem(url) }
            install(v)
            v.load(url)
        case .system:
            useSystem(url)
        }
    }

    /// Development aid: the same presses as RichPreviewView.demo, for whatever the stage shows.
    func demo(_ spec: String) {
        if let rich = content as? RichPreviewView { rich.demo(spec) }
        if let list = content as? ListingView { for part in spec.split(separator: ";") where part.hasPrefix("entry=") { list.demoSelect(String(part.dropFirst(6))) } }
        if let compare = content as? ImageCompareView { for part in spec.split(separator: ";") where part.hasPrefix("zoom=") { compare.demoZoom(CGFloat(Double(part.dropFirst(5)) ?? 1)) } }
    }

    /// Apple's own preview of one file, for what the app has no view of its own for.
    private func useSystem(_ url: URL) {
        guard shown.first == url, let q = QLPreviewView(frame: bounds, style: .normal) else { return }
        q.autostarts = true
        q.shouldCloseWithWindow = false
        q.previewItem = url as NSURL
        install(q) { [weak q] in q?.close() }
    }
}

/// A row of small pictures of the files around the one in focus; the one in focus is outlined, a click chooses one.
@MainActor
final class Filmstrip: FlippedView {
    private final class Thumb: NSView {
        var image: NSImage? { didSet { needsDisplay = true } }
        var current = false { didSet { needsDisplay = true } }
        var onClick: (() -> Void)?
        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            let r = bounds.insetBy(dx: 2, dy: 2)
            if let image {
                let s = min(r.width / image.size.width, r.height / image.size.height)
                let size = NSSize(width: image.size.width * s, height: image.size.height * s)
                image.draw(in: NSRect(x: r.midX - size.width / 2, y: r.midY - size.height / 2, width: size.width, height: size.height))
            }
            if current {
                NSColor.controlAccentColor.setStroke()
                let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
                p.lineWidth = 2
                p.stroke()
            }
        }

        override func mouseDown(with event: NSEvent) { onClick?() }
    }

    private let scroll = NSScrollView()
    private let strip = FlippedView()
    private var thumbs: [Thumb] = []
    private var urls: [URL] = []
    private var cache: [URL: NSImage] = [:]
    var onChoose: ((URL) -> Void)?
    private let size: CGFloat = 54

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.documentView = strip
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.drawsBackground = false
        addSubview(scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        strip.frame = NSRect(x: 0, y: 0, width: max(CGFloat(thumbs.count) * (size + 4) + 8, bounds.width), height: bounds.height)
        for (i, t) in thumbs.enumerated() { t.frame = NSRect(x: 6 + CGFloat(i) * (size + 4), y: (bounds.height - size) / 2, width: size, height: size) }
    }

    func update(_ newURLs: [URL], current: Int) {
        if newURLs != urls {
            urls = newURLs
            thumbs.forEach { $0.removeFromSuperview() }
            thumbs = newURLs.map { url in
                let t = Thumb()
                t.image = cache[url]
                t.onClick = { [weak self] in self?.onChoose?(url) }
                strip.addSubview(t)
                if cache[url] == nil { fetch(url, into: t) }
                return t
            }
            needsLayout = true
        }
        for (i, t) in thumbs.enumerated() { t.current = i == current }
        layoutSubtreeIfNeeded()
        if current >= 0, current < thumbs.count { scroll.contentView.scrollToVisible(thumbs[current].frame.insetBy(dx: -40, dy: 0)) }
    }

    private func fetch(_ url: URL, into thumb: Thumb) {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: scale, representationTypes: .all)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self, weak thumb] rep, _ in
            let image = rep?.nsImage ?? NSWorkspace.shared.icon(forFile: url.path)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.cache[url] = image
                    if self?.cache.count ?? 0 > 400 { self?.cache.removeAll() }
                    thumb?.image = image
                }
            }
        }
    }
}

/// Space: a panel with a body for what is selected, a bar with the name and ‹ ›, and a filmstrip of the files
/// around it. Arrow keys step through the list while the panel stays open; Space or Esc closes it.
@MainActor
final class QuickLookPanel: NSPanel {
    static var shared: QuickLookPanel {
        if let made { return made }
        let p = QuickLookPanel()
        made = p
        return p
    }
    private static var made: QuickLookPanel?
    /// The panel while it is on screen, without making it (the list asks on every change of selection, and making it
    /// at launch held the first listing back by a few milliseconds).
    static var visible: QuickLookPanel? { made?.isVisible == true ? made : nil }

    weak var owner: QuickLookOwner?
    let stage = QuickLookStage()
    private let filmstrip = Filmstrip()
    private let bar = FlippedView()
    private let previous = NSButton()
    private let next = NSButton()
    private let nameLabel = NSTextField(labelWithString: "")
    private var compareButton: ClosureButton!
    private var openButton: ClosureButton!
    private var systemButton: ClosureButton!
    private var wantsCompare = true
    private var context = QuickLookContext(selection: [], neighbours: [], current: 0)
    private let root = FlippedView()

    private init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600), styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: true)
        isFloatingPanel = true
        titleVisibility = .hidden
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: 420, height: 320)
        setFrameAutosaveName("RustyFilesQuickLook")
        contentView = root
        for (b, symbol, label, action) in [
            (previous, "chevron.left", String(localized: "Previous"), #selector(goPrevious)),
            (next, "chevron.right", String(localized: "Next"), #selector(goNext)),
        ] {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            b.bezelStyle = .accessoryBarAction
            b.isBordered = false
            b.target = self
            b.action = action
            b.toolTip = label
            bar.addSubview(b)
        }
        nameLabel.font = Metrics.textXsSemibold
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.alignment = .center
        bar.addSubview(nameLabel)
        func button(_ title: String, _ action: @escaping () -> Void) -> ClosureButton {
            let b = ClosureButton(title: title, action: action)
            b.bezelStyle = .push
            b.controlSize = .small
            b.font = Metrics.textXs
            bar.addSubview(b)
            return b
        }
        compareButton = button(String(localized: "Compare")) { [weak self] in
            guard let self else { return }
            self.wantsCompare.toggle()
            self.refresh()
        }
        openButton = button(String(localized: "Open")) { [weak self] in
            if let url = self?.context.neighbours[safe: self?.context.current ?? 0] { NSWorkspace.shared.open(url) }
        }
        systemButton = button(String(localized: "macOS Quick Look")) { [weak self] in self?.owner?.quickLookUseSystem() }
        filmstrip.onChoose = { [weak self] url in self?.owner?.quickLookChoose(url) }
        [stage, filmstrip, bar].forEach(root.addSubview)
        root.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: root, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.layoutRoot() }
        }
    }

    private func layoutRoot() {
        let w = root.bounds.width, h = root.bounds.height
        let barH: CGFloat = 32
        let stripH: CGFloat = context.neighbours.count > 1 ? 70 : 0
        bar.frame = NSRect(x: 0, y: 0, width: w, height: barH)
        previous.frame = NSRect(x: 6, y: 5, width: 24, height: 22)
        next.frame = NSRect(x: 32, y: 5, width: 24, height: 22)
        var right = w - 8
        for b in [systemButton!, openButton!, compareButton!] where !b.isHidden {
            b.sizeToFit()
            b.frame.origin = NSPoint(x: right - b.frame.width, y: 5)
            right = b.frame.minX - 6
        }
        nameLabel.frame = NSRect(x: 64, y: 8, width: max(right - 70, 40), height: 16)
        stage.frame = NSRect(x: 0, y: barH, width: w, height: max(h - barH - stripH, 40))
        filmstrip.frame = NSRect(x: 0, y: h - stripH, width: w, height: stripH)
        filmstrip.isHidden = stripH == 0
    }

    // MARK: showing

    func present(owner: QuickLookOwner) {
        self.owner = owner
        wantsCompare = true
        if !isVisible, !setFrameUsingName("RustyFilesQuickLook") { center() }
        refresh(force: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(root)
    }

    /// Takes the list's current selection again (the selection changed, or Compare was switched).
    func refresh(force: Bool = false) {
        guard let owner else { return }
        let c = owner.quickLookContext()
        context = c
        guard let focus = c.neighbours[safe: c.current] ?? c.selection.first else {
            stage.clear()
            nameLabel.stringValue = ""
            return
        }
        let pair = c.selection.count == 2 && c.selection.allSatisfy { QuickLookContent.classify($0) == .image }
        compareButton.isHidden = !pair
        compareButton.title = wantsCompare ? String(localized: "Show One by One") : String(localized: "Compare")
        if force { stage.clear() }
        if pair, wantsCompare { stage.show(c.selection, compare: true) } else { stage.show([focus]) }
        let name = FileManager.default.displayName(atPath: focus.path)
        let place = c.neighbours.count > 1 && c.selection.count > 1 ? " (\(c.current + 1)/\(c.neighbours.count))" : ""
        nameLabel.stringValue = name + place
        title = name
        previous.isEnabled = c.current > 0
        next.isEnabled = c.current + 1 < c.neighbours.count
        filmstrip.update(c.neighbours, current: c.current)
        layoutRoot()
    }

    @objc private func goPrevious() { owner?.quickLookStep(delta: -1) }
    @objc private func goNext() { owner?.quickLookStep(delta: 1) }

    func closePanel() {
        orderOut(nil)
        stage.clear()
        let o = owner
        owner = nil
        o?.quickLookClosed()
    }

    override func close() { closePanel() }
    override func cancelOperation(_ sender: Any?) { closePanel() }
    override var canBecomeKey: Bool { true }

    // MARK: keys

    /// Whether the first responder is a place where typing means text (the find field).
    private var typing: Bool {
        guard let r = firstResponder as? NSText else { return false }
        return r.isEditable
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, !typing {
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            if event.keyCode == 53 { return closePanel() }
            if mods.isEmpty, event.charactersIgnoringModifiers == " " { return closePanel() }
            // the arrows step through the list unless the key is meant for what is in focus (a table, a text, a player)
            if mods.isEmpty, [123, 124, 125, 126].contains(event.keyCode), firstResponder === root || firstResponder === self || firstResponder === stage {
                // left and up go back, right and down go on
                owner?.quickLookStep(delta: event.keyCode == 123 || event.keyCode == 126 ? -1 : 1)
                return
            }
        }
        super.sendEvent(event)
    }
}
