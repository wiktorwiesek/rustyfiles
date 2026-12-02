import AppKit
import UniformTypeIdentifiers

/// The text view of the preview pane's quick edit. ⌘S writes the file, wherever the cursor is.
@MainActor
final class EditorTextView: NSTextView {
    var onSave: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Caps Lock changes the flags and the letter's case, not what ⌘S means
        if event.type == .keyDown, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command,
            event.charactersIgnoringModifiers?.lowercased() == "s"
        {
            onSave?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// A scrolling plain-text editor for the pane (ForkLift's "quick edit text files in place"):
/// monospaced for code and data, the system font for prose; no smart quotes or dashes, which
/// would change a file's characters behind the user's back.
@MainActor
final class PreviewTextEditor: NSScrollView, NSTextViewDelegate {
    private let textView = EditorTextView()
    /// Whether the text was edited since it was read or last saved. Set by the edits themselves
    /// (undoing back to the start still counts: asking once too often costs less than losing text).
    private(set) var isDirty = false
    /// Counts the edits, so a save that ran while typing went on knows if it covers them all.
    private(set) var revision = 0
    var onChange: (() -> Void)?
    var onSave: (() -> Void)? { didSet { textView.onSave = onSave } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        hasVerticalScroller = true
        autohidesScrollers = true
        drawsBackground = false
        borderType = .noBorder
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.drawsBackground = false
        textView.delegate = self
        documentView = textView
        setAccessibilityLabel(String(localized: "Text editor"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var text: String { textView.string }

    /// Shows `text` as the file's content, with no changes yet and nothing to undo.
    func load(_ text: String, monospaced: Bool) {
        isDirty = false
        // never back to an earlier number: a save that began before this (a Revert) must not match it
        revision += 1
        textView.font = monospaced ? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) : Metrics.textSm
        textView.textColor = Palette.of(self).text
        textView.insertionPointColor = Palette.of(self).text
        textView.string = text
        typing.removeAllActions()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollToBeginningOfDocument(nil)
    }

    /// What was saved (as of edit number `revision`) is now what is on disk.
    func markSaved(revision saved: Int) {
        if saved == revision { isDirty = false }
        onChange?()
    }

    /// Development aid: types `text` at the end.
    func demoAppend(_ text: String) {
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText(text, replacementRange: textView.selectedRange())
    }

    func focus() { window?.makeFirstResponder(textView) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        textView.textColor = Palette.of(self).text
        textView.insertionPointColor = Palette.of(self).text
    }

    func textDidChange(_ notification: Notification) {
        revision += 1
        isDirty = true
        onChange?()
    }

    /// ⌘Z while typing here undoes typing, not the file operations the window's own manager has.
    private let typing = UndoManager()
    func undoManager(for view: NSTextView) -> UndoManager? { typing }
}

/// The strip under the pane's picture: "Edit" for a text file, a line saying why it can't be
/// edited, or while editing "Revert", "Save" and "Done" with the file's encoding and line
/// endings beneath.
@MainActor
final class PreviewActionBar: FlippedView {
    enum State: Equatable {
        case hidden
        case canEdit
        case blocked(String)
        case editing(info: String, dirty: Bool)
    }

    var onEdit: (() -> Void)?
    var onRevert: (() -> Void)?
    var onSave: (() -> Void)?
    var onDone: (() -> Void)?
    var onSummarise: (() -> Void)?

    /// "Summarise" under the picture of a PDF or document, and what it answered.
    enum Summary: Equatable {
        case none
        case available
        case working
        case result(String, byModel: Bool)
    }

    private(set) var summary: Summary = .none
    private var summarise: ClosureButton!
    private let summaryNote = NSTextField(wrappingLabelWithString: "")

    private(set) var state: State = .hidden
    private var edit: ClosureButton!
    private var revert: ClosureButton!
    private var save: ClosureButton!
    private var done: ClosureButton!
    private let note = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        func make(_ title: String, _ action: @escaping () -> Void) -> ClosureButton {
            let b = ClosureButton(title: title, action: action)
            b.bezelStyle = .push
            b.controlSize = .small
            b.font = Metrics.textXs
            addSubview(b)
            return b
        }
        edit = make(String(localized: "Edit")) { [weak self] in self?.onEdit?() }
        revert = make(String(localized: "Revert")) { [weak self] in self?.onRevert?() }
        save = make(String(localized: "Save")) { [weak self] in self?.onSave?() }
        done = make(String(localized: "Done")) { [weak self] in self?.onDone?() }
        summarise = make(String(localized: "Summarise")) { [weak self] in self?.onSummarise?() }
        summarise.toolTip = String(localized: "A short summary of this document, made on this Mac")
        summaryNote.font = Metrics.textXs
        summaryNote.textColor = .labelColor
        summaryNote.isSelectable = true
        addSubview(summaryNote)
        edit.toolTip = String(localized: "Edit this text file here")
        save.keyEquivalent = ""
        save.toolTip = String(localized: "Write the changes to the file (⌘S)")
        revert.toolTip = String(localized: "Throw the changes away and read the file again")
        done.toolTip = String(localized: "Leave the editor")
        note.font = Metrics.textXs
        note.textColor = .secondaryLabelColor
        note.isSelectable = false
        addSubview(note)
        set(.hidden)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var ready = false

    func set(_ state: State) {
        // typing sets the same state again and again: nothing to redo
        if ready, state == self.state { return }
        ready = true
        self.state = state
        edit.isHidden = state != .canEdit
        var editing = false
        var dirty = false
        switch state {
        case .hidden, .canEdit: note.stringValue = ""
        case .blocked(let why): note.stringValue = why
        case .editing(let info, let d):
            note.stringValue = info + (d ? " · " + String(localized: "Edited") : "")
            editing = true
            dirty = d
        }
        [revert, save, done].forEach { $0.isHidden = !editing }
        summarise.isHidden = summary == .none || summary == .working || editing
        revert.isEnabled = dirty
        save.isEnabled = dirty
        isHidden = state == .hidden && summary == .none
        needsLayout = true
    }

    func setSummary(_ s: Summary) {
        summary = s
        summarise.isHidden = s == .none || s == .working
        if case .result(let text, let byModel) = s {
            let head = byModel ? String(localized: "Summary (Apple Intelligence)") : String(localized: "Key sentences")
            summaryNote.stringValue = head + "\n" + text
        } else if s == .working {
            summaryNote.stringValue = String(localized: "Summarising…")
        } else {
            summaryNote.stringValue = ""
        }
        if case .result = s { summarise.title = String(localized: "Summarise Again") } else { summarise.title = String(localized: "Summarise") }
        isHidden = state == .hidden && summary == .none
        needsLayout = true
    }

    /// Lays the strip out for `width` and returns how high it is (0 when hidden).
    @discardableResult
    func fit(width: CGFloat) -> CGFloat {
        guard state != .hidden || summary != .none else { return 0 }
        var y: CGFloat = 0
        switch state {
        case .canEdit:
            edit.sizeToFit()
            edit.frame = NSRect(x: 0, y: 0, width: max(edit.frame.width, 60), height: 22)
            y = 22
        case .editing:
            var x = width
            for b in [done, save, revert] as [ClosureButton] {
                b.sizeToFit()
                let w = max(b.frame.width, 58)
                x -= w
                b.frame = NSRect(x: x, y: 0, width: w, height: 22)
                x -= 6
            }
            y = 22
        default: break
        }
        if !summarise.isHidden {
            summarise.sizeToFit()
            let x: CGFloat = state == .canEdit ? edit.frame.maxX + 6 : 0
            summarise.frame = NSRect(x: x, y: 0, width: max(summarise.frame.width, 70), height: 22)
            y = 22
        }
        if !summaryNote.stringValue.isEmpty {
            summaryNote.preferredMaxLayoutWidth = width
            let h = summaryNote.sizeThatFits(NSSize(width: width, height: 2000)).height
            summaryNote.frame = NSRect(x: 0, y: y == 0 ? 0 : y + 6, width: width, height: h)
            y = summaryNote.frame.maxY
        } else {
            summaryNote.frame = .zero
        }
        if !note.stringValue.isEmpty {
            note.preferredMaxLayoutWidth = width
            let h = note.sizeThatFits(NSSize(width: width, height: 200)).height
            note.frame = NSRect(x: 0, y: y == 0 ? 0 : y + 4, width: width, height: h)
            y = note.frame.maxY
        } else {
            note.frame = .zero
        }
        frame.size = NSSize(width: width, height: y)
        return y
    }
}
