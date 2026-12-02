import AppKit
import QuickLookThumbnailing

/// The Gallery layout (the sixth one): the selected item large above, and the folder's items as a
/// strip of thumbnails below. The strip is the grid's own collection view, laid out in one row
/// (see `FileListController.layoutCard`), so selecting, dragging, menus and keys work as in the
/// other layouts; this view is only the big picture and the line of facts under it.
/// Idea from Strata Files' gallery view (MIT), written for rustyfiles' own view stack.
@MainActor
final class GalleryPreview: FlippedView {
    private let picture = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let facts = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: String(localized: "Nothing selected"))
    /// The item shown now (nil: nothing selected).
    private(set) var url: URL?
    /// Counts the pictures asked for: a thumbnail that arrives for an item left since is dropped.
    private var ticket = 0
    /// The picture being made; asked to stop when another item is shown (a key held down must not queue renders).
    private var pending: QLThumbnailGenerator.Request?

    override init(frame: NSRect) {
        super.init(frame: frame)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.imageAlignment = .alignCenter
        title.font = Metrics.textSmMedium
        title.alignment = .center
        title.lineBreakMode = .byTruncatingMiddle
        facts.font = Metrics.textXs
        facts.alignment = .center
        facts.lineBreakMode = .byTruncatingTail
        empty.font = Metrics.textSm
        empty.alignment = .center
        [picture, title, facts, empty].forEach(addSubview)
        empty.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A click on the picture opens the item, as a double click in the strip does.
    var onOpen: (() -> Void)?

    override func mouseUp(with event: NSEvent) {
        if event.clickCount == 2, picture.frame.contains(convert(event.locationInWindow, from: nil)) { onOpen?() }
    }

    /// Shows `url` (with `name` and the line of `facts` under it), or nothing.
    func show(_ url: URL?, name: String = "", facts text: String = "") {
        guard url != self.url || title.stringValue != name else {
            facts.stringValue = text
            return
        }
        self.url = url
        ticket += 1
        if let pending { QLThumbnailGenerator.shared.cancel(pending) }
        pending = nil
        title.stringValue = name
        facts.stringValue = text
        empty.isHidden = url != nil
        picture.isHidden = url == nil
        title.isHidden = url == nil
        facts.isHidden = url == nil
        needsLayout = true
        guard let url else { return }
        // the icon at once, the picture when Quick Look has made it
        picture.image = NSWorkspace.shared.icon(forFile: url.path)
        // asked for large: the view may not be laid out yet, and the picture is shown as big as the window allows
        let side = max(min(picture.bounds.width, picture.bounds.height), 640)
        let scale = window?.backingScaleFactor ?? 2
        let mine = ticket
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: scale, representationTypes: .all)
        pending = request
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] rep, _ in
            guard let cg = rep?.cgImage else { return }
            let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale))
            Task { @MainActor in
                guard let self, self.ticket == mine else { return }
                self.picture.image = image
            }
        }
    }

    override func layout() {
        super.layout()
        let captionH: CGFloat = 40
        let pad: CGFloat = 20
        picture.frame = NSRect(x: pad, y: pad, width: max(bounds.width - 2 * pad, 0), height: max(bounds.height - 2 * pad - captionH, 0))
        title.frame = NSRect(x: pad, y: bounds.height - captionH - 4, width: max(bounds.width - 2 * pad, 0), height: 20)
        facts.frame = NSRect(x: pad, y: bounds.height - captionH + 16, width: max(bounds.width - 2 * pad, 0), height: 16)
        empty.frame = NSRect(x: pad, y: bounds.midY - 10, width: max(bounds.width - 2 * pad, 0), height: 20)
        let p = Palette.of(self)
        title.textColor = p.text
        facts.textColor = p.textSecondary
        empty.textColor = p.textTertiary
    }

    override func viewDidChangeEffectiveAppearance() { needsLayout = true }
}

/// The Gallery's keys. Left and up go to the item before, right and down to the one after; Home and
/// End to the first and the last. Pure, so the self-test can check the stepping.
enum GalleryStep {
    /// The row to move to from `row` (nil: no row yet) for a key, out of `count` rows; nil when the key
    /// is not one of the Gallery's or there is nothing to move to.
    static func target(from row: Int?, key: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let last = count - 1
        switch key {
        case NSLeftArrowFunctionKey, NSUpArrowFunctionKey: return row.map { max($0 - 1, 0) } ?? last
        case NSRightArrowFunctionKey, NSDownArrowFunctionKey: return row.map { min($0 + 1, last) } ?? 0
        case NSHomeFunctionKey: return 0
        case NSEndFunctionKey: return last
        default: return nil
        }
    }
}
