import Foundation

/// One open file of an editor tab and its cursor (1-based), restored on launch (HD-080).
public struct EditorFile: Codable, Equatable, Sendable {
    public var path: String
    public var line: Int
    public var column: Int

    public init(path: String, line: Int, column: Int) {
        self.path = path
        self.line = max(1, line)
        self.column = max(1, column)
    }
}

extension Leaf {
    public var editorFileList: [EditorFile] { editorFiles ?? [] }
}

/// What opening a file or a page does to the tab on screen (HD-176).
public enum OpenFocus: Equatable, Sendable {
    /// The user opened it: its tab becomes active, its pane has the focus.
    case take
    /// A program did, from the chat's active tab: the tab becomes active; a pane already on screen keeps the focus where it is.
    case show
    /// A program did, from elsewhere: the tab is only added or updated.
    case leave
}

extension WorkspaceState {
    private mutating func updateEditor(_ leafId: UUID, _ change: (inout Leaf) -> Void) {
        for i in tasks.indices {
            for t in tasks[i].tabs.indices where tasks[i].tabs[t].root.leaf(id: leafId)?.kind == .editor {
                tasks[i].tabs[t].root = tasks[i].tabs[t].root.mapLeaves { leaf in
                    var leaf = leaf
                    if leaf.id == leafId { change(&leaf) }
                    return leaf
                }
                return
            }
        }
    }

    /// Only for an open file.
    public mutating func setEditorCursor(leafId: UUID, path: String, line: Int, column: Int) {
        updateEditor(leafId) { leaf in
            var files = leaf.editorFileList
            guard let i = files.firstIndex(where: { $0.path == path }) else { return }
            files[i] = EditorFile(path: path, line: line, column: column)
            leaf.editorFiles = files
        }
    }
}

// MARK: One tab per file (HD-083)

extension WorkspaceState {
    /// The task's tab showing `path` (its editor leaf).
    public func fileTab(taskId: UUID, path: String) -> (tab: UUID, leaf: UUID)? {
        guard let task = tasks.first(where: { $0.id == taskId }) else { return nil }
        for tab in task.tabs {
            if let leaf = tab.root.leaves.first(where: { $0.kind == .editor && $0.openFile == path }) { return (tab.id, leaf.id) }
        }
        return nil
    }

    /// Opens `path` in the task: its own tab if open (a line moves the cursor; a non-preview open pins it), else the
    /// task's preview tab with this file (`preview`), else a new tab right after `after` (the active one). The tab becomes active.
    /// An HTML file (HD-176) shows its source at a line, its page when asked for (`page`), else as the last one was left.
    @discardableResult
    public mutating func openFileTab(taskId: UUID, path: String, line: Int?, column: Int?, preview: Bool, page: Bool = false,
                                     after: UUID? = nil, focus: OpenFocus = .take) -> (tab: UUID, leaf: UUID)? {
        guard let i = tasks.firstIndex(where: { $0.id == taskId }) else { return nil }
        if let found = fileTab(taskId: taskId, path: path) {
            if let line { setEditorCursor(leafId: found.leaf, path: path, line: line, column: column ?? 1) }
            if !preview { pinTab(taskId: taskId, tabId: found.tab) }
            // A program never turns the source the user is in, or looks at while it works elsewhere, into the page.
            let shown = tasks[i].activeTabId == found.tab
            let typing = shown && tasks[i].tabs.first { $0.id == found.tab }?.focusedLeafId == found.leaf
            if LocalPage.isHTML(path), page || line != nil, focus == .take || !shown || (focus == .show && !typing) {
                updateEditor(found.leaf) { $0.asCode = !page }
            }
            show(found, task: i, focus: focus)
            return found
        }
        let leaf = Leaf(kind: .editor, cwd: cwd(for: tasks[i]), openFile: path, openLine: line)
        var editor = leaf
        editor.editorFiles = [EditorFile(path: path, line: line ?? 1, column: column ?? 1)]
        if LocalPage.isHTML(path) { editor.asCode = !page && (line != nil || htmlAsCode) }
        if preview, let t = tasks[i].tabs.firstIndex(where: { $0.preview }) {
            // A new leaf: the replaced file's buffer and view go with the old one.
            tasks[i].tabs[t].root = .leaf(editor)
            tasks[i].tabs[t].focusedLeafId = editor.id
            tasks[i].activeTabId = tasks[i].tabs[t].id
            return (tasks[i].tabs[t].id, editor.id)
        }
        var tab = Tab(title: LeafKind.editor.rawValue, root: .leaf(editor), focusedLeafId: editor.id)
        tab.preview = preview
        insertTab(tab, task: i, after: after, focus: focus)
        return (tab.id, editor.id)
    }

    /// Files were renamed or moved on this Mac (HD-175): editors follow (`moved`: the new path, nil — not affected), and
    /// a shell opened in a moved folder restores in it. Returns the editor leaves that changed.
    public mutating func moveFiles(_ moved: (String) -> String?) -> [UUID] {
        var changed: [UUID] = []
        for i in tasks.indices where !isHostShellTask(tasks[i]) && projects.first(where: { $0.id == tasks[i].projectId })?.host == nil {
            for t in tasks[i].tabs.indices {
                tasks[i].tabs[t].root = tasks[i].tabs[t].root.mapLeaves { leaf in
                    var leaf = leaf
                    if leaf.kind == .shell, let cwd = moved(leaf.cwd) { leaf.cwd = cwd }
                    guard leaf.kind == .editor, let file = leaf.openFile, let path = moved(file) else { return leaf }
                    leaf.openFile = path
                    leaf.editorFiles = leaf.editorFiles?.map { var f = $0; f.path = moved(f.path) ?? f.path; return f }
                    changed.append(leaf.id)
                    return leaf
                }
            }
        }
        return changed
    }

    /// Opens a local server's page: the tab opened with that address, else a new one right after `after` (the active one).
    /// The tab becomes the chat's active one, unless `focus` says to leave it.
    @discardableResult
    public mutating func openPageTab(taskId: UUID, url: URL, after: UUID? = nil, focus: OpenFocus = .take) -> (tab: UUID, leaf: UUID)? {
        guard let i = tasks.firstIndex(where: { $0.id == taskId }) else { return nil }
        for tab in tasks[i].tabs {
            guard let leaf = tab.root.leaves.first(where: { $0.kind == .browser && $0.url == url }) else { continue }
            show((tab.id, leaf.id), task: i, focus: focus)
            return (tab.id, leaf.id)
        }
        var leaf = Leaf(kind: .browser, cwd: cwd(for: tasks[i]))
        leaf.url = url
        let tab = Tab(title: LeafKind.browser.rawValue, root: .leaf(leaf), focusedLeafId: leaf.id)
        insertTab(tab, task: i, after: after, focus: focus)
        return (tab.id, leaf.id)
    }

    /// An open tab and its pane, opened again.
    private mutating func show(_ found: (tab: UUID, leaf: UUID), task i: Int, focus: OpenFocus) {
        guard focus == .take || (focus == .show && tasks[i].activeTabId != found.tab) else { return }
        if let t = tasks[i].tabs.firstIndex(where: { $0.id == found.tab }) { tasks[i].tabs[t].focusedLeafId = found.leaf }
        tasks[i].activeTabId = found.tab
    }

    private mutating func insertTab(_ tab: Tab, task i: Int, after: UUID?, focus: OpenFocus) {
        let anchor = tasks[i].tabs.firstIndex { $0.id == after } ?? tasks[i].tabs.firstIndex { $0.id == tasks[i].activeTabId }
        tasks[i].tabs.insert(tab, at: anchor.map { $0 + 1 } ?? tasks[i].tabs.count)
        if focus != .leave { tasks[i].activeTabId = tab.id }
    }

    /// «Код · Просмотр» in an HTML file's header: this tab, and how the next HTML file opens.
    public mutating func setHTMLAsCode(leafId: UUID, _ on: Bool) {
        htmlAsCode = on
        updateEditor(leafId) { $0.asCode = on }
    }

    /// A preview tab becomes a normal one (edited, double-clicked, opened for real).
    public mutating func pinTab(taskId: UUID, tabId: UUID) {
        guard let i = tasks.firstIndex(where: { $0.id == taskId }), let t = tasks[i].tabs.firstIndex(where: { $0.id == tabId }),
              tasks[i].tabs[t].preview else { return }
        tasks[i].tabs[t].preview = false
    }

    /// state.json of the multi-file editor tab (HD-080): every file but the active one moves to its own tab right after it.
    mutating func splitEditorTabs() {
        for i in tasks.indices {
            var t = 0
            while t < tasks[i].tabs.count {
                let tab = tasks[i].tabs[t]
                guard let leaf = tab.root.leaves.first(where: { $0.kind == .editor && $0.editorFileList.count > 1 }) else { t += 1; continue }
                let files = leaf.editorFileList
                let active = files.first { $0.path == leaf.openFile } ?? files[0]
                tasks[i].tabs[t].root = tab.root.mapLeaves { l in
                    guard l.id == leaf.id else { return l }
                    var kept = l
                    kept.editorFiles = [active]
                    kept.openFile = active.path
                    return kept
                }
                let others: [Tab] = files.filter { $0 != active }.map { file in
                    var l = Leaf(kind: .editor, cwd: leaf.cwd, openFile: file.path)
                    l.editorFiles = [file]
                    return Tab(title: LeafKind.editor.rawValue, root: .leaf(l), focusedLeafId: l.id)
                }
                tasks[i].tabs.insert(contentsOf: others, at: t + 1)
                t += 1 + others.count
            }
        }
    }
}
