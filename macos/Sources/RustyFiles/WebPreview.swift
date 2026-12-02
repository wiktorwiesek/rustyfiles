import AppKit
import UniformTypeIdentifiers
import WebKit

/// A web view that shows a document and nothing else: no JavaScript, no network (a content rule blocks every
/// http, https, ftp, file and websocket load), no stored data, no downloads, no popups, and a click on a link
/// goes nowhere (or to `onLink`). The content is given as a string, or comes from a private scheme served by the app.
@MainActor
final class OfflineWebView: FlippedView, WKNavigationDelegate {
    let web: WKWebView
    var onLink: ((URL) -> Void)?
    var onFinish: (() -> Void)?
    private var pending: (() -> Void)?
    /// Where compiled rules are kept: WebKit's own place unless a test points it elsewhere.
    nonisolated(unsafe) static var rulesStore: URL?
    private static var rules: WKContentRuleList?
    private static var compiling = false
    private static var waiting: [() -> Void] = []
    private let allowedSchemes: Set<String>

    init(schemes: [String: WKURLSchemeHandler] = [:]) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = false
        config.defaultWebpagePreferences = prefs
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isElementFullscreenEnabled = false
        for (scheme, handler) in schemes { config.setURLSchemeHandler(handler, forURLScheme: scheme) }
        allowedSchemes = Set(["about"] + schemes.keys)
        web = WKWebView(frame: .zero, configuration: config)
        super.init(frame: .zero)
        web.navigationDelegate = self
        web.allowsLinkPreview = false
        web.allowsBackForwardNavigationGestures = false
        addSubview(web)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        web.frame = bounds
    }

    /// Runs `work` once the blocking rules are in place (they compile the first time, then are kept).
    private func withRules(_ work: @escaping () -> Void) {
        if let rules = Self.rules {
            web.configuration.userContentController.add(rules)
            return work()
        }
        Self.waiting.append { [weak self] in
            guard let self, let rules = Self.rules else { return }
            self.web.configuration.userContentController.removeAllContentRuleLists()
            self.web.configuration.userContentController.add(rules)
            work()
        }
        guard !Self.compiling else { return }
        Self.compiling = true
        // one rule for each scheme: the url filter has no alternation
        let json = """
            [{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
             {"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}},
             {"trigger":{"url-filter":"^file://"},"action":{"type":"block"}},
             {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}]
            """
        let store = Self.rulesStore.flatMap { WKContentRuleListStore(url: $0) } ?? WKContentRuleListStore.default()
        store?.compileContentRuleList(forIdentifier: "rustyfiles-offline", encodedContentRuleList: json) { list, _ in
            MainActor.assumeIsolated {
                Self.rules = list
                Self.compiling = false
                let queued = Self.waiting
                Self.waiting = []
                queued.forEach { $0() }
            }
        }
    }

    func load(html: String) {
        web.stopLoading()
        withRules { [weak self] in self?.web.loadHTMLString(html, baseURL: nil) }
    }

    func load(url: URL) {
        web.stopLoading()
        withRules { [weak self] in self?.web.load(URLRequest(url: url)) }
    }

    func teardown() {
        web.stopLoading()
        web.navigationDelegate = nil
        web.removeFromSuperview()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        let scheme = url?.scheme?.lowercased() ?? ""
        if navigationAction.navigationType == .linkActivated {
            // a link inside the document may be one the owner follows (an EPUB's next chapter); nothing else goes anywhere
            if allowedSchemes.contains(scheme), let url { onLink?(url) }
            return decisionHandler(.cancel)
        }
        decisionHandler(navigationAction.navigationType == .other && allowedSchemes.contains(scheme) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish?() }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
    }

    func find(_ text: String) {
        guard !text.isEmpty else { return }
        web.find(text, configuration: WKFindConfiguration()) { _ in }
    }
}

/// Markdown or HTML: the rendered page, or its source, by a switch. The page is built from at most
/// `documentBytes` of the file, off the main thread.
@MainActor
final class DocumentPreviewView: FlippedView {
    private let modes = NSSegmentedControl(labels: [String(localized: "Rendered"), String(localized: "Source")], trackingMode: .selectOne, target: nil, action: nil)
    private let search = NSSearchField()
    private let web = OfflineWebView()
    private let code = CodePreviewView(frame: .zero)
    private let bar = FlippedView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var generation = 0
    var onUnsupported: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        modes.selectedSegment = 0
        modes.controlSize = .small
        modes.target = self
        modes.action = #selector(modeChanged)
        search.placeholderString = String(localized: "Find")
        search.controlSize = .small
        search.font = Metrics.textXs
        search.target = self
        search.action = #selector(findChanged)
        message.font = Metrics.textXs
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        [modes, search].forEach(bar.addSubview)
        [web, code, bar, message].forEach(addSubview)
        code.isHidden = true
        message.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width
        bar.frame = NSRect(x: 0, y: 0, width: w, height: 30)
        modes.frame = NSRect(x: 6, y: 4, width: min(170, w * 0.5), height: 22)
        search.frame = NSRect(x: modes.frame.maxX + 6, y: 4, width: max(w - modes.frame.maxX - 12, 40), height: 22)
        let body = NSRect(x: 0, y: 30, width: w, height: max(bounds.height - 30, 20))
        web.frame = body
        code.frame = body
        message.frame = NSRect(x: 16, y: body.midY - 20, width: max(w - 32, 20), height: 40)
    }

    func load(_ url: URL, kind: RichKind) {
        generation += 1
        let gen = generation
        message.stringValue = String(localized: "Loading…")
        message.isHidden = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () -> (String, PreparedCode) in
                let prefix = try PreviewText.readPrefix(url, limit: PreviewLimits.documentBytes)
                guard PreviewText.looksLikeText(prefix.data) else { throw PreviewReadError.unsupported }
                let text = PreviewText.decode(prefix.data, truncated: prefix.truncated)
                let size = PreviewText.bytes(prefix.fileSize)
                let note = prefix.truncated ? String(localized: "Only the beginning of this \(size) file is shown.") : nil
                switch kind {
                case .markdown:
                    var body = MarkdownHTML.render(text)
                    if let note { body += "<p class=\"note\">" + MarkdownHTML.escape(note) + "</p>" }
                    return (MarkdownHTML.page(body: body), PreparedCode.make(text, language: .markdown, note: note))
                default:
                    return (text, PreparedCode.make(text, language: .xml, note: note))
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(let (html, source)):
                        self.message.isHidden = true
                        self.web.load(html: html)
                        self.code.show(source)
                        self.modes.selectedSegment == 1 ? self.showSource() : self.showRendered()
                    case .failure(let error):
                        if case PreviewReadError.unsupported = error, let f = self.onUnsupported { return f() }
                        self.message.stringValue = error.localizedDescription
                    }
                }
            }
        }
    }

    private func showRendered() {
        web.isHidden = false
        code.isHidden = true
        search.isHidden = false
    }

    private func showSource() {
        web.isHidden = true
        code.isHidden = false
        search.isHidden = true
    }

    @objc private func modeChanged() { modes.selectedSegment == 0 ? showRendered() : showSource() }
    @objc private func findChanged() { web.find(search.stringValue) }

    func teardown() {
        generation += 1
        web.teardown()
    }

    func demoSource() {
        modes.selectedSegment = 1
        showSource()
    }
}

// MARK: EPUB

/// An EPUB read from its zip: the spine (chapters in reading order) and the titles the contents list gives them.
final class EPUBBook {
    let zip: ZipArchive
    private(set) var spine: [String] = []
    private(set) var titles: [String: String] = [:]
    private(set) var title = ""

    nonisolated init(url: URL) throws {
        zip = try ZipArchive(url: url)
        let container = try zip.read(named: "META-INF/container.xml", limit: 1 << 20)
        var rootFile = ""
        let cw = XMLWalker()
        cw.start = { name, a in if name == "rootfile", rootFile.isEmpty, let p = a["full-path"] { rootFile = p } }
        cw.run(container)
        guard !rootFile.isEmpty else { throw PreviewReadError.corrupt(String(localized: "This isn’t a readable EPUB.")) }
        let opf = try zip.read(named: rootFile, limit: 8 << 20)
        let base = (rootFile as NSString).deletingLastPathComponent
        var manifest: [String: (href: String, props: String, type: String)] = [:]
        var itemrefs: [String] = []
        var tocID: String?
        var inTitle = false
        var bookTitle = ""
        let ow = XMLWalker()
        ow.start = { name, a in
            switch name {
            case "item": if let id = a["id"], let href = a["href"] { manifest[id] = (href, a["properties"] ?? "", a["media-type"] ?? "") }
            case "itemref": if let id = a["idref"] { itemrefs.append(id) }
            case "spine": tocID = a["toc"]
            case "dc:title": inTitle = bookTitle.isEmpty
            default: break
            }
        }
        ow.text = { s in if inTitle { bookTitle += s } }
        ow.end = { name in if name == "dc:title" { inTitle = false } }
        ow.run(opf)
        title = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        func resolve(_ href: String, from dir: String) -> String {
            let decoded = href.removingPercentEncoding ?? href
            let path = dir.isEmpty ? decoded : dir + "/" + decoded
            var parts: [String] = []
            for p in path.split(separator: "/") {
                if p == ".." { _ = parts.popLast() } else if p != "." { parts.append(String(p)) }
            }
            return parts.joined(separator: "/")
        }
        spine = itemrefs.compactMap { manifest[$0].map { resolve($0.href, from: base) } }.filter { zip.entry(named: $0) != nil }
        guard !spine.isEmpty else { throw PreviewReadError.corrupt(String(localized: "This EPUB has no chapters.")) }
        // titles from the navigation document (EPUB 3) or the NCX (EPUB 2)
        let navItem = manifest.values.first { $0.props.contains("nav") }
        let ncxItem = tocID.flatMap { manifest[$0] } ?? manifest.values.first { $0.type == "application/x-dtbncx+xml" }
        if let nav = navItem, let data = try? zip.read(named: resolve(nav.href, from: base), limit: 4 << 20) {
            let navDir = (resolve(nav.href, from: base) as NSString).deletingLastPathComponent
            var href: String?
            var label = ""
            let nw = XMLWalker()
            nw.start = { name, a in if name == "a" { href = a["href"]; label = "" } }
            nw.text = { s in if href != nil { label += s } }
            nw.end = { [self] name in
                if name == "a", let h = href {
                    let key = resolve(String(h.split(separator: "#").first ?? ""), from: navDir)
                    let t = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    if titles[key] == nil, !t.isEmpty { titles[key] = t }
                    href = nil
                }
            }
            nw.run(data)
        } else if let ncx = ncxItem, let data = try? zip.read(named: resolve(ncx.href, from: base), limit: 4 << 20) {
            let ncxDir = (resolve(ncx.href, from: base) as NSString).deletingLastPathComponent
            var labels: [String] = []
            var inText = false
            var current = ""
            let nw = XMLWalker()
            nw.start = { name, a in
                switch name {
                case "navPoint": labels.append("")
                case "text": inText = true; current = ""
                case "content":
                    if let src = a["src"], let l = labels.last {
                        let key = resolve(String(src.split(separator: "#").first ?? ""), from: ncxDir)
                        if self.titles[key] == nil, !l.isEmpty { self.titles[key] = l }
                    }
                default: break
                }
            }
            nw.text = { s in if inText { current += s } }
            nw.end = { name in
                if name == "text" {
                    inText = false
                    if !labels.isEmpty { labels[labels.count - 1] = current.trimmingCharacters(in: .whitespacesAndNewlines) }
                } else if name == "navPoint", !labels.isEmpty { labels.removeLast() }
            }
            nw.run(data)
        }
    }

    func chapterTitle(_ index: Int) -> String {
        let n = index + 1
        return titles[spine[index]] ?? String(localized: "Chapter \(n)")
    }
}

/// Serves a book's files to its web view under "rfepub://book/<path>": only files that are in the zip, each
/// at most `epubResourceBytes`. A chapter comes with a policy that lets only the book's own images, styles and fonts load.
final class EPUBSchemeHandler: NSObject, WKURLSchemeHandler {
    private let book: EPUBBook

    init(book: EPUBBook) { self.book = book }

    private static func mime(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "xhtml", "html", "htm": "text/html"
        case "css": "text/css"
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "gif": "image/gif"
        case "svg": "image/svg+xml"
        case "webp": "image/webp"
        case "otf": "font/otf"
        case "ttf": "font/ttf"
        case "woff": "font/woff"
        default: "application/octet-stream"
        }
    }

    /// Tasks WebKit has stopped: answering one afterwards raises an exception. Touched on the main thread only.
    private var stopped = Set<ObjectIdentifier>()

    /// Unpacking happens off the main thread; the answer goes back to WebKit on it.
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        let path = String(url.path.dropFirst()).removingPercentEncoding ?? ""
        let zip = book.zip
        let id = ObjectIdentifier(task)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let data = zip.entry(named: path).flatMap { try? zip.read($0, limit: PreviewLimits.epubResourceBytes).data }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.stopped.remove(id) != nil { return }
                guard let data else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
                let type = Self.mime(path)
                var headers = ["Content-Type": type.hasPrefix("text/") ? type + "; charset=utf-8" : type, "Content-Length": String(data.count)]
                if type == "text/html" {
                    headers["Content-Security-Policy"] = "default-src 'none'; img-src rfepub: data:; style-src rfepub: 'unsafe-inline'; font-src rfepub: data:"
                }
                task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
                task.didReceive(data)
                task.didFinish()
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { stopped.insert(ObjectIdentifier(task)) }
}

/// An EPUB's chapters, one at a time, with a list of them and previous / next buttons.
@MainActor
final class EPUBPreviewView: FlippedView {
    private let bar = FlippedView()
    private let chapters = NSPopUpButton(frame: .zero, pullsDown: false)
    private let previous = NSButton()
    private let next = NSButton()
    private var web: OfflineWebView?
    private var book: EPUBBook?
    private var index = 0
    private let message = NSTextField(wrappingLabelWithString: "")
    private var generation = 0
    var onUnsupported: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        chapters.controlSize = .small
        chapters.font = Metrics.textXs
        chapters.target = self
        chapters.action = #selector(chosen)
        for (b, symbol, label, action) in [
            (previous, "chevron.left", String(localized: "Previous chapter"), #selector(goPrevious)),
            (next, "chevron.right", String(localized: "Next chapter"), #selector(goNext)),
        ] {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            b.bezelStyle = .accessoryBarAction
            b.isBordered = false
            b.target = self
            b.action = action
            b.toolTip = label
            bar.addSubview(b)
        }
        bar.addSubview(chapters)
        message.font = Metrics.textXs
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        [bar, message].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width
        bar.frame = NSRect(x: 0, y: 0, width: w, height: 30)
        previous.frame = NSRect(x: 4, y: 4, width: 22, height: 22)
        next.frame = NSRect(x: w - 26, y: 4, width: 22, height: 22)
        chapters.frame = NSRect(x: 30, y: 4, width: max(w - 60, 40), height: 22)
        web?.frame = NSRect(x: 0, y: 30, width: w, height: max(bounds.height - 30, 20))
        message.frame = NSRect(x: 16, y: bounds.midY - 20, width: max(w - 32, 20), height: 40)
    }

    func load(_ url: URL) {
        generation += 1
        let gen = generation
        message.stringValue = String(localized: "Loading…")
        message.isHidden = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try EPUBBook(url: url) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(let book):
                        self.book = book
                        self.message.isHidden = true
                        let web = OfflineWebView(schemes: ["rfepub": EPUBSchemeHandler(book: book)])
                        web.onLink = { [weak self] link in self?.follow(link) }
                        self.web = web
                        self.addSubview(web)
                        self.chapters.removeAllItems()
                        for i in 0..<book.spine.count { self.chapters.addItem(withTitle: book.chapterTitle(i)) }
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
        guard let book, i >= 0, i < book.spine.count else { return }
        index = i
        chapters.selectItem(at: i)
        previous.isEnabled = i > 0
        next.isEnabled = i + 1 < book.spine.count
        var c = URLComponents()
        c.scheme = "rfepub"
        c.host = "book"
        c.path = "/" + book.spine[i]
        if let u = c.url { web?.load(url: u) }
        needsLayout = true
    }

    private func follow(_ link: URL) {
        guard let book else { return }
        let path = String(link.path.dropFirst()).removingPercentEncoding ?? ""
        if let i = book.spine.firstIndex(of: path) { show(i) }
    }

    @objc private func chosen() { show(chapters.indexOfSelectedItem) }
    @objc private func goPrevious() { show(index - 1) }
    @objc private func goNext() { show(index + 1) }

    func teardown() {
        generation += 1
        web?.teardown()
    }

    func demoChapter(_ i: Int) { show(i) }
}
