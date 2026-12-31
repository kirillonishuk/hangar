import AgentStatus
import AppKit
import ControlServer
import Exec
import Foundation
import Testing
@testable import HangarUI
import Workspace

@MainActor @Suite struct ActionsTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-actions-\(UUID())")

    /// Project "app" at a real temp folder with tasks "a" (active) and "b" (archived).
    private func makeApp(externalEditor: String? = nil) throws -> (AppState, project: UUID, active: UUID, archived: UUID) {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: dir.path)
        let a = s.addTask(projectId: p, name: "a")
        let b = s.addTask(projectId: p, name: "b")
        s.archiveTask(id: b)
        var config = HangarConfig()
        config.externalEditor = externalEditor
        let app = AppState(state: s, store: StateStore(directory: dir.appendingPathComponent("state")),
                           config: config, configURL: dir.appendingPathComponent("config.toml"))
        return (app, p, a, b)
    }

    private func cleanup() { try? FileManager.default.removeItem(at: dir) }

    @Test func archivedTaskActions() throws {
        let (app, _, _, archived) = try makeApp(externalEditor: "code")
        defer { cleanup() }
        #expect(Action.list(for: .task(archived), app: app) == [.restore, .deletePermanently])
    }

    /// The leaf's launch env carries the task's `HANGAR_PORT` (HD-060).
    @Test func launchEnvCarriesPort() throws {
        let (app, _, a, _) = try makeApp()
        defer { cleanup() }
        let port = try #require(app.state.tasks.first { $0.id == a }?.port)
        app.perform { _ = $0.addTab(taskId: a, kind: .shell) }
        let task = try #require(app.state.tasks.first { $0.id == a })
        let leaf = try #require(task.tabs.first?.root.leaves.first)
        let (spec, _) = try app.spec(for: leaf, tabId: task.tabs[0].id, context: .created(prompt: nil))
        #expect(spec.env["HANGAR_PORT"] == String(port))
    }

    @Test func taskProjectAndTabActions() throws {
        let (app, p, a, _) = try makeApp(externalEditor: "zed")
        defer { cleanup() }
        #expect(Action.list(for: .task(a), app: app)
            == [.newSubSession, .rename, .togglePin, .toggleMute, .revealInFinder, .copyPath, .openInEditor, .archive])
        #expect(Action.list(for: .project(p), app: app)
            == [.newTask, .projectSessions, .rename, .projectSettings, .projectNotifications, .revealInFinder, .copyPath, .openInEditor, .closeProjectTab, .removeProject])
        let tab = UUID()
        #expect(Action.list(for: .tab(task: a, tab: tab), app: app) == [.rename, .splitRight, .splitDown, .closeTab])
        #expect(Action.openInEditor.title(for: .task(a), app: app) == L10n.openIn("Zed"))
    }

    @Test func externalEditorHiddenWhenUnset() throws {
        let (app, p, a, _) = try makeApp(externalEditor: nil)
        defer { cleanup() }
        #expect(!Action.list(for: .task(a), app: app).contains(.openInEditor))
        #expect(!Action.list(for: .project(p), app: app).contains(.openInEditor))
    }

    @Test func pinTitleFollowsState() throws {
        let (app, _, a, _) = try makeApp()
        defer { cleanup() }
        let ctx = ActionContext(app: app)
        #expect(Action.togglePin.title(for: .task(a), app: app) == L10n.pin)
        Action.togglePin.perform(.task(a), ctx)
        #expect(app.pinnedTasks.map(\.id) == [a])
        #expect(Action.togglePin.title(for: .task(a), app: app) == L10n.unpin)
    }

    @Test func copyPathPutsPathOnPasteboard() throws {
        let (app, p, a, _) = try makeApp()
        defer { cleanup() }
        let board = NSPasteboard(name: .init("hangar-test-\(UUID())"))
        defer { board.releaseGlobally() }
        var ctx = ActionContext(app: app)
        ctx.pasteboard = board
        Action.copyPath.perform(.project(p), ctx)
        #expect(board.string(forType: .string) == dir.path)
        app.perform { $0.tasks[0].mode = .worktree(path: "/wt/a", branch: "a", base: "main") }
        Action.copyPath.perform(.task(a), ctx)
        #expect(board.string(forType: .string) == "/wt/a")
    }

    @Test func shortcutsForActions() {
        #expect(shortcut(keyCode: 120, modifiers: []) == .rename)  // F2
        #expect(shortcut(keyCode: 120, modifiers: .function) == .rename)
        #expect(shortcut(keyCode: 13, modifiers: [.command, .shift]) == .archiveTask)
        #expect(shortcut(keyCode: 11, modifiers: .command) == .toggleSidebar)  // B
        #expect(shortcut(keyCode: 45, modifiers: [.command, .shift]) == .newTaskSheet)
        #expect(shortcut(keyCode: 126, modifiers: [.command, .option, .numericPad, .function]) == .focusSplit(.up))  // ↑: split, else task
        #expect(shortcut(keyCode: 125, modifiers: [.command, .option]) == .focusSplit(.down))  // ↓
        #expect(shortcut(keyCode: 126, modifiers: .command) == nil)  // ⌘↑ stays with the terminal
        #expect(Action.rename.shortcut == .rename)
        #expect(Action.archive.shortcut == .archiveTask)
        #expect(Action.splitRight.shortcut == .splitRight)
        #expect(Action.closeTab.shortcut == .closeTab)
    }

    @Test func deleteAndRemoveAskFirstAndKeepDisk() async throws {
        let (app, p, _, archived) = try makeApp()
        defer { cleanup() }
        var pending: [() -> Void] = []
        var ctx = ActionContext(app: app)
        ctx.confirm = { _, _, _, then in pending.append(then) }
        var asked: [UUID] = []
        ctx.deleteChat = { asked.append($0) }
        Action.deletePermanently.perform(.task(archived), ctx)
        #expect(app.state.tasks.count == 2 && asked == [archived] && pending.isEmpty)  // the sheet asks
        await deleteTaskPermanently(archived, alsoWorktree: false, ctx: ctx)
        #expect(!app.state.tasks.contains { $0.id == archived })
        Action.removeProject.perform(.project(p), ctx)
        #expect(app.state.projects.count == 1)
        pending.removeFirst()()
        #expect(app.state.projects.isEmpty && app.state.tasks.isEmpty)
        #expect(FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func copyIsOfferedOnlyForItsOwn() throws {
        let (app, _, _, archived) = try makeApp()
        defer { cleanup() }
        #expect(ChatDeletion(archived, ctx: ActionContext(app: app), close: {})?.model.offersCopy == false)
        app.perform { $0.tasks[1].mode = .worktree(path: "/wt/b", branch: "b", base: "main") }
        #expect(ChatDeletion(archived, ctx: ActionContext(app: app), close: {})?.model.offersCopy == true)
    }

    @Test func renameStartsInlineEditing() throws {
        let (app, p, a, _) = try makeApp()
        defer { cleanup() }
        let ctx = ActionContext(app: app)
        Action.rename.perform(.task(a), ctx)
        #expect(app.renaming == .task(a))
        app.commitRename(.task(a), "  fixed ")
        #expect(app.renaming == nil)
        #expect(app.state.tasks[0].name == "fixed")
        app.perform { $0.sidebarCollapsed = true }
        #expect(!Action.rename.isEnabled(for: .task(a), app: app))
        #expect(Action.rename.isEnabled(for: .project(p), app: app))  // the field is on its tab (HD-184)
        app.perform { $0.hideTab(p) }
        #expect(!Action.rename.isEnabled(for: .project(p), app: app))
    }

    @Test func tabLabelPrefersCustomTitle() throws {
        let (app, _, a, _) = try makeApp()
        defer { cleanup() }
        app.select(taskId: a)
        app.addTab(.shell)
        let tab = try #require(app.selectedTask?.tabs.first)
        app.setTitle("vim README", leafId: tab.root.leaves[0].id)
        #expect(app.tabLabel(tab) == "vim README")
        app.commitRename(.tab(task: a, tab: tab.id), "server")
        let renamed = try #require(app.selectedTask?.tabs.first)
        #expect(app.tabLabel(renamed) == "server")
    }

    @Test func groupMoveSkipsPinnedTasks() throws {
        let (app, p, a, _) = try makeApp()
        defer { cleanup() }
        var ids = [a]
        app.perform { s in for n in ["c", "d", "e"] { ids.append(s.addTask(projectId: p, name: n)) } }
        app.setPinned(ids[1], true)  // c pinned: group shows a, d, e
        app.moveTask(ids[3], toGroupIndex: 0)  // e to the top of the group
        #expect(app.groupTasks(p).map(\.name) == ["e", "a", "d"])
        app.moveTask(ids[3], toGroupIndex: 2)
        #expect(app.groupTasks(p).map(\.name) == ["a", "d", "e"])
    }

    @Test func dropIndexByCenters() {
        #expect(dropIndex(heights: [32, 32, 32], from: 0, dy: 40) == 1)
        #expect(dropIndex(heights: [32, 32, 32], from: 0, dy: 0) == 0)
        #expect(dropIndex(heights: [32, 32, 32], from: 2, dy: -70) == 0)
        #expect(dropIndex(heights: [32, 32, 32], from: 1, dy: 500) == 2)
        #expect(dropIndex(heights: [96, 32, 64], from: 2, dy: -100) == 1)
    }

    @Test func clickThenF2Renames() {
        let task = UUID(), project = UUID(), tab = UUID()
        // The click leaves the terminal focused; F2 still renames what was clicked.
        #expect(f2Route(.terminal, lastInteraction: .chromeClick(.project(project)), selectedTask: task) == .rename(.project(project)))
        #expect(f2Route(.terminal, lastInteraction: .chromeClick(.tab(task: task, tab: tab)), selectedTask: task)
            == .rename(.tab(task: task, tab: tab)))
        #expect(f2Route(.other, lastInteraction: .chromeClick(.task(task)), selectedTask: nil) == .rename(.task(task)))
    }

    /// Monaco (editor or the diff's editable side) types like a text field: F2 is its rename, not the session's.
    @Test func monacoFocusIsTyping() {
        #expect(responderKind(isText: false, isWeb: true, inTerminalArea: true, isDiff: true) == .text)
        #expect(responderKind(isText: false, isWeb: true, inTerminalArea: true, isDiff: false) == .text)
        #expect(responderKind(isText: false, isWeb: false, inTerminalArea: true, isDiff: true) == .other)
        #expect(f2Route(responderKind(isText: false, isWeb: true, inTerminalArea: true, isDiff: true), lastInteraction: .typing,
                        selectedTask: UUID()) == .passthrough)
    }

    @Test func clickTypeThenF2PassesThrough() throws {
        let (app, p, _, _) = try makeApp()
        defer { cleanup() }
        app.chromeClicked(.project(p))
        #expect(f2Route(.terminal, lastInteraction: app.lastInteraction, selectedTask: nil) == .rename(.project(p)))
        app.keyReachedTerminal()
        #expect(app.lastInteraction == .typing)
        #expect(f2Route(.terminal, lastInteraction: app.lastInteraction, selectedTask: nil) == .passthrough)
        #expect(f2Route(.text, lastInteraction: app.lastInteraction, selectedTask: nil) == .passthrough)
    }

    @Test func noClickF2PassesThroughWhenTerminalFocused() {
        let task = UUID()
        #expect(f2Route(.terminal, lastInteraction: .typing, selectedTask: task) == .passthrough)
        // Nothing focused that could take F2: the selected task, else nothing.
        #expect(f2Route(.other, lastInteraction: .typing, selectedTask: task) == .rename(.task(task)))
        #expect(f2Route(.other, lastInteraction: .typing, selectedTask: nil) == .ignore)
    }

    @Test func clickedTargetIsForgottenWhenGone() throws {
        let (app, p, a, _) = try makeApp()
        defer { cleanup() }
        app.chromeClicked(.project(p))
        #expect(app.lastInteraction == .chromeClick(.project(p)))
        app.perform { $0.removeProject(id: p) }
        #expect(app.lastInteraction == .typing)
        _ = a
    }

    @Test func consumedShortcutEndsClickState() throws {
        let (app, p, _, _) = try makeApp()
        defer { cleanup() }
        app.chromeClicked(.project(p))
        app.hangarShortcutConsumed()  // click row -> ⌘T -> F2 must not rename the stale target
        #expect(app.lastInteraction == .typing)
        #expect(f2Route(.terminal, lastInteraction: app.lastInteraction, selectedTask: nil) == .passthrough)
    }

    @Test func sessionsViewKeepsKeysOffTheHiddenTerminals() {
        // «Сессии» covers the tabs: ⌘W closes the view (not the hidden tab, which would kill its agent unseen),
        // splits and ⌘J would change terminals nobody sees.
        #expect(drawerRoute(.closeTab, drawerFocused: false, diffActive: false, sessionsShown: true) == .closeSessions)
        #expect(drawerRoute(.closeTab, drawerFocused: true, diffActive: true, sessionsShown: true) == .closeSessions)
        for sc in [Shortcut.splitRight, .splitDown, .toggleDrawer] {
            #expect(drawerRoute(sc, drawerFocused: false, diffActive: false, sessionsShown: true) == .ignore)
        }
        #expect(drawerRoute(.sessions, drawerFocused: false, diffActive: false, sessionsShown: true) == .perform)
        #expect(drawerRoute(.newTask, drawerFocused: false, diffActive: false, sessionsShown: true) == .perform)
    }

    @Test func drawerFocusRoutesShortcuts() {
        // Terminal drawer focused: ⌘W collapses it, splits are ignored, ⌘T and the rest behave as usual.
        #expect(drawerRoute(.closeTab, drawerFocused: true, diffActive: false) == .collapseDrawer)
        #expect(drawerRoute(.splitRight, drawerFocused: true, diffActive: false) == .ignore)
        #expect(drawerRoute(.splitDown, drawerFocused: true, diffActive: false) == .ignore)
        #expect(drawerRoute(.newTab, drawerFocused: true, diffActive: false) == .perform)
        #expect(drawerRoute(.toggleDrawer, drawerFocused: true, diffActive: false) == .perform)
        #expect(drawerRoute(.tab(2), drawerFocused: true, diffActive: false) == .perform)
        for sc in [Shortcut.closeTab, .splitRight, .splitDown, .newTab] { #expect(drawerRoute(sc, drawerFocused: false, diffActive: false) == .perform) }
        // The shown diff tab is not a terminal: splits would split the hidden tab.
        #expect(drawerRoute(.splitRight, drawerFocused: false, diffActive: true) == .ignore)
        #expect(drawerRoute(.splitDown, drawerFocused: false, diffActive: true) == .ignore)
        #expect(drawerRoute(.newTab, drawerFocused: false, diffActive: true) == .perform)
        #expect(drawerRoute(.tab(1), drawerFocused: false, diffActive: true) == .perform)
        // The diff view holds the keyboard: not a terminal (F2 renames, keys don't count as typing).
        #expect(responderKind(isText: false, inTerminalArea: true, isDiff: true) == .other)
        #expect(responderKind(isText: false, inTerminalArea: true, isDiff: false) == .terminal)
        #expect(responderKind(isText: true, inTerminalArea: true, isDiff: false) == .text)
        #expect(responderKind(isText: false, inTerminalArea: false, isDiff: false) == .other)
    }

    @Test func drawerWithoutSurfaceHoldsFocus() throws {
        let (app, _, a, _) = try makeApp()
        app.select(taskId: a)
        cleanup()  // missing folder: the shell never starts, the leaf has no surface
        let drawer = TerminalDrawer(app: app)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView?.addSubview(drawer)
        app.perform { $0.toggleDrawer(taskId: a) }
        drawer.sync()
        // ⌘W then sees `drawerFocused` (collapses the drawer), not the tab.
        #expect(window.makeFirstResponder(drawer.currentSurface))
        #expect(drawer.focusedLeaf != nil)
    }

    @Test func insideRootRefusedOnlyWhenNewlyTyped() {
        #expect(worktreeRootRefused("/p/app/.claude/worktrees", stored: nil, path: "/p/app", remote: false))
        #expect(worktreeRootRefused("/p/app", stored: "/p/app.worktrees", path: "/p/app/", remote: true))
        // The stored inside folder (set before) is kept as is: existing copies keep working.
        #expect(!worktreeRootRefused("/p/app/.claude/worktrees", stored: "/p/app/.claude/worktrees", path: "/p/app", remote: false))
        #expect(!worktreeRootRefused(nil, stored: "/p/app/wt", path: "/p/app", remote: false))
        // The stored folder in another spelling is still the stored one.
        #expect(!worktreeRootRefused("/p/app/.claude/./worktrees/", stored: "/p/app/.claude/worktrees", path: "/p/app", remote: false))
        #expect(worktreeRootRefused("/p/app/.claude/x/../wt", stored: "/p/app/.claude/worktrees", path: "/p/app", remote: false))
        #expect(!worktreeRootRefused("/p/app.worktrees", stored: nil, path: "/p/app", remote: false))
        // On a server the path is compared as typed: Linux is case-sensitive.
        #expect(!worktreeRootRefused("/P/APP/wt", stored: nil, path: "/p/app", remote: true))
    }

    @Test func insideNoticeOnlyForInsideRoots() {
        var p = Project(name: "app", location: .local(path: "/p/app"))
        #expect(!worktreesInsideNoticeShown(p))
        p.worktreeRoot = "/p/app.worktrees"
        #expect(!worktreesInsideNoticeShown(p))
        p.worktreeRoot = "/p/other/wt"
        #expect(!worktreesInsideNoticeShown(p))
        p.worktreeRoot = "/p/app/.claude/worktrees"
        #expect(worktreesInsideNoticeShown(p))
        let remote = Project(name: "api", location: .ssh(host: "box", path: "/srv/api"), worktreeRoot: "/srv/api/.wt")
        #expect(worktreesInsideNoticeShown(remote))
        #expect(!worktreesInsideNoticeShown(Project(name: "api", location: .ssh(host: "box", path: "/srv/api"), worktreeRoot: "/srv/api.worktrees")))
    }

    @Test func worktreeRootInputValidation() {
        L10n.language = .en
        #expect(worktreeRootInput("") == .success(nil))
        #expect(worktreeRootInput("  ") == .success(nil))
        #expect(worktreeRootInput("~/wt") == .success(NSHomeDirectory() + "/wt"))
        #expect(worktreeRootInput(" /tmp/wt ") == .success("/tmp/wt"))
        #expect(worktreeRootInput("wt") == .failure(PathInputError(message: L10n.pathMustBeAbsolute)))
        #expect(L10n.pathMustBeAbsolute == "Use an absolute path")
        #expect(L10n.branchAuto("origin/main") == "default (origin/main)")
        #expect(L10n.worktreeFolder == "Where to create copies")
        #expect(L10n.worktreeRootInsideProject("~/dev/app.worktrees").hasSuffix("Use a folder next to the project: ~/dev/app.worktrees"))
        #expect(L10n.creatingWorktreeWait == "Creating the copy — wait a few seconds")
        L10n.language = .ru
        #expect(L10n.pathMustBeAbsolute == "Нужен абсолютный путь")
        #expect(L10n.branchAuto("origin/main") == "по умолчанию (origin/main)")
    }

    // MARK: Pane (leaf) actions

    /// Session "a" with a split tab: `kind` on the left (focused), a shell on the right.
    /// A file tab and an editor pane are named by their file: no «Переименовать», no double-click / F2 rename.
    @Test func fileTabAndEditorPaneAreNotRenamed() throws {
        let (app, _, a, _) = try makeApp()
        defer { cleanup() }
        var file: (tab: UUID, leaf: UUID)?, shell = UUID()
        app.perform { s in
            file = s.openFileTab(taskId: a, path: "/repo/a.ts", line: nil, column: nil, preview: false)
            shell = s.addTab(taskId: a, kind: .shell)
        }
        let f = try #require(file)
        let fileTab = ActionTarget.tab(task: a, tab: f.tab)
        #expect(!Action.list(for: fileTab, app: app).contains(.rename))
        #expect(!Action.rename.isEnabled(for: fileTab, app: app))
        Action.rename.perform(fileTab, ActionContext(app: app))
        #expect(app.renaming == nil)
        #expect(Action.list(for: .tab(task: a, tab: shell), app: app).first == .rename)
        // Split: the editor pane keeps its file name, the shell pane can be renamed.
        var other = UUID()
        app.perform { s in other = s.split(taskId: a, tabId: f.tab, leafId: f.leaf, axis: .horizontal, kind: .shell) }
        #expect(!Action.list(for: .leaf(task: a, tab: f.tab, leaf: f.leaf), app: app).contains(.rename))
        #expect(!Action.rename.isEnabled(for: .leaf(task: a, tab: f.tab, leaf: f.leaf), app: app))
        #expect(Action.rename.isEnabled(for: .leaf(task: a, tab: f.tab, leaf: other), app: app))
        #expect(Action.rename.isEnabled(for: .tab(task: a, tab: f.tab), app: app))  // a split tab has its own name
    }

    private func splitApp(_ kind: LeafKind = .shell) throws -> (AppState, task: UUID, tab: UUID, left: UUID, right: UUID) {
        let (app, _, a, _) = try makeApp()
        var tab = UUID(), left = UUID(), right = UUID()
        app.perform { s in
            tab = s.addTab(taskId: a, kind: kind)
            left = s.tasks.first { $0.id == a }!.tabs.first { $0.id == tab }!.root.leaves[0].id
            right = s.split(taskId: a, tabId: tab, leafId: left, axis: .horizontal, kind: .shell)
            s.setFocusedLeaf(taskId: a, tabId: tab, leafId: left)
        }
        return (app, a, tab, left, right)
    }

    private func tab(_ app: AppState, _ task: UUID, _ tab: UUID) -> Workspace.Tab? {
        app.state.tasks.first { $0.id == task }?.tabs.first { $0.id == tab }
    }

    @Test func leafActionsListAndEnablement() throws {
        let (app, a, t, left, right) = try splitApp()
        defer { cleanup() }
        let target = ActionTarget.leaf(task: a, tab: t, leaf: left)
        #expect(Action.list(for: target, app: app) == [.splitRight, .splitDown, .detachPane, .rename, .closePane])
        #expect(Action.detachPane.isEnabled(for: target, app: app))
        app.closeLeaf(right)
        #expect(!Action.detachPane.isEnabled(for: target, app: app))  // an unsplit tab is already its own tab
        // ⌘D from a pane's menu splits that pane.
        Action.splitDown.perform(target, ActionContext(app: app))
        #expect(tab(app, a, t)?.root.leaves.count == 2)
    }

    @Test func closePaneWithWorkingAgentAsks() throws {
        let (app, a, t, left, right) = try splitApp(.claude)
        defer { cleanup() }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        #expect(app.state(ofLeaf: left) == .working)
        var asked: [(String, String, String)] = []
        var pending: (() -> Void)?
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, i, b, then in asked.append((m, i, b)); pending = then }
        Action.closePane.perform(.leaf(task: a, tab: t, leaf: left), ctx)
        #expect(asked.count == 1)
        #expect(asked.first?.0 == L10n.paneAgentWorking && asked.first?.1 == L10n.paneAgentWorkingInfo && asked.first?.2 == L10n.closePane)
        #expect(tab(app, a, t)?.root.leaf(id: left) != nil)  // nothing until confirmed
        let confirm = try #require(pending)
        confirm()
        #expect(tab(app, a, t)?.root.leaf(id: left) == nil)
        #expect(tab(app, a, t)?.root.leaves.map(\.id) == [right])
    }

    @Test func closePaneIdleClosesAtOnce() throws {
        let (app, a, t, left, right) = try splitApp()
        defer { cleanup() }
        var asked = 0
        var ctx = ActionContext(app: app)
        ctx.confirm = { _, _, _, _ in asked += 1 }
        Action.closePane.perform(.leaf(task: a, tab: t, leaf: right), ctx)
        #expect(asked == 0)
        #expect(tab(app, a, t)?.root.leaves.map(\.id) == [left])
    }

    /// HD-194: a program in a shell is named and asked about; a prompt closes at once (above).
    @Test func closingARunningProgramAsks() throws {
        let (app, a, t, left, right) = try splitApp()
        defer { cleanup() }
        app.probePrograms = { [right: ForegroundProgram(name: "npm run dev", pids: [7])] }
        var asked: [(String, String, String)] = []
        var pending: (() -> Void)?
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, i, b, then in asked.append((m, i, b)); pending = then }
        Action.closeTab.perform(.tab(task: a, tab: t), ctx)
        #expect(asked.last.map { $0 == (L10n.programRunning("npm run dev"), L10n.tabProgramInfo, L10n.closeTab) } == true)
        Action.closePane.perform(.leaf(task: a, tab: t, leaf: right), ctx)
        #expect(asked.last.map { $0 == (L10n.programRunning("npm run dev"), L10n.paneProgramInfo, L10n.closePane) } == true)
        #expect(asked.count == 2 && tab(app, a, t)?.root.leaves.count == 2)
        let confirm = try #require(pending)
        confirm()
        #expect(tab(app, a, t)?.root.leaves.map(\.id) == [left])
    }

    /// Removing a chat or a project says what it stops, agents and programs alike.
    @Test func removingNamesWhatStops() throws {
        let (app, a, t, left, right) = try splitApp(.claude)
        defer { cleanup() }
        app.probePrograms = { [right: ForegroundProgram(name: "npm run dev", pids: [7])] }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        let task = try #require(app.state.tasks.first { $0.id == a })
        let stops = "\n\n" + L10n.riskAgent(task.name) + "\n\n" + L10n.riskProgram("npm run dev")
        var infos: [String] = []
        var ctx = ActionContext(app: app)
        ctx.confirm = { _, i, _, _ in infos.append(i) }
        Action.removeProject.perform(.project(task.projectId), ctx)
        Action.removeFreeChat.perform(.task(a), ctx)
        #expect(infos == [L10n.removeProjectInfo + stops, L10n.removeFreeChatInfo + stops])
    }

    /// ⌘Q: the decision and the question come from one look at the processes.
    @Test func quitCountsAndNamesPrograms() throws {
        let (app, _, _, _, right) = try splitApp()
        defer { cleanup() }
        var looks = 0
        app.probePrograms = { looks += 1; return [right: ForegroundProgram(name: "npm run dev", pids: [7])] }
        let ask = { (confirmed: Bool, forced: Bool) in app.quitDecision(creating: false, confirmed: confirmed, asking: false, forced: forced) }
        guard case .ask(let risks) = ask(false, false) else { Issue.record("not asked"); return }
        #expect(looks == 1 && risks == QuitRisks(programs: ["npm run dev"]) && risks.count == 1)
        #expect(risks.question?.message == L10n.programsQuit("npm run dev") && risks.question?.info == L10n.programsQuitInfo)
        #expect(QuitRisks(unsaved: 1, work: QuitWork(agents: 1), programs: ["vim"]).count == 3)
        #expect(QuitRisks(unsaved: 1, programs: ["vim"]).question?.info == L10n.editorUnsavedInfo + "\n\n" + L10n.riskProgram("vim"))
        #expect(QuitRisks(work: QuitWork(agents: 1)).question?.message == L10n.quitWork(QuitWork(agents: 1)))
        #expect(QuitRisks().question == nil)
        // One question names it all (HD-190, HD-194), under unsaved text too.
        let all = QuitRisks(unsaved: 1, work: QuitWork(agents: 1, commands: 2, scheduled: 1), programs: ["vim"])
        #expect(all.count == 6 && all.question?.message == L10n.editorUnsavedQuit(1))
        #expect(all.question?.info == [L10n.editorUnsavedInfo, L10n.quitWorkStops(all.work), L10n.riskProgram("vim")].joined(separator: "\n\n"))
        #expect(ask(true, false) == .terminateNow && ask(false, true) == .terminateNow && looks == 1)
        app.probePrograms = { [:] }
        #expect(ask(false, false) == .terminateNow)
        app.diffUnsaved = { 2 }  // unsaved text alone asks too
        #expect(ask(false, false) == .ask(QuitRisks(unsaved: 2)))
    }

    /// Background work of an agent that answered and a program in a terminal: both in the one question.
    @Test func quitNamesBackgroundWorkAndPrograms() throws {
        defer { L10n.language = .system }
        L10n.language = .ru
        let (app, _, t, left, right) = try splitApp(.claude)
        defer { cleanup() }
        app.probePrograms = { [right: ForegroundProgram(name: "npm run dev", pids: [7])] }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        var stop = EventMessage(tab: t, leaf: left, kind: .stop)
        stop.backgroundTasks = [BackgroundTask(id: "b", kind: .command, title: "pnpm dev")]
        app.handle(.event(stop))
        guard case .ask(let risks) = app.quitDecision(creating: false, confirmed: false, asking: false, forced: false) else { Issue.record("not asked"); return }
        #expect(risks == QuitRisks(work: QuitWork(commands: 1), programs: ["npm run dev"]))
        #expect(risks.question?.message == "Работают фоновые команды: 1. Выйти?")
        #expect(risks.question?.info.hasSuffix("В терминале остановится: npm run dev") == true)
    }

    /// An agent out of sight may still work there (HD-191): closing its pane and removing its chat ask as for a working one.
    @Test func anUnknownAgentIsAskedAbout() throws {
        let (app, a, t, left, _) = try splitApp(.claude)
        defer { cleanup() }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        app.signal(.lost(.connection), leaf: left)
        #expect(app.state(ofLeaf: left) == .unknown)
        let task = try #require(app.state.tasks.first { $0.id == a })
        #expect(app.midTaskAgents(of: [task]) == [left: task.name] && app.workStops(of: [task]).contains(L10n.riskAgent(task.name)))
        var risks = ArchiveRisks()
        app.noteTabs(of: [task], in: &risks)
        #expect(risks.agents == [left: task.name])
        var asked: [String] = []
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, _, _, _ in asked.append(m) }
        Action.closePane.perform(.leaf(task: a, tab: t, leaf: left), ctx)
        #expect(asked == [L10n.paneAgentWorking] && app.leaf(id: left) != nil)
    }

    /// The window's close button and «Выйти» in the «state.json is newer» alert hand on what is at risk, and ask (for an open sheet) with nothing at risk too.
    @Test func aQuitAsksAboutTheRisks() throws {
        let (app, _, t, left, _) = try splitApp(.claude)
        defer { cleanup() }
        app.probePrograms = { [:] }
        let question = QuitQuestion(app: app)
        var asked: [QuitRisks] = [], refused = 0
        let alertQuit = { (creating: Bool) in question.start(creating: creating, refuse: { refused += 1 }, ask: { asked.append($0) }) }
        alertQuit(false)
        #expect(asked == [QuitRisks()])
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        app.diffUnsaved = { 1 }
        alertQuit(false)
        #expect(asked.last == QuitRisks(unsaved: 1, work: QuitWork(agents: 1)) && asked.count == 2)
        alertQuit(true)
        #expect(refused == 1 && asked.count == 2)
        question.isOpen = true
        alertQuit(false)
        #expect(refused == 1 && asked.count == 2)
    }

    /// The Mac goes down: agents don't hold it, unsaved text does, in a file or «Новый чат»; the question that is up stays.
    @Test func theMacGoesDown() throws {
        let (app, _, t, left, _) = try splitApp(.claude)
        defer { cleanup() }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        let question = QuitQuestion(app: app), down = OSType(kAEShutDown)
        func answer(_ reason: OSType?, typed: Bool = false, creating: Bool = false) -> QuitRequestAnswer {
            question.answer(reason: reason, typed: typed, creating: creating)
        }
        #expect(answer(down) == .force && answer(nil) == .ordinary)
        #expect(answer(down, typed: true) == .ask && answer(down, creating: true) == .ask)
        question.isOpen = true
        #expect(answer(down) == .force)
        app.diffUnsaved = { 1 }
        #expect(answer(down) == .keepQuestion)
        question.isOpen = false
        #expect(answer(down) == .ask)
        #expect(question.route(sheetOpen: true) == .pastSheets && question.route(sheetOpen: false) == .appKit)
        question.quit { #expect(question.route(sheetOpen: true) == .appKit) }
    }

    /// A yes is for one quit: one that did not happen (another window stayed, a sheet held it) leaves the next to ask again.
    @Test func aYesHoldsForOneQuit() throws {
        let (app, _, t, left, _) = try splitApp(.claude)
        defer { cleanup() }
        app.probePrograms = { [:] }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        let question = QuitQuestion(app: app), ask = QuitDecision.ask(QuitRisks(work: QuitWork(agents: 1)))
        #expect(question.decision(creating: false) == ask)
        var during: QuitDecision?
        question.quit { during = question.decision(creating: false) }
        #expect(during == .terminateNow && question.decision(creating: false) == ask)
    }

    /// The title is cut after `sheetTitleMaxLines`: many long names must not push the question itself out. All of them are below.
    @Test(arguments: [Language.ru, .en]) func manyProgramsKeepTheTitleShort(_ language: Language) throws {
        defer { L10n.language = .system }
        L10n.language = language
        let (app, a, t, _, _) = try splitApp()
        defer { cleanup() }
        let names = (1...5).map { "node\($0) packages/web-app/scripts/dev-serve" }
        let more = names[0] + ", " + names[1] + " " + L10n.riskMore(3)
        var asked = [try #require(quitConfirmation(QuitWork(), programs: names))]
        #expect(asked[0] == (L10n.programsQuit(more), L10n.programsQuitInfo + "\n\n" + L10n.riskProgram(names.joined(separator: ", "))))
        let leaves = try #require(tab(app, a, t)).root.leaves
        app.probePrograms = { [leaves[0].id: ForegroundProgram(name: names[0], pids: [7]), leaves[1].id: ForegroundProgram(name: names[1], pids: [8])] }
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, i, _, _ in asked.append((message: m, info: i)) }
        Action.closeTab.perform(.tab(task: a, tab: t), ctx)
        #expect(asked.last.map { $0 == (L10n.programRunning(names[0] + ", " + names[1]), L10n.tabProgramInfo) } == true)
        asked.append((message: L10n.programRunning(more), info: ""))
        let font = Theme.Typography.title.nsFont(.semibold), width = Theme.sheetWidth - 2 * Theme.sheetPaddingH
        for question in asked {
            let height = (question.message as NSString).boundingRect(with: NSSize(width: width, height: .infinity),
                                                                     options: .usesLineFragmentOrigin, attributes: [.font: font]).height
            #expect(height <= ceil(font.ascender - font.descender + font.leading) * CGFloat(Theme.sheetTitleMaxLines) + 1)
        }
    }

    /// The process table can't be read: ask, once, rather than stop something silently.
    @Test func unknownProgramsAsk() throws {
        let (app, a, t, _, _) = try splitApp()
        defer { cleanup() }
        app.probePrograms = { nil }
        var asked: [String] = []
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, i, _, _ in asked += [m, i] }
        Action.closeTab.perform(.tab(task: a, tab: t), ctx)
        #expect(asked == [L10n.programUnknown, L10n.programUnknownInfo])
        #expect(app.quitDecision(creating: false, confirmed: false, asking: false, forced: false) == .ask(QuitRisks(programs: [unknownProgram])))
        #expect(QuitRisks(programs: [unknownProgram]).question?.message == L10n.programUnknown)
        #expect(app.programsStop([unknownProgram]) == "\n\n" + L10n.programUnknown)
        #expect(ArchiveRisks(programs: [t: unknownProgram]).summary == "whatever runs in its terminals (could not check)")
    }

    /// An agent has its own question: idle it closes without one, working it is asked about once and the program is named there.
    @Test func agentsAreNotPrograms() throws {
        let (app, a, t, left, right) = try splitApp(.claude)
        defer { cleanup() }
        app.probePrograms = { [left: ForegroundProgram(name: "claude", pids: [5]), right: ForegroundProgram(name: "claude", pids: [7])] }
        #expect(app.runningPrograms(of: app.state.tasks) == ["claude"])  // no hooks: nobody else asks about it
        var start = EventMessage(tab: t, leaf: right, kind: .sessionStart, session: "s")
        start.claudePid = 7
        app.watchExit = { _, _ in {} }  // a made-up pid
        app.handle(.event(start))
        #expect(app.runningPrograms(of: app.state.tasks).isEmpty)
        app.probePrograms = { [right: ForegroundProgram(name: "vim", pids: [8])] }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        var asked: [(String, String)] = []
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, i, _, _ in asked.append((m, i)) }
        Action.closeTab.perform(.tab(task: a, tab: t), ctx)
        #expect(asked.count == 1 && asked.first?.0 == L10n.paneAgentWorking)
        #expect(asked.first?.1 == L10n.tabAgentWorkingInfo + "\n\n" + L10n.riskProgram("vim"))
    }

    /// Ruling R1: closing a whole tab with a working agent asks too.
    @Test func closeTabWithWorkingAgentAsks() throws {
        let (app, a, t, left, _) = try splitApp(.claude)
        defer { cleanup() }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        var pending: (() -> Void)?
        var title: String?
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, _, _, then in title = m; pending = then }
        Action.closeTab.perform(.tab(task: a, tab: t), ctx)
        #expect(title == L10n.paneAgentWorking)
        #expect(tab(app, a, t) != nil)
        let confirm = try #require(pending)
        confirm()
        #expect(tab(app, a, t) == nil)
    }

    @Test func closeKeyRouteTable() throws {
        let (app, a, t, left, right) = try splitApp()
        defer { cleanup() }
        let split = try #require(tab(app, a, t))
        #expect(closeKeyRoute(split, focused: right) == .pane(right))
        #expect(closeKeyRoute(split, focused: nil) == .pane(left))
        app.closeLeaf(right)
        let single = try #require(tab(app, a, t))
        #expect(closeKeyRoute(single, focused: left) == .tab)
        #expect(closeKeyRoute(single, focused: nil) == .tab)
        // ⌘W with the TERMINAL drawer focused still collapses it (routed before `closeKeyRoute`).
        #expect(drawerRoute(.closeTab, drawerFocused: true, diffActive: false) == .collapseDrawer)
    }

    @Test func renameLeafViaCommit() throws {
        let (app, a, t, left, _) = try splitApp()
        defer { cleanup() }
        let target = ActionTarget.leaf(task: a, tab: t, leaf: left)
        Action.rename.perform(target, ActionContext(app: app))
        #expect(app.renaming == target)
        #expect(app.name(of: target) == app.paneTitle(try #require(app.leaf(id: left))))
        app.commitRename(target, "api")
        #expect(app.renaming == nil)
        #expect(app.leaf(id: left)?.customTitle == "api")
        #expect(app.name(of: target) == "api")
        app.commitRename(target, "")
        #expect(app.leaf(id: left)?.customTitle == nil)
        // F2 then a click elsewhere commits the unchanged automatic name: it must keep following the terminal.
        app.commitRename(target, app.title(of: try #require(app.leaf(id: left))))
        #expect(app.leaf(id: left)?.customTitle == nil)
    }

    @Test func f2RenamesClickedPane() throws {
        let (app, a, t, left, right) = try splitApp()
        defer { cleanup() }
        let target = ActionTarget.leaf(task: a, tab: t, leaf: left)
        app.chromeClicked(target)
        #expect(f2Route(.terminal, lastInteraction: app.lastInteraction, selectedTask: a) == .rename(target))
        app.closeLeaf(left)  // a clicked pane that is gone no longer takes F2
        #expect(app.lastInteraction == .typing)
        _ = right
    }

    /// Diff tab / «Сессии» cover the panes (ruling R3): no pane action applies to an unseen pane.
    @Test func leafActionsOffWhileSessionsShown() throws {
        let (app, a, t, left, _) = try splitApp()
        defer { cleanup() }
        let target = ActionTarget.leaf(task: a, tab: t, leaf: left)
        app.select(taskId: a)
        app.showSessionsView(projectId: try #require(app.state.projects.first?.id))
        for action in Action.list(for: target, app: app) { #expect(!action.isEnabled(for: target, app: app), "\(action)") }
    }

    @Test func leafActionsOffWhileDiffShown() throws {
        let (app, a, t, left, _) = try splitApp()
        defer { cleanup() }
        let target = ActionTarget.leaf(task: a, tab: t, leaf: left)
        app.select(taskId: a)
        app.openDiff(path: "a.txt")
        for action in Action.list(for: target, app: app) { #expect(!action.isEnabled(for: target, app: app), "\(action)") }
        app.deactivateDiff()
        #expect(Action.closePane.isEnabled(for: target, app: app))
    }

    /// Ruling R5: an agent blocked on a permission/question is mid-task too.
    @Test func closePaneWithWaitingAgentAsks() throws {
        let (app, a, t, left, _) = try splitApp(.claude)
        defer { cleanup() }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .notification, notificationType: "permission_prompt", message: "Needs permission")))
        #expect(app.state(ofLeaf: left) == .waiting)
        var title: String?
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, _, _, _ in title = m }
        Action.closePane.perform(.leaf(task: a, tab: t, leaf: left), ctx)
        #expect(title == L10n.paneAgentWorking)
        #expect(tab(app, a, t)?.root.leaf(id: left) != nil)
    }

    /// Unsaved files and a working agent in one tab: one question, the unsaved one (it loses data).
    @Test func closeTabUnsavedWinsOverWorkingAgent() throws {
        let (app, a, t, left, right) = try splitApp(.claude)
        defer { cleanup() }
        var editor = UUID()
        app.perform { s in
            editor = s.split(taskId: a, tabId: t, leafId: left, axis: .horizontal, kind: nil)
            _ = s.chooseKind(leafId: editor, kind: .editor, file: "/repo/a.ts")
        }
        app.editorUnsaved = { $0 == editor ? ["/repo/a.ts"] : [] }
        app.handle(.event(EventMessage(tab: t, leaf: left, kind: .prompt)))
        #expect(app.state(ofLeaf: left) == .working)
        app.probePrograms = { [right: ForegroundProgram(name: "vim", pids: [8])] }
        var asked: [String] = []
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, i, _, _ in asked += [m, i] }
        Action.closeTab.perform(.tab(task: a, tab: t), ctx)
        #expect(asked == [L10n.editorUnsavedTitle("a.ts"), L10n.editorUnsavedInfo + "\n\n" + L10n.riskProgram("vim")])
        #expect(tab(app, a, t) != nil)
        // Many files: two names in the title, all of them below.
        app.editorUnsaved = { $0 == editor ? (1...5).map { "/repo/\($0).ts" } : [] }
        app.probePrograms = { [:] }
        Action.closePane.perform(.leaf(task: a, tab: t, leaf: editor), ctx)
        #expect(asked.suffix(2) == [L10n.editorUnsavedTitle("1.ts, 2.ts " + L10n.riskMore(3)), L10n.editorUnsavedInfo + "\n\n1.ts, 2.ts, 3.ts, 4.ts, 5.ts"])
    }

    /// ⌘W closes the focused pane of a split tab: only that pane advertises it, not the tab (menu, × tooltip).
    @Test func closeHintFollowsWhatCmdWCloses() throws {
        let (app, a, t, left, right) = try splitApp()
        defer { cleanup() }
        #expect(Action.closeTab.shortcut(for: .tab(task: a, tab: t), app: app) == nil)
        #expect(Action.closePane.shortcut(for: .leaf(task: a, tab: t, leaf: left), app: app) == .closeTab)
        #expect(Action.closePane.shortcut(for: .leaf(task: a, tab: t, leaf: right), app: app) == nil)
        #expect(Action.splitRight.shortcut(for: .tab(task: a, tab: t), app: app) == .splitRight)
        app.closeLeaf(right)
        #expect(Action.closeTab.shortcut(for: .tab(task: a, tab: t), app: app) == .closeTab)
        let entries = actionMenu(for: .tab(task: a, tab: t), ctx: ActionContext(app: app))
        let close = entries.compactMap { if case .item(let i) = $0, i.title == L10n.closeTab { i } else { nil } }.first
        #expect(close?.shortcut == Shortcut.closeTab.label)
    }
}
