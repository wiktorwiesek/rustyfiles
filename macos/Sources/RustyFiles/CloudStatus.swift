import AppKit

/// Where an item of iCloud Drive or of a File Provider folder (Dropbox, OneDrive, Google Drive…) is:
/// only in the cloud, on its way, or here. Read only in folders that hold such items, so an ordinary
/// folder costs one check. The states and the way they are told apart follow Strata Files (MIT).
enum CloudStatus: Equatable, Sendable {
    /// iCloud: only in the cloud ("Download Now" brings it here).
    case cloudOnly
    /// A File Provider placeholder (a dataless file): its provider owns what happens to it.
    case providerOnly
    case downloading
    case uploading
    /// Here, not uploaded yet: its download can't be removed.
    case waitingToUpload
    /// Here and in the cloud ("Remove Download" frees the space).
    case downloaded
    /// Local content of a File Provider folder.
    case local

    static let keys: Set<URLResourceKey> = [
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
        .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey,
    ]

    /// An iCloud item's state from what the system reports about it.
    static func ubiquitous(downloading: Bool?, uploading: Bool?, status: URLUbiquitousItemDownloadingStatus?, uploaded: Bool?) -> CloudStatus {
        if downloading == true { return .downloading }
        if uploading == true { return .uploading }
        if status == .notDownloaded { return .cloudOnly }
        if uploaded == false { return .waitingToUpload }
        return uploaded == true ? .downloaded : .local
    }

    /// A File Provider item's state from the file's flags: a dataless file has no content here.
    static func provider(flags: UInt32) -> CloudStatus { flags & UInt32(SF_DATALESS) != 0 ? .providerOnly : .local }

    /// The item's state, nil when it is not a cloud item.
    static func read(_ url: URL) -> CloudStatus? {
        var info = stat()
        guard lstat(url.path, &info) == 0, [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT) else { return nil }
        // a fresh URL: resource values are kept per URL object, and these change while one watches (told whether it is a
        // folder: otherwise making it looks at the disk once more)
        let isDir = info.st_mode & S_IFMT == S_IFDIR
        guard let values = try? URL(fileURLWithPath: url.path, isDirectory: isDir).resourceValues(forKeys: keys) else { return nil }
        guard values.isUbiquitousItem == true else {
            return isProviderFolder(url) ? provider(flags: info.st_flags) : nil
        }
        return ubiquitous(
            downloading: values.ubiquitousItemIsDownloading, uploading: values.ubiquitousItemIsUploading,
            status: values.ubiquitousItemDownloadingStatus, uploaded: values.ubiquitousItemIsUploaded)
    }

    /// Inside ~/Library/CloudStorage (the File Provider folders).
    static func isProviderFolder(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path + "/Library/CloudStorage/")
    }

    /// Whether a folder holds cloud items: iCloud Drive, a File Provider folder, or what the system calls ubiquitous.
    static func isCloudFolder(_ folder: URL) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = folder.standardizedFileURL.path
        if path.hasPrefix(home + "/Library/Mobile Documents") || path.hasPrefix(home + "/Library/CloudStorage") { return true }
        return (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }

    /// The states of `names` in `folder` (items that are not cloud items are left out). Blocks on the disk: call it
    /// off the main thread.
    static func read(folder: URL, names: [String]) -> [String: CloudStatus] {
        guard isCloudFolder(folder) else { return [:] }
        var out: [String: CloudStatus] = [:]
        for n in names.prefix(20_000) {
            autoreleasepool {
                if let s = read(folder.appendingPathComponent(n, isDirectory: false)) { out[n] = s }
            }
        }
        return out
    }

    /// Only items that are not here (or on their way) carry the badge.
    var showsBadge: Bool { self != .downloaded && self != .local }
    var isPlaceholder: Bool { self == .cloudOnly || self == .providerOnly }
    /// Mid-transfer: worth looking at again soon.
    var isActive: Bool { self == .downloading || self == .uploading || self == .waitingToUpload }

    var symbol: String {
        switch self {
        case .cloudOnly, .providerOnly: "icloud"
        case .downloading: "icloud.and.arrow.down"
        case .uploading, .waitingToUpload: "icloud.and.arrow.up"
        case .downloaded: "checkmark.icloud"
        case .local: "arrow.down.circle"
        }
    }

    var label: String {
        switch self {
        // words that fit iCloud, Dropbox, OneDrive and Google Drive alike
        case .cloudOnly, .providerOnly: String(localized: "Only in the cloud")
        case .downloading: String(localized: "Downloading")
        case .uploading: String(localized: "Uploading")
        case .waitingToUpload: String(localized: "Waiting to upload")
        case .downloaded, .local: String(localized: "Downloaded")
        }
    }
}

/// Download Now and Remove Download: asks the provider to bring items here, or to free their space (they stay in the cloud).
enum CloudActions {
    /// What to ask for among `urls` (known states): the placeholders for a download, the items that are here and in the cloud for a removal.
    static func downloadable(_ urls: [URL], status: (URL) -> CloudStatus?) -> [URL] { urls.filter { status($0)?.isPlaceholder == true } }
    static func removable(_ urls: [URL], status: (URL) -> CloudStatus?) -> [URL] { urls.filter { status($0) == .downloaded } }

    /// Asks for each item to come here; returns the ones that could not be asked, with the reason. Blocks (a File
    /// Provider file is fetched before the call returns): off the main thread.
    static func download(_ urls: [URL], status: (URL) -> CloudStatus? = { CloudStatus.read($0) }) -> [(URL, Error)] {
        urls.compactMap { url in
            do {
                if status(url) == .providerOnly {
                    // file coordination makes the provider fetch the file before it is handed to a reader
                    var coordination: NSError?
                    var readError: Error?
                    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) { _ in
                        var info = stat()
                        if lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) != 0 { readError = POSIXError(.EAGAIN) }
                    }
                    if let coordination { throw coordination }
                    if let readError { throw readError }
                } else {
                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                }
                return nil
            } catch {
                return (url, error)
            }
        }
    }

    /// Asks for each item's space to be freed (a link would free what it points to: never through one).
    static func removeDownload(_ urls: [URL]) -> [(URL, Error)] {
        urls.compactMap { url in
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return (url, POSIXError(.EPERM)) }
            do {
                try FileManager.default.evictUbiquitousItem(at: url)
                return nil
            } catch {
                return (url, error)
            }
        }
    }
}
