import AppKit
import Compression
import CoreText
import ImageIO

// MARK: fonts

enum WOFF {
    /// A WOFF 1 file as the plain font (sfnt) it wraps, so CoreText can read it without installing it.
    nonisolated static func sfnt(_ data: Data) -> Data? {
        func u32(_ o: Int) -> Int { Int(data[o]) << 24 | Int(data[o + 1]) << 16 | Int(data[o + 2]) << 8 | Int(data[o + 3]) }
        func u16(_ o: Int) -> Int { Int(data[o]) << 8 | Int(data[o + 1]) }
        guard data.count >= 44, u32(0) == 0x774F_4646 else { return nil }
        let flavor = u32(4), count = u16(12)
        guard count > 0, count < 256, data.count >= 44 + count * 20 else { return nil }
        var tables: [(tag: Int, body: Data, checksum: Int)] = []
        // all the tables together may not inflate past this, however the entries overlap
        var total = 0
        var ranges: [Range<Int>] = []
        for i in 0..<count {
            let e = 44 + i * 20
            let offset = u32(e + 4), comp = u32(e + 8), orig = u32(e + 12)
            guard offset >= 0, comp >= 0, offset + comp <= data.count, orig <= 64 << 20 else { return nil }
            total += orig
            guard total <= 64 << 20 else { return nil }
            // tables never share bytes in a real font
            let range = offset..<offset + comp
            guard !ranges.contains(where: { $0.overlaps(range) && !range.isEmpty }) else { return nil }
            ranges.append(range)
            let raw = data.subdata(in: offset..<offset + comp)
            if comp < orig {
                // zlib: two header bytes, raw deflate, a checksum; the decoder wants only the deflate part
                guard raw.count > 6 else { return nil }
                var out = Data(count: orig)
                let n = out.withUnsafeMutableBytes { dst in
                    raw.dropFirst(2).withUnsafeBytes { src in
                        compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, orig, src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
                    }
                }
                guard n == orig else { return nil }
                tables.append((u32(e), out, u32(e + 16)))
            } else {
                tables.append((u32(e), raw, u32(e + 16)))
            }
        }
        var out = Data()
        func put32(_ v: Int) { out.append(contentsOf: [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
        func put16(_ v: Int) { out.append(contentsOf: [UInt8(v >> 8 & 255), UInt8(v & 255)]) }
        put32(flavor)
        put16(count)
        var power = 1, log = 0
        while power * 2 <= count { power *= 2; log += 1 }
        put16(power * 16)
        put16(log)
        put16(count * 16 - power * 16)
        var offset = 12 + count * 16
        for t in tables.sorted(by: { $0.tag < $1.tag }) {
            put32(t.tag)
            put32(t.checksum)
            put32(offset)
            put32(t.body.count)
            offset += (t.body.count + 3) & ~3
        }
        for t in tables.sorted(by: { $0.tag < $1.tag }) {
            out.append(t.body)
            out.append(Data(count: (4 - t.body.count % 4) % 4))
        }
        return out
    }
}

/// A grid of every glyph of a font, each in its own cell.
@MainActor
final class GlyphGridView: FlippedView {
    var font: CTFont? { didSet { needsDisplay = true; needsLayout = true } }
    var glyphCount = 0
    var cell: CGFloat = 46
    var onSelect: ((Int) -> Void)?
    private(set) var selected: Int?

    func clearSelection() {
        selected = nil
        needsDisplay = true
    }

    private var columns: Int { max(Int(bounds.width / cell), 1) }

    override func draw(_ dirtyRect: NSRect) {
        guard let font, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let cols = columns
        let first = max(Int(dirtyRect.minY / cell) * cols, 0)
        let last = min((Int(dirtyRect.maxY / cell) + 1) * cols, glyphCount)
        guard first < last else { return }
        let size = CTFontGetSize(font)
        let drawFont = CTFontCreateCopyWithAttributes(font, min(size, cell * 0.55), nil, nil)
        NSColor.separatorColor.withAlphaComponent(0.5).setStroke()
        for g in first..<last {
            let x = CGFloat(g % cols) * cell, y = CGFloat(g / cols) * cell
            let box = NSRect(x: x, y: y, width: cell, height: cell)
            if g == selected {
                NSColor.controlAccentColor.withAlphaComponent(0.25).setFill()
                box.fill()
            }
            NSBezierPath(rect: box.insetBy(dx: 0.25, dy: 0.25)).stroke()
            var glyph = CGGlyph(g)
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(drawFont, .horizontal, &glyph, &advance, 1)
            ctx.saveGState()
            ctx.textMatrix = .identity
            // the view is flipped: the glyph is drawn upright on a baseline at three quarters of the cell
            ctx.translateBy(x: x + (cell - advance.width) / 2, y: y + cell * 0.72)
            ctx.scaleBy(x: 1, y: -1)
            NSColor.labelColor.setFill()
            var position = CGPoint.zero
            CTFontDrawGlyphs(drawFont, &glyph, &position, 1, ctx)
            ctx.restoreGState()
        }
    }

    override func layout() {
        super.layout()
        let rows = (glyphCount + columns - 1) / columns
        let h = CGFloat(rows) * cell
        if abs(frame.height - h) > 0.5 { frame.size.height = h }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let g = Int(p.y / cell) * columns + Int(p.x / cell)
        guard g >= 0, g < glyphCount, p.x < CGFloat(columns) * cell else { return }
        selected = g
        needsDisplay = true
        onSelect?(g)
    }
}

/// A font file without installing it: choose the face, set the sample size, read a sample text or the glyph grid.
@MainActor
final class FontPreviewView: FlippedView {
    private let bar = FlippedView()
    private let faces = NSPopUpButton(frame: .zero, pullsDown: false)
    private let size = NSSlider(value: 28, minValue: 10, maxValue: 120, target: nil, action: nil)
    private let modes = NSSegmentedControl(labels: [String(localized: "Sample"), String(localized: "Glyphs")], trackingMode: .selectOne, target: nil, action: nil)
    private let info = NSTextField(wrappingLabelWithString: "")
    private let sampleScroll = NSScrollView()
    private let sample = NSTextView()
    private let glyphScroll = NSScrollView()
    private let grid = GlyphGridView()
    private let glyphInfo = NSTextField(labelWithString: "")
    private var descriptors: [CTFontDescriptor] = []
    private var generation = 0
    private var fileSize: Int64 = 0
    var onUnsupported: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        faces.controlSize = .small
        faces.font = Metrics.textXs
        faces.target = self
        faces.action = #selector(faceChanged)
        size.controlSize = .small
        size.target = self
        size.action = #selector(sizeChanged)
        size.toolTip = String(localized: "Sample size")
        modes.selectedSegment = 0
        modes.controlSize = .small
        modes.target = self
        modes.action = #selector(modeChanged)
        info.font = NSFont.systemFont(ofSize: 10)
        info.textColor = .secondaryLabelColor
        info.maximumNumberOfLines = 2
        [faces, size, modes].forEach(bar.addSubview)
        sample.isEditable = false
        sample.drawsBackground = false
        sample.textContainerInset = NSSize(width: 8, height: 8)
        sample.isVerticallyResizable = true
        sample.autoresizingMask = [.width]
        sampleScroll.documentView = sample
        sampleScroll.hasVerticalScroller = true
        sampleScroll.autohidesScrollers = true
        sampleScroll.drawsBackground = false
        glyphScroll.documentView = grid
        glyphScroll.hasVerticalScroller = true
        glyphScroll.autohidesScrollers = true
        glyphScroll.drawsBackground = false
        glyphScroll.isHidden = true
        glyphInfo.font = Metrics.textXs
        glyphInfo.textColor = .secondaryLabelColor
        glyphInfo.isHidden = true
        grid.onSelect = { [weak self] g in self?.showGlyph(g) }
        [bar, sampleScroll, glyphScroll, info, glyphInfo].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width
        bar.frame = NSRect(x: 0, y: 0, width: w, height: 54)
        faces.frame = NSRect(x: 6, y: 4, width: max(w - 12, 60), height: 22)
        modes.frame = NSRect(x: 6, y: 29, width: 130, height: 20)
        size.frame = NSRect(x: 144, y: 29, width: max(w - 150, 40), height: 20)
        let infoH: CGFloat = 30
        info.frame = NSRect(x: 8, y: bounds.height - infoH, width: w - 16, height: infoH - 4)
        let body = NSRect(x: 0, y: 54, width: w, height: max(bounds.height - 54 - infoH, 20))
        sampleScroll.frame = body
        glyphScroll.frame = NSRect(x: body.minX, y: body.minY, width: body.width, height: max(body.height - 20, 10))
        glyphInfo.frame = NSRect(x: 8, y: glyphScroll.frame.maxY + 2, width: w - 16, height: 16)
        grid.frame.size.width = glyphScroll.contentSize.width
        grid.needsLayout = true
        sample.textContainer?.containerSize = NSSize(width: max(body.width - 16, 40), height: 1e7)
    }

    func load(_ url: URL) {
        generation += 1
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () -> ([CTFontDescriptor], Int64) in
                let attrs = try? url.resourceValues(forKeys: [.fileSizeKey])
                let size = Int64(attrs?.fileSize ?? 0)
                if url.pathExtension.lowercased() == "woff" {
                    guard size < 32 << 20, let sfnt = WOFF.sfnt(try Data(contentsOf: url)),
                        let d = CTFontManagerCreateFontDescriptorsFromData(sfnt as CFData) as? [CTFontDescriptor], !d.isEmpty
                    else { throw PreviewReadError.unsupported }
                    return (d, size)
                }
                guard let d = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor], !d.isEmpty else { throw PreviewReadError.unsupported }
                return (d, size)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(let (d, size)):
                        self.descriptors = d
                        self.fileSize = size
                        self.faces.removeAllItems()
                        for desc in d {
                            let name = CTFontDescriptorCopyAttribute(desc, kCTFontDisplayNameAttribute) as? String ?? "?"
                            self.faces.addItem(withTitle: name)
                        }
                        self.faces.isEnabled = d.count > 1
                        self.showFace(0)
                    case .failure: self.onUnsupported?()
                    }
                }
            }
        }
    }

    static let sampleLines: [String] = [
        "Aa Bb Cc Dd Ee Ff Gg Hh Ii Jj Kk Ll Mm",
        "The quick brown fox jumps over the lazy dog.",
        "Zażółć gęślą jaźń. Pchnąć w tę łódź jeża lub ośm skrzyń fig.",
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
        "abcdefghijklmnopqrstuvwxyz",
        "0123456789  ! ? & @ # % ( ) [ ] { } + − × ÷ = € $ £",
    ]

    private func font(_ face: Int, at points: CGFloat) -> CTFont? {
        guard face >= 0, face < descriptors.count else { return nil }
        return CTFontCreateWithFontDescriptor(descriptors[face], points, nil)
    }

    private func showFace(_ i: Int) {
        faces.selectItem(at: i)
        guard let ct = font(i, at: CGFloat(size.doubleValue)) else { return }
        let nsFont = unsafeBitCast(ct, to: NSFont.self)
        let text = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 6
        for line in Self.sampleLines {
            text.append(NSAttributedString(string: line + "\n", attributes: [.font: nsFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]))
        }
        sample.textStorage?.setAttributedString(text)
        grid.font = CTFontCreateWithFontDescriptor(descriptors[i], 26, nil)
        grid.glyphCount = min(CTFontGetGlyphCount(grid.font!), 8192)
        grid.needsLayout = true
        grid.clearSelection()
        glyphInfo.stringValue = String(localized: "Click a glyph for its number and name.")
        var lines: [String] = []
        let family = CTFontCopyFamilyName(ct) as String
        let style = CTFontCopyName(ct, kCTFontStyleNameKey) as String? ?? ""
        let glyphs = PreviewFormat.int(CTFontGetGlyphCount(ct))
        lines.append("\(family) \(style) · " + String(localized: "\(glyphs) glyphs") + " · " + PreviewText.bytes(fileSize))
        info.stringValue = lines.joined(separator: "\n")
        needsLayout = true
    }

    private func showGlyph(_ g: Int) {
        guard let f = grid.font else { return }
        let name = CTFontCopyNameForGlyph(f, CGGlyph(g)) as String? ?? "—"
        let number = PreviewFormat.int(g)
        glyphInfo.stringValue = String(localized: "Glyph \(number) · \(name)")
    }

    @objc private func faceChanged() { showFace(faces.indexOfSelectedItem) }
    @objc private func sizeChanged() { showFace(faces.indexOfSelectedItem) }

    @objc private func modeChanged() {
        let glyphs = modes.selectedSegment == 1
        glyphScroll.isHidden = !glyphs
        glyphInfo.isHidden = !glyphs
        sampleScroll.isHidden = glyphs
        size.isHidden = glyphs
    }

    func demoGlyphs() {
        modes.selectedSegment = 1
        modeChanged()
    }
}

// MARK: comics

/// A CBZ: the pictures in the zip in name order, one at a time, with a stepper.
@MainActor
final class ComicPreviewView: FlippedView {
    private let bar = FlippedView()
    private let previous = NSButton()
    private let next = NSButton()
    private let label = NSTextField(labelWithString: "")
    private let picture = NSImageView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var zip: ZipArchive?
    private var pages: [ZipArchive.Entry] = []
    private var index = 0
    private var generation = 0
    private let queue = DispatchQueue(label: "rustyfiles.comic", qos: .userInitiated)
    var onUnsupported: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for (b, symbol, text, action) in [
            (previous, "chevron.left", String(localized: "Previous page"), #selector(goPrevious)),
            (next, "chevron.right", String(localized: "Next page"), #selector(goNext)),
        ] {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: text)
            b.bezelStyle = .accessoryBarAction
            b.isBordered = false
            b.target = self
            b.action = action
            b.toolTip = text
            bar.addSubview(b)
        }
        label.font = Metrics.textXs
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        bar.addSubview(label)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.imageAlignment = .alignCenter
        message.font = Metrics.textXs
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        [bar, picture, message].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width
        bar.frame = NSRect(x: 0, y: 0, width: w, height: 30)
        previous.frame = NSRect(x: 4, y: 4, width: 22, height: 22)
        next.frame = NSRect(x: w - 26, y: 4, width: 22, height: 22)
        label.frame = NSRect(x: 30, y: 7, width: max(w - 60, 20), height: 16)
        picture.frame = NSRect(x: 0, y: 30, width: w, height: max(bounds.height - 30, 20))
        message.frame = NSRect(x: 16, y: bounds.midY - 20, width: max(w - 32, 20), height: 40)
    }

    func load(_ url: URL) {
        generation += 1
        let gen = generation
        message.stringValue = String(localized: "Loading…")
        message.isHidden = false
        queue.async { [weak self] in
            let result = Result { () -> (ZipArchive, [ZipArchive.Entry]) in
                let zip = try ZipArchive(url: url)
                let exts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "tif", "tiff", "bmp", "heic", "avif"]
                let pages = zip.entries.filter { e in
                    let last = (e.name as NSString).lastPathComponent
                    return !e.isDirectory && !last.hasPrefix(".") && !e.name.hasPrefix("__MACOSX") && exts.contains((last as NSString).pathExtension.lowercased())
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                guard !pages.isEmpty else { throw PreviewReadError.unsupported }
                return (zip, pages)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(let (zip, pages)):
                        self.zip = zip
                        self.pages = pages
                        self.show(0)
                    case .failure(let error):
                        if case PreviewReadError.unsupported = error, let f = self.onUnsupported { return f() }
                        self.message.stringValue = error.localizedDescription
                    }
                }
            }
        }
    }

    private func show(_ i: Int) {
        guard let zip, i >= 0, i < pages.count else { return }
        index = i
        generation += 1
        let gen = generation
        previous.isEnabled = i > 0
        next.isEnabled = i + 1 < pages.count
        let at = PreviewFormat.int(i + 1), all = PreviewFormat.int(pages.count)
        label.stringValue = String(localized: "Page \(at) of \(all)")
        let entry = pages[i]
        queue.async { [weak self] in
            // decoded at most 2000 points on a side: a page of a scan can be many megapixels
            let image: NSImage? = (try? zip.read(entry, limit: PreviewLimits.comicPageBytes).data).flatMap { data in
                guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 2000]
                return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary).map { NSImage(cgImage: $0, size: NSSize(width: $0.width / 2, height: $0.height / 2)) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    self.picture.image = image
                    self.message.isHidden = image != nil
                    if image == nil { self.message.stringValue = String(localized: "This page can’t be read.") }
                }
            }
        }
    }

    @objc private func goPrevious() { show(index - 1) }
    @objc private func goNext() { show(index + 1) }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .leftArrow, .pageUp: goPrevious()
        case .rightArrow, .pageDown: goNext()
        default: super.keyDown(with: event)
        }
    }

    func demoPage(_ i: Int) { show(i) }
}
