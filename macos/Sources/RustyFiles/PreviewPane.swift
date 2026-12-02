import AppKit
import AVFoundation
import AVKit
import ImageIO
import Quartz
import UniformTypeIdentifiers

/// The preview / details pane at the right of the list (preview.rs): a large picture of the
/// focused item, its name, and its properties. Quick Look draws the picture, so pictures,
/// PDFs, text, code, audio and video (playable) show as they do in Finder; a folder shows its
/// icon and how much is in it. Nothing is read on the main thread.
@MainActor
final class PreviewPane: FlippedView {
    static let minWidth: CGFloat = 220
    static let maxWidth: CGFloat = 720
    static let defaultWidth: CGFloat = 300

    private let visualBox = FlippedView()
    private var quickLook: QLPreviewView?
    /// The rich preview (table, code, rendered page, font, book) for the kinds Quick Look shows poorly; nil until one is needed.
    private var rich: RichPreviewView?
    private var richActive: Bool { rich?.isHidden == false }
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let rows = FlippedView()
    private let empty = NSTextField(labelWithString: String(localized: "Select an item to preview"))
    private let emptyIcon = NSImageView()
    private let scroll = NSScrollView()
    private let content = FlippedView()
    private var shown: URL?
    private var properties: [(String, String)] = []
    private var generation = 0
    /// The strip under the picture: Edit (or why there is none), and Revert / Save / Done while editing.
    private let actionBar = PreviewActionBar()
    /// The text editor over the picture while a text file is edited, and what it takes to write it back.
    private var editor: PreviewTextEditor?
    private var editFile: TextFile?
    /// The edited file itself, so a rename is followed.
    private var editRef: FileIdentity?
    private var saving = false
    private let commentKey = NSTextField(labelWithString: String(localized: "Comments"))
    private var commentField: CommentField?
    /// A question about unsaved changes is on screen; the item it was asked for waits in `pending`.
    private var leaving = false
    private var pending: URL?
    /// The editor was kept (Cancel): the list should select the edited file again.
    var onStay: ((URL) -> Void)?
    /// Panes with unsaved edits, so closing a window or quitting can ask first.
    private static let all = NSHashTable<PreviewPane>.weakObjects()
    /// The file whose playback last stopped part way, and where (seconds): back on it, the
    /// player is put at that place, so Play goes on from there (issue 326). One for the app,
    /// as the pane of another tab or window may be the one that shows the file next.
    private static var resume: (url: URL, at: Double)?
    /// The project card (ProjectCard.swift): under a selected folder's properties, or, when nothing is selected, for
    /// the folder the list shows, in a scroll view of its own over the empty prompt.
    private let projectCard = ProjectCardView()
    private let projectHome = ProjectCardView()
    private let homeScroll = NSScrollView()
    private let homeContent = FlippedView()
    /// The folder the list shows; what the card is for when no item is selected.
    var contextFolder: URL?

    override init(frame: NSRect) {
        super.init(frame: frame)
        visualBox.wantsLayer = true
        visualBox.layer?.cornerRadius = Metrics.radius
        visualBox.layer?.masksToBounds = true
        iconView.imageScaling = .scaleProportionallyUpOrDown
        visualBox.addSubview(iconView)
        nameLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        nameLabel.maximumNumberOfLines = 4
        nameLabel.isSelectable = true
        empty.font = Metrics.textSm
        empty.alignment = .center
        emptyIcon.image = Icons.named("panel-right")
        emptyIcon.contentTintColor = .tertiaryLabelColor
        [visualBox, nameLabel, rows, actionBar, commentKey].forEach(content.addSubview)
        commentKey.font = Metrics.textXs
        actionBar.onEdit = { [weak self] in self?.beginEditing() }
        actionBar.onSave = { [weak self] in self?.saveEdits() }
        actionBar.onRevert = { [weak self] in self?.revertEdits() }
        actionBar.onDone = { [weak self] in self?.finishEditing() }
        actionBar.onSummarise = { [weak self] in self?.summarise() }
        Self.all.add(self)
        scroll.documentView = content
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        content.addSubview(projectCard)
        projectCard.onChange = { [weak self] in self?.needsLayout = true }
        homeContent.addSubview(projectHome)
        homeScroll.documentView = homeContent
        homeScroll.drawsBackground = false
        homeScroll.hasVerticalScroller = true
        homeScroll.autohidesScrollers = true
        homeScroll.isHidden = true
        projectHome.onChange = { [weak self] in self?.homeCardChanged() }
        addSubview(homeScroll)
        [scroll, empty, emptyIcon].forEach(addSubview)
        // the rich preview sits over the picture's place but outside the scrolling content (see placeRich)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        show(nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Under the list (Appearance › Preview pane position): the picture at the left, the
    /// name and properties beside it (preview_wide.rs).
    var atBottom = false { didSet { if atBottom != oldValue { needsLayout = true; needsDisplay = true } } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let p = Palette.of(self)
        nameLabel.textColor = p.text
        empty.textColor = p.textSecondary
        for pair in rows.subviews.chunked(2) {
            guard pair.count == 2, let key = pair[0] as? NSTextField, let value = pair[1] as? NSTextField else { continue }
            key.textColor = p.textSecondary
            value.textColor = p.text
        }
        needsLayout = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // the divider on the side next to the list (`border_l_1`, or `border_t_1` at the bottom)
        let p = Palette.of(self)
        p.divider.setFill()
        (atBottom ? NSRect(x: 0, y: 0, width: bounds.width, height: 1) : NSRect(x: 0, y: 0, width: 1, height: bounds.height)).fill()
    }

    override func layout() {
        super.layout()
        let p = Palette.of(self)
        visualBox.layer?.backgroundColor = p.hover.cgColor
        scroll.frame = atBottom ? NSRect(x: 0, y: 1, width: bounds.width, height: bounds.height - 1) : NSRect(x: 1, y: 0, width: bounds.width - 1, height: bounds.height)
        homeScroll.frame = scroll.frame
        layoutHome()
        emptyIcon.frame = NSRect(x: (bounds.width - 32) / 2, y: bounds.height / 2 - 40, width: 32, height: 32)
        empty.frame = NSRect(x: 12, y: bounds.height / 2, width: bounds.width - 24, height: 20)
        empty.textColor = p.textSecondary
        layoutContent()
        placeRich()
    }

    @objc private func scrolled() { placeRich() }

    /// The card the pane sits in clips its content to rounded corners, and a clipped layer drops the page a web view
    /// draws (it is another process's layer). While a web page is shown the card does not clip; its corners are
    /// only a few points and the pane's own bars cover most of them.
    private func clipCard(_ clip: Bool) {
        var up = superview
        while let v = up, !(v is CardView) { up = v.superview }
        (up as? CardView)?.layer?.masksToBounds = clip
    }

    /// A web view (Markdown, HTML, EPUB) draws nothing when it lives inside a scroll view's document, so the rich
    /// preview is a sibling of the scroll view: it is put where the picture's box is, and follows it as the pane scrolls.
    private func placeRich() {
        guard let r = rich, !r.isHidden else { return }
        let frame = convert(visualBox.bounds, from: visualBox)
        if r.frame != frame { r.frame = frame }
    }

    /// `p_3 gap_3`: the picture 232 high (taller while editing), the strip of edit buttons, the
    /// name, then the property rows and the comment.
    private func layoutContent() {
        let details = AppSettings.previewDetails
        nameLabel.isHidden = !details
        rows.isHidden = !details
        let comment = details && shown != nil && commentField != nil
        commentKey.isHidden = !comment
        commentField?.isHidden = !comment
        if !details {
            // only the picture (or the editor), as large as the pane, with the edit strip under it
            let w = scroll.contentSize.width, h = scroll.contentSize.height
            let barH = actionBar.fit(width: w - 24)
            let gap: CGFloat = barH > 0 ? 8 : 0
            visualBox.frame = NSRect(x: 12, y: 12, width: w - 24, height: max(h - 24 - barH - gap, 60))
            fitVisual()
            actionBar.frame.origin = NSPoint(x: 12, y: visualBox.frame.maxY + gap)
            content.frame = NSRect(x: 0, y: 0, width: w, height: h)
            return
        }
        if atBottom { return layoutWide() }
        let w = scroll.contentSize.width
        let inner = w - 24
        var y: CGFloat = 12
        // a project folder gives its room to the project card, which comes right under the name
        let visualH: CGFloat = editor == nil && !richActive ? (projectCard.isActive ? 112 : 232) : max(232, scroll.contentSize.height - 24 - 90)
        visualBox.frame = NSRect(x: 12, y: y, width: inner, height: visualH)
        fitVisual()
        y += visualH + 12
        let barH = actionBar.fit(width: inner)
        if barH > 0 {
            actionBar.frame.origin = NSPoint(x: 12, y: y)
            y += barH + 12
        }
        nameLabel.preferredMaxLayoutWidth = inner
        let nh = nameLabel.sizeThatFits(NSSize(width: inner, height: 200)).height
        nameLabel.frame = NSRect(x: 12, y: y, width: inner, height: nh)
        y += nh + 12
        y += layoutProject(x: 12, y: y, width: inner)
        let rh = layoutRows(width: inner)
        rows.frame = NSRect(x: 12, y: y, width: inner, height: rh)
        y += rh + 12
        y += layoutComment(x: 12, y: y, width: inner)
        content.frame = NSRect(x: 0, y: 0, width: w, height: max(y, scroll.contentSize.height))
    }

    private func layoutWide() {
        let w = scroll.contentSize.width, h = scroll.contentSize.height
        let side = min(h - 24, 320, w * 0.4)
        visualBox.frame = NSRect(x: 12, y: 12, width: side, height: side)
        fitVisual()
        let x = 12 + side + 16, inner = w - x - 12
        nameLabel.preferredMaxLayoutWidth = inner
        let nh = nameLabel.sizeThatFits(NSSize(width: inner, height: 200)).height
        nameLabel.frame = NSRect(x: x, y: 12, width: inner, height: nh)
        var y = 12 + nh + 10
        let barH = actionBar.fit(width: inner)
        if barH > 0 {
            actionBar.frame.origin = NSPoint(x: x, y: y)
            y += barH + 10
        }
        let rh = layoutRows(width: inner)
        rows.frame = NSRect(x: x, y: y, width: inner, height: rh)
        y += rh + 10
        y += layoutComment(x: x, y: y, width: inner)
        y += layoutProject(x: x, y: y, width: inner)
        content.frame = NSRect(x: 0, y: 0, width: w, height: max(y + 2, side + 24, h))
    }

    /// Fits the picture, the icon and the editor to the picture's box.
    private func fitVisual() {
        let size = visualBox.bounds.size
        quickLook?.frame = visualBox.bounds
        editor?.frame = visualBox.bounds
        iconView.frame = NSRect(x: (size.width - 96) / 2, y: (size.height - 96) / 2, width: 96, height: 96)
    }

    /// The project card under a selected folder's rows; returns the height taken with the gap after it.
    private func layoutProject(x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let h = projectCard.fit(width: width)
        projectCard.frame = NSRect(x: x, y: y, width: width, height: h)
        return h > 0 ? h + 12 : 0
    }

    /// The card that is showing (development hooks).
    var projectCardForDemo: ProjectCardView? { projectHome.isActive ? projectHome : projectCard.isActive ? projectCard : nil }

    /// The card for the open folder, filling the pane while nothing is selected.
    private func layoutHome() {
        guard !homeScroll.isHidden else { return }
        let w = homeScroll.contentSize.width - 24
        let h = projectHome.fit(width: w)
        projectHome.frame = NSRect(x: 12, y: 12, width: w, height: h)
        homeContent.frame = NSRect(x: 0, y: 0, width: homeScroll.contentSize.width, height: max(h + 24, homeScroll.contentSize.height))
    }

    /// Nothing is selected: the open folder's card instead of the prompt, when the folder is a project.
    private func updateHome() {
        projectHome.show(shown == nil ? contextFolder : nil)
        homeCardChanged()
    }

    private func homeCardChanged() {
        let on = shown == nil && projectHome.isActive
        homeScroll.isHidden = !on
        empty.isHidden = on || shown != nil
        emptyIcon.isHidden = on || shown != nil
        needsLayout = true
    }

    /// The "Comments" key and its field, like a property row; returns the height taken (with
    /// the gap after it), 0 when there is no field.
    private func layoutComment(x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        guard let field = commentField, !field.isHidden else { return 0 }
        let fw = width - 100
        field.preferredMaxLayoutWidth = fw - 8
        let fh = max(field.sizeThatFits(NSSize(width: fw, height: 400)).height, 22)
        commentKey.frame = NSRect(x: x, y: y + 3, width: 92, height: 16)
        field.frame = NSRect(x: x + 100, y: y, width: fw, height: fh)
        return fh + 12
    }

    /// Key 92 wide in the secondary colour, the value beside it (`prop_row`).
    private func layoutRows(width: CGFloat) -> CGFloat {
        var y: CGFloat = 0
        for pair in rows.subviews.chunked(2) {
            guard pair.count == 2, let key = pair[0] as? NSTextField, let value = pair[1] as? NSTextField else { continue }
            let vw = width - 92 - 8
            value.preferredMaxLayoutWidth = vw
            let h = max(value.sizeThatFits(NSSize(width: vw, height: 400)).height, 16)
            key.frame = NSRect(x: 0, y: y, width: 92, height: 16)
            value.frame = NSRect(x: 100, y: y, width: vw, height: h)
            y += h + 6
        }
        return max(y - 6, 0)
    }

    // MARK: what it shows

    /// Shows `url` (the focused item), or the empty prompt for nil. While a text file is being
    /// edited, a different item is shown only once its changes are saved or let go.
    func show(_ url: URL?) {
        guard url != shown || url == nil else { return }
        if editor != nil, url != shown {
            if leaving { pending = url; return }
            if editor?.isDirty == true { return askToLeave(for: url) }
            endEditing()
        }
        commentField?.commit()
        rememberPlace()
        shown = url
        generation += 1
        let none = url == nil
        clipCard(true)
        scroll.isHidden = none
        empty.isHidden = !none
        emptyIcon.isHidden = !none
        actionBar.set(.hidden)
        actionBar.setSummary(.none)
        guard let url else {
            quickLook?.previewItem = nil
            rich?.clear()
            rich?.isHidden = true
            projectCard.show(nil)
            updateHome()
            return
        }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        let folder = values?.isDirectory == true && values?.isPackage != true
        projectCard.show(folder && AppSettings.previewDetails ? url : nil)
        updateHome()
        nameLabel.stringValue = FileManager.default.displayName(atPath: url.path)

        if folder {
            quickLook?.isHidden = true
            rich?.clear()
            rich?.isHidden = true
            iconView.isHidden = false
            iconView.image = NSWorkspace.shared.icon(forFile: url.path)
        } else if let kind = RichPreview.kind(of: url) {
            showRich(url, kind)
        } else {
            rich?.clear()
            rich?.isHidden = true
            if quickLook == nil, let q = QLPreviewView(frame: visualBox.bounds, style: .compact) {
                q.autostarts = false
                q.shouldCloseWithWindow = false
                visualBox.addSubview(q)
                quickLook = q
            }
            quickLook?.isHidden = false
            iconView.isHidden = true
            quickLook?.previewItem = url as NSURL
            if let r = Self.resume, r.url == url { putBack(at: r.at, gen: generation, tries: 20) }
        }
        if let field = commentField {
            field.show(url)
        } else {
            let field = CommentField(url: url)
            field.onResize = { [weak self] in self?.needsLayout = true }
            content.addSubview(field)
            commentField = field
        }
        commentField?.isEnabled = FileManager.default.isWritableFile(atPath: url.path)
        loadProperties(url, folder: folder)
        if !folder {
            offerEditing(url)
            if Summarizer.canSummarise(url) { actionBar.setSummary(.available) }
        }
        needsLayout = true
    }

    /// The rich preview of `url` in the picture's place; Quick Look takes over if the file isn't what its name says.
    private func showRich(_ url: URL, _ kind: RichKind) {
        if rich == nil {
            let r = RichPreviewView(frame: convert(visualBox.bounds, from: visualBox))
            addSubview(r, positioned: .above, relativeTo: scroll)
            rich = r
            clipsToBounds = true
        }
        quickLook?.previewItem = nil
        quickLook?.isHidden = true
        iconView.isHidden = true
        rich?.isHidden = false
        switch kind {
        case .markdown, .html, .epub: clipCard(false)
        default: clipCard(true)
        }
        placeRich()
        rich?.onUnsupported = { [weak self] in self?.fallBackToQuickLook(url) }
        rich?.show(url, kind: kind)
    }

    private func fallBackToQuickLook(_ url: URL) {
        guard shown == url, editor == nil else { return }
        clipCard(true)
        rich?.clear()
        rich?.isHidden = true
        if quickLook == nil, let q = QLPreviewView(frame: visualBox.bounds, style: .compact) {
            q.autostarts = false
            q.shouldCloseWithWindow = false
            visualBox.addSubview(q)
            quickLook = q
        }
        quickLook?.isHidden = false
        quickLook?.previewItem = url as NSURL
        needsLayout = true
    }

    private func loadProperties(_ url: URL, folder: Bool) {
        setProperties(Self.quickProperties(url, folder: folder))
        // the slow ones (folder contents, picture size, duration) come when they are known
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async {
            let more = Self.slowProperties(url, folder: folder)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard gen == self.generation, !more.isEmpty else { return }
                    self.setProperties(self.properties + more)
                }
            }
        }
    }

    /// Quick Look's player, when the shown item is a sound or a video it has loaded.
    private var player: AVPlayer? {
        func find(_ v: NSView) -> AVPlayerView? {
            if let p = v as? AVPlayerView { return p }
            for s in v.subviews { if let p = find(s) { return p } }
            return nil
        }
        return quickLook.flatMap(find)?.player
    }

    /// Before the pane shows something else: where the shown file's playback stopped. One that
    /// had hardly begun or was at its end starts over next time (preview.rs `left_at`).
    private func rememberPlace() {
        guard let url = shown, let p = player, let item = p.currentItem else { return }
        let at = p.currentTime().seconds, length = item.duration.seconds
        let edge = 2.0
        if length.isFinite, length > 0, at >= edge, at < length - edge {
            Self.resume = (url, at)
        } else if Self.resume?.url == url {
            Self.resume = nil
        }
        p.pause()
    }

    /// Puts the newly shown file's player at `at` once Quick Look has made it.
    private func putBack(at: Double, gen: Int, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen, tries > 0 else { return }
                guard let p = self.player, p.currentItem?.status == .readyToPlay else {
                    return self.putBack(at: at, gen: gen, tries: tries - 1)
                }
                p.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    /// Forgets what it showed, so the next `show` reads it again (the file changed).
    func reload() {
        guard editor == nil else { return }
        let u = shown
        shown = nil
        show(u)
    }

    // MARK: quick edit

    /// Whether the pane has edits that are not saved.
    var hasUnsavedEdits: Bool { editor?.isDirty == true }

    /// Before the app quits or a window closes: true when no pane holds unsaved edits, or the
    /// user chose to lose them.
    static func confirmDiscardingEdits(in window: NSWindow? = nil) -> Bool {
        guard let pane = all.allObjects.first(where: { $0.hasUnsavedEdits && (window == nil || $0.window === window || $0.window == nil) }),
            let name = pane.shown.map({ FileManager.default.displayName(atPath: $0.path) })
        else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "“\(name)” has changes that aren’t saved.")
        alert.informativeText = String(localized: "They will be lost if you go on.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Discard Changes"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// For a file that is not a folder: Edit when it is text that can be written, else why not.
    private func offerEditing(_ url: URL) {
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async {
            let a = TextFile.availability(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard gen == self.generation, self.editor == nil else { return }
                    switch a {
                    case .notText: self.actionBar.set(.hidden)
                    case .blocked(let why): self.actionBar.set(.blocked(why))
                    case .editable: self.actionBar.set(.canEdit)
                    }
                    self.needsLayout = true
                }
            }
        }
    }

    /// Proportional type for prose, monospaced for code, data and everything unknown.
    private static func wantsMonospace(_ url: URL) -> Bool {
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else { return true }
        let prose: [UTType] = [.plainText, .utf8PlainText, .utf16PlainText, .rtf]
        return !(prose.contains(type) || type.identifier == "net.daringfireball.markdown")
    }

    /// Edit: reads the file (off the main thread) and puts the editor over the picture.
    private func beginEditing() {
        guard let url = shown, editor == nil else { return }
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try TextFile.load(url) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard gen == self.generation, self.editor == nil else { return }
                    switch result {
                    case .success(let file): self.startEditor(file, url)
                    case .failure(let error): self.actionBar.set(.blocked(error.localizedDescription))
                    }
                    self.needsLayout = true
                }
            }
        }
    }

    /// Development aid (RF_DEMO_EDIT): presses Edit, and RF_DEMO_COMMENT types that comment.
    func demoEdit() {
        if let text = ProcessInfo.processInfo.environment["RF_DEMO_COMMENT"], let field = commentField {
            field.stringValue = text
            field.commit()
        }
        beginEditing()
        if let text = ProcessInfo.processInfo.environment["RF_DEMO_EDIT_APPEND"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.demoAppend(text) }
        }
    }

    /// Summarise: the document's text is read and summarised off the main thread; the answer shows under the picture.
    func summarise() {
        guard let url = shown else { return }
        let gen = generation
        actionBar.setSummary(.working)
        needsLayout = true
        Task { @MainActor [weak self] in
            let result = await Summarizer.summarise(url)
            guard let self, gen == self.generation else { return }
            if let result { self.actionBar.setSummary(.result(result.text, byModel: result.byModel)) } else {
                self.actionBar.setSummary(.result(String(localized: "There is not enough text in this file to summarise."), byModel: false))
            }
            self.needsLayout = true
        }
    }

    /// Development aid (RF_DEMO_RICH): presses things in the rich preview.
    func demoRich(_ spec: String) {
        if spec == "summarise" { summarise() } else { rich?.demo(spec) }
    }

    /// Development aid (RF_DEMO_EDIT_APPEND): types `text` at the end of what is being edited.
    func demoAppend(_ text: String) { editor?.demoAppend(text) }

    private func startEditor(_ file: TextFile, _ url: URL) {
        let e = PreviewTextEditor(frame: visualBox.bounds)
        e.load(file.text, monospaced: Self.wantsMonospace(url))
        e.onChange = { [weak self] in self?.editChanged() }
        e.onSave = { [weak self] in self?.saveEdits() }
        visualBox.addSubview(e)
        editor = e
        editFile = file
        editRef = FileIdentity(path: url.path)
        quickLook?.isHidden = true
        rich?.isHidden = true
        iconView.isHidden = true
        editChanged()
        needsLayout = true
        layoutSubtreeIfNeeded()
        e.focus()
    }

    private func editChanged() {
        guard let e = editor, let f = editFile else { return }
        var info = f.encodingName + " · " + f.newline.name
        if f.mixedNewlines { info += " · " + String(localized: "mixed line endings become \(f.newline.name)") }
        let state = PreviewActionBar.State.editing(info: info, dirty: e.isDirty)
        // each keystroke comes here: the strip is laid out again only when it says something new
        guard actionBar.state != state else { return }
        actionBar.set(state)
        needsLayout = true
    }

    private func fail(_ error: Error) {
        if let window { NSAlert(error: error).beginSheetModal(for: window) } else { NSAlert(error: error).runModal() }
    }

    /// A question on the pane's window: `buttons` in order, `answer` gets the index of the one pressed.
    private func ask(_ message: String, _ info: String, _ buttons: [String], _ answer: @escaping @MainActor (Int) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        buttons.forEach { alert.addButton(withTitle: $0) }
        let done: (NSApplication.ModalResponse) -> Void = { r in
            MainActor.assumeIsolated { answer(r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue) }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: done) } else { done(alert.runModal()) }
    }

    /// Save (⌘S): writes the file in its own encoding and line endings; the editor stays open.
    /// The file may have been renamed since it was opened (the text goes to it under its new name),
    /// thrown away (it comes back only if asked to), or changed by someone else (overwrite or
    /// reload). `done` is told whether the text is on disk.
    private func saveEdits(_ done: @escaping @MainActor (Bool) -> Void = { _ in }) {
        guard let e = editor, let file = editFile, let original = shown, e.isDirty else { return done(true) }
        guard !saving else { return done(false) }
        let fm = FileManager.default
        let name = fm.displayName(atPath: original.path)
        var place = TextFile.currentLocation(of: editRef)
        if place == nil, fm.fileExists(atPath: original.path), !TextFile.isInTrash(original) { place = original }
        guard let target = place else {
            ask(String(localized: "“\(name)” is no longer there."),
                String(localized: "It was moved to the Trash or deleted. Save the text as a new file in the same place?"),
                [String(localized: "Save as New File"), String(localized: "Cancel")]) { [weak self] answer in
                    if answer == 0 { self?.write(file, from: e, to: original, done) } else { done(false) }
                }
            return
        }
        guard TextFile.stamp(of: target) == file.stamp else {
            ask(String(localized: "“\(name)” was changed by another app."),
                String(localized: "Saving would replace those changes with yours. Reload reads the file again and drops your changes."),
                [String(localized: "Overwrite"), String(localized: "Reload"), String(localized: "Cancel")]) { [weak self] answer in
                    switch answer {
                    case 0: self?.write(file, from: e, to: target, done)
                    case 1:
                        self?.revertEdits()
                        done(false)
                    default: done(false)
                    }
                }
            return
        }
        write(file, from: e, to: target, done)
    }

    /// Writes what `e` holds to `target` off the main thread.
    private func write(_ file: TextFile, from e: PreviewTextEditor, to target: URL, _ done: @escaping @MainActor (Bool) -> Void) {
        saving = true
        let text = e.text, revision = e.revision
        DispatchQueue.global(qos: .userInitiated).async {
            var saved = file
            let result = Result { try saved.save(text, to: target) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.saving = false
                    if case .failure(let error) = result {
                        self.fail(error)
                        return done(false)
                    }
                    guard self.editor === e else { return done(true) }
                    self.editFile = saved
                    // the new file has a new identity: follow that one from now on
                    self.editRef = FileIdentity(path: target.path)
                    e.markSaved(revision: revision)
                    if target == self.shown {
                        self.quickLook?.refreshPreviewItem()
                        self.loadProperties(target, folder: false)
                    }
                    done(true)
                }
            }
        }
    }

    /// Revert: the changes go, the file is read again.
    private func revertEdits() {
        // a save in flight would be marked as covering text that is gone
        guard !saving, let e = editor, let url = TextFile.currentLocation(of: editRef) ?? shown else { return }
        do {
            let file = try TextFile.load(url)
            editFile = file
            editRef = FileIdentity(path: url.path)
            e.load(file.text, monospaced: Self.wantsMonospace(url))
            editChanged()
            e.focus()
        } catch { fail(error) }
    }

    /// Done: back to the picture, after asking when there are unsaved changes.
    private func finishEditing() {
        if editor?.isDirty == true { return askToLeave(for: shown) }
        endEditing()
    }

    private func endEditing() {
        guard let e = editor else { return }
        e.removeFromSuperview()
        editor = nil
        editFile = nil
        editRef = nil
        if let url = shown {
            if let kind = RichPreview.kind(of: url) {
                showRich(url, kind)
            } else {
                quickLook?.isHidden = false
                quickLook?.refreshPreviewItem()
            }
            actionBar.set(.canEdit)
            window?.makeFirstResponder(nil)
        }
        needsLayout = true
    }

    /// Unsaved changes with another item (or nothing) about to be shown, or Done pressed
    /// (`target` is the shown file then): Save, Don't Save or Cancel.
    private func askToLeave(for target: URL?) {
        guard let name = shown.map({ FileManager.default.displayName(atPath: $0.path) }) else { return }
        let stayingHere = target == shown
        leaving = true
        pending = stayingHere ? nil : target
        ask(String(localized: "Save the changes to “\(name)”?"), String(localized: "Your changes will be lost if you don’t save them."),
            [String(localized: "Save"), String(localized: "Don’t Save"), String(localized: "Cancel")]) { [weak self] answer in
                guard let self else { return }
                // whatever is chosen, the item that was waiting is shown only once it is settled
                @MainActor func settle(_ leave: Bool) {
                    self.leaving = false
                    let next = self.pending
                    self.pending = nil
                    guard leave else { return self.stay() }
                    self.endEditing()
                    if !stayingHere { self.show(next) }
                }
                switch answer {
                case 0: self.saveEdits { settle($0) }
                case 1: settle(true)
                default: settle(false)
                }
            }
    }

    /// Stays on the edited file: the list is asked to select it again.
    private func stay() { if let u = shown { onStay?(u) } }

    private func setProperties(_ list: [(String, String)]) {
        properties = list
        rows.subviews.forEach { $0.removeFromSuperview() }
        let p = Palette.of(self)
        for (k, v) in list {
            let key = NSTextField(labelWithString: k)
            key.font = Metrics.textXs
            key.textColor = p.textSecondary
            key.lineBreakMode = .byTruncatingTail
            let value = NSTextField(wrappingLabelWithString: v)
            value.font = Metrics.textXs
            value.textColor = p.text
            value.isSelectable = true
            rows.addSubview(key)
            rows.addSubview(value)
        }
        needsLayout = true
    }

    // MARK: properties

    private static let keys: Set<URLResourceKey> = [
        .localizedTypeDescriptionKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey,
        .contentAccessDateKey, .isHiddenKey, .isWritableKey,
    ]

    private static func when(_ d: Date?) -> String? {
        guard let d else { return nil }
        return ItemDisplay.date(Int64(d.timeIntervalSince1970 * 1000), style: AppSettings.dateStyle)
    }

    nonisolated private static func quickPropertiesRaw(_ url: URL) -> URLResourceValues? { try? url.resourceValues(forKeys: keys) }

    /// The box shown when the pointer rests on an item (Explorer's info tip, folder_view.rs
    /// `item_tooltip_text`): its name, then type, size, dates and a picture's dimensions.
    static func hoverDetails(_ url: URL, folder: Bool) -> String {
        let v = quickPropertiesRaw(url)
        var lines = [FileManager.default.displayName(atPath: url.path)]
        func add(_ k: String, _ value: String?) { if let value, !value.isEmpty { lines.append("\(k): \(value)") } }
        add(String(localized: "Type"), v?.localizedTypeDescription ?? (folder ? String(localized: "Folder") : nil))
        if !folder { add(String(localized: "Size"), v?.fileSize.map { formatSize(bytes: UInt64($0)) }) }
        if !folder, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
            let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        {
            add(String(localized: "Dimensions"), "\(w) × \(h)")
        }
        add(String(localized: "Modified"), when(v?.contentModificationDate))
        add(String(localized: "Created"), when(v?.creationDate))
        return lines.joined(separator: "\n")
    }

    private static func quickProperties(_ url: URL, folder: Bool) -> [(String, String)] {
        let v = quickPropertiesRaw(url)
        var out: [(String, String)] = []
        out.append((String(localized: "Type"), v?.localizedTypeDescription ?? (folder ? String(localized: "Folder") : "")))
        if !folder, let s = v?.fileSize { out.append((String(localized: "Size"), formatSize(bytes: UInt64(s)))) }
        if let m = when(v?.contentModificationDate) { out.append((String(localized: "Modified"), m)) }
        if let c = when(v?.creationDate) { out.append((String(localized: "Created"), c)) }
        if let a = when(v?.contentAccessDate) { out.append((String(localized: "Accessed"), a)) }
        // zero-width spaces after each "/" let long paths wrap at folder boundaries
        out.append((String(localized: "Location"), url.deletingLastPathComponent().path.replacingOccurrences(of: "/", with: "/\u{200B}")))
        var attrs: [String] = []
        if v?.isHidden == true { attrs.append(String(localized: "Hidden")) }
        if v?.isWritable == false { attrs.append(String(localized: "Read only")) }
        if !attrs.isEmpty { out.append((String(localized: "Attributes"), attrs.joined(separator: ", "))) }
        return out
    }

    /// Read off the main thread: a folder's contents and size; a picture's dimensions; a
    /// recording's length; Finder tags.
    nonisolated private static func slowProperties(_ url: URL, folder: Bool) -> [(String, String)] {
        var out: [(String, String)] = []
        if folder {
            let n = (try? FileManager.default.contentsOfDirectory(atPath: url.path).count) ?? 0
            out.append((String(localized: "Contains"), n == 1 ? String(localized: "1 item") : String(localized: "\(n) items")))
            // a folder at the root of a disk (Users, System, Applications…) is most of the disk:
            // its size waits for "Calculate size", as in the list (issue 324)
            let parent = url.deletingLastPathComponent()
            let atRoot = parent.path == "/" || ((try? parent.resourceValues(forKeys: [.isVolumeKey]).isVolume) ?? false)
            let isVolume = (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) ?? false
            if !atRoot && !isVolume {
                out.append((String(localized: "Size"), formatSize(bytes: folderSize(path: url.path))))
            }
        } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
            let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        {
            out.append((String(localized: "Dimensions"), "\(w) × \(h)"))
            if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any], let taken = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                out.append((String(localized: "Taken"), taken))
            }
            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any], let model = tiff[kCGImagePropertyTIFFModel] as? String {
                out.append((String(localized: "Camera"), model))
            }
        } else {
            let asset = AVURLAsset(url: url)
            let semaphore = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var seconds: Double = 0
            Task.detached {
                if let d = try? await asset.load(.duration), d.isNumeric { seconds = d.seconds }
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + 2)
            if seconds > 0 {
                let s = Int(seconds.rounded())
                let text = s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
                out.append((String(localized: "Length"), text))
            }
        }
        if let tags = try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames, !tags.isEmpty {
            out.append((String(localized: "Tags"), tags.joined(separator: ", ")))
        }
        return out
    }
}

/// The pane's left edge: drag to resize (the pane grows to the left).
@MainActor
final class PreviewResizeHandle: FlippedView {
    var onDrag: ((CGFloat) -> Void)?
    var currentWidth: () -> CGFloat = { PreviewPane.defaultWidth }
    private var start: (x: CGFloat, width: CGFloat)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) { start = (event.locationInWindow.x, currentWidth()) }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        onDrag?(min(max(start.width - (event.locationInWindow.x - start.x), PreviewPane.minWidth), PreviewPane.maxWidth))
    }

    override func mouseUp(with event: NSEvent) { start = nil }
}

extension Array {
    func chunked(_ n: Int) -> [[Element]] {
        stride(from: 0, to: count, by: n).map { Array(self[$0..<Swift.min($0 + n, count)]) }
    }
}
