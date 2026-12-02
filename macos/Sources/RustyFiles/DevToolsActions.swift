import AppKit

/// Where Compare, Git staging and the command-line tools meet the app: the Tools menu, the
/// context menus and the dual pane's other side. The logic is in FileCompare.swift, GitStage.swift
/// and DevTools.swift.

/// The pane next to this one in a dual pane.
struct DevPeer {
    var folder: URL?
    var selection: [URL]
    /// This pane is the right one, so the other is the left.
    var selfIsRight: Bool
}

extension FileListController {
    /// The two items to compare: two selected here, or one selected in each pane of a dual pane
    /// (left first). Two files or two folders, on disk; a file against a folder is no comparison.
    func comparePair() -> (URL, URL)? {
        guard archive == nil, url?.isFileURL == true else { return nil }
        let mine = selectedURLs
        var pair: (URL, URL)?
        if mine.count == 2 {
            pair = (mine[0], mine[1])
        } else if mine.count == 1, let peer = devPeer?(), peer.selection.count == 1 {
            pair = peer.selfIsRight ? (peer.selection[0], mine[0]) : (mine[0], peer.selection[0])
        }
        guard let (a, b) = pair, a.isFileURL, b.isFileURL else { return nil }
        func isDirectory(_ u: URL) -> Bool { (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        return isDirectory(a) == isDirectory(b) ? (a, b) : nil
    }

    func compareSelected() {
        guard let (a, b) = comparePair(), let found = DiffTools.current() else { return }
        DiffTools.launch(found.tool, program: found.path, a, b) { [weak self] message in self?.onError?(message) }
    }

    /// What a tool would run on in this folder, or nil where tools cannot run (not a folder on
    /// disk, an archive).
    func toolContext() -> ToolContext? {
        guard archive == nil, let dir = url, dir.isFileURL else { return nil }
        return ToolContext(selection: selectedURLs, folder: dir, other: devPeer?()?.folder)
    }

    func runTool(_ tool: CommandTool) {
        guard let ctx = toolContext() else { return }
        ToolRunner.run(tool, ctx) { [weak self] in self?.onError?($0) }
    }

    func gitStageSelection() {
        guard let info = status.git else { return }
        gitStage(selectedURLs, in: info)
    }

    func gitUnstageSelection() {
        guard let info = status.git else { return }
        gitUnstage(selectedURLs, in: info)
    }

    /// Compare, Git and Tools in a context menu. `urls` is the selection (none in the menu of the
    /// folder itself, where Git works on the whole repository).
    func devMenuEntries(_ b: MenuBuilder, urls: [URL]) {
        guard archive == nil, url?.isFileURL == true else { return }
        b.separator()
        if comparePair() != nil {
            let found = DiffTools.currentCached()
            let item = b.add(found.map { String(localized: "Compare in \($0.tool.title)") } ?? String(localized: "Compare"), "git-compare", enabled: found != nil) { [weak self] in
                self?.compareSelected()
            }
            if found == nil { item.toolTip = DiffTools.noneInstalled }
        }
        if let info = status.git {
            b.sub(String(localized: "Git"), "git-branch") { m in
                if urls.isEmpty {
                    m.add(String(localized: "Stage all tracked changes"), "plus") { [weak self] in self?.gitStageAll(info) }
                    m.add(String(localized: "Unstage all"), "minus", enabled: info.staged > 0) { [weak self] in self?.gitUnstageAll(info) }
                } else {
                    m.add(String(localized: "Stage"), "plus") { [weak self] in self?.gitStage(urls, in: info) }
                    m.add(String(localized: "Unstage"), "minus") { [weak self] in self?.gitUnstage(urls, in: info) }
                }
                m.separator()
                m.add(String(localized: "Commit…"), "git-commit-horizontal") { [weak self] in self?.showCommitSheet() }
            }
        }
        if !urls.isEmpty {
            if canAsk { b.add(String(localized: "Ask…"), "sparkles", key: "a", mods: [.command, .option]) { [weak self] in self?.askSelected() } }
            if selectionIsApps { b.add(String(localized: "Check for updates…"), "refresh-cw") { [weak self] in self?.checkSelectedForUpdates() } }
        }
        let tools = ToolStore.tools
        if !tools.isEmpty {
            let ctx = toolContext()
            b.sub(String(localized: "Tools"), "square-terminal") { m in
                for tool in tools {
                    let combo = tool.shortcut.flatMap { $0.key.isEmpty ? nil : $0 }
                    m.add(tool.name, key: combo?.key ?? "", mods: combo?.flags ?? [], enabled: tool.runnable(in: ctx)) { [weak self] in self?.runTool(tool) }
                }
            }
        }
    }
}

extension BrowserWindowController {
    @objc func compareFiles(_ sender: Any?) { list.compareSelected() }
    @objc func gitStageSelection(_ sender: Any?) { list.gitStageSelection() }
    @objc func gitUnstageSelection(_ sender: Any?) { list.gitUnstageSelection() }
    @objc func gitCommit(_ sender: Any?) { list.showCommitSheet() }
    @objc func openToolsSettings(_ sender: Any?) { openSettings(page: .tools) }

    @objc func runCommandTool(_ sender: Any?) {
        guard let tool = ToolStore.tool((sender as? NSMenuItem)?.representedObject as? String) else { return }
        list.runTool(tool)
    }

    /// The Tools menu's items: nil for any other command.
    func devValidate(_ item: NSMenuItem) -> Bool? {
        switch item.action {
        case #selector(compareFiles(_:)):
            let found = DiffTools.currentCached()
            // the reason shows when the pointer rests on the dimmed item
            let title = found?.tool.title ?? ""
            item.toolTip = found == nil ? DiffTools.noneInstalled : String(localized: "Opens the two items in \(title)")
            return found != nil && list.comparePair() != nil
        case #selector(gitStageSelection(_:)), #selector(gitUnstageSelection(_:)):
            return list.status.git != nil && !list.selectedURLs.isEmpty && list.archiveIsNil
        case #selector(gitCommit(_:)):
            return list.status.git != nil && list.archiveIsNil
        case #selector(runCommandTool(_:)):
            guard let tool = ToolStore.tool(item.representedObject as? String) else { return false }
            return tool.runnable(in: list.toolContext())
        default:
            return nil
        }
    }
}
