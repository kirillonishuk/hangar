import AppKit
import Workspace

extension AppState {
    /// The folder the inspector shows for this chat (HD-044): the checked copy (its subfolder for a subfolder project),
    /// the project's folder, or the free chats' folder; nil while a moved copy isn't found.
    func inspectorRoot(of task: HangarTask) -> String? {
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
    /// opens as a Files click would; web links go to the system, other files are only selected in Finder; a missing path does nothing.
    func openTerminalLink(_ text: String, leafId: UUID) {
        let task = selectedTask.flatMap { t in location(ofLeaf: leafId)?.task == t.id ? t : nil }
        // A remote chat's paths are on its server: only web links make sense locally.
        let local = task.flatMap { project($0.projectId) }?.host == nil && task.map { !isHostShellTask($0.id) } ?? false
        let root = local ? task.flatMap(inspectorRoot(of:)) : nil
        let cwd = local ? leaf(id: leafId)?.cwd : nil
        switch terminalLinkTarget(text, cwd: cwd, root: root) {
        case .tree(let relative, let isDir, let line, let column):
            guard let root else { return }
            showInspector(.files)  // shows the task's tree first: a reveal before it would be reset by the load
            if inspector.shownTaskId == task?.id, inspector.root == root { inspector.reveal(relative, isDir: isDir) }
            // One Files click: the reused preview tab.
            if !isDir { openInEditor(path: root + "/" + relative, line: line, column: column, preview: true) }
        case .system(let url): NSWorkspace.shared.open(url)
        case .reveal(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case .none: break
        }
    }
}

/// Terminals without a chat (the server check's install terminal): web links by the system, absolute paths in Finder.
@MainActor func openTerminalLinkInSystem(_ text: String) {
    switch terminalLinkTarget(text, cwd: nil, root: nil) {
    case .system(let url): NSWorkspace.shared.open(url)
    case .reveal(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
    case .tree, .none: break
    }
}
