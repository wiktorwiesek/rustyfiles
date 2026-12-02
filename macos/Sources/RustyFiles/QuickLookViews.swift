import AVFoundation
import AVKit
import AppKit
import CryptoKit
import ImageIO
import QuickLookUI
import Security
import UniformTypeIdentifiers
import VisionKit

// MARK: pictures

/// A clip view that keeps a picture smaller than the view in the middle (the default puts it at the corner).
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let doc = documentView else { return rect }
        if rect.width > doc.frame.width { rect.origin.x = (doc.frame.width - rect.width) / 2 }
        if rect.height > doc.frame.height { rect.origin.y = (doc.frame.height - rect.height) / 2 }
        return rect
    }
}

/// A picture to look at: fitted to the view, zoomed with a pinch or ⌘-scroll, with Live Text (VisionKit):
/// text in the picture can be selected and copied. The picture is decoded off the main thread at no more
/// than 4096 pixels on a side.
@MainActor
final class ImagePreviewView: FlippedView {
    private let scroll = NSScrollView()
    private let imageView = NSImageView()
    private let overlay = ImageAnalysisOverlayView()
    private let caption = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private var generation = 0
    private var fitted = false
    private(set) var liveText: Bool?
    var onUnsupported: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.contentView = CenteringClipView()
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.05
        scroll.maxMagnification = 16
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        imageView.imageScaling = .scaleAxesIndependently
        imageView.isEditable = false
        scroll.documentView = imageView
        overlay.trackingImageView = imageView
        overlay.preferredInteractionTypes = .textSelection
        overlay.autoresizingMask = [.width, .height]
        imageView.addSubview(overlay)
        caption.font = NSFont.systemFont(ofSize: 10)
        caption.textColor = .secondaryLabelColor
        caption.alignment = .center
        message.font = Metrics.textXs
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        [scroll, caption, message].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        caption.frame = NSRect(x: 8, y: bounds.height - 18, width: max(bounds.width - 16, 20), height: 14)
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height - 20, 20))
        message.frame = NSRect(x: 16, y: bounds.midY - 20, width: max(bounds.width - 32, 20), height: 40)
        if !fitted { fit() }
    }

    private func fit() {
        guard let image = imageView.image, image.size.width > 0, scroll.bounds.width > 0 else { return }
        let scale = min(scroll.bounds.width / image.size.width, scroll.bounds.height / image.size.height, 1)
        scroll.magnification = scale
        fitted = true
    }

    /// Decodes `url` for display: at most 4096 pixels on a side, orientation applied.
    nonisolated static func decode(_ url: URL, maxPixels: Int = 4096) -> (CGImage, Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return (image, w, h)
    }

    func load(_ url: URL) {
        generation += 1
        let gen = generation
        fitted = false
        liveText = nil
        message.stringValue = String(localized: "Loading…")
        message.isHidden = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let decoded = Self.decode(url)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { PreviewText.bytes(Int64($0 ?? 0)) } ?? ""
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    guard let (cg, w, h) = decoded else {
                        if let f = self.onUnsupported { return f() }
                        self.message.stringValue = String(localized: "This picture can’t be read.")
                        return
                    }
                    self.message.isHidden = true
                    let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    self.imageView.image = image
                    self.imageView.frame = NSRect(origin: .zero, size: image.size)
                    self.overlay.frame = self.imageView.bounds
                    self.overlay.analysis = nil
                    let pixels = String(localized: "\(PreviewFormat.int(w)) × \(PreviewFormat.int(h)) pixels")
                    self.caption.stringValue = [pixels, size].filter { !$0.isEmpty }.joined(separator: " · ")
                    self.fit()
                    self.analyze(cg, gen)
                }
            }
        }
    }

    private func analyze(_ cg: CGImage, _ gen: Int) {
        guard ImageAnalyzer.isSupported else { liveText = false; return }
        Task { @MainActor [weak self] in
            let analyzer = ImageAnalyzer()
            let config = ImageAnalyzer.Configuration([.text])
            let analysis = try? await analyzer.analyze(cg, orientation: .up, configuration: config)
            guard let self, gen == self.generation else { return }
            self.overlay.analysis = analysis
            self.liveText = analysis?.hasResults(for: .text) ?? false
            if self.liveText == true {
                let base = self.caption.stringValue
                self.caption.stringValue = base + " · " + String(localized: "Text in the picture can be selected")
            }
        }
    }

    func teardown() {
        generation += 1
        overlay.analysis = nil
    }
}

// MARK: comparing two pictures

/// Two pictures side by side, each in its own scrolling, zooming view; zooming or scrolling one moves the other
/// to the same place in its picture (as a fraction of the picture), even when their sizes differ.
@MainActor
final class ImageCompareView: FlippedView {
    private final class Side {
        let scroll = NSScrollView()
        let imageView = NSImageView()
        let caption = NSTextField(labelWithString: "")
        var fit: CGFloat = 1
    }

    private let sides = [Side(), Side()]
    private var syncing = false
    private var generation = 0
    private var fitted = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        for s in sides {
            s.scroll.contentView = CenteringClipView()
            s.scroll.allowsMagnification = true
            s.scroll.minMagnification = 0.05
            s.scroll.maxMagnification = 16
            s.scroll.hasVerticalScroller = true
            s.scroll.hasHorizontalScroller = true
            s.scroll.autohidesScrollers = true
            s.scroll.drawsBackground = false
            s.scroll.documentView = s.imageView
            s.scroll.contentView.postsBoundsChangedNotifications = true
            s.caption.font = NSFont.systemFont(ofSize: 10)
            s.caption.textColor = .secondaryLabelColor
            s.caption.alignment = .center
            s.caption.lineBreakMode = .byTruncatingMiddle
            addSubview(s.scroll)
            addSubview(s.caption)
            NotificationCenter.default.addObserver(self, selector: #selector(moved(_:)), name: NSView.boundsDidChangeNotification, object: s.scroll.contentView)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func layout() {
        super.layout()
        let w = bounds.width / 2
        for (i, s) in sides.enumerated() {
            s.scroll.frame = NSRect(x: CGFloat(i) * w + (i == 1 ? 2 : 0), y: 0, width: w - 2, height: max(bounds.height - 18, 20))
            s.caption.frame = NSRect(x: CGFloat(i) * w + 4, y: bounds.height - 16, width: w - 8, height: 14)
        }
        if !fitted { fitBoth() }
    }

    private func fitBoth() {
        var any = false
        syncing = true
        for s in sides {
            guard let image = s.imageView.image, image.size.width > 0, s.scroll.bounds.width > 0 else { continue }
            s.fit = min(s.scroll.bounds.width / image.size.width, s.scroll.bounds.height / image.size.height, 1)
            s.scroll.magnification = s.fit
            any = true
        }
        syncing = false
        fitted = any
    }

    func load(_ a: URL, _ b: URL) {
        generation += 1
        let gen = generation
        fitted = false
        for (s, url) in zip(sides, [a, b]) {
            s.caption.stringValue = url.lastPathComponent
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let decoded = ImagePreviewView.decode(url)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, gen == self.generation, let (cg, w, h) = decoded else { return }
                        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        s.imageView.image = image
                        s.imageView.frame = NSRect(origin: .zero, size: image.size)
                        s.caption.stringValue = url.lastPathComponent + " · " + "\(w) × \(h)"
                        self.fitted = false
                        self.needsLayout = true
                    }
                }
            }
        }
    }

    /// One side moved or zoomed: the other goes to the same relative place and relative zoom.
    @objc private func moved(_ note: Notification) {
        guard !syncing, let clip = note.object as? NSClipView, let from = sides.first(where: { $0.scroll.contentView === clip }),
            let to = sides.first(where: { $0 !== from }), let fi = from.imageView.image, let ti = to.imageView.image,
            fi.size.width > 0, fi.size.height > 0, from.fit > 0, to.fit > 0
        else { return }
        syncing = true
        defer { syncing = false }
        let relative = from.scroll.magnification / from.fit
        to.scroll.magnification = min(max(relative * to.fit, to.scroll.minMagnification), to.scroll.maxMagnification)
        let bounds = clip.bounds
        let fx = bounds.midX / fi.size.width, fy = bounds.midY / fi.size.height
        let target = to.scroll.contentView.bounds
        to.scroll.contentView.scroll(to: NSPoint(x: fx * ti.size.width - target.width / 2, y: fy * ti.size.height - target.height / 2))
        to.scroll.reflectScrolledClipView(to.scroll.contentView)
    }

    /// For the demo and the test: zooms the left picture, which moves the right one.
    func demoZoom(_ factor: CGFloat) {
        sides[0].scroll.magnification = sides[0].fit * factor
    }

    var zoomRatios: [CGFloat] { sides.map { $0.fit > 0 ? $0.scroll.magnification / $0.fit : 0 } }
}

// MARK: audio and video

/// A strip under the player that shows where the playback is and seeks when clicked.
@MainActor
class ScrubStrip: FlippedView {
    var progress: Double = 0 { didSet { needsDisplay = true } }
    var onSeek: ((Double) -> Void)?

    override func mouseDown(with event: NSEvent) { seek(event) }
    override func mouseDragged(with event: NSEvent) { seek(event) }

    private func seek(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        onSeek?(min(max(p.x / max(bounds.width, 1), 0), 1))
    }

    func drawPlayhead() {
        NSColor.controlAccentColor.setFill()
        NSRect(x: bounds.width * progress - 1, y: 0, width: 2, height: bounds.height).fill()
    }
}

/// A row of frames from across a video (an AVAssetImageGenerator makes them).
@MainActor
final class StoryboardStrip: ScrubStrip {
    var frames: [CGImage] = [] { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        guard !frames.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width / CGFloat(frames.count)
        for (i, f) in frames.enumerated() {
            let cell = NSRect(x: CGFloat(i) * w, y: 0, width: w, height: bounds.height)
            ctx.saveGState()
            ctx.clip(to: cell)
            // fill the cell, cropping what does not fit
            let scale = max(cell.width / CGFloat(f.width), cell.height / CGFloat(f.height))
            let size = CGSize(width: CGFloat(f.width) * scale, height: CGFloat(f.height) * scale)
            let rect = CGRect(x: cell.midX - size.width / 2, y: cell.midY - size.height / 2, width: size.width, height: size.height)
            // the view is flipped: draw the picture upright
            ctx.translateBy(x: 0, y: rect.midY * 2)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(f, in: rect)
            ctx.restoreGState()
        }
        drawPlayhead()
    }
}

/// The loudness of an audio file over its length, as bars; the part played is in the accent colour.
@MainActor
final class WaveformStrip: ScrubStrip {
    var peaks: [Float] = [] { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        guard !peaks.isEmpty else { return }
        let w = bounds.width / CGFloat(peaks.count)
        let mid = bounds.height / 2
        for (i, p) in peaks.enumerated() {
            let h = max(CGFloat(p) * (bounds.height - 4), 1)
            (Double(i) / Double(peaks.count) < progress ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setFill()
            NSRect(x: CGFloat(i) * w, y: mid - h / 2, width: max(w - 0.5, 0.5), height: h).fill()
        }
    }

    /// Peaks of a file's first audio track in `count` buckets (nil when it can't be read), by decoding to 8 kHz mono.
    nonisolated static func peaks(of url: URL, count: Int, limitSeconds: Double = 1800) async -> [Float]? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0, duration <= limitSeconds,
            let track = try? await asset.loadTracks(withMediaType: .audio).first, let reader = try? AVAssetReader(asset: asset)
        else { return nil }
        let rate = 8000.0
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: rate,
        ])
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        let total = max(Int(duration * rate), 1)
        var peaks = [Float](repeating: 0, count: count)
        var index = 0
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var data = [Int16](repeating: 0, count: length / 2)
            data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            for s in data {
                let bucket = min(index * count / total, count - 1)
                peaks[bucket] = max(peaks[bucket], abs(Float(s)) / 32768)
                index += 1
            }
        }
        let top = peaks.max() ?? 0
        return top > 0 ? peaks.map { $0 / top } : peaks
    }
}

/// A player with a storyboard of frames (video) or a waveform (audio) under it; clicking either seeks.
@MainActor
final class MediaPreviewView: FlippedView {
    private let player = AVPlayerView()
    private let storyboard = StoryboardStrip()
    private let waveform = WaveformStrip()
    private let caption = NSTextField(labelWithString: "")
    private var observer: Any?
    private var avPlayer: AVPlayer?
    private var duration: Double = 0
    private var video = false
    private var generation = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        player.controlsStyle = .inline
        player.showsFullScreenToggleButton = false
        caption.font = NSFont.systemFont(ofSize: 10)
        caption.textColor = .secondaryLabelColor
        caption.alignment = .center
        [player, storyboard, waveform, caption].forEach(addSubview)
        storyboard.isHidden = true
        waveform.isHidden = true
        for strip in [storyboard as ScrubStrip, waveform] {
            strip.onSeek = { [weak self] f in
                guard let self, self.duration > 0 else { return }
                self.avPlayer?.seek(to: CMTime(seconds: f * self.duration, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let strip: CGFloat = video ? 54 : 64
        let w = bounds.width
        caption.frame = NSRect(x: 8, y: bounds.height - 16, width: max(w - 16, 20), height: 14)
        let stripFrame = NSRect(x: 8, y: bounds.height - 20 - strip, width: max(w - 16, 20), height: strip)
        storyboard.frame = stripFrame
        waveform.frame = stripFrame
        player.frame = NSRect(x: 0, y: 0, width: w, height: max(stripFrame.minY - 6, 20))
    }

    func load(_ url: URL, isVideo: Bool) {
        generation += 1
        let gen = generation
        video = isVideo
        let p = AVPlayer(url: url)
        avPlayer = p
        player.player = p
        storyboard.isHidden = !isVideo
        waveform.isHidden = isVideo
        needsLayout = true
        observer = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.duration > 0 else { return }
                let f = min(max(t.seconds / self.duration, 0), 1)
                self.storyboard.progress = f
                self.waveform.progress = f
            }
        }
        Task { @MainActor [weak self] in
            let asset = AVURLAsset(url: url)
            guard let d = try? await asset.load(.duration).seconds, d.isFinite, d > 0 else { return }
            guard let self, gen == self.generation else { return }
            self.duration = d
            let minutes = Int(d) / 60, seconds = Int(d) % 60
            self.caption.stringValue = String(format: "%d:%02d", minutes, seconds)
            if isVideo { await self.makeStoryboard(asset, gen) } else {
                let peaks = await WaveformStrip.peaks(of: url, count: 600)
                guard gen == self.generation else { return }
                self.waveform.peaks = peaks ?? []
            }
        }
    }

    private func makeStoryboard(_ asset: AVURLAsset, _ gen: Int) async {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let count = 12
        let times = (0..<count).map { NSValue(time: CMTime(seconds: duration * (Double($0) + 0.5) / Double(count), preferredTimescale: 600)) }
        var frames: [Int: CGImage] = [:]
        for (i, v) in times.enumerated() {
            guard gen == generation else { return }
            if let image = try? await generator.image(at: v.timeValue).image { frames[i] = image }
        }
        guard gen == generation else { return }
        storyboard.frames = (0..<count).compactMap { frames[$0] }
    }

    func teardown() {
        generation += 1
        if let observer { avPlayer?.removeTimeObserver(observer) }
        observer = nil
        avPlayer?.pause()
        player.player = nil
        avPlayer = nil
    }

    var storyboardFrames: Int { storyboard.frames.count }
    var waveformPeaks: Int { waveform.peaks.count }
}

// MARK: certificates

/// A certificate (.cer .crt .der .pem), a provisioning profile, or a key file, summarised: who it is for, who
/// issued it, when it is valid, its key and fingerprints.
enum CertificateInfo {
    static let extensions: Set<String> = ["cer", "crt", "der", "pem", "mobileprovision", "provisionprofile"]

    /// The short names of the common X.500 attributes (Security gives their object identifiers).
    private nonisolated static func attributeName(_ oid: String) -> String {
        switch oid {
        case "2.5.4.3": return "CN"
        case "2.5.4.6": return "C"
        case "2.5.4.7": return "L"
        case "2.5.4.8": return "ST"
        case "2.5.4.10": return "O"
        case "2.5.4.11": return "OU"
        case "2.5.4.5": return "serialNumber"
        case "1.2.840.113549.1.9.1": return "emailAddress"
        default: return oid
        }
    }

    private nonisolated static func signatureName(_ oid: String) -> String? {
        switch oid {
        case "1.2.840.113549.1.1.5": return "SHA-1 with RSA"
        case "1.2.840.113549.1.1.11": return "SHA-256 with RSA"
        case "1.2.840.113549.1.1.12": return "SHA-384 with RSA"
        case "1.2.840.113549.1.1.13": return "SHA-512 with RSA"
        case "1.2.840.10045.4.3.2": return "ECDSA with SHA-256"
        case "1.2.840.10045.4.3.3": return "ECDSA with SHA-384"
        case "1.3.101.112": return "Ed25519"
        default: return nil
        }
    }

    private nonisolated static func line(_ out: NSMutableAttributedString, _ key: String, _ value: String) {
        out.append(NSAttributedString(string: key + "\n", attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]))
        out.append(NSAttributedString(string: value + "\n\n", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
    }

    private nonisolated static func title(_ out: NSMutableAttributedString, _ text: String) {
        out.append(NSAttributedString(string: text + "\n\n", attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .bold), .foregroundColor: NSColor.labelColor]))
    }

    private nonisolated static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02X", $0) }.joined(separator: ":") }

    /// The certificates in a file: DER, or the blocks of a PEM.
    nonisolated static func certificates(in data: Data) -> (certs: [Data], notes: [String]) {
        guard let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN") else { return ([data], []) }
        var certs: [Data] = [], notes: [String] = []
        var inside = false, label = "", body = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("-----BEGIN ") {
                inside = true
                label = String(l.dropFirst(11).dropLast(5))
                body = ""
            } else if l.hasPrefix("-----END ") {
                inside = false
                if label.contains("CERTIFICATE"), let d = Data(base64Encoded: body) { certs.append(d) } else if !label.isEmpty { notes.append(label.lowercased()) }
            } else if inside, !l.contains(":") { body += l }
        }
        return (certs, notes)
    }

    nonisolated static func describe(_ url: URL) throws -> NSAttributedString {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count < 4 << 20 else { throw PreviewReadError.tooLarge }
        let out = NSMutableAttributedString()
        if ["mobileprovision", "provisionprofile"].contains(url.pathExtension.lowercased()) {
            try profile(data, into: out)
            return out
        }
        let (certs, notes) = certificates(in: data)
        let parsed = certs.compactMap { d in SecCertificateCreateWithData(nil, d as CFData).map { ($0, d) } }
        guard !parsed.isEmpty else { throw PreviewReadError.unsupported }
        for (i, (cert, der)) in parsed.enumerated() {
            let at = String(i + 1), all = String(parsed.count)
            if parsed.count > 1 { title(out, String(localized: "Certificate \(at) of \(all)")) }
            describe(cert, der: der, into: out)
        }
        if !notes.isEmpty { line(out, String(localized: "Also in the file"), notes.joined(separator: ", ") + " — " + String(localized: "not shown")) }
        return out
    }

    nonisolated static func describe(_ cert: SecCertificate, der: Data, into out: NSMutableAttributedString) {
        let summary = SecCertificateCopySubjectSummary(cert) as String? ?? "—"
        title(out, summary)
        let oids: [CFString] = [kSecOIDX509V1SubjectName, kSecOIDX509V1IssuerName, kSecOIDX509V1SerialNumber, kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter, kSecOIDX509V1SignatureAlgorithm]
        let values = SecCertificateCopyValues(cert, oids as CFArray, nil) as? [String: [String: Any]] ?? [:]
        func name(_ oid: CFString) -> String? {
            guard let list = values[oid as String]?[kSecPropertyKeyValue as String] as? [[String: Any]] else { return nil }
            let parts = list.compactMap { item -> String? in
                guard let label = item[kSecPropertyKeyLabel as String] as? String, let v = item[kSecPropertyKeyValue as String] else { return nil }
                return attributeName(label) + " = " + String(describing: v)
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        func date(_ oid: CFString) -> Date? {
            let v = values[oid as String]?[kSecPropertyKeyValue as String]
            if let d = v as? Date { return d }
            if let n = v as? NSNumber { return Date(timeIntervalSinceReferenceDate: n.doubleValue) }
            return nil
        }
        if let s = name(kSecOIDX509V1SubjectName) { line(out, String(localized: "Issued to"), s) }
        if let s = name(kSecOIDX509V1IssuerName) { line(out, String(localized: "Issued by"), s) }
        if let serial = values[kSecOIDX509V1SerialNumber as String]?[kSecPropertyKeyValue as String] as? String { line(out, String(localized: "Serial number"), serial) }
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        if let from = date(kSecOIDX509V1ValidityNotBefore), let to = date(kSecOIDX509V1ValidityNotAfter) {
            let state = to < Date() ? String(localized: "expired") : (from > Date() ? String(localized: "not valid yet") : String(localized: "valid"))
            line(out, String(localized: "Validity"), "\(formatter.string(from: from)) – \(formatter.string(from: to)) (\(state))")
        }
        if let key = SecCertificateCopyKey(cert), let attrs = SecKeyCopyAttributes(key) as? [String: Any] {
            let type = attrs[kSecAttrKeyType as String] as? String
            let bits = attrs[kSecAttrKeySizeInBits as String] as? Int ?? 0
            let kind = type == (kSecAttrKeyTypeRSA as String) ? "RSA" : (type == (kSecAttrKeyTypeECSECPrimeRandom as String) ? "EC" : String(localized: "other"))
            line(out, String(localized: "Public key"), "\(kind), \(bits) bit")
        }
        if let algorithm = values[kSecOIDX509V1SignatureAlgorithm as String]?[kSecPropertyKeyValue as String] as? [[String: Any]],
            let first = algorithm.first(where: { ($0[kSecPropertyKeyLabel as String] as? String) == "Algorithm" })?[kSecPropertyKeyValue as String] as? String
        {
            let algorithm = signatureName(first).map { $0 + " (" + first + ")" } ?? first
            line(out, String(localized: "Signature algorithm"), algorithm)
        }
        line(out, "SHA-256", hex(SHA256.hash(data: der)))
        line(out, "SHA-1", hex(Insecure.SHA1.hash(data: der)))
    }

    /// A provisioning profile is a CMS message around a property list: the list is read and its main fields shown.
    nonisolated static func profile(_ data: Data, into out: NSMutableAttributedString) throws {
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder else { throw PreviewReadError.unsupported }
        let ok = data.withUnsafeBytes { CMSDecoderUpdateMessage(decoder, $0.baseAddress!, data.count) == errSecSuccess } && CMSDecoderFinalizeMessage(decoder) == errSecSuccess
        var content: CFData?
        guard ok, CMSDecoderCopyContent(decoder, &content) == errSecSuccess, let content,
            let plist = try? PropertyListSerialization.propertyList(from: content as Data, format: nil) as? [String: Any]
        else { throw PreviewReadError.unsupported }
        title(out, plist["Name"] as? String ?? String(localized: "Provisioning profile"))
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        func put(_ label: String, _ key: String) { if let v = plist[key] { line(out, label, "\(v)") } }
        put(String(localized: "App ID name"), "AppIDName")
        put(String(localized: "Team"), "TeamName")
        if let ids = plist["TeamIdentifier"] as? [String] { line(out, String(localized: "Team identifier"), ids.joined(separator: ", ")) }
        if let platform = plist["Platform"] as? [String] { line(out, String(localized: "Platform"), platform.joined(separator: ", ")) }
        if let created = plist["CreationDate"] as? Date { line(out, String(localized: "Created"), formatter.string(from: created)) }
        if let expires = plist["ExpirationDate"] as? Date {
            line(out, String(localized: "Expires"), formatter.string(from: expires) + " (" + (expires < Date() ? String(localized: "expired") : String(localized: "valid")) + ")")
        }
        put("UUID", "UUID")
        if plist["ProvisionsAllDevices"] as? Bool == true { line(out, String(localized: "Devices"), String(localized: "All devices (enterprise)")) } else if let devices = plist["ProvisionedDevices"] as? [String] {
            let count = devices.count
            line(out, String(localized: "Devices"), String(localized: "\(count) devices"))
        }
        if let ent = plist["Entitlements"] as? [String: Any] { line(out, String(localized: "Entitlements"), ent.keys.sorted().joined(separator: "\n")) }
        if let certs = plist["DeveloperCertificates"] as? [Data] {
            let names = certs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData).flatMap { SecCertificateCopySubjectSummary($0) as String? } }
            if !names.isEmpty { line(out, String(localized: "Signing certificates"), names.joined(separator: "\n")) }
        }
    }
}

@MainActor
final class CertificateView: FlippedView {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var generation = 0
    var onUnsupported: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        text.isEditable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 10, height: 10)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        message.font = Metrics.textXs
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.isHidden = true
        [scroll, message].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        text.textContainer?.containerSize = NSSize(width: max(bounds.width - 20, 40), height: 1e7)
        message.frame = NSRect(x: 16, y: bounds.midY - 20, width: max(bounds.width - 32, 20), height: 40)
    }

    func load(_ url: URL) {
        generation += 1
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try CertificateInfo.describe(url) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(let s): self.text.textStorage?.setAttributedString(s)
                    case .failure(let error):
                        if case PreviewReadError.unsupported = error, let f = self.onUnsupported { return f() }
                        self.message.stringValue = error.localizedDescription
                        self.message.isHidden = false
                    }
                }
            }
        }
    }

    var plain: String { text.string }
}
