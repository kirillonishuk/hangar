import AppKit
import ControlServer
import Workspace

extension AppState {
    /// The open chat a pane belongs to (a tab's or the TERMINAL panel's) when it is on this Mac: a server's localhost is another machine.
    func localChat(ofLeaf leafId: UUID) -> HangarTask? {
        guard let task = state.tasks.first(where: { !$0.archived && ($0.drawer.leaf?.id == leafId || $0.tabs.contains { $0.root.leaf(id: leafId) != nil }) }),
              !isHostShellTask(task.id), project(task.projectId)?.host == nil else { return nil }
        return task
    }

    /// The page of an HTML file, links resolved: of the chat's folder when it is inside, else of its own; nil — not HTML.
    /// `loading`: about to load, so its folder is looked at anew.
    func pageTarget(file path: String, in task: HangarTask, loading: Bool = false) -> PageTarget? {
        guard LocalPage.isHTML(path) else { return nil }
        if let root = inspectorRoot(of: task), let relative = pagePath(path, in: root) { return .file(root: root, path: relative) }
        return outsidePage(path, isBroad: { [self] folder in
            if !loading, let known = broadPageFolders[folder] { return known }
            let broad = isBroadFolder(folder)
            broadPageFolders[folder] = broad
            return broad
        }).map { .file(root: $0.folder, path: $0.name, scope: $0.alone ? .alone : .folder) }
    }

    /// Opens `page` in `task`, in its own tab — reused and reloaded if open — right after `after`'s; `focus`: who asked.
    /// False: not a page this chat may show.
    @discardableResult
    func openPage(_ page: LocalPage, in task: HangarTask, after: UUID? = nil, preview: Bool = false, focus: OpenFocus = .take) -> Bool {
        let target: PageTarget
        var opened: (tab: UUID, leaf: UUID)?
        switch page {
        case .server(let url):
            guard let url = LocalPage.serverURL(url) else { return false }
            target = .server(url)
        case .file(let path):
            guard let file = pageTarget(file: path, in: task, loading: true) else { return false }
            target = file
        }
        if focus == .take, task.id == selectedTask?.id { deactivateDiff() }
        perform { s in
            switch target {
            case .server(let url): opened = s.openPageTab(taskId: task.id, url: url, after: after, focus: focus)
            case .file(let root, let path, _):
                opened = s.openFileTab(taskId: task.id, path: (root == "/" ? "" : root) + "/" + path, line: nil, column: nil, preview: preview, page: true, after: after,
                                       focus: focus)
            }
            guard focus != .take, let opened, let now = s.tasks.first(where: { $0.id == task.id }), s.selectedTaskId == task.id,
                  now.activeTabId == opened.tab, pages[opened.leaf]?.view?.pageHasKeyboard != true else { return }
            quietPages.insert(opened.leaf)  // on screen by a program's wish: it gets no keys, also once it loads
        }
        guard let opened else { return false }
        pages[opened.leaf]?.view?.open(target)  // a pane made just now loads by itself
        return true
    }

    /// `open` in a tab (HD-176). Trust boundary: any program of this user can ask, so the page is checked anew.
    func openPage(fromControl text: String, caller: UUID) -> ControlError? {
        guard let task = localChat(ofLeaf: caller) else { return ControlError(code: .notFound, message: "no local chat for the calling pane") }
        // Only the tab the user is in may give way to its page; elsewhere the user works on something else, a diff included.
        let tab = location(ofLeaf: caller)?.tab
        let focus: OpenFocus = tab != nil && task.id == selectedTask?.id && task.activeTabId == tab && activeDiff == nil ? .show : .leave
        guard let page = LocalPage(text, cwd: nil), openShimPage([text], cwd: "/") == page, openPage(page, in: task, after: tab, focus: focus) else {
            return ControlError(code: .badParams, message: "not a page of this chat")
        }
        return nil
    }

    /// «Код · Просмотр» of an HTML file's tab. «Код» on a page reached by a link shows that page's own source, in its tab.
    func setHTMLAsCode(_ leaf: Leaf, _ on: Bool) {
        if on, let shown = pages[leaf.id]?.file, let own = leaf.openFile, realPath(shown) != realPath(own) {
            perform { $0.htmlAsCode = true }
            openInEditor(path: shown, line: 1)
        } else {
            perform { $0.setHTMLAsCode(leafId: leaf.id, on) }
        }
    }
}
