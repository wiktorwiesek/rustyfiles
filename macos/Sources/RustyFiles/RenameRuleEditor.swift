import AppKit

/// One rule of the bulk rename as a card: its kind, its settings, and the buttons that move
/// or remove it. Edits go to `onChange` as they are typed; a change of kind or a move asks the
/// window to build the cards again.
@MainActor
final class RenameRuleEditor: NSObject, NSTextFieldDelegate {
    private(set) var rule: RenameRule
    let view = RenameCardView()
    var onChange: ((RenameRule) -> Void)?
    var onKind: ((RenameRuleKind) -> Void)?
    var onMove: ((Int) -> Void)?
    var onRemove: (() -> Void)?

    private var handlers: [ObjectIdentifier: (NSControl) -> Void] = [:]
    private let note = NSTextField(wrappingLabelWithString: "")
    private let index: Int
    private let count: Int
    private let sample: Date
    /// "Custom…" is the chosen date format (its field shows).
    private var customFormat: Bool

    /// A date of which day and month cannot be mistaken for each other, to show the formats with.
    static let sampleDate: Date = {
        var c = DateComponents()
        c.year = 2026
        c.month = 7
        c.day = 28
        c.hour = 14
        c.minute = 5
        c.second = 9
        return Calendar(identifier: .gregorian).date(from: c) ?? Date()
    }()

    static let dateFormats = ["yyyy-MM-dd", "yyyyMMdd", "dd-MM-yyyy", "dd.MM.yyyy", "yyyy-MM", "yyyy-MM-dd HH.mm.ss", "yyyyMMdd_HHmmss", "yyyy-MM-dd_HH-mm"]

    init(rule: RenameRule, index: Int, count: Int) {
        self.rule = rule
        self.index = index
        self.count = count
        sample = Self.sampleDate
        customFormat = !Self.dateFormats.contains(rule.dateFormat)
        super.init()
        build()
    }

    // MARK: pieces

    private func small<T: NSControl>(_ c: T) -> T {
        c.controlSize = .small
        c.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return c
    }

    private func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        l.textColor = .secondaryLabelColor
        l.setContentHuggingPriority(.required, for: .horizontal)
        l.setContentCompressionResistancePriority(.required, for: .horizontal)
        return l
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = .firstBaseline
        s.spacing = 8
        return s
    }

    private func edit(_ change: (inout RenameRule) -> Void) {
        change(&rule)
        onChange?(rule)
    }

    private func field(_ value: String, _ placeholder: String, width: CGFloat? = nil, _ set: @escaping (inout RenameRule, String) -> Void) -> NSTextField {
        let f = small(NSTextField(string: value))
        f.placeholderString = placeholder
        f.delegate = self
        f.lineBreakMode = .byClipping
        f.cell?.usesSingleLineMode = true
        if let width {
            f.widthAnchor.constraint(equalToConstant: width).isActive = true
        } else {
            f.setContentHuggingPriority(.defaultLow, for: .horizontal)
            f.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        }
        handlers[ObjectIdentifier(f)] = { [unowned self] c in edit { set(&$0, c.stringValue) } }
        return f
    }

    private func number(_ value: Int, _ tip: String, _ set: @escaping (inout RenameRule, Int) -> Void) -> NSTextField {
        let f = field(String(value), "", width: 52) { r, s in set(&r, min(max(Int(s.trimmingCharacters(in: .whitespaces)) ?? 0, -1_000_000_000), 1_000_000_000)) }
        f.toolTip = tip
        f.alignment = .right
        return f
    }

    private func popup<V: Equatable>(_ items: [(String, V)], _ selected: V, _ set: @escaping (inout RenameRule, V) -> Void, then: ((V) -> Void)? = nil) -> NSPopUpButton {
        let p = small(NSPopUpButton(frame: .zero, pullsDown: false))
        p.addItems(withTitles: items.map(\.0))
        if let i = items.firstIndex(where: { $0.1 == selected }) { p.selectItem(at: i) }
        p.setContentHuggingPriority(.required, for: .horizontal)
        p.target = self
        p.action = #selector(controlChanged(_:))
        handlers[ObjectIdentifier(p)] = { [unowned self] c in
            guard let i = (c as? NSPopUpButton)?.indexOfSelectedItem, items.indices.contains(i) else { return }
            edit { set(&$0, items[i].1) }
            then?(items[i].1)
        }
        return p
    }

    private func check(_ title: String, _ on: Bool, _ set: @escaping (inout RenameRule, Bool) -> Void) -> NSButton {
        let b = small(NSButton(checkboxWithTitle: title, target: self, action: #selector(controlChanged(_:))))
        b.state = on ? .on : .off
        handlers[ObjectIdentifier(b)] = { [unowned self] c in edit { set(&$0, c.integerValue == 1) } }
        return b
    }

    @objc private func controlChanged(_ sender: NSControl) { handlers[ObjectIdentifier(sender)]?(sender) }

    func controlTextDidChange(_ obj: Notification) {
        if let f = obj.object as? NSTextField { handlers[ObjectIdentifier(f)]?(f) }
    }

    // MARK: shared groups

    private func targetPopup(_ items: [(String, RenameTarget)]) -> [NSView] {
        [label(String(localized: "Applies to")), popup(items, rule.target) { $0.target = $1 }]
    }

    private static let nameExtBoth: [(String, RenameTarget)] = [
        (String(localized: "Name"), .name), (String(localized: "Extension"), .ext), (String(localized: "Name and extension"), .both),
    ]

    /// "At the beginning / at the end / at position N", and the separator when asked for.
    private func positionRow(separator: Bool) -> NSStackView {
        let n = number(rule.offset, String(localized: "Number of characters before it, counted from the start or from the end")) { $0.offset = $1 }
        n.isHidden = !(rule.position == .fromStart || rule.position == .fromEnd)
        let pos = popup(
            [
                (String(localized: "At the beginning"), RenamePosition.start), (String(localized: "At the end"), .end),
                (String(localized: "At position (from the start)"), .fromStart), (String(localized: "At position (from the end)"), .fromEnd),
            ], rule.position, { $0.position = $1 },
            then: { n.isHidden = !($0 == .fromStart || $0 == .fromEnd) })
        var views: [NSView] = [label(String(localized: "Position")), pos, n]
        if separator {
            views += [label(String(localized: "Separator")), field(rule.separator, "", width: 48) { $0.separator = $1 }]
        }
        return row(views)
    }

    /// The date format: a few ready ones with today's look, or "Custom…" with a field for the pattern (yyyy, MM, dd, HH, mm, ss).
    private func formatViews() -> (label: NSView, popup: NSView, custom: NSTextField) {
        let custom = small(NSTextField(string: rule.dateFormat))
        custom.placeholderString = "yyyy-MM-dd"
        custom.delegate = self
        custom.widthAnchor.constraint(equalToConstant: 150).isActive = true
        custom.toolTip = String(localized: "Pattern: yyyy year, MM month, dd day, HH hour, mm minute, ss second")
        handlers[ObjectIdentifier(custom)] = { [unowned self] c in edit { $0.dateFormat = c.stringValue } }
        let isCustom = customFormat
        custom.isHidden = !isCustom
        let ctx = RenameContext(now: sample, timeZone: .current, locale: .current)
        var items: [(String, String?)] = Self.dateFormats.map { f in (RenameEngine.formatter(f, ctx).string(from: sample), f) }
        items.append((String(localized: "Custom…"), nil))
        let p = small(NSPopUpButton(frame: .zero, pullsDown: false))
        p.addItems(withTitles: items.map(\.0))
        p.selectItem(at: isCustom ? items.count - 1 : (Self.dateFormats.firstIndex(of: rule.dateFormat) ?? 0))
        p.setContentHuggingPriority(.required, for: .horizontal)
        p.target = self
        p.action = #selector(controlChanged(_:))
        handlers[ObjectIdentifier(p)] = { [unowned self] c in
            guard let i = (c as? NSPopUpButton)?.indexOfSelectedItem, items.indices.contains(i) else { return }
            customFormat = items[i].1 == nil
            if let f = items[i].1 {
                custom.isHidden = true
                edit { $0.dateFormat = f }
            } else {
                custom.isHidden = false
                custom.window?.makeFirstResponder(custom)
            }
        }
        return (label(String(localized: "Format")), p, custom)
    }

    // MARK: building

    private func build() {
        let kind = small(NSPopUpButton(frame: .zero, pullsDown: false))
        kind.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        for k in RenameRuleKind.allCases { kind.addItem(withTitle: k.title) }
        kind.selectItem(at: RenameRuleKind.allCases.firstIndex(of: rule.kind) ?? 0)
        kind.target = self
        kind.action = #selector(controlChanged(_:))
        handlers[ObjectIdentifier(kind)] = { [unowned self] c in
            guard let i = (c as? NSPopUpButton)?.indexOfSelectedItem else { return }
            onKind?(RenameRuleKind.allCases[i])
        }

        let badge = NSTextField(labelWithString: "\(index + 1)")
        badge.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        badge.textColor = .tertiaryLabelColor

        func symbol(_ name: String, _ tip: String, enabled: Bool, _ action: @escaping () -> Void) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: name, accessibilityDescription: tip) ?? NSImage(), target: nil, action: nil)
            b.isBordered = false
            b.bezelStyle = .accessoryBarAction
            b.imagePosition = .imageOnly
            b.contentTintColor = .secondaryLabelColor
            b.toolTip = tip
            b.isEnabled = enabled
            b.target = self
            b.action = #selector(controlChanged(_:))
            handlers[ObjectIdentifier(b)] = { _ in action() }
            return b
        }
        let header = row([
            badge, kind, NSView(),
            symbol("chevron.up", String(localized: "Move the rule up"), enabled: index > 0) { [unowned self] in onMove?(-1) },
            symbol("chevron.down", String(localized: "Move the rule down"), enabled: index < count - 1) { [unowned self] in onMove?(1) },
            symbol("minus.circle", String(localized: "Remove the rule"), enabled: true) { [unowned self] in onRemove?() },
        ])
        header.alignment = .centerY

        var lines: [NSView] = [header]
        switch rule.kind {
        case .changeCase:
            lines.append(row([
                label(String(localized: "Change to")),
                popup(
                    [
                        (String(localized: "lowercase"), RenameCase.lower), (String(localized: "UPPERCASE"), .upper),
                        (String(localized: "Title Case"), .title), (String(localized: "Sentence case"), .sentence),
                    ], rule.caseStyle, { $0.caseStyle = $1 }),
            ] + targetPopup(Self.nameExtBoth)))
        case .replace:
            let find = field(rule.find, String(localized: "Text to find")) { $0.find = $1 }
            let replacement = field(rule.replacement, String(localized: "Replace with")) { $0.replacement = $1 }
            lines.append(row([label(String(localized: "Find")), find, label(String(localized: "Replace with")), replacement]))
            // (once both are in the row)
            replacement.widthAnchor.constraint(equalTo: find.widthAnchor).isActive = true
            lines.append(row(
                targetPopup(Self.nameExtBoth) + [
                    check(String(localized: "Match case"), rule.matchCase) { $0.matchCase = $1 },
                    check(String(localized: "Regular expression ($1 for groups)"), rule.regex) { $0.regex = $1 },
                ]))
        case .addText:
            lines.append(row([label(String(localized: "Text")), field(rule.text, String(localized: "Text to add")) { $0.text = $1 }]))
            lines.append(positionRow(separator: false))
            lines.append(row(targetPopup([(String(localized: "Name"), .name), (String(localized: "Extension"), .ext)])))
        case .addDate:
            lines.append(row([
                label(String(localized: "Date")),
                popup(
                    [
                        (String(localized: "Date modified"), RenameDateSource.modified), (String(localized: "Date created"), .created),
                        (String(localized: "Current date"), .current), (String(localized: "Date taken (photo metadata)"), .taken),
                    ], rule.dateSource, { $0.dateSource = $1 }),
            ] + { let f = formatViews(); return [f.label, f.popup, f.custom] }()))
            lines.append(positionRow(separator: true))
        case .addSequence:
            lines.append(row([
                label(String(localized: "Start")), number(rule.start, String(localized: "The first number")) { $0.start = $1 },
                label(String(localized: "Step")), number(rule.step, String(localized: "How much the number grows per file")) { $0.step = $1 },
                label(String(localized: "Digits")), number(rule.digits, String(localized: "Zero padding: 3 makes 001, 002… (0: none)")) { $0.digits = $1 },
            ]))
            lines.append(positionRow(separator: true))
        case .metadata:
            let f = formatViews()
            let showDate: (RenameMeta) -> Void = { [unowned self] m in
                f.label.isHidden = !m.isDate
                f.popup.isHidden = !m.isDate
                f.custom.isHidden = !(m.isDate && customFormat)
            }
            showDate(rule.meta)
            let fieldPopup = popup(RenameMeta.allCases.map { ($0.title, $0) }, rule.meta, { $0.meta = $1 }, then: showDate)
            lines.append(row([label(String(localized: "Field")), fieldPopup, f.label, f.popup, f.custom]))
            lines.append(positionRow(separator: true))
        case .pattern:
            lines.append(row([
                label(String(localized: "Pattern")), field(rule.pattern, "{name}_{n:02}") { $0.pattern = $1 },
                label(String(localized: "Start")), number(rule.start, String(localized: "The first number")) { $0.start = $1 },
                label(String(localized: "Step")), number(rule.step, String(localized: "How much the number grows per file")) { $0.step = $1 },
            ]))
            let hint = NSTextField(wrappingLabelWithString: String(localized: "{n} counter ({n:03} pads with zeros) · {name} the old name · {ext} extension · {date} date modified (YYYY-MM-DD)"))
            hint.font = .systemFont(ofSize: 11)
            hint.textColor = .secondaryLabelColor
            lines.append(hint)
            lines.append(check(String(localized: "Change the extension too"), rule.target == .both) { $0.target = $1 ? .both : .name })
        }

        note.font = .systemFont(ofSize: 11)
        note.isHidden = true
        lines.append(note)

        let stack = NSStackView(views: lines)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 9), stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
        // the rows use the card's whole width, the long fields stretch
        for l in lines where l is NSStackView {
            l.translatesAutoresizingMaskIntoConstraints = false
            l.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    /// What the card says about its rule: a mistake in red, files it had no value for in orange.
    func show(error: String?, missing: Int) {
        if let error {
            note.stringValue = error
            note.textColor = .systemRed
            note.isHidden = false
        } else if missing > 0 {
            let n = missing
            note.stringValue = n == 1
                ? String(localized: "1 file has no value for this rule and keeps its name")
                : String(localized: "\(n) files have no value for this rule and keep their names")
            note.textColor = .systemOrange
            note.isHidden = false
        } else {
            note.isHidden = true
        }
    }
}

/// The card's background: a rounded panel with a hairline, in the colours of the appearance it is drawn in.
final class RenameCardView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let r = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor.controlBackgroundColor.setFill()
        r.fill()
        NSColor.separatorColor.setStroke()
        r.lineWidth = 1
        r.stroke()
    }
}
