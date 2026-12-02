import AppKit

/// Source text ready to show: coloured, its long lines cut, and where each line begins (for the line numbers).
struct PreparedCode {
    var text: NSAttributedString
    var lineStarts: [Int]
    var language: CodeLanguage
    var note: String?

    static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    /// Colours `text` and cuts lines longer than the limit; runs off the main thread.
    nonisolated static func make(_ source: String, language: CodeLanguage, note: String?) -> PreparedCode {
        var text = source
        var cutLines = false
        if text.utf8.count > PreviewLimits.lineLength {
            // a minified file is one huge line: lines are cut where they pass the limit
            var out = ""
            out.reserveCapacity(text.utf8.count)
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.utf16.count > PreviewLimits.lineLength {
                    out += line.prefix(PreviewLimits.lineLength) + "…"
                    cutLines = true
                } else { out += line }
                out += "\n"
            }
            if cutLines { text = String(out.dropLast()) }
        }
        let u = text.utf16
        var starts = [0]
        var offset = 0
        for c in u {
            offset += 1
            if c == 10 { starts.append(offset) }
        }
        let attributed = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        for span in SyntaxHighlighter.spans(text, language: language) {
            if let colour = SyntaxHighlighter.colour(span.token) {
                attributed.addAttribute(.foregroundColor, value: colour, range: NSRange(location: span.location, length: span.length))
            }
        }
        var full = note
        if cutLines {
            let count = PreviewLimits.lineLength
            let cut = String(localized: "Lines longer than \(count) characters are cut.")
            full = [note, cut].compactMap { $0 }.joined(separator: " ")
        }
        return PreparedCode(text: attributed, lineStarts: starts, language: language, note: full)
    }
}

/// The line numbers at the left of the code: one number per line of the file, at its first row when a line wraps.
@MainActor
final class LineNumberRuler: NSRulerView {
    var lineStarts: [Int] = [0] {
        didSet {
            ruleThickness = max(34, CGFloat(String(lineStarts.count).count) * 7 + 16)
            needsDisplay = true
        }
    }

    init(scrollView: NSScrollView) {
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = scrollView.documentView
        ruleThickness = 34
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The line a character offset is on (0-based): the last line start at or before it.
    private func line(of offset: Int) -> (index: Int, exact: Bool) {
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return (lo, lineStarts[lo] == offset)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = clientView as? NSTextView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        NSColor.windowBackgroundColor.withAlphaComponent(0.35).setFill()
        bounds.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor]
        let visible = tv.visibleRect
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
        let inset = tv.textContainerInset.height
        lm.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, range, _ in
            let char = lm.characterIndexForGlyph(at: range.location)
            let l = self.line(of: char)
            guard l.exact else { return }
            let s = String(l.index + 1) as NSString
            let size = s.size(withAttributes: attrs)
            let y = fragment.minY + inset - visible.minY + (fragment.height - size.height) / 2
            s.draw(at: NSPoint(x: self.ruleThickness - size.width - 6, y: y), withAttributes: attrs)
        }
    }
}

/// Code or any text as a read-only, coloured, selectable view with line numbers, Find (⌘F), and word wrap.
@MainActor
final class CodePreviewView: FlippedView {
    private let bar = FlippedView()
    private let languageLabel = NSTextField(labelWithString: "")
    private let wrapButton = NSButton(checkboxWithTitle: String(localized: "Wrap"), target: nil, action: nil)
    private let findButton = NSButton()
    private let scroll = NSScrollView()
    private var ruler: LineNumberRuler!
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private static let wrapKey = "previewCodeWrap"
    /// The text view is built by hand: a layout manager is what makes the line numbers possible (TextKit 1).
    private var view: NSTextView!

    override init(frame: NSRect) {
        super.init(frame: frame)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 300, height: 1e7))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layoutManager)
        configure(NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100), textContainer: container))
    }

    private func configure(_ tv: NSTextView) {
        view = tv
        ruler = LineNumberRuler(scrollView: scroll)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.font = PreparedCode.font
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.verticalRulerView = ruler
        ruler.clientView = tv
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        languageLabel.font = Metrics.textXs
        languageLabel.textColor = .secondaryLabelColor
        wrapButton.controlSize = .small
        wrapButton.font = Metrics.textXs
        wrapButton.target = self
        wrapButton.action = #selector(wrapChanged)
        wrapButton.state = UserDefaults.standard.object(forKey: Self.wrapKey) == nil || UserDefaults.standard.bool(forKey: Self.wrapKey) ? .on : .off
        findButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: String(localized: "Find"))
        findButton.bezelStyle = .accessoryBarAction
        findButton.isBordered = false
        findButton.toolTip = String(localized: "Find")
        findButton.target = self
        findButton.action = #selector(showFind)
        noteLabel.font = NSFont.systemFont(ofSize: 10)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.maximumNumberOfLines = 3
        [languageLabel, wrapButton, findButton].forEach(bar.addSubview)
        [bar, scroll, noteLabel].forEach(addSubview)
        applyWrap()
        setAccessibilityLabel(String(localized: "Code preview"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width
        bar.frame = NSRect(x: 0, y: 0, width: w, height: 26)
        languageLabel.sizeToFit()
        languageLabel.frame.origin = NSPoint(x: 8, y: 5)
        findButton.frame = NSRect(x: w - 30, y: 2, width: 24, height: 22)
        wrapButton.sizeToFit()
        wrapButton.frame.origin = NSPoint(x: findButton.frame.minX - wrapButton.frame.width - 4, y: 4)
        let noteH: CGFloat = noteLabel.stringValue.isEmpty ? 0 : min(noteLabel.sizeThatFits(NSSize(width: w - 16, height: 100)).height + 6, 46)
        noteLabel.preferredMaxLayoutWidth = w - 16
        noteLabel.frame = NSRect(x: 8, y: bounds.height - noteH + 2, width: w - 16, height: max(noteH - 4, 0))
        scroll.frame = NSRect(x: 0, y: 26, width: w, height: max(bounds.height - 26 - noteH, 20))
        if wrapButton.state == .on { fitWidth() }
    }

    private func fitWidth() {
        let w = scroll.contentSize.width
        guard w > 0 else { return }
        view.textContainer?.containerSize = NSSize(width: max(w - ruler.ruleThickness, 40), height: 1e7)
    }

    func show(_ code: PreparedCode) {
        view.textStorage?.setAttributedString(code.text)
        ruler.lineStarts = code.lineStarts
        languageLabel.stringValue = code.language.title + " · " + String(localized: "\(PreviewFormat.int(code.lineStarts.count)) lines")
        noteLabel.stringValue = code.note ?? ""
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.scrollToBeginningOfDocument(nil)
        needsLayout = true
    }

    private func applyWrap() {
        let wrap = wrapButton.state == .on
        let container = view.textContainer
        if wrap {
            view.isHorizontallyResizable = false
            container?.widthTracksTextView = true
            scroll.hasHorizontalScroller = false
            fitWidth()
        } else {
            view.isHorizontallyResizable = true
            container?.widthTracksTextView = false
            container?.containerSize = NSSize(width: 1e7, height: 1e7)
            scroll.hasHorizontalScroller = true
        }
        view.needsDisplay = true
    }

    @objc private func wrapChanged() {
        UserDefaults.standard.set(wrapButton.state == .on, forKey: Self.wrapKey)
        applyWrap()
    }

    @objc private func showFind() {
        window?.makeFirstResponder(view)
        let item = NSMenuItem()
        item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        view.performFindPanelAction(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "f" {
            showFind()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    var plainText: String { view.string }
}
