import AppKit
import ControlServer
import Exec
import Git
import SwiftUI
import Workspace

/// What an action applies to.
enum ActionTarget: Equatable {
    case task(UUID), project(UUID), tab(task: UUID, tab: UUID)
    /// One pane of a split tab (its header).
    case leaf(task: UUID, tab: UUID, leaf: UUID)
}

/// Window-level services actions need (sheets, alerts, panels live in MainWindowController); tests inject fakes.
@MainActor struct ActionContext {
    let app: AppState
    var pasteboard: NSPasteboard = .general
    /// «+ проект»: the menu «Локальная папка…» / «Удалённый (SSH)…».
    var addProject: () -> Void = {}
    var addLocalProject: () -> Void = {}
    var addRemoteProject: () -> Void = {}
    /// «Подключиться к хосту…»: a plain ssh shell without a project (HD-064).
    var connectHost: () -> Void = {}
    /// «Сервер <host>» sheet.
    var checkServer: (String) -> Void = { _ in }
    var newTask: (UUID?) -> Void = { _ in }  // the sheet; project id, nil = `newChatProjectId`
    /// «Новый подчат…» of this chat (HD-128).
    var newSubSession: (UUID) -> Void = { _ in }
    /// The read-only viewer of a chat's subagent (leaf, subagent id).
    var openSubagent: (UUID, String) -> Void = { _, _ in }
    var projectSettings: (UUID) -> Void = { _ in }
    var toggleSidebar: () -> Void = {}
    var openSettings: () -> Void = {}
    /// Shows/hides the task's bottom terminal (window-level: moves focus); nil = just flip the model.
    var toggleDrawer: ((UUID) -> Void)?
    /// message, informative text, destructive button title, called on confirm.
    var confirm: (String, String, String, @escaping () -> Void) -> Void = { _, _, _, _ in }
    /// message, informative text, destructive button title, checkbox title (unchecked); `then(checked)` only on confirm.
    var confirmWithCheckbox: (String, String, String, String, @escaping (Bool) -> Void) -> Void = { _, _, _, _, _ in }
    /// message, details.
    var showError: (String, String) -> Void = { _, _ in }
    /// A task was archived from a menu or ⇧⌘W: the undo toast.
    var didArchive: (ArchivedChats) -> Void = { _ in }
    /// The chats are gone from the list, their copies are still being checked (HD-178): «Отменить» is there already.
    var archiving: (ArchivedChats) -> Void = { _ in }
    /// It did not happen after all (HD-178): the toast shown meanwhile goes.
    var didNotArchive: (ArchivedChats) -> Void = { _ in }
}

/// Every action on projects, tasks and tabs, defined once: context menus, the `…` menu, shortcuts and the ⇧⌘P palette read it here.
enum Action: CaseIterable {
    case newTask, rename, togglePin, projectSettings, revealInFinder, copyPath, openInEditor
    case archive, restore, deletePermanently, removeProject, splitRight, splitDown, closeTab, toggleDrawer, reconnect
    case toggleMute, projectNotifications, projectSessions, removeFreeChat, newSubSession, markUnread, closeProjectTab
    // After `closeTab`: ⌘W looks its action up by shortcut and must find the tab's (MainWindow routes it to panes).
    case detachPane, closePane

    /// Menu order per target; "Open in …" only when `external_editor` is set.
    @MainActor static func list(for target: ActionTarget, app: AppState) -> [Action] {
        let editor: [Action] = app.config.externalEditor == nil ? [] : [.openInEditor]
        // A remote project's rows can bring their host back.
        let reconnect: [Action] = app.project(of: target)?.host == nil ? [] : [.reconnect]
        switch target {
        case .task(let id):
            // A host's terminal has its own row menu (open / close), none of a project task's actions.
            if app.isHostShellTask(id) { return [] }
            // Only a chat whose «готово» is already seen (HD-135).
            let unread: [Action] = app.canMarkUnread(id) ? [.markUnread] : []
            // A chat without a project: no folder, branch or link of its own; closing it only puts it to sleep.
            if app.isFreeChatTask(id) {
                let open = app.state.tasks.first(where: { $0.id == id })?.archived == false
                return unread + (open ? [.newSubSession] : []) + [.rename, .togglePin] + (open ? [.toggleMute] : []) + [.removeFreeChat]
            }
            if app.state.tasks.first(where: { $0.id == id })?.archived == true { return [.restore, .deletePermanently] }
            return reconnect + unread + [.newSubSession, .rename, .togglePin, .toggleMute, .revealInFinder, .copyPath] + editor + [.archive]
        case .project(let id):
            let close: [Action] = app.project(id)?.tabHidden == false ? [.closeProjectTab] : []
            return reconnect + [.newTask, .projectSessions, .rename, .projectSettings, .projectNotifications, .revealInFinder, .copyPath] + editor + close + [.removeProject]
        case .tab:
            return (app.renameable(target) ? [.rename] : []) + [.splitRight, .splitDown, .closeTab]
        case .leaf:
            return [.splitRight, .splitDown, .detachPane] + (app.renameable(target) ? [.rename] : []) + [.closePane]
        }
    }

    /// A divider goes before these (unless first in the menu).
    var startsGroup: Bool { [.revealInFinder, .archive, .deletePermanently, .closeProjectTab, .removeProject, .removeFreeChat, .splitRight, .closeTab, .detachPane, .closePane].contains(self) }

    var shortcut: Shortcut? {
        switch self {
        case .rename: .rename
        case .archive: .archiveTask
        case .splitRight: .splitRight
        case .splitDown: .splitDown
        case .closeTab, .closePane: .closeTab
        case .toggleDrawer: .toggleDrawer
        case .revealInFinder: .revealInFinder
        case .copyPath: .copyPath
        case .newSubSession: .newSubSession
        default: nil
        }
    }

    /// The key as shown for `target`: ⌘W closes a split tab's focused pane, so neither the tab nor another pane shows it.
    @MainActor func shortcut(for target: ActionTarget, app: AppState) -> Shortcut? {
        let tab: (UUID, UUID) -> Workspace.Tab? = { task, id in app.state.tasks.first { $0.id == task }?.tabs.first { $0.id == id } }
        switch (self, target) {
        case (.closeTab, .tab(let task, let id)):
            if case .split = tab(task, id)?.root { return nil }
        case (.closePane, .leaf(let task, let id, let leaf)):
            if tab(task, id)?.focusedLeafId != leaf { return nil }
        default: break
        }
        return shortcut
    }

    var icon: Icon {
        switch self {
        case .newTask, .newSubSession: .add
        case .rename: .rename
        case .togglePin: .pin
        case .projectSettings: .settings
        case .revealInFinder: .finder
        case .copyPath: .copy
        case .openInEditor: .openExternal
        case .archive: .archive
        case .restore, .markUnread: .restore
        case .deletePermanently: .trash
        case .removeProject, .removeFreeChat: .remove
        case .splitRight: .splitRight
        case .splitDown: .splitDown
        case .closeTab, .closePane, .closeProjectTab: .close
        case .detachPane: .popOut
        case .toggleDrawer: .shell
        case .reconnect: .reconnect
        case .toggleMute: .bellSlash
        case .projectNotifications: .bell
        case .projectSessions: .history
        }
    }

    @MainActor func title(for target: ActionTarget, app: AppState) -> String {
        switch self {
        case .newTask: L10n.newTaskSheet  // the menu opens the sheet; «+» makes a chat at once
        case .newSubSession: L10n.newSubChat
        case .rename: L10n.rename
        case .togglePin:
            if case .task(let id) = target, app.state.tasks.first(where: { $0.id == id })?.pinned == true { L10n.unpin } else { L10n.pin }
        case .projectSettings: L10n.projectSettingsEllipsis
        case .revealInFinder: L10n.revealInFinder
        case .copyPath: L10n.copyPath
        case .openInEditor: L10n.openIn(editorName(app.config.externalEditor ?? ""))
        case .archive: L10n.archive
        case .restore: L10n.restore
        case .deletePermanently: L10n.deletePermanently
        case .removeProject: L10n.removeFromHangar
        case .removeFreeChat: L10n.removeFromList
        case .splitRight: L10n.splitRight
        case .splitDown: L10n.splitDown
        case .closeTab: L10n.closeTab
        case .closeProjectTab: L10n.closeProjectTab
        case .closePane: L10n.closePane
        case .detachPane: L10n.detachPane
        case .toggleDrawer: L10n.drawerToggle
        case .reconnect: L10n.reconnect
        case .toggleMute:
            if case .task(let id) = target, app.state.tasks.first(where: { $0.id == id })?.muted == true { L10n.unmuteSession } else { L10n.muteSession }
        case .projectNotifications: L10n.projectNotificationsItem(app.project(of: target)?.notifications ?? .all)
        case .projectSessions: L10n.projectSessions
        case .markUnread: L10n.markUnread
        }
    }

    @MainActor func isEnabled(for target: ActionTarget, app: AppState) -> Bool {
        // Keyboard actions on a host's terminal: only its TERMINAL drawer (another ssh shell); ⇧⌘W, F2 and the rest do nothing.
        if case .task(let id) = target, app.isHostShellTask(id) { return self == .toggleDrawer }
        if case .leaf(let task, let tab, let leaf) = target {
            // The diff tab or «Сессии» covers the panes (ruling R3): nothing acts on one unseen.
            guard let loc = app.location(ofLeaf: leaf), loc.task == task, loc.tab == tab, !app.sessionsViewVisible,
                  app.activeDiff == nil || app.selectedTask?.id != task else { return false }
            if self == .detachPane { return app.state.tasks.first { $0.id == task }?.tabs.first { $0.id == tab }?.root.leaves.count ?? 0 > 1 }
            if self == .rename { return app.renameable(target) }
            return true
        }
        return switch self {
        // Sidebar rows can't host a text field in rail mode; a project's field is on its tab.
        case .rename:
            switch target {
            case .tab: app.renameable(target)
            case .project(let id): app.project(id)?.tabHidden == false
            default: !app.sidebarRail
            }
        case .newTask: app.isAvailable(target)
        case .newSubSession: if case .task(let id) = target { app.state.tasks.contains { $0.id == id && !$0.archived } } else { false }
        // Finder and the external editor see only this Mac's disk.
        case .revealInFinder, .openInEditor: app.project(of: target)?.host == nil && app.isAvailable(target)
        case .copyPath: app.path(of: target) != nil
        case .reconnect: app.project(of: target)?.host.map { app.remote.hosts[$0]?.state != .connected } ?? false
        // As the keyboard (`drawerRoute`): the shown diff tab hides the task's tabs, a split would land in a hidden one.
        case .splitRight, .splitDown: if case .tab(let task, _) = target { app.activeDiff == nil || app.selectedTask?.id != task } else { true }
        default: true
        }
    }

    @MainActor func perform(_ target: ActionTarget, _ ctx: ActionContext) {
        let app = ctx.app
        guard isEnabled(for: target, app: app) else { return }
        switch (self, target) {
        case (.newTask, .project(let id)): ctx.newTask(id)
        case (.newSubSession, .task(let id)): ctx.newSubSession(id)
        case (.projectSessions, .project(let id)): app.showSessionsView(projectId: id)
        case (.rename, _): app.renaming = target
        case (.togglePin, .task(let id)):
            if let task = app.state.tasks.first(where: { $0.id == id }) { app.setPinned(id, !task.pinned) }
        case (.projectSettings, .project(let id)): ctx.projectSettings(id)
        case (.markUnread, .task(let id)): app.markUnread(taskId: id)
        case (.toggleMute, .task(let id)):
            if let task = app.state.tasks.first(where: { $0.id == id }) { app.setMuted(taskId: id, !task.muted) }
        case (.projectNotifications, .project(let id)):
            if let project = app.project(id) { app.setProjectNotifications(id, project.notifications.next) }
        case (.revealInFinder, _):
            if let path = app.path(of: target) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        case (.copyPath, _):
            guard let path = app.path(of: target) else { return }
            ctx.pasteboard.clearContents()
            ctx.pasteboard.setString((app.project(of: target)?.host).map { "\($0):\(path)" } ?? path, forType: .string)
        case (.openInEditor, _):
            guard let editor = app.config.externalEditor, let path = app.path(of: target) else { return }
            openInExternalEditor(editor, path: path, shell: posixShell(app.userShell)) { details in
                ctx.showError(L10n.openFailed(editorName(editor)), details)
            }
        case (.archive, .task(let id)):
            Task { await archiveTask(id, ctx: ctx) }
        case (.removeFreeChat, .task(let id)):
            guard let task = app.state.tasks.first(where: { $0.id == id }) else { return }
            ctx.confirm(L10n.removeFreeChatConfirm(task.name), L10n.removeFreeChatInfo + app.workStops(of: [task]), L10n.removeFreeChatButton) { app.removeFreeChat(id) }
        case (.restore, .task(let id)): Task { await restoreArchivedTask(id, ctx: ctx) }
        case (.deletePermanently, .task(let id)):
            guard let task = app.state.tasks.first(where: { $0.id == id }) else { return }
            // A worktree another session works in (a sub-chat in its parent's, HD-131) is not this one's to delete.
            guard case .worktree = task.mode, app.state.worktreeSharers(of: task, openOnly: false).isEmpty,
                  let project = app.project(task.projectId) else {
                ctx.confirm(L10n.deleteTaskConfirm(task.name), L10n.deleteTaskInfo, L10n.delete) {
                    app.perform { $0.deleteTask(id: id) }
                }
                return
            }
            ctx.confirmWithCheckbox(L10n.deleteTaskConfirm(task.name), L10n.deleteTaskInfo, L10n.delete, L10n.alsoDeleteWorktree) { alsoWorktree in
                Task {
                    await deleteTaskPermanently(id, alsoWorktree: alsoWorktree, ctx: ctx, git: app.git(for: project), runner: app.runner(for: project))
                }
            }
        case (.closeProjectTab, .project(let id)): app.perform { $0.hideTab(id) }
        case (.removeProject, .project(let id)):
            guard let project = app.project(id) else { return }
            // Copies waiting to be wiped are not Hangar's business any more (HD-178): they stay, and nothing else names them later.
            let copies = app.state.pendingRemovals.filter { $0.projectId == id && $0.stage == .waiting }.map(\.folder)
            let info = L10n.removeProjectInfo + (copies.isEmpty ? "" : "\n\n" + L10n.removeProjectCopies + "\n" + copies.joined(separator: "\n"))
                + app.workStops(of: app.state.tasks.filter { $0.projectId == id })
            ctx.confirm(L10n.removeProjectConfirm(project.name), info, L10n.remove) {
                app.revertProjectStatuslines(projectId: id)  // queued before the project's folders are forgotten
                app.perform { $0.removeProject(id: id) }
            }
        case (.splitRight, .tab(let task, let tab)), (.splitDown, .tab(let task, let tab)):
            guard let leaf = app.state.tasks.first(where: { $0.id == task })?.tabs.first(where: { $0.id == tab })?.focusedLeafId
            else { return }
            app.split(leafId: leaf, axis: self == .splitRight ? .horizontal : .vertical)
        case (.splitRight, .leaf(_, _, let leaf)), (.splitDown, .leaf(_, _, let leaf)):
            app.split(leafId: leaf, axis: self == .splitRight ? .horizontal : .vertical)
        case (.detachPane, .leaf(_, _, let leaf)): app.detachLeaf(leaf, toIndex: nil)
        case (.closeTab, .tab(let task, let tab)):
            let leaves = app.state.tasks.first { $0.id == task }?.tabs.first { $0.id == tab }?.root.leaves ?? []
            askBeforeClosing(leaves, ctx, agentInfo: L10n.tabAgentWorkingInfo, programInfo: L10n.tabProgramInfo, button: L10n.closeTab) {
                app.perform { $0.closeTab(taskId: task, tabId: tab) }
            }
        case (.closePane, .leaf(_, _, let id)):
            guard let leaf = app.leaf(id: id) else { return }
            askBeforeClosing([leaf], ctx, agentInfo: L10n.paneAgentWorkingInfo, programInfo: L10n.paneProgramInfo, button: L10n.closePane) { app.closeLeaf(id) }
        case (.reconnect, _): if let host = app.project(of: target)?.host { app.reconnect(host: host) }
        case (.toggleDrawer, .task(let id)):
            if let toggle = ctx.toggleDrawer { toggle(id) } else { app.perform { $0.toggleDrawer(taskId: id) } }
        default: assertionFailure("\(self) does not apply to \(target)")
        }
    }

    /// Closing these panes loses unsaved editor files, stops an agent mid-task or a program in a shell (HD-194): one question
    /// first (unsaved wins, it loses data; the programs are named in any of them); otherwise `close` at once.
    @MainActor private func askBeforeClosing(_ leaves: [Leaf], _ ctx: ActionContext, agentInfo: String, programInfo: String, button: String,
                                             close: @escaping () -> Void) {
        let app = ctx.app
        let unsaved = leaves.filter { $0.kind == .editor }.flatMap { app.editorUnsaved?($0.id) ?? [] }
        let programs = app.runningPrograms(in: leaves)
        if !unsaved.isEmpty {
            let names = unsaved.map { ($0 as NSString).lastPathComponent }
            let all = names.count > titleNames ? "\n\n" + names.joined(separator: ", ") : ""
            ctx.confirm(L10n.editorUnsavedTitle(riskNames(names, limit: titleNames)), L10n.editorUnsavedInfo + all + app.programsStop(programs), L10n.editorDontSave, close)
        } else if leaves.contains(where: { [.working, .waiting, .unknown].contains(app.state(ofLeaf: $0.id)) }) {  // waiting: mid-task (R5)
            ctx.confirm(L10n.paneAgentWorking, agentInfo + app.programsStop(programs), button, close)
        } else if programs.contains(unknownProgram) {
            ctx.confirm(L10n.programUnknown, L10n.programUnknownInfo, button, close)
        } else if !programs.isEmpty {
            let question = programsQuestion(programs, title: L10n.programRunning, info: programInfo)
            ctx.confirm(question.message, question.info, button, close)
        } else {
            close()
        }
    }
}

func folderExists(_ path: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
}

/// `code` → "VS Code"; unknown commands are shown by their first word.
func editorName(_ command: String) -> String {
    let known = ["code": "VS Code", "cursor": "Cursor", "zed": "Zed"]
    let first = command.split(separator: " ").first.map(String.init) ?? command
    return known[first] ?? first
}

/// Runs `<editor> <path>` through the user's login shell: a Finder-launched app's PATH lacks /usr/local/bin and
/// ~/.local/bin, where `code`/`cursor`/`zed` live (decision HD-027). Non-zero exit → `onError` with stderr's last line.
@MainActor func openInExternalEditor(_ editor: String, path: String, shell: String, onError: @escaping @MainActor (String) -> Void) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = ["-l", "-i", "-c", "exec \(editor) \(shellQuote(path))"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    let stderr = Pipe()
    process.standardError = stderr
    process.terminationHandler = { p in
        let status = p.terminationStatus
        guard status != 0 else { return }
        let text = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // The last line is the error; earlier ones are often noise from the user's rc files (e.g. zle in a non-tty zsh).
        let details = String((text.split(separator: "\n").last.map(String.init) ?? "").suffix(400))
        DispatchQueue.main.async { MainActor.assumeIsolated { onError(details.isEmpty ? L10n.exitStatus(status) : details) } }
    }
    do {
        try process.run()
        uiLog.info("open in \(editor, privacy: .public): \(path, privacy: .public)")
    } catch {
        onError(error.localizedDescription)
    }
}

enum CloseRoute: Equatable { case tab, pane(UUID) }

/// ⌘W in the tab area (after `drawerRoute`): a split tab loses its focused pane (`focused`: the pane holding the keyboard,
/// when it is in this tab), an unsplit one closes.
func closeKeyRoute(_ tab: Workspace.Tab, focused: UUID?) -> CloseRoute {
    guard case .split = tab.root else { return .tab }
    return .pane(focused.flatMap { tab.root.leaf(id: $0)?.id } ?? tab.focusedLeafId)
}

enum DrawerRoute: Equatable { case perform, collapseDrawer, closeSessions, ignore }

/// Shortcut routing while the bottom terminal has focus: it is not a tab, so ⌘W collapses it (the tab stays),
/// splits are ignored, everything else (⌘T, ⌘J, ⌘1…9, …) works as usual.
/// While the diff tab is shown (`diffActive`, focus not in the drawer) splits are ignored too: they would split the hidden tab.
/// While «Сессии» covers the terminals (`sessionsShown`), ⌘W closes it and splits / ⌘J are ignored: they would act unseen.
func drawerRoute(_ sc: Shortcut, drawerFocused: Bool, diffActive: Bool, sessionsShown: Bool = false) -> DrawerRoute {
    if sessionsShown {
        switch sc {
        case .closeTab: return .closeSessions
        case .splitRight, .splitDown, .toggleDrawer: return .ignore
        default: return .perform
        }
    }
    if diffActive, !drawerFocused, sc == .splitRight || sc == .splitDown { return .ignore }
    guard drawerFocused else { return .perform }
    switch sc {
    case .closeTab: return .collapseDrawer
    case .splitRight, .splitDown: return .ignore
    default: return .perform
    }
}

/// What holds the keyboard when F2 is pressed.
enum FirstResponderKind { case terminal, text, other }

/// Esc closes the subagent panel when focus is in the inspector, on nothing typing, or right after the row click; a focused
/// terminal or field keeps its Esc (an agent is interrupted with it).
func subagentEscCloses(_ kind: FirstResponderKind, inInspector: Bool, justOpened: Bool) -> Bool {
    inInspector || justOpened || kind == .other
}

/// The diff view sits in the terminal area but is not a terminal: F2 renames, its keys are not typing — except inside
/// Monaco (`isWeb`, the editor or the diff's editor), which types like a text field and owns F2 (rename symbol).
func responderKind(isText: Bool, isWeb: Bool = false, inTerminalArea: Bool, isDiff: Bool) -> FirstResponderKind {
    if isText || isWeb { return .text }
    return inTerminalArea && !isDiff ? .terminal : .other
}
enum F2Route: Equatable { case passthrough, rename(ActionTarget), ignore }
/// What the user did last: clicked a sidebar row / tab, or typed into a terminal or field.
enum Interaction: Equatable { case typing, chromeClick(ActionTarget) }

/// A sidebar row / tab clicked with no typing since → F2 renames it (the terminal keeps focus through the click).
/// Otherwise F2 belongs to the focused terminal or field; with neither focused, the selected task is renamed.
func f2Route(_ kind: FirstResponderKind, lastInteraction: Interaction, selectedTask: UUID?) -> F2Route {
    if case .chromeClick(let target) = lastInteraction { return .rename(target) }
    guard kind == .other else { return .passthrough }
    return selectedTask.map { .rename(.task($0)) } ?? .ignore
}

extension ProjectNotifications {
    /// The project menu item cycles all → urgent → off (popover menus have no submenus).
    var next: ProjectNotifications {
        switch self {
        case .all: .urgent
        case .urgent: .off
        case .off: .all
        }
    }
}
