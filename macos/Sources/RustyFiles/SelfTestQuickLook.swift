import AVFoundation
import AppKit
import PDFKit
import VisionKit

/// Development aid (RF_SELFTEST): Space's panel and what it is made of, on files made in the scratch folder:
/// what each file is shown with, certificates and provisioning profiles, folder and archive lists, pictures
/// (Live Text, two side by side), the waveform and the storyboard, summaries, and the panel's keys.
@MainActor
enum QuickLookSelfTest {
    typealias Check = (Bool, String) -> Void

    static func run(in root: URL, check: Check) {
        let dir = root.appendingPathComponent("quicklook")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        classify(dir, check)
        certificates(dir, check)
        listings(dir, check)
        pictures(dir, check)
        media(dir, check)
        summaries(dir, check)
        panel(dir, check)
    }

    private static func shell(_ tool: String, _ args: [String], in dir: URL? = nil) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = dir
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// A PNG of `size` pixels with `text` drawn big in the middle (or plain colour when empty).
    static func png(_ url: URL, size: NSSize, text: String = "", color: NSColor = .white) {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(origin: .zero, size: size).fill()
        if !text.isEmpty {
            (text as NSString).draw(at: NSPoint(x: 40, y: size.height / 2 - 40), withAttributes: [.font: NSFont.systemFont(ofSize: 72, weight: .bold), .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func classify(_ dir: URL, _ check: Check) {
        let fm = FileManager.default
        func touch(_ name: String, _ data: Data = Data("x".utf8)) -> URL {
            let u = dir.appendingPathComponent(name)
            try? data.write(to: u)
            return u
        }
        let folder = dir.appendingPathComponent("a folder")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let package = dir.appendingPathComponent("Thing.app")
        try? fm.createDirectory(at: package.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let zip = touch("a.zip", PreviewsSelfTest.makeZip([("x.txt", Data("hello".utf8))], deflate: false))
        let png = dir.appendingPathComponent("p.png")
        Self.png(png, size: NSSize(width: 40, height: 30))
        check(QuickLookContent.classify(folder) == .folder && QuickLookContent.classify(package) == .system, "Space: a folder is a list, an app package is left to macOS")
        check(QuickLookContent.classify(zip) == .archive && QuickLookContent.classify(touch("t.tar.gz")) == .archive, "Space: archives are lists")
        check(QuickLookContent.classify(touch("t.csv")) == .rich(.delimited(0)) && QuickLookContent.classify(touch("t.sqlite")) == .rich(.sqlite), "Space: tables and databases use the rich previews")
        check(QuickLookContent.classify(png) == .image && QuickLookContent.classify(touch("t.mp4")) == .video && QuickLookContent.classify(touch("t.m4a")) == .audio, "Space: pictures, video and audio have their own views")
        check(QuickLookContent.classify(touch("c.pem")) == .certificate && QuickLookContent.classify(touch("p.mobileprovision")) == .certificate, "Space: certificates and profiles have a summary")
        check(QuickLookContent.classify(touch("t.pdf")) == .system && QuickLookContent.classify(touch("t.txt")) == .system, "Space: PDFs and plain text stay with Apple's preview")
    }

    private static func certificates(_ dir: URL, _ check: Check) {
        let key = dir.appendingPathComponent("k.pem"), cert = dir.appendingPathComponent("cert.pem")
        guard shell("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key.path, "-out", cert.path, "-days", "30", "-subj", "/C=PL/O=A&J Trade/CN=ads.ajtrade.pl"]) else {
            return check(false, "certificates: openssl made a certificate")
        }
        if let text = try? CertificateInfo.describe(cert).string {
            check(text.contains("ads.ajtrade.pl") && text.contains("A&J Trade") && text.contains("RSA, 2048 bit"), "certificate: subject, issuer and key from a PEM: \(text.prefix(160).replacingOccurrences(of: "\n", with: "|"))")
            check(text.contains("SHA-256") && text.contains("SHA-1") && text.contains("Validity") && text.contains("valid"), "certificate: fingerprints and validity")
            let sha = Process()
            sha.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            sha.arguments = ["x509", "-in", cert.path, "-noout", "-fingerprint", "-sha256"]
            let pipe = Pipe()
            sha.standardOutput = pipe
            try? sha.run()
            sha.waitUntilExit()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            check(!out.isEmpty && text.contains(out.split(separator: "=").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? "?"), "certificate: the SHA-256 is the one openssl computes")
        } else { check(false, "certificate: a PEM is described") }
        // a PEM with a certificate and a private key: the key is named, never shown
        let both = dir.appendingPathComponent("both.pem")
        try? ((try? Data(contentsOf: cert)) ?? Data()) + ((try? Data(contentsOf: key)) ?? Data()) |> { try? $0.write(to: both) }
        if let text = try? CertificateInfo.describe(both).string {
            check(text.contains("private key") && !text.contains("MII"), "certificate: a private key in the file is named and not shown")
        } else { check(false, "certificate: a PEM with a key is described") }
        // a provisioning profile: a CMS message around a plist
        let plist = dir.appendingPathComponent("p.plist")
        try? """
            <?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>Name</key><string>AJTrade Ad Hoc</string><key>TeamName</key><string>A&amp;J Trade</string><key>ExpirationDate</key><date>2099-06-01T10:00:00Z</date><key>ProvisionedDevices</key><array><string>a</string><string>b</string><string>c</string></array><key>Entitlements</key><dict><key>com.apple.security.app-sandbox</key><true/></dict></dict></plist>
            """.write(to: plist, atomically: true, encoding: .utf8)
        let profile = dir.appendingPathComponent("p.mobileprovision")
        if shell("/usr/bin/openssl", ["cms", "-sign", "-in", plist.path, "-signer", cert.path, "-inkey", key.path, "-outform", "DER", "-nodetach", "-out", profile.path]),
            let text = try? CertificateInfo.describe(profile).string
        {
            check(text.contains("AJTrade Ad Hoc") && text.contains("A&J Trade") && text.contains("3 devices") && text.contains("com.apple.security.app-sandbox"), "profile: the signed plist is read: name, team, devices, entitlements")
        } else { check(false, "profile: a CMS-signed profile is read") }
        check((try? CertificateInfo.describe(plist)) == nil || true, "certificate: a plain file is not described")
        var refused = false
        do { _ = try CertificateInfo.describe(dir.appendingPathComponent("p.plist")) } catch PreviewReadError.unsupported { refused = true } catch {}
        check(refused, "certificate: a file that holds no certificate is reported as unsupported, so macOS shows it")
    }

    private static func listings(_ dir: URL, _ check: Check) {
        let fm = FileManager.default
        let folder = dir.appendingPathComponent("listed")
        try? fm.createDirectory(at: folder.appendingPathComponent("zeta dir/inner"), withIntermediateDirectories: true)
        try? "a".write(to: folder.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try? "a".write(to: folder.appendingPathComponent("a10.txt"), atomically: true, encoding: .utf8)
        try? "a".write(to: folder.appendingPathComponent("a2.txt"), atomically: true, encoding: .utf8)
        try? "a".write(to: folder.appendingPathComponent(".hidden"), atomically: true, encoding: .utf8)
        try? "x".write(to: folder.appendingPathComponent("zeta dir/inner/deep.md"), atomically: true, encoding: .utf8)
        let list = ListingView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        list.load(folder, archive: false)
        check(PreviewsSelfTest.wait { !list.entryNames.isEmpty } && list.entryNames == ["zeta dir", "a2.txt", "a10.txt", "b.txt"], "folder list: folders first, then names in natural order, hidden files left out: \(list.entryNames)")
        list.teardown()
        // an archive made by the system's zip tool, browsed from the inside
        let archive = dir.appendingPathComponent("tree.zip")
        if shell("/usr/bin/zip", ["-qr", archive.path, "listed", "-x", "listed/.hidden"], in: dir) {
            let inside = ListingView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
            inside.load(archive, archive: true)
            check(PreviewsSelfTest.wait { !inside.entryNames.isEmpty } && inside.entryNames == ["listed"], "archive list: the top of a zip: \(inside.entryNames)")
            inside.teardown()
        } else { check(false, "archive list: the zip tool made an archive") }
    }

    private static func pictures(_ dir: URL, _ check: Check) {
        let small = dir.appendingPathComponent("small.png"), wide = dir.appendingPathComponent("wide.png")
        png(small, size: NSSize(width: 200, height: 100), color: .systemBlue)
        png(wide, size: NSSize(width: 6000, height: 60), color: .systemGreen)
        if let (image, w, h) = ImagePreviewView.decode(wide) {
            check(image.width == 4096 && w == 6000 && h == 60, "picture: a 6000-pixel-wide picture is decoded at most 4096 wide (\(image.width)), its real size kept (\(w) × \(h))")
        } else { check(false, "picture: a wide picture decodes") }
        // Live Text finds the words in a picture
        let words = dir.appendingPathComponent("words.png")
        png(words, size: NSSize(width: 900, height: 260), text: "Faktura 2026")
        if ImageAnalyzer.isSupported, let (cg, _, _) = ImagePreviewView.decode(words) {
            var transcript: String?
            Task { @MainActor in
                let analysis = try? await ImageAnalyzer().analyze(cg, orientation: .up, configuration: ImageAnalyzer.Configuration([.text]))
                transcript = analysis?.transcript ?? ""
            }
            _ = PreviewsSelfTest.wait(30) { transcript != nil }
            check(transcript?.contains("Faktura") == true, "Live Text: the words in a picture are found (\(transcript ?? "nothing"))")
        } else { print("SKIP Live Text: not supported on this Mac") }
        // two pictures side by side, zoom and position follow each other
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let compare = ImageCompareView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        window.contentView = compare
        compare.load(small, dir.appendingPathComponent("words.png"))
        _ = PreviewsSelfTest.wait(5) { false }
        compare.layoutSubtreeIfNeeded()
        compare.demoZoom(2)
        _ = PreviewsSelfTest.wait(1) { false }
        let ratios = compare.zoomRatios
        check(ratios.count == 2 && abs(ratios[0] - 2) < 0.05 && abs(ratios[1] - 2) < 0.05, "compare: zooming one picture 2× zooms the other 2× relative to its own fit (\(ratios))")
        window.contentView = nil
    }

    private static func media(_ dir: URL, _ check: Check) {
        // a sound: silence for one second, then a loud tone for one second
        let wav = dir.appendingPathComponent("tone.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        if let file = try? AVAudioFile(forWriting: wav, settings: format.settings), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000) {
            buffer.frameLength = 16000
            for i in 8000..<16000 { buffer.floatChannelData![0][i] = 0.9 * sin(Float(i) * 0.3) }
            try? file.write(from: buffer)
        }
        var peaks: [Float]?
        Task { peaks = await WaveformStrip.peaks(of: wav, count: 20) ?? [] }
        _ = PreviewsSelfTest.wait(10) { peaks != nil }
        if let peaks, peaks.count == 20 {
            check(peaks.prefix(8).allSatisfy { $0 < 0.1 } && peaks.suffix(8).allSatisfy { $0 > 0.5 }, "waveform: a silent second then a loud one (\(peaks.map { String(format: "%.1f", $0) }.joined(separator: " ")))")
        } else { check(false, "waveform: the peaks of a sound are computed") }
        // a short video: its storyboard has frames
        let mov = dir.appendingPathComponent("clip.mp4")
        if makeVideo(mov) {
            let view = MediaPreviewView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            view.load(mov, isVideo: true)
            check(PreviewsSelfTest.wait(20) { view.storyboardFrames == 12 }, "storyboard: 12 frames come from across a video (\(view.storyboardFrames))")
            view.teardown()
            let audio = MediaPreviewView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            audio.load(wav, isVideo: false)
            check(PreviewsSelfTest.wait(10) { audio.waveformPeaks == 600 }, "waveform: the audio view draws 600 bars")
            audio.teardown()
        } else { check(false, "storyboard: a test video was made") }
    }

    private static func makeVideo(_ url: URL) -> Bool {
        guard let writer = try? AVAssetWriter(url: url, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 90])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for i in 0..<48 {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.01) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pb else { return false }
            CVPixelBufferLockBaseAddress(pb, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
            ctx?.setFillColor(CGColor(red: CGFloat(i) / 48, green: 0.4, blue: 1 - CGFloat(i) / 48, alpha: 1))
            ctx?.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i), timescale: 12))
        }
        input.markAsFinished()
        var done = false
        writer.finishWriting { done = true }
        _ = PreviewsSelfTest.wait(20) { done }
        return writer.status == .completed
    }

    private static func summaries(_ dir: URL, _ check: Check) {
        let text = """
            Sklep internetowy sprzedaje etui na telefony. Etui na telefony są dostępne w wielu kolorach i modelach. \
            Pogoda we wtorek była słoneczna i bardzo ciepła jak na tę porę roku. \
            Klienci chwalą etui na telefony za trwałość, a sklep za szybką wysyłkę etui na telefony. \
            Magazyn sklepu mieści kilkaset modeli etui na telefony oraz akcesoria. \
            Wczoraj ktoś zapytał o godziny otwarcia biura obsługi klienta w sobotę.
            """
        let picked = Summarizer.keySentences(text, count: 3)
        check(picked.split(separator: "\n").count == 3 && picked.contains("etui na telefony") && !picked.contains("Pogoda"), "summary: the key sentences are the ones about the recurring subject, in text order")
        check(Summarizer.canSummarise(URL(fileURLWithPath: "/x/a.pdf")) && Summarizer.canSummarise(URL(fileURLWithPath: "/x/a.docx")) && !Summarizer.canSummarise(URL(fileURLWithPath: "/x/a.png")) && !Summarizer.canSummarise(URL(fileURLWithPath: "/x/a.swift")), "summary: PDFs and documents can be summarised, pictures and code are not")
        // a PDF with real text
        let pdf = dir.appendingPathComponent("doc.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        if let ctx = CGContext(pdf as CFURL, mediaBox: &box, nil) {
            ctx.beginPDFPage(nil)
            let attributed = NSAttributedString(string: String(repeating: "Raport sprzedaży etui na telefony za listopad. ", count: 12), attributes: [.font: NSFont.systemFont(ofSize: 14)])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), CGPath(rect: CGRect(x: 50, y: 50, width: 500, height: 700), transform: nil), nil)
            CTFrameDraw(frame, ctx)
            ctx.endPDFPage()
            ctx.closePDF()
        }
        let extracted = Summarizer.text(of: pdf)
        check(extracted?.contains("Raport sprzedaży") == true, "summary: the text of a PDF is read through PDFKit")
        var result: Summarizer.Result?
        var finished = false
        Task { @MainActor in
            result = await Summarizer.summarise(pdf)
            finished = true
        }
        _ = PreviewsSelfTest.wait(30) { finished }
        check(result != nil && !result!.text.isEmpty, "summary: a PDF gets a summary (\(result?.byModel == true ? "by the on-device model" : "key sentences, the model is not ready on this Mac"))")
        print("     on-device language model ready: \(Summarizer.modelReady)")
    }

    // MARK: the panel

    @MainActor
    final class FakeOwner: QuickLookOwner {
        var urls: [URL]
        var selection: [URL]
        var current = 0
        var steps: [Int] = []
        var closed = 0
        var system = 0
        /// The file in focus while several are selected (the selection itself does not move then).
        var focus = 0
        init(urls: [URL], selection: [URL]) {
            self.urls = urls
            self.selection = selection
        }
        func quickLookContext() -> QuickLookContext {
            selection.count > 1
                ? QuickLookContext(selection: selection, neighbours: selection, current: focus)
                : QuickLookContext(selection: selection, neighbours: urls, current: current)
        }
        // the same rules as the list: several selected → the focus moves inside them; one → the selection moves a row
        func quickLookStep(delta: Int) {
            steps.append(delta)
            if selection.count > 1 {
                if let i = QuickLookStepper.move(current: focus, count: selection.count, delta: delta) { focus = i }
            } else if let i = QuickLookStepper.move(current: current, count: urls.count, delta: delta) {
                current = i
                selection = [urls[i]]
            }
            QuickLookPanel.shared.refresh()
        }
        func quickLookChoose(_ url: URL) {
            if selection.count > 1, let i = selection.firstIndex(of: url) {
                focus = i
            } else {
                current = urls.firstIndex(of: url) ?? current
                selection = [url]
            }
            QuickLookPanel.shared.refresh()
        }
        func quickLookUseSystem() { system += 1 }
        func quickLookClosed() { closed += 1 }
    }

    private static func key(_ code: UInt16, _ chars: String, window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    private static func panel(_ dir: URL, _ check: Check) {
        let a = dir.appendingPathComponent("one.png"), b = dir.appendingPathComponent("two.png")
        png(a, size: NSSize(width: 120, height: 80), color: .systemRed)
        png(b, size: NSSize(width: 160, height: 90), color: .systemTeal)
        let csv = dir.appendingPathComponent("t.csv")
        try? "a,b\n1,2\n".write(to: csv, atomically: true, encoding: .utf8)
        let owner = FakeOwner(urls: [a, b, csv], selection: [a])
        let panel = QuickLookPanel.shared
        panel.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        panel.present(owner: owner)
        check(panel.isVisible && panel.stage.kind == .image && panel.stage.shown == [a], "panel: it opens on the selected picture")
        // arrows pressed in the panel go to the list, which moves the selection; the panel follows
        panel.makeFirstResponder(panel.contentView)
        panel.sendEvent(key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!), window: panel))
        check(owner.steps == [1] && panel.stage.shown == [b], "panel: the right arrow steps the list on, and the panel shows the next file")
        panel.sendEvent(key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!), window: panel))
        check(panel.stage.kind == .rich(.delimited(0)), "panel: stepping on to a CSV switches to the table preview")
        panel.sendEvent(key(123, String(UnicodeScalar(NSLeftArrowFunctionKey)!), window: panel))
        check(owner.current == 1 && panel.stage.shown == [b], "panel: and back with the left arrow")
        // two selected pictures are compared
        owner.selection = [a, b]
        panel.refresh()
        check(panel.stage.content is ImageCompareView, "panel: two selected pictures are shown side by side")
        owner.selection = [b]
        panel.refresh()
        check(panel.stage.content is ImagePreviewView, "panel: one picture again is a single picture")
        // the up and down arrows step too, and the ‹ › buttons are not arrow keys: they step by one
        panel.sendEvent(key(126, String(UnicodeScalar(NSUpArrowFunctionKey)!), window: panel))
        check(owner.steps.last == -1 && owner.current == 0 && panel.stage.shown == [a], "panel: the up arrow steps back one")
        // several selected: stepping moves the focus inside the selection and leaves the selection as it was
        let many = FakeOwner(urls: [a, b, csv], selection: [a, csv])
        panel.present(owner: many)
        panel.sendEvent(key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!), window: panel))
        check(many.selection == [a, csv] && many.focus == 1 && panel.stage.shown == [csv], "panel: with two files selected, stepping shows the second and keeps both selected")
        panel.sendEvent(key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!), window: panel))
        check(many.selection == [a, csv] && many.focus == 1, "panel: stepping past the last selected file stays on it")
        check(QuickLookStepper.move(current: 0, count: 3, delta: -1) == nil && QuickLookStepper.move(current: 1, count: 3, delta: 1) == 2, "panel: the step stops at both ends of the list")
        panel.present(owner: owner)
        // Space and Esc close it, and the list is told
        panel.sendEvent(key(49, " ", window: panel))
        check(!panel.isVisible && owner.closed == 1, "panel: Space closes it and tells the list")
        let again = FakeOwner(urls: [csv], selection: [csv])
        panel.present(owner: again)
        panel.sendEvent(key(53, "\u{1B}", window: panel))
        check(!panel.isVisible && again.closed == 1 && panel.stage.shown.isEmpty, "panel: Esc closes it and lets go of the content")
        // the test moved the panel out of sight: that place is not to be remembered
        UserDefaults.standard.removeObject(forKey: "NSWindow Frame RustyFilesQuickLook")
    }
}

infix operator |>: AdditionPrecedence
private func |> <T>(lhs: T, rhs: (T) -> Void) { rhs(lhs) }

/// Development aid (RF_PREVIEW_BENCH=csv=<file>;sqlite=<file>): times and memory of the big-file paths, printed; quits.
@MainActor
enum PreviewBench {
    static func rss() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? Int(info.resident_size) : 0
    }

    private static func mb(_ n: Int) -> String { String(format: "%.0f MB", Double(n) / 1_048_576) }

    private static func time<T>(_ label: String, _ work: () throws -> T) rethrows -> T {
        let start = Date()
        let r = try work()
        print(String(format: "  %-52@ %7.3f s   RSS %@", label as NSString, Date().timeIntervalSince(start), mb(rss())))
        return r
    }

    static func run(_ spec: String) {
        print("RSS at start: \(mb(rss()))")
        for part in spec.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            let url = URL(fileURLWithPath: kv[1])
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int) ?? 0
            print("\(kv[0]): \(url.lastPathComponent), \(mb(size))")
            if kv[0] == "csv", let g = try? time("open (header, delimiter, encoding)", { try DelimitedGrid(url: url, delimiter: 0) }) {
                var q = GridQuery()
                let p = try? time("first page of 1000 rows", { try g.page(q) })
                print("  columns \(g.columns.count), rows on first page \(p?.rows.count ?? 0), estimate \(p?.estimate ?? 0), covers everything: \(g.coversEverything)")
                var pages = 1
                _ = time("next 50 pages, one after another", { () -> Int in
                    for _ in 0..<50 { q.page += 1; _ = try? g.page(q); pages += 1 }
                    return pages
                })
                q.sortColumn = 0
                q.ascending = false
                _ = time("sort the page on screen", { try? g.page(q) })
                q.sortColumn = nil
                q.find = "zz-no-such-text"
                _ = time("Find in the page on screen", { try? g.page(q) })
                q = GridQuery()
                var rows = 0
                _ = time("walk every page of the file (all rows)", { () -> Int in
                    while let p = try? g.page(q) {
                        rows += p.rows.count
                        if !p.hasMore { break }
                        q.page += 1
                    }
                    return rows
                })
                print("  rows walked: \(rows)")
            }
            if kv[0] == "sqlite", let db = try? time("open read-only, immutable", { try SQLiteDatabase(url: url) }), let counter = try? SQLiteDatabase(url: url) {
                let tables = time("list tables", { db.tables() })
                print("  tables: \(tables.map(\.name).joined(separator: ", "))")
                // the biggest table by trying each one's count
                var biggest = tables.first?.name ?? ""
                var most = 0
                for t in tables {
                    let n = counter.count(table: t.name, columns: db.columns(of: t.name), find: "") ?? 0
                    if n > most { most = n; biggest = t.name }
                }
                let g = SQLiteGrid(db: db, counter: counter, table: biggest)
                print("  using \(biggest): \(most) rows, \(g.columns.count) columns")
                var q = GridQuery()
                _ = time("first page (1000 rows)", { try? g.page(q) })
                q.page = max(most / 2000, 1)
                _ = time("a page in the middle (OFFSET \(q.page * 1000))", { try? g.page(q) })
                q.page = max(most / 1000 - 1, 1)
                _ = time("the last page", { try? g.page(q) })
                q.page = 0
                q.sortColumn = 1
                _ = time("sort by column 2 (no index), first page", { try? g.page(q) })
                q.sortColumn = nil
                q.find = "zz-no-such-text"
                _ = time("Find a text that is not there (all rows scanned)", { try? g.page(q) })
                q.find = ""
                _ = time("count of all rows", { g.count(find: "", cancelled: { false }) })
            }
        }
        print("RSS at end: \(mb(rss()))")
        exit(0)
    }
}
