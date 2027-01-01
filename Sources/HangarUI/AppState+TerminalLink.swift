import AppKit
import Workspace

extension AppState {
    /// The folder the inspector shows for this chat (HD-044): the checked copy (its subfolder for a subfolder project),
    /// the project's folder, or the free chats' folder; nil while a moved copy isn't found.
    func inspectorRoot(of task: HangarTask) -> String? {
        if task.awaitsCopy { return nil }
        let project = project(task.projectId)
        switch task.mode {
        case .worktree:
            // Only a checked copy: a moved one's old folder would show the main checkout (HD-122).
            guard let path = gitFolder(of: task.id) else { return nil }
            // A subfolder project: the same subfolder inside the worktree (local only; a remote one shows the whole worktree).
            guard let project, project.host == nil, let sub = subfolderInRepository(project.path),
                  FileManager.default.fileExists(atPath: path + "/" + sub) else { return path }
            return path + "/" + sub
        case .mainFolder:
            if let project { return project.path }
            // Chats without a project: the shared folder, recreated if the user removed it (spec free-chats §3).
            guard state.isFreeChatTask(task), ensureChatsFolder() else { return nil }
            return state.chatsFolder
        }
    }

    /// ⌘-click on a link in a terminal (HD-171): a file or folder of the selected local chat is shown in Files and a file
    /// opens as a Files click would; web links go to the system, other files are only selected in Finder.
    /// A relative path is looked up where the tab's agent works now, then at the top of that git checkout
    /// (agents print paths from there too, and the main checkout has a file of the same name), then in the tab's start folder, then in the chat's;
    /// found nowhere — a toast (HD-173).
    func openTerminalLink(_ text: String, leafId: UUID) {
        // A server on this Mac, printed by a chat on this Mac: its page here (HD-176); from a server's chat it is another machine.
        if let chat = localChat(ofLeaf: leafId), case .server(let url)? = LocalPage(text.trimmingCharacters(in: .whitespacesAndNewlines), cwd: nil) {
            openPage(.server(url), in: chat, after: location(ofLeaf: leafId)?.tab)
            return
        }
        let task = selectedTask.flatMap { t in location(ofLeaf: leafId)?.task == t.id ? t : nil }
        // A remote chat's paths are on its server: only web links make sense locally.
        let local = task.flatMap { project($0.projectId) }?.host == nil && task.map { !isHostShellTask($0.id) } ?? false
        let root = local ? task.flatMap(inspectorRoot(of:)) : nil
        let agent = agentCwds[leafId]
        let folders = local ? [agent, agent.flatMap { checkoutRoot(of: $0) }, leaf(id: leafId)?.cwd].compactMap { $0 } : []
        switch terminalLinkTarget(text, folders: folders, root: root) {
        case .tree(let relative, let isDir, let line, let column):
            guard let root else { return }
            showInspector(.files)  // shows the task's tree first: a reveal before it would be reset by the load
            if inspector.shownTaskId == task?.id, inspector.root == root { inspector.reveal(relative, isDir: isDir) }
            // One Files click: the reused preview tab. An HTML file opens as the page (HD-176); a line means its source.
            if !isDir, line == nil, let task, openPage(.file(root + "/" + relative), in: task, after: location(ofLeaf: leafId)?.tab, preview: true) { return }
            if !isDir { openInEditor(path: root + "/" + relative, line: line, column: column, preview: true) }
        case .system(let url): NSWorkspace.shared.open(url)
        case .reveal(let url, let line, let column):
            // An HTML file elsewhere on this Mac: agents write pages to temporary folders (HD-176).
            if let chat = localChat(ofLeaf: leafId), chat.id == task?.id, let page = outsidePage(url.path), !url.hasDirectoryPath {
                if line == nil { openPage(.file(url.path), in: chat, after: location(ofLeaf: leafId)?.tab, preview: true) } else {
                    openInEditor(path: page.folder + "/" + page.name, line: line, column: column, preview: true)
                }
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        // A server's file may well exist there: «not found» would be a guess.
        case .missing(let name): if local { showToast?(L10n.terminalLinkMissing(shortLinkName(name))) }
        case .none: break
        }
    }
}

/// Untrusted terminal text in the one-line toast, which is as wide as its text: one line, long names lose their middle.
func shortLinkName(_ name: String) -> String {
    let line = name.split(whereSeparator: \.isNewline).joined(separator: " ")
    return line.count > 60 ? line.prefix(30) + "…" + line.suffix(29) : line
}

/// Terminals without a chat (the server check's install terminal): web links by the system, absolute paths in Finder.
@MainActor func openTerminalLinkInSystem(_ text: String) {
    switch terminalLinkTarget(text, folders: [], root: nil) {
    case .system(let url): NSWorkspace.shared.open(url)
    case .reveal(let url, _, _): NSWorkspace.shared.activateFileViewerSelecting([url])
    case .tree, .missing, .none: break
    }
}
