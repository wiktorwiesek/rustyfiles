import AppKit

/// Development aids for project tools, the update checker and Ask (set in the environment, never by users):
///
/// - RF_DEMO_PROJECT=open: the preview pane open with nothing selected, so the project card shows for the open folder
///   (RF_DEMO_PREVIEW=<row> shows it under a selected folder); RF_DEMO_PROJECT=clean also presses Clean (a question
///   that is asked as usual, and answered by nobody)
/// - RF_DEMO_UPDATES=<folder of apps>[,all]: the update results for the apps there, answered by a fixture feed (no
///   network): a Sparkle appcast with newer versions for apps whose build is below 210, store answers for store apps
/// - RF_DEMO_CLI=install: with RF_CLI_BIN set, the rustyfiles command is installed there at once (Settings shows it installed)
/// - RF_BENCH_PROJECT=<folder>: detects the project, measures every build folder, prints the times and the peak memory, quits
/// - RF_DEMO_ASK=<folder>|<request>: the Ask sheet over the first window for the files in that folder, the request
///   typed in and planned
@MainActor
enum MacDevDemo {
    static func schedule(_ app: AppDelegate) {
        let env = ProcessInfo.processInfo.environment
        if let mode = env["RF_DEMO_PROJECT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let w = app.controllers.first else { return }
                let was = UserDefaults.standard.bool(forKey: "previewShown")
                w.list.previewShown = true
                UserDefaults.standard.set(was, forKey: "previewShown")
                if mode == "clean" { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { w.list.previewPane.demoProjectClean() } }
            }
        }
        if let folder = env["RF_BENCH_PROJECT"] {
            DispatchQueue.global().async {
                let url = URL(fileURLWithPath: folder)
                var t = Date()
                guard var info = ProjectDetector.detect(url) else { print("not a project"); exit(1) }
                print(String(format: "detect: %.0f ms", -t.timeIntervalSinceNow * 1000))
                t = Date()
                info.artifacts = ProjectDetector.untracked(info.artifacts, in: url)
                print(String(format: "git check: %.0f ms", -t.timeIntervalSinceNow * 1000))
                for a in info.artifacts {
                    t = Date()
                    let size = ProjectSizes.measure(a.urls, cancel: ProjectCancel())
                    print(String(format: "%@: %d files, %lld bytes, %.0f ms", a.name, size?.files ?? -1, size?.bytes ?? -1, -t.timeIntervalSinceNow * 1000))
                }
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                print("peak memory: \(usage.ru_maxrss / 1_048_576) MB")
                exit(0)
            }
        }
        if env["RF_DEMO_CLI"] == "install", env["RF_CLI_BIN"] != nil {
            try? CommandLineTool.install(into: CommandLineTool.directory(.home))
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "cli"])
        }
        if let spec = env["RF_DEMO_UPDATES"] {
            let dir = URL(fileURLWithPath: spec.split(separator: ",").first.map(String.init) ?? spec)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                AppUpdatesWindow.show(InstalledApp.apps(in: [dir]), fetch: fixtureFetch)
            }
        }
        if let spec = env["RF_DEMO_ASK"] {
            let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
            let dir = URL(fileURLWithPath: parts[0])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let urls = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted().map { dir.appendingPathComponent($0) }
                AskSheet.show(urls, base: dir, over: app.controllers.first?.window, request: parts.count > 1 ? parts[1] : nil) { _ in }
            }
        }
    }

    /// A feed that answers without a network: an appcast for any https address, a store listing for any lookup.
    static let fixtureFetch: AppUpdateCheck.Fetch = { url in
        if url.host == "itunes.apple.com" {
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "bundleId" }?.value ?? ""
            return Data(#"{"results":[{"kind":"mac-software","trackId":4242,"version":"\#(id.hasSuffix("new") ? "9.1" : "1.0")"}]}"#.utf8)
        }
        let feed = """
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
              <item><enclosure url="https://updates.example.invalid/App-2.1.zip" sparkle:version="210" sparkle:shortVersionString="2.1" length="1" type="application/zip"/>
                <sparkle:releaseNotesLink>https://updates.example.invalid/notes/2.1.html</sparkle:releaseNotesLink></item>
              <item><enclosure url="https://updates.example.invalid/App-2.0.zip" sparkle:version="200" sparkle:shortVersionString="2.0" length="1" type="application/zip"/></item>
            </channel></rss>
            """
        return Data(feed.utf8)
    }
}

extension PreviewPane {
    /// Development aid (RF_DEMO_PROJECT=clean): presses Clean on the card that is showing.
    func demoProjectClean() { projectCardForDemo?.demoClean() }
}
