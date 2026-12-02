import AppKit
import Foundation

/// App update checker: for the applications picked (or everything in /Applications) it says which have a newer
/// version, and where to get it. An app's own Info.plist says how it updates: a Sparkle appcast (`SUFeedURL`), the
/// Mac App Store (a `_MASReceipt`; the store's lookup by bundle id answers), or neither. The versions are compared
/// the way Sparkle compares them. The network is used only when the user asks, with short timeouts and HTTPS
/// only, nothing is downloaded but the feed (a few hundred kilobytes at most) and nothing is installed: a
/// result is a version and a link. The shape of the checks is adapted from Strata Files (MIT).

// MARK: - what is installed

struct InstalledApp: Sendable, Equatable {
    enum Source: Sendable, Equatable {
        case sparkle(URL)
        /// A feed address that is not allowed (not HTTPS, or this Mac).
        case refusedFeed
        case appStore(id: Int?)
        /// What macOS itself comes with.
        case macOS
        /// No feed: it updates itself (Sparkle inside) or through its maker's site.
        case itself(hasSparkle: Bool)
        case unreadable
    }

    let url: URL
    let name: String
    let bundleID: String?
    /// CFBundleShortVersionString, as the app shows it.
    let version: String?
    /// CFBundleVersion: what Sparkle compares.
    let build: String?
    let source: Source

    /// What is known of an app before its Info.plist has been read: its name from the file name.
    static func placeholder(_ url: URL) -> InstalledApp {
        InstalledApp(url: url, name: url.deletingPathExtension().lastPathComponent, bundleID: nil, version: nil, build: nil, source: .unreadable)
    }

    nonisolated static func read(_ url: URL) -> InstalledApp {
        let fallbackName = url.deletingPathExtension().lastPathComponent
        // a regular file of reasonable size only: an app from a download can name anything as its Info.plist
        guard let data = SafeRead.data(url.appendingPathComponent("Contents/Info.plist"), limit: 2_000_000),
            let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return InstalledApp(url: url, name: fallbackName, bundleID: nil, version: nil, build: nil, source: .unreadable) }
        let id = info["CFBundleIdentifier"] as? String
        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? fallbackName
        return InstalledApp(url: url, name: name, bundleID: id, version: VersionOrder.clean(info["CFBundleShortVersionString"] as? String ?? ""),
                            build: VersionOrder.clean(info["CFBundleVersion"] as? String ?? ""), source: source(of: url, info: info, bundleID: id))
    }

    private static func source(of url: URL, info: [String: Any], bundleID: String?) -> Source {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.appendingPathComponent("Contents/_MASReceipt/receipt").path) { return .appStore(id: appStoreID(url)) }
        let path = url.resolvingSymlinksInPath().path
        if ["/System/Applications/", "/System/Library/", "/System/Cryptexes/"].contains(where: path.hasPrefix) || ["com.apple.Safari", "com.apple.SafariTechnologyPreview"].contains(bundleID ?? "") {
            return .macOS
        }
        if let text = info["SUFeedURL"] as? String {
            guard let feed = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), FeedAddress.isAllowed(feed) else { return .refusedFeed }
            return .sparkle(feed)
        }
        return .itself(hasSparkle: fm.fileExists(atPath: url.appendingPathComponent("Contents/Frameworks/Sparkle.framework").path))
    }

    /// The store's id, which Spotlight records for apps installed from it.
    private static func appStoreID(_ url: URL) -> Int? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL), let value = MDItemCopyAttribute(item, "kMDItemAppStoreAdamID" as CFString) else { return nil }
        return (value as? NSNumber)?.intValue
    }

    /// The `.app` bundles directly in `folders` (not those inside other apps), sorted by name.
    static func apps(in folders: [URL]) -> [URL] {
        var out: [URL] = []
        for folder in folders {
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending })
            where name.hasSuffix(".app") && !name.hasPrefix(".") {
                out.append(folder.appendingPathComponent(name))
            }
        }
        return out
    }
}

// MARK: - feed addresses

enum FeedAddress {
    /// HTTPS, and not this Mac or a private network: an app's bundle names the address, so the request goes only where
    /// a feed on the internet would be. (Redirects are held to the same rule.)
    /// Loopback, "this network", private, link-local and shared (carrier-grade NAT, 100.64/10) addresses, by their first two bytes.
    private static func privateV4(_ a: UInt8, _ b: UInt8) -> Bool {
        a == 127 || a == 10 || a == 0 || (a == 169 && b == 254) || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 100 && (64...127).contains(b))
    }

    /// A host name that resolves to a private address is not caught here: only addresses written out are judged.
    static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", var host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return false }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let b = withUnsafeBytes(of: v4) { Array($0) }
            return !privateV4(b[0], b[1])
        }
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            // an IPv4 address in IPv6 clothes (::ffff:a.b.c.d, ::a.b.c.d, the NAT64 range) is judged as the IPv4 one
            let mapped = b[0..<10].allSatisfy { $0 == 0 } && ((b[10] == 0xff && b[11] == 0xff) || (b[10] == 0 && b[11] == 0))
            let nat64 = b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b[4..<12].allSatisfy { $0 == 0 }
            if mapped || nat64 { return privateV4(b[12], b[13]) == false }
            return !(b[0] == 0xfe || (b[0] & 0xfe) == 0xfc)
        }
        // forms like "127.1" or "2130706433" that a resolver takes as numbers
        if host.allSatisfy({ $0.isNumber || $0 == "." }) || host.hasPrefix("0x") { return false }
        return true
    }
}

// MARK: - versions

/// Versions compared by Sparkle's rules (its standard comparator), so a result agrees with what the app's own
/// updater would find: runs of digits compare as numbers, letters as text ("1.0b1" is before "1.0"), and "1.0" equals "1.0.0".
enum VersionOrder {
    private enum Part: Equatable {
        case number(Int)
        case text(String)
    }

    private static func parts(_ s: String) -> [Part] {
        var out: [Part] = []
        var digits = "", letters = ""
        func flush() {
            if !digits.isEmpty { out.append(.number(Int(digits.prefix(18)) ?? Int.max)); digits = "" }
            if !letters.isEmpty { out.append(.text(letters)); letters = "" }
        }
        for c in s {
            if c.isASCII, c.isNumber {
                if !letters.isEmpty { flush() }
                digits.append(c)
            } else if c.isLetter {
                if !digits.isEmpty { flush() }
                letters.append(c)
            } else {
                flush()
            }
        }
        flush()
        return out
    }

    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : nil, y = i < pb.count ? pb[i] : nil
            switch (x, y) {
            case let (.number(m)?, .number(n)?): if m != n { return m < n ? .orderedAscending : .orderedDescending }
            case let (.text(m)?, .text(n)?): if m != n { return m.compare(n) }
            // a number beats text: "1.0.1" is after "1.0b"
            case (.number?, .text?): return .orderedDescending
            case (.text?, .number?): return .orderedAscending
            // one is longer: extra zeros change nothing, extra numbers make it newer, extra text makes it a pre-release
            case let (.number(m)?, nil): if m != 0 { return .orderedDescending }
            case let (nil, .number(n)?): if n != 0 { return .orderedAscending }
            case (.text?, nil): return .orderedAscending
            case (nil, .text?): return .orderedDescending
            case (nil, nil): break
            }
        }
        return .orderedSame
    }

    /// A version as shown: one line, no control characters, at most 32 characters (a feed is someone else's text).
    static func clean(_ text: String) -> String? {
        let line = String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : String(line.prefix(32))
    }

    static var system: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}

// MARK: - appcasts

/// A Sparkle appcast read the way Sparkle reads it: each `/rss/channel/item`'s own children, the enclosure's
/// attributes before the item's elements.
enum AppcastParser {
    struct Item: Sendable, Equatable {
        /// What Sparkle compares: the build (CFBundleVersion).
        var version: String
        var shortVersion: String?
        var minimumSystemVersion: String?
        var maximumSystemVersion: String?
        var channel: String?
        var os: String?
        /// Where to read about it (HTTPS only).
        var page: URL?
        var displayVersion: String { shortVersion ?? version }
    }

    private static let sparkleNamespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"

    static func parse(_ data: Data, feed: URL? = nil) -> [Item] {
        // nothing a feed points at is loaded while reading it
        guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
            let nodes = try? document.nodes(forXPath: "/rss/channel/item")
        else { return [] }
        return nodes.compactMap { item(from: $0, feed: feed) }
    }

    /// Sparkle's elements and attributes spelled `sparkle:` whatever prefix the feed gave them.
    private static func name(_ node: XMLNode) -> String? {
        if node.uri == sparkleNamespace, let local = node.localName { return "sparkle:" + local }
        return node.name
    }

    private static func item(from node: XMLNode, feed: URL?) -> Item? {
        var fields: [String: String] = [:]
        var enclosure: [String: String] = [:]
        for child in node.children ?? [] where child.kind == .element {
            guard let key = name(child), fields[key] == nil else { continue }
            if key == "enclosure", enclosure.isEmpty, let element = child as? XMLElement {
                for attribute in element.attributes ?? [] {
                    if let n = name(attribute), let value = attribute.stringValue { enclosure[n] = value }
                }
            }
            if child.children?.allSatisfy({ $0.kind == .text }) ?? true, let value = child.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                fields[key] = value
            }
        }
        guard let version = (enclosure["sparkle:version"] ?? fields["sparkle:version"]).flatMap(VersionOrder.clean) else { return nil }
        let page = ["sparkle:fullReleaseNotesLink", "sparkle:releaseNotesLink", "link"].lazy
            .compactMap { fields[$0].flatMap { URL(string: $0, relativeTo: feed)?.absoluteURL } }
            .first { $0.scheme?.lowercased() == "https" }
        return Item(
            version: version, shortVersion: (enclosure["sparkle:shortVersionString"] ?? fields["sparkle:shortVersionString"]).flatMap(VersionOrder.clean),
            minimumSystemVersion: fields["sparkle:minimumSystemVersion"].flatMap(VersionOrder.clean),
            maximumSystemVersion: fields["sparkle:maximumSystemVersion"].flatMap(VersionOrder.clean),
            channel: fields["sparkle:channel"], os: enclosure["sparkle:os"]?.lowercased(), page: page)
    }
}

// MARK: - the check

enum AppUpdateResult: Sendable, Equatable {
    case upToDate
    case available(version: String, page: URL?, store: Bool)
    case needsNewerMacOS(version: String, macOS: String)
    /// A store app whose listing could not be found: the App Store app knows.
    case askAppStore
    case withMacOS
    case itself(hasSparkle: Bool)
    case failed(String)
}

enum AppUpdateCheck {
    typealias Fetch = @Sendable (URL) async throws -> Data

    /// The newest version this Mac can run among `items`, against the installed build (Sparkle's rules).
    static func evaluate(_ items: [AppcastParser.Item], installedBuild: String, system: String) -> AppUpdateResult {
        // betas live on channels, and other systems' builds say so; neither is for this Mac
        let candidates = items.filter { $0.channel == nil && ($0.os == nil || $0.os == "macos") }
            .sorted { VersionOrder.compare($0.version, $1.version) == .orderedDescending }
        guard let newest = candidates.first, VersionOrder.compare(newest.version, installedBuild) == .orderedDescending else { return .upToDate }
        let runnable = candidates.first { item in
            (item.minimumSystemVersion.map { VersionOrder.compare($0, system) != .orderedDescending } ?? true)
                && (item.maximumSystemVersion.map { VersionOrder.compare($0, system) != .orderedAscending } ?? true)
        }
        if let runnable, VersionOrder.compare(runnable.version, installedBuild) == .orderedDescending {
            return .available(version: runnable.displayVersion, page: runnable.page, store: false)
        }
        if let needs = newest.minimumSystemVersion, VersionOrder.compare(needs, system) == .orderedDescending {
            return .needsNewerMacOS(version: newest.displayVersion, macOS: needs)
        }
        return .upToDate
    }

    struct StoreListing: Sendable, Equatable {
        let id: Int
        let version: String
        let minimumOS: String?
        let page: URL?
    }

    /// The Mac apps in a lookup's answer, by bundle id and by store id.
    static func parseStore(_ data: Data) -> [StoreListing] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let results = json["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { r in
            guard (r["kind"] as? String) == "mac-software", let id = r["trackId"] as? Int, let v = (r["version"] as? String).flatMap(VersionOrder.clean) else { return nil }
            return StoreListing(id: id, version: v, minimumOS: (r["minimumOsVersion"] as? String).flatMap(VersionOrder.clean), page: URL(string: "macappstore://apps.apple.com/app/id\(id)"))
        }
    }

    static func evaluate(_ listing: StoreListing, app: InstalledApp, system: String) -> AppUpdateResult {
        let installed = app.version ?? app.build ?? "0"
        guard VersionOrder.compare(listing.version, installed) == .orderedDescending else { return .upToDate }
        if let needs = listing.minimumOS, VersionOrder.compare(needs, system) == .orderedDescending { return .needsNewerMacOS(version: listing.version, macOS: needs) }
        return .available(version: listing.version, page: listing.page, store: true)
    }

    /// One app. `fetch` reads an address (the network, or a fixture); `system` is the macOS version compared against.
    static func check(_ app: InstalledApp, fetch: Fetch = AppUpdateNetwork.fetch, system: String = VersionOrder.system) async -> AppUpdateResult {
        switch app.source {
        case .sparkle(let feed):
            let data: Data
            do { data = try await fetch(feed) } catch { return .failed(AppUpdateNetwork.failure(error)) }
            let items = AppcastParser.parse(data, feed: feed)
            guard !items.isEmpty else { return .failed(String(localized: "Its update feed doesn’t list any versions.")) }
            return evaluate(items, installedBuild: app.build ?? app.version ?? "0", system: system)
        case .refusedFeed:
            return .failed(String(localized: "Its update feed isn’t a secure web address, so it was not read."))
        case .appStore(let id):
            switch await storeListing(for: app, id: id, fetch: fetch) {
            case .found(let listing): return evaluate(listing, app: app, system: system)
            case .none: return .askAppStore
            case .failed(let message): return .failed(message)
            }
        case .macOS: return .withMacOS
        case .itself(let sparkle): return .itself(hasSparkle: sparkle)
        case .unreadable: return .failed(String(localized: "Its Info.plist could not be read."))
        }
    }

    private enum StoreAnswer {
        case found(StoreListing)
        case none
        case failed(String)
    }

    /// The store's answer for an app: by its store id when Spotlight knew it, else by bundle id; the Mac's region
    /// first, then the US store (for apps not sold here).
    private static func storeListing(for app: InstalledApp, id: Int?, fetch: Fetch) async -> StoreAnswer {
        var query: [URLQueryItem] = []
        if let id { query.append(URLQueryItem(name: "id", value: String(id))) } else if let b = app.bundleID { query.append(URLQueryItem(name: "bundleId", value: b)) } else { return .none }
        query.append(URLQueryItem(name: "entity", value: "macSoftware"))
        let local = Locale.current.region?.identifier.uppercased()
        var regions = [local].compactMap { $0 }.filter { $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isLetter } }
        if !regions.contains("US") { regions.append("US") }
        var failure: String?
        for region in regions {
            var components = URLComponents(string: "https://itunes.apple.com/lookup")!
            components.queryItems = query + [URLQueryItem(name: "country", value: region)]
            do {
                let data = try await fetch(components.url!)
                if let hit = parseStore(data).first(where: { id == nil || $0.id == id }) { return .found(hit) }
            } catch {
                failure = AppUpdateNetwork.failure(error)
                // a refusal in one region lets the next one answer; a lost connection does not
                if case AppUpdateNetwork.FetchError.status(let code) = error, (400..<500).contains(code) { continue }
                return .failed(failure ?? "")
            }
        }
        return failure.map { .failed($0) } ?? .none
    }
}

// MARK: - the network

enum AppUpdateNetwork {
    enum FetchError: Error {
        case status(Int)
        case tooLarge
        case refused
    }

    static let maximumSize = 8 * 1024 * 1024

    /// Holds redirects to the same rule as the address itself.
    private final class SafeRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url.map(FeedAddress.isAllowed) == true ? request : nil)
        }
    }

    /// No cookies, no cache, no credentials; ten seconds for an answer, twenty for all of it.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.timeoutIntervalForResource = 20
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpAdditionalHeaders = ["User-Agent": "rustyfiles update check"]
        return URLSession(configuration: c, delegate: SafeRedirects(), delegateQueue: nil)
    }()

    @Sendable static func fetch(_ url: URL) async throws -> Data {
        guard FeedAddress.isAllowed(url) else { throw FetchError.refused }
        var request = URLRequest(url: url)
        request.setValue("application/rss+xml, application/xml, application/json;q=0.9, */*;q=0.5", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw FetchError.status(http.statusCode) }
        if response.expectedContentLength > Int64(maximumSize) { throw FetchError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maximumSize { throw FetchError.tooLarge }
        }
        return data
    }

    static func failure(_ error: Error) -> String {
        switch error {
        case FetchError.status(let code) where (300..<400).contains(code): return String(localized: "Its update feed moved to an address that isn’t secure.")
        case FetchError.status(let n): return String(localized: "Its update server answered with an error (\(n)).")
        case FetchError.refused: return String(localized: "Its update feed isn’t a secure web address, so it was not read.")
        case FetchError.tooLarge: return String(localized: "Its update feed is too large to be one.")
        case let e as URLError where e.code == .notConnectedToInternet || e.code == .networkConnectionLost: return String(localized: "You’re offline.")
        case let e as URLError where e.code == .timedOut: return String(localized: "Its update server didn’t answer in time.")
        default: return String(localized: "Its update server couldn’t be reached.")
        }
    }
}

// MARK: - the window

/// The results: one row per app, updates first. Opened by the context menu on apps and by Tools › Check Applications
/// for Updates…; the checks start at once, a few at a time, and Stop ends them. A row's button opens the release
/// notes (Sparkle) or the App Store page; nothing is downloaded or installed from here.
@MainActor
final class AppUpdatesWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private static var open: [AppUpdatesWindow] = []

    struct Row {
        var app: InstalledApp
        var result: AppUpdateResult?
    }

    /// Shows the window for `urls` (app bundles) and starts checking. `fetch` stands in for the network (the self-test, a demo).
    @discardableResult
    static func show(_ urls: [URL], title: String? = nil, fetch: @escaping AppUpdateCheck.Fetch = AppUpdateNetwork.fetch, system: String = VersionOrder.system, start: Bool = true) -> AppUpdatesWindow {
        let w = AppUpdatesWindow(apps: urls.map(InstalledApp.placeholder), title: title, fetch: fetch, system: system)
        open.append(w)
        w.window.center()
        w.window.makeKeyAndOrderFront(nil)
        if start { w.begin() }
        return w
    }

    private(set) var rows: [Row]
    private let fetch: AppUpdateCheck.Fetch
    private let system: String
    private var task: Task<Void, Never>?
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 460), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
    private let table = NSTableView()
    private let summary = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let stop = NSButton(title: String(localized: "Stop"), target: nil, action: nil)
    private let onlyUpdates = NSButton(checkboxWithTitle: String(localized: "Only apps with updates"), target: nil, action: nil)
    private var shown: [Int] = []

    private init(apps: [InstalledApp], title: String?, fetch: @escaping AppUpdateCheck.Fetch, system: String) {
        rows = apps.map { Row(app: $0, result: nil) }
        self.fetch = fetch
        self.system = system
        super.init()
        window.title = title ?? String(localized: "Check for updates")
        window.minSize = NSSize(width: 560, height: 300)
        window.isReleasedWhenClosed = false
        window.delegate = self
        build()
        refilter()
    }

    private func build() {
        let root = NSView()
        window.contentView = root
        for (id, title, width) in [("app", String(localized: "Application"), 190.0), ("installed", String(localized: "Installed"), 90.0), ("result", String(localized: "Result"), 270.0), ("link", "", 190.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            c.minWidth = id == "link" ? 100 : 60
            c.resizingMask = id == "result" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(c)
        }
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 30
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = Double(max(rows.count, 1))
        stop.target = self
        stop.action = #selector(stopChecking)
        stop.controlSize = .small
        onlyUpdates.target = self
        onlyUpdates.action = #selector(refilterAction)
        onlyUpdates.controlSize = .small
        summary.font = .systemFont(ofSize: 12)
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        let note = NSTextField(labelWithString: String(localized: "Nothing is downloaded or installed here: open the page, or update in the app."))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .tertiaryLabelColor
        let footer = NSStackView(views: [summary, NSView(), onlyUpdates, stop])
        footer.spacing = 10
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        let stack = NSStackView(views: [scroll, progress, footer, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 10, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor), progress.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor), note.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 12),
        ])
    }

    // MARK: checking

    private var finished: Int { rows.filter { $0.result != nil }.count }

    /// Starts the checks: six at a time.
    func begin() {
        guard task == nil else { return }
        // the apps are read in the checks themselves, a few at a time, never on the main thread
        let apps = rows.map(\.app.url)
        let fetch = fetch, system = system
        updateSummary()
        task = Task { [weak self] in
            await withTaskGroup(of: (Int, InstalledApp, AppUpdateResult).self) { group in
                var next = 0
                func add() {
                    guard next < apps.count, !Task.isCancelled else { return }
                    let i = next
                    next += 1
                    group.addTask {
                        let app = InstalledApp.read(apps[i])
                        return (i, app, await AppUpdateCheck.check(app, fetch: fetch, system: system))
                    }
                }
                for _ in 0..<min(6, apps.count) { add() }
                for await (i, app, result) in group {
                    await MainActor.run { self?.record(i, app, result) }
                    add()
                }
            }
            await MainActor.run { self?.checksEnded() }
        }
    }

    func dismiss() { window.close() }

    /// For a test: waits until every check has ended.
    func waitUntilDone() async { await task?.value }

    private func record(_ i: Int, _ app: InstalledApp, _ result: AppUpdateResult) {
        guard rows.indices.contains(i) else { return }
        rows[i].app = app
        rows[i].result = result
        progress.doubleValue = Double(finished)
        updateSummary()
        refilter()
    }

    private func checksEnded() {
        stop.isEnabled = false
        task = nil
        progress.isHidden = true
        updateSummary()
        refilter()
    }

    @objc private func stopChecking() {
        task?.cancel()
        stop.isEnabled = false
    }

    private func updateSummary() {
        let updates = rows.filter { if case .available = $0.result { true } else { false } }.count
        let waiting = rows.count - finished
        let n = finished
        if waiting > 0, task != nil {
            summary.stringValue = String(localized: "Checking… \(n) of \(rows.count)")
        } else if updates == 0 {
            summary.stringValue = rows.count == 1 ? String(localized: "No update.") : String(localized: "No updates in \(rows.count) apps.")
        } else {
            let n = updates
            summary.stringValue = String(localized: "\(n) of \(rows.count) apps have updates.")
        }
        if waiting > 0, task == nil, finished > 0 { summary.stringValue += " " + String(localized: "Stopped.") }
    }

    @objc private func refilterAction() { refilter() }

    /// Rows to show: updates first, then the rest in the order of the list; the check box keeps only updates.
    private func refilter() {
        func rank(_ r: Row) -> Int {
            switch r.result {
            case .available?: return 0
            case .needsNewerMacOS?, .askAppStore?: return 1
            case .failed?: return 2
            case nil: return 3
            default: return 4
            }
        }
        let only = onlyUpdates.state == .on
        func hasUpdate(_ r: Row) -> Bool { if case .available? = r.result { true } else { false } }
        shown = rows.indices.filter { !only || hasUpdate(rows[$0]) }.sorted { (rank(rows[$0]), $0) < (rank(rows[$1]), $1) }
        table.reloadData()
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard shown.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        let r = rows[shown[row]]
        switch id {
        case "app":
            let cell = NSTableCellView()
            let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: r.app.url.path))
            let name = NSTextField(labelWithString: r.app.name)
            name.lineBreakMode = .byTruncatingTail
            name.toolTip = r.app.url.path
            let stack = NSStackView(views: [icon, name])
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20),
            ])
            return cell
        case "installed":
            return Self.text(r.app.version ?? r.app.build ?? "—", color: .secondaryLabelColor)
        case "result":
            let (text, color) = Self.describe(r.result)
            return Self.text(text, color: color)
        default:
            switch r.result {
            case .available(_, .some, let store)?:
                return Self.button(store ? String(localized: "Open App Store") : String(localized: "Release notes"), tag: shown[row], target: self, action: #selector(openLink(_:)))
            case .askAppStore?:
                return Self.button(String(localized: "Open App Store"), tag: shown[row], target: self, action: #selector(openStoreApp(_:)))
            default:
                return nil
            }
        }
    }

    private static func text(_ s: String, color: NSColor) -> NSView {
        let cell = NSTableCellView()
        let t = NSTextField(labelWithString: s)
        t.textColor = color
        t.lineBreakMode = .byTruncatingTail
        t.toolTip = s
        t.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(t)
        NSLayoutConstraint.activate([t.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), t.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4), t.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }

    private static func button(_ title: String, tag: Int, target: AnyObject, action: Selector) -> NSView {
        let cell = NSTableCellView()
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.tag = tag
        b.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(b)
        NSLayoutConstraint.activate([b.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), b.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }

    /// What a result says, and in what colour.
    static func describe(_ result: AppUpdateResult?) -> (String, NSColor) {
        switch result {
        case nil: return (String(localized: "Checking…"), .tertiaryLabelColor)
        case .upToDate?: return (String(localized: "Up to date"), .secondaryLabelColor)
        case .available(let v, _, _)?: return (String(localized: "Version \(v) is available"), .systemGreen)
        case .needsNewerMacOS(let v, let os)?: return (String(localized: "Version \(v) needs macOS \(os)"), .systemOrange)
        case .askAppStore?: return (String(localized: "From the App Store: look there for updates"), .secondaryLabelColor)
        case .withMacOS?: return (String(localized: "Updated with macOS"), .secondaryLabelColor)
        case .itself(let sparkle)?: return (sparkle ? String(localized: "Updates itself: open the app to check") : String(localized: "No update feed: see the developer’s site"), .secondaryLabelColor)
        case .failed(let why)?: return (why, .systemRed)
        }
    }

    @objc private func openLink(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag), case .available(_, let page?, _)? = rows[sender.tag].result else { return }
        NSWorkspace.shared.open(page)
    }

    @objc private func openStoreApp(_ sender: NSButton) {
        NSWorkspace.shared.open(URL(string: "macappstore://showUpdatesPage")!)
    }

    func windowWillClose(_ notification: Notification) {
        task?.cancel()
        Self.open.removeAll { $0 === self }
    }

    // MARK: the self-test and demos

    /// The text of each row, for a test.
    var texts: [String] { rows.map { "\($0.app.name): \(Self.describe($0.result).0)" } }
}

// MARK: - menu entries

extension AppUpdatesWindow {
    /// The applications of this Mac: /Applications and ~/Applications (and their folders one level down, as Setapp's).
    static func installedApplications() -> [URL] {
        let fm = FileManager.default
        var folders = [URL(fileURLWithPath: "/Applications", isDirectory: true), fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
        // folders of apps one level down (Utilities, Setapp…); a folder that is itself an app is not one
        for top in folders {
            for n in ((try? fm.contentsOfDirectory(atPath: top.path)) ?? []).sorted() where !n.hasSuffix(".app") && !n.hasPrefix(".") {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: top.appendingPathComponent(n).path, isDirectory: &isDir), isDir.boolValue, ["Utilities", "Setapp"].contains(n) { folders.append(top.appendingPathComponent(n)) }
            }
        }
        return InstalledApp.apps(in: folders)
    }

    static func checkAll() {
        let apps = installedApplications()
        guard !apps.isEmpty else { return }
        show(apps, title: String(localized: "Check applications for updates"))
    }
}
