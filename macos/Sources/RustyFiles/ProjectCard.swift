import AppKit

/// The project card of the preview pane: what the folder is as a project, its scripts (a click runs one in the
/// terminal chosen in Settings › Advanced › Developer tools) and its build folders with their sizes, which
/// Clean moves to the Trash after asking. It shows itself only for a project; the pane gives it the folder.
/// Detection and the git check run off the main thread, and so do the size walks (stopped when the card moves on).
@MainActor
final class ProjectCardView: FlippedView {
    /// The card appeared, changed height or went: the pane lays itself out again.
    var onChange: (() -> Void)?
    /// Whether a project is shown (the card is hidden otherwise).
    private(set) var isActive = false

    private(set) var info: ProjectInfo?
    private var folder: URL?
    private var loadedAt = Date.distantPast
    private var generation = 0
    private var cancel: ProjectCancel?
    private var ticked: Set<String> = []
    private var expanded = false
    private let stack = NSStackView()
    private static let collapsedScripts = 5

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
        ])
        wantsLayer = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layer?.backgroundColor = Palette.of(self).hover.cgColor
        layer?.cornerRadius = Metrics.radius
    }

    /// Height of the card at `width` (0 when it is not shown).
    func fit(width: CGFloat) -> CGFloat {
        guard isActive else { return 0 }
        frame.size.width = width
        layoutSubtreeIfNeeded()
        let h = stack.fittingSize.height + 0
        frame.size.height = h
        return h
    }

    // MARK: loading

    /// Looks at `folder` (nil: nothing to show). The same folder again does nothing within half a minute.
    func show(_ folder: URL?) {
        if folder == self.folder, -loadedAt.timeIntervalSinceNow < 30 { return }
        cancel?.cancel()
        self.folder = folder
        loadedAt = Date()
        generation += 1
        guard let folder, folder.isFileURL else { return set(nil) }
        // the same project again keeps what was ticked and measured
        if info?.folder != folder {
            ticked = []
            expanded = false
            info = nil
            rebuild()
        }
        let gen = generation
        let flag = ProjectCancel()
        cancel = flag
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var found = ProjectDetector.detect(folder)
            if var f = found {
                if !flag.isCancelled { f.artifacts = ProjectDetector.untracked(f.artifacts, in: folder) }
                // sizes known from a measure a moment ago come with it
                for i in f.artifacts.indices {
                    if let s = ProjectSizes.cached(f.artifacts[i]) { f.artifacts[i].bytes = s.bytes; f.artifacts[i].files = s.files }
                }
                found = f
            }
            let result = found
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation, !flag.isCancelled else { return }
                    self.set(result)
                }
            }
            // the walk itself (after the card showed what it knows)
            guard let result, !flag.isCancelled else { return }
            let todo = result.artifacts.enumerated().filter { !$0.element.isMeasured }
            for (i, a) in todo {
                if flag.isCancelled { return }
                guard let size = ProjectSizes.cached(a) ?? ProjectSizes.measure(a.urls, cancel: flag) else { return }
                ProjectSizes.remember(a, size)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, gen == self.generation, self.info?.artifacts.indices.contains(i) == true else { return }
                        self.info?.artifacts[i].bytes = size.bytes
                        self.info?.artifacts[i].files = size.files
                        self.rebuild()
                    }
                }
            }
        }
    }

    /// Shows `info` as it is (the development hook's, no scan).
    func demo(_ shown: ProjectInfo) {
        cancel?.cancel()
        folder = shown.folder
        loadedAt = Date()
        generation += 1
        set(shown)
    }

    /// Forgets the folder, so the next `show` reads it again.
    func reload() {
        let f = folder
        folder = nil
        show(f)
    }

    private func set(_ new: ProjectInfo?) {
        info = new
        if let new, ticked.isEmpty { ticked = Set(new.artifacts.filter(\.isSelectedByDefault).map(\.id)) }
        rebuild()
    }

    // MARK: view

    private func label(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        l.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        return l
    }

    private func rebuild() {
        let wasActive = isActive
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let info, info.isProject else {
            isActive = false
            isHidden = true
            if wasActive { onChange?() }
            return
        }
        isActive = true
        isHidden = false
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)

        // the head: what it is
        let kinds = info.kinds.map { $0.detail.isEmpty || $0.detail == $0.kind.title ? $0.kind.title : "\($0.kind.title) · \($0.detail)" }
        let icon = NSImageView(image: NSImage(systemSymbolName: info.kinds.first?.kind.symbol ?? "hammer", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .controlAccentColor
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let head = NSStackView(views: [icon, label(String(localized: "Project"), size: 13, weight: .semibold), label(kinds.isEmpty ? "Makefile" : kinds.joined(separator: ", "), color: .secondaryLabelColor)])
        head.spacing = 6
        stack.addArrangedSubview(head)

        if !info.scripts.isEmpty {
            stack.addArrangedSubview(section(String(localized: "Scripts")))
            let shown = expanded ? info.scripts : Array(info.scripts.prefix(Self.collapsedScripts))
            var lastSource = ""
            for s in shown {
                if s.source != lastSource, Set(info.scripts.map(\.source)).count > 1 {
                    stack.addArrangedSubview(label(s.source, size: 11, color: .tertiaryLabelColor))
                }
                lastSource = s.source
                stack.addArrangedSubview(scriptRow(s))
            }
            if info.scripts.count > Self.collapsedScripts {
                let n = info.scripts.count
                let more = NSButton(title: expanded ? String(localized: "Show fewer") : String(localized: "Show all \(n)"), target: self, action: #selector(toggleExpanded))
                more.isBordered = false
                more.font = .systemFont(ofSize: 11)
                more.contentTintColor = .controlAccentColor
                stack.addArrangedSubview(more)
            }
        }

        stack.addArrangedSubview(section(String(localized: "Build folders")))
        if info.artifacts.isEmpty {
            stack.addArrangedSubview(label(String(localized: "Nothing to clean"), color: .secondaryLabelColor))
        } else {
            for (i, a) in info.artifacts.enumerated() { stack.addArrangedSubview(artifactRow(a, index: i)) }
            let chosen = info.artifacts.filter { ticked.contains($0.id) }
            let bytes = chosen.compactMap(\.bytes).reduce(0, +)
            let measuring = chosen.contains { !$0.isMeasured }
            let clean = NSButton(title: String(localized: "Clean…"), target: self, action: #selector(cleanTicked))
            clean.bezelStyle = .rounded
            clean.controlSize = .small
            clean.isEnabled = !chosen.isEmpty
            clean.setContentCompressionResistancePriority(.required, for: .horizontal)
            let total = label(chosen.isEmpty ? "" : (measuring ? String(localized: "measuring…") : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)), color: .secondaryLabelColor)
            let foot = NSStackView(views: [clean, total])
            foot.spacing = 8
            stack.addArrangedSubview(foot)
        }
        for v in stack.arrangedSubviews { v.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -24).isActive = true }
        needsLayout = true
        onChange?()
    }

    private func section(_ title: String) -> NSView {
        let l = label(title.uppercased(), size: 10, weight: .semibold, color: .tertiaryLabelColor)
        let box = NSStackView(views: [l])
        box.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 0, right: 0)
        return box
    }

    private func scriptRow(_ s: ProjectScript) -> NSView {
        let b = NSButton(title: "", target: self, action: #selector(runScript(_:)))
        b.isBordered = false
        b.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: String(localized: "Run"))
        b.imagePosition = .imageLeading
        b.contentTintColor = .controlAccentColor
        b.alignment = .left
        b.lineBreakMode = .byTruncatingTail
        b.identifier = NSUserInterfaceItemIdentifier(s.id)
        let text = NSMutableAttributedString(string: " " + s.name, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
        if !s.detail.isEmpty {
            text.append(NSAttributedString(string: "  " + s.detail, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        b.attributedTitle = text
        b.toolTip = String(localized: "Run “\(s.command)” in the terminal")
        b.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        return b
    }

    private func artifactRow(_ a: ProjectArtifact, index: Int) -> NSView {
        let check = NSButton(checkboxWithTitle: a.name, target: self, action: #selector(toggleArtifact(_:)))
        check.state = ticked.contains(a.id) ? .on : .off
        check.font = .systemFont(ofSize: 12)
        check.identifier = NSUserInterfaceItemIdentifier(a.id)
        check.lineBreakMode = .byTruncatingMiddle
        check.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let size = a.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…"
        let sz = label(size, color: .secondaryLabelColor)
        sz.setContentHuggingPriority(.required, for: .horizontal)
        sz.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: [check, sz])
        row.spacing = 8
        row.distribution = .fill
        check.setContentHuggingPriority(.init(1), for: .horizontal)
        let n = a.urls.count
        row.toolTip = n == 1 ? a.urls[0].path : String(localized: "\(n) folders")
        return row
    }

    // MARK: actions

    @objc private func toggleExpanded() {
        expanded.toggle()
        rebuild()
    }

    @objc private func toggleArtifact(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if sender.state == .on { ticked.insert(id) } else { ticked.remove(id) }
        rebuild()
    }

    @objc private func runScript(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let script = info?.scripts.first(where: { $0.id == id }) else { return }
        do { try ProjectActions.run(script) } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    @objc private func cleanTicked() {
        guard let info else { return }
        let chosen = info.artifacts.filter { ticked.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let folder = info.folder
        ProjectActions.confirmClean(chosen, project: folder.lastPathComponent, window: window) { [weak self] pairs in
            guard !pairs.isEmpty else { return }
            ProjectSizes.forget(under: folder)
            self?.ticked = []
            self?.reload()
        }
    }

    /// Development aid (RF_DEMO_PROJECT): presses Clean with what is ticked, asking as usual.
    func demoClean() { cleanTicked() }
}
