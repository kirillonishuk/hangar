import AgentStatus
import ControlServer
import Exec
import Foundation
import Git
import Workspace

/// What CLI/MCP commands need from the terminals (Ghostty surfaces live in the views, not in the model).
struct TerminalAccess {
    /// Starts the tab's surfaces hidden if they never ran (a `--prompt` agent must not wait to be shown).
    var start: (UUID /* tab, or a drawer leaf */) -> Void
    /// One check for send and read, so both answer the same way.
    var state: (UUID /* leaf */) -> LeafState
    /// Only called on a `running` leaf.
    var send: (UUID /* leaf */, String?, [SendKey]) -> Void
    var read: (UUID /* leaf */) -> String?
}

/// `starting`: spawned but nothing drawn yet (the agent may not take a paste); `failed`: the launch failed or cannot
/// happen (missing folder), so a retry will not help.
enum LeafState { case notStarted, starting, running, exited, failed }

/// Requests from the control socket (decision HD-045); handlers run on the main actor.
extension AppState {
    public func respond(_ id: Int, _ call: ControlCall) async -> ControlResponse {
        func fail(_ e: ControlError) -> ControlResponse { ControlResponse(id: id, body: .failure(e)) }
        switch call {
        case .projectsList:
            return .ok(id, ProjectsResult(projects: state.projects.map(projectInfo)))

        case .doctor:
            return .ok(id, await doctorResult())

        case .projectsAdd(let raw, .some(let host)):
            return await addRemote(id, path: raw, host: host)

        case .projectsAdd(let raw, nil):
            let path = (raw as NSString).standardizingPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                return fail(ControlError(code: .notFound, message: "no such directory"))
            }
            // A remote project with the same path is another folder.
            let known = localProject(at: path) != nil
            let project = project(addProject(path: path))!
            return .ok(id, ProjectAddResult(project: projectInfo(project), added: !known))

        case let .tasksList(ref, withGit):
            var projects = state.projects
            if let ref {
                switch resolveProject(ref) {
                case .success(let p): projects = projects.filter { $0.id == p }
                case .failure(let e): return fail(e)
                }
            }
            var infos = projects.flatMap { state.tasks(in: $0.id) }.map(taskInfo)
            if withGit { infos = await addingGitStatus(infos) }
            return .ok(id, TasksResult(tasks: infos))

        case let .tasksRestore(ref):
            let taskId: UUID
            switch resolveTask(ref, archived: true) {
            case .success(let t): taskId = t
            case .failure(let e): return fail(e)
            }
            let outcome = await restoreFromArchive(taskId)
            switch outcome {
            case .restored, .restoredKeeping, .restoredLeaving, .restoredTooLate:
                guard let task = state.tasks.first(where: { $0.id == taskId && !$0.archived }) else {
                    return fail(ControlError(code: .notFound, message: "session \"\(ref)\" is gone"))
                }
                let note: String? = switch outcome {
                case .restoredKeeping(let orphan): "the folder without .git was kept as \(orphan)"
                case let .restoredLeaving(folder, orphan): "this is a new worktree of the branch; the uncommitted changes stayed in the old one, moved to \(folder)"
                    + (orphan.map { "; the folder without .git was kept as \($0)" } ?? "")
                case .restoredTooLate(let branch): "the old worktree was already deleted: this is a new one on branch \(branch), without the uncommitted changes"
                default: nil
                }
                return .ok(id, TaskResult(task: taskInfo(task), note: note))
            case .branchMissing(let branch):
                return fail(ControlError(code: .failed, message: "branch \"\(branch)\" is gone, the worktree cannot be re-created; "
                                         + "restore it in Hangar to keep the session in the project folder"))
            case let .otherRepository(path, repo):
                return fail(ControlError(code: .failed, message: "\(path) is \(path == repo ? "another repository" : "a checkout of another repository (\(repo))"); move it away and restore again"))
            case .projectMissing(let path):
                return fail(ControlError(code: .failed, message: "the project's folder is not at \(path); correct the project's path in Hangar and restore again"))
            case let .heldBySession(name, branch):
                return fail(ControlError(code: .failed, message: "the open session \"\(name)\" works in this session's folder \(branch.map { "on branch \"\($0)\"" } ?? "on a detached HEAD"); "
                                         + "archive that session and restore again"))
            case let .heldByRemoval(name, branch):
                return fail(ControlError(code: .busy, message: "this session's folder is the worktree of the archived session \"\(name)\" (\(branch.map { "branch \"\($0)\"" } ?? "detached HEAD")) "
                                         + "and is not deleted yet; restore again once it is gone"))
            case .underWay: return fail(ControlError(code: .busy, message: "this session is being restored already"))
            case .failed(let details): return fail(ControlError(code: .failed, message: details))
            }

        case let .tasksCreate(ref, name, worktree, base, branch, prompt):
            let projectId: UUID
            switch resolveProject(ref) {
            case .success(let p): projectId = p
            case .failure(let e): return fail(e)
            }
            var mode = TaskMode.mainFolder, setup: String?, made: MadeBranch?
            if worktree, let project = project(projectId) {
                switch await countingCreation({ await worktreeMode(project, base: base, branch: branch) }) {
                case .success(let m): (mode, setup, made) = m
                case .failure(let e): return fail(e)
                }
                // Removed while git ran: the worktree stays on disk.
                guard self.project(projectId) != nil else {
                    var left = ""
                    if case .worktree(let path, let branch, _) = mode { left = "; worktree left at \(path) (branch \(branch))" }
                    return fail(ControlError(code: .notFound, message: "project \"\(ref)\" was removed while creating the worktree" + left))
                }
            }
            let created = createTask(projectId: projectId, name: name, firstMessage: prompt ?? "", mode: mode, select: false, setup: setup, made: made)
            terminals?.start(created.tab)
            guard let task = state.tasks.first(where: { $0.id == created.task }) else {
                return fail(ControlError(code: .failed, message: "session was not created"))
            }
            // Pane #968: a new folder makes the agent ask to trust it first; that is the user's call, never answered here.
            let agentTab = task.tabs.first?.root.leaves.first.map { $0.kind == .claude || $0.kind == .codex } ?? false
            let note = agentTab ? "\(config.defaultAgent.rawValue) may ask to trust the folder on first open; "
                + "the user answers that in the tab (check with tabs read). The prompt is a launch argument, not typed in, so the dialog does not eat it" : nil
            return .ok(id, TaskResult(task: taskInfo(task), note: note))

        case let .tasksArchive(ref, force, caller):
            let taskId: UUID
            switch resolveTask(ref) {
            case .success(let t): taskId = t
            case .failure(let e): return fail(e)
            }
            switch await archiveRemovingWorktree(taskId, force: force, caller: caller.flatMap(UUID.init(uuidString:))) {
            case .archived(let removed): return .ok(id, ArchiveResult(task: taskId, archived: true, worktreeRemoved: removed))
            case .worktreeKept(let details):
                return fail(ControlError(code: .failed, message: "session archived, but the worktree was not removed: \(details)"))
            case .atRisk(let risks):
                let hint = !risks.beyondForce ? "pass --force (MCP: force: true) to archive anyway"
                    : "--force does not cover unsaved text or a locked worktree: the user saves the text, or unlocks it with git worktree unlock"
                return fail(ControlError(code: .confirmRequired, message: "archiving would lose or stop: \(risks.summary); \(hint)"))
            case .failed(let details): return fail(ControlError(code: .failed, message: details))
            case .undone: return fail(ControlError(code: .failed, message: "the session was restored before its worktree was removed"))
            case .inProgress: return fail(ControlError(code: .busy, message: "the session is already being archived"))
            }

        case let .tabsOpen(ref, kind, prompt):
            let taskId: UUID
            switch resolveTask(ref) {
            case .success(let t): taskId = t
            case .failure(let e): return fail(e)
            }
            guard state.tasks.first(where: { $0.id == taskId })?.awaitsCopy != true else { return fail(noCopyYet) }
            var tabId = UUID()
            perform { s in
                guard let i = s.tasks.firstIndex(where: { $0.id == taskId }) else { return }
                let previous = s.tasks[i].activeTabId
                tabId = s.addTab(taskId: taskId, kind: leafKind(kind))
                if let previous { s.tasks[i].activeTabId = previous }
                // Agents only: a shell runs its launch prompt as commands (worktree setup), never the wire's text.
                let agent = kind == .claude || kind == .codex
                let message = agent ? prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : ""
                if !message.isEmpty, let leaf = s.tasks[i].tabs.last?.root.leaves.first { pendingPrompts[leaf.id] = message }
            }
            terminals?.start(tabId)
            guard let tab = state.tasks.first(where: { $0.id == taskId })?.tabs.first(where: { $0.id == tabId }) else {
                return fail(ControlError(code: .failed, message: "tab was not created"))
            }
            return .ok(id, TabResult(task: taskId, tab: tabInfo(tab)))

        case let .sshOpen(host):
            // Shown, unlike every other command: the user asked for a shell to work in (HD-064, HD-183).
            guard let opened = openHostShell(host) else { return fail(ControlError(code: .badParams, message: "invalid host")) }
            terminals?.start(opened.tab)
            guard let tab = state.tasks.first(where: { $0.id == opened.task })?.tabs.first(where: { $0.id == opened.tab }) else {
                return fail(ControlError(code: .failed, message: "tab was not created"))
            }
            return .ok(id, TabResult(task: opened.task, tab: tabInfo(tab)))

        case let .tabsSend(ref, text, keys, wait):
            let target: (tab: UUID, leaf: UUID)
            switch resolveLeaf(ref) {
            case .success(let t): target = t
            case .failure(let e): return fail(e)
            }
            switch leafState(target) {
            case .running:
                return await send(id, target, text: text, keys: keys, wait: wait)
            case .notStarted, .starting: return fail(ControlError(code: .notStarted, message: "tab is starting, retry"))
            case .exited: return fail(ControlError(code: .exited, message: "process has exited; relaunch the tab"))
            case .failed: return fail(Self.couldNotStart)
            }

        case let .tabsRead(ref, lines):
            let target: (tab: UUID, leaf: UUID)
            switch resolveLeaf(ref) {
            case .success(let t): target = t
            case .failure(let e): return fail(e)
            }
            if leafState(target) == .failed { return fail(Self.couldNotStart) }
            guard let screen = terminals?.read(target.leaf) else {
                return fail(ControlError(code: .notStarted, message: "tab is starting, retry"))
            }
            let tail = screenTail(screen, lines: lines)
            return .ok(id, ScreenResult(tab: target.tab, leaf: target.leaf, text: tail.text, lines: tail.lines, truncated: tail.truncated))

        case let .tasksSpawn(parentRef, name, prompt, agent, worktree, base, branch):
            return await spawn(id, parentRef: parentRef, name: name, prompt: prompt, agent: agent, worktree: worktree, base: base, branch: branch)

        case let .tasksWait(refs, parentRef, timeout):
            var ids: [UUID] = []
            if refs.isEmpty {
                guard let parentRef else { return fail(ControlError(code: .badParams, message: "pass sessions or parent")) }
                switch resolveParent(parentRef) {
                case .success(let p): ids = state.subSessions(of: p).map(\.id)
                case .failure(let e): return fail(e)
                }
                guard !ids.isEmpty else { return fail(ControlError(code: .notFound, message: "the calling chat has no open sub-sessions")) }
            } else {
                for ref in refs {
                    switch resolveTask(ref) {
                    case .success(let t): if !ids.contains(t) { ids.append(t) }
                    case .failure(let e): return fail(e)
                    }
                }
            }
            return .ok(id, WaitResult(sessions: await waitForSubSessions(ids, timeout: .seconds(timeout))))

        case let .tasksNote(ref, note):
            guard let ref else { return fail(ControlError(code: .badParams, message: "not inside a Hangar chat: pass session")) }
            switch resolveParent(ref) {
            case .success(let taskId):
                if state.tasks.first(where: { $0.id == taskId })?.note != note { perform { $0.setNote(taskId: taskId, note) } }
                return .ok(id, NoteResult(task: taskId, note: note))
            case .failure(let e): return fail(e)
            }

        case let .tabsWait(ref, waitFor, next, timeout):
            switch resolveLeaf(ref) {
            case .success(let target): return .ok(id, await waitForTab(target, for: waitFor, next: next, timeout: .seconds(timeout)))
            case .failure(let e): return fail(e)
            }

        case let .pagesOpen(page, caller):
            if let error = openPage(fromControl: page, caller: caller) { return fail(error) }
            return .ok(id, [String: String]())

        case let .linksCreate(kind, ref):
            switch linkTarget(kind, ref) {
            case .success(let target): return .ok(id, LinkResult(url: target.link.url.absoluteString))
            case .failure(let e): return fail(e)
            }

        case let .actionsList(ref):
            let taskId: UUID
            switch resolveParent(ref) {
            case .success(let t): taskId = t
            case .failure(let e): return fail(e)
            }
            guard let task = state.tasks.first(where: { $0.id == taskId }), actionsFolder(of: task) != nil else {
                return fail(ControlError(code: .badParams, message: "this session has no project: no actions"))
            }
            let repo = await loadRepoActions(task)
            let approved = project(task.projectId)?.approvedActions
            let running = runningActions(of: task)
            let infos = actions(of: task).map { a in
                ActionInfo(name: a.name, command: a.action.command, folder: a.action.folder, source: a.source.rawValue, restart: a.action.restart,
                           approved: !actionNeedsApproval(a, approved: approved), runningTab: running.first { $0.name == a.name }?.tab)
            }
            return .ok(id, ActionsResult(task: taskId, actions: infos, error: repo.error))

        case let .actionsRun(ref, name):
            let taskId: UUID
            switch resolveParent(ref) {
            case .success(let t): taskId = t
            case .failure(let e): return fail(e)
            }
            switch await runActionFromControl(name, taskId: taskId) {
            case .failure(.noAction(let n)): return fail(ControlError(code: .notFound, message: "no action \"\(n.prefix(64))\" in this session's project (see actions list)"))
            case .failure(.needsApproval(let n)):
                return fail(ControlError(code: .failed, message: "action \"\(n.prefix(64))\" comes from .hangar/actions.json and its command is not approved yet: the user runs it once in Hangar (the Run button) to approve it"))
            case .failure(.notAvailable): return fail(ControlError(code: .badParams, message: "this session has no project: no actions"))
            case .failure(.missingFolder(let path)):
                return fail(ControlError(code: .notFound, message: "the action's folder is not in this session's checkout: \(path)"))
            case .success(let started):
                guard let tab = state.tasks.first(where: { $0.id == taskId })?.tabs.first(where: { $0.id == started.tab }) else {
                    return fail(ControlError(code: .failed, message: "tab was not created"))
                }
                return .ok(id, ActionRunResult(task: taskId, tab: tabInfo(tab), restarted: started.restarted))
            }
        }
    }

    private static let couldNotStart = ControlError(code: .failed, message: "tab could not start")

    /// Appended to a `sessions_spawn` prompt: its last message is what `sessions_wait` and the notification show (HD-128).
    /// A sub-chat made by hand keeps the user's text as typed.
    static let subSessionPromptSuffix = "\n\n(You run as a Hangar sub-session. When you are done, end with a concise final result: "
        + "what you found or did, key paths and links, under 1500 characters. The chat that started you may read only that last message.)"

    /// `sessions_spawn` (spec sub-sessions §5): a chat under the parent, its agent started at once with the prompt.
    private func spawn(_ id: Int, parentRef: String?, name: String, prompt: String, agent: TabKind?, worktree: Bool,
                       base: String?, branch: String?) async -> ControlResponse {
        func fail(_ e: ControlError) -> ControlResponse { ControlResponse(id: id, body: .failure(e)) }
        guard let parentRef else { return fail(ControlError(code: .badParams, message: "not inside a Hangar chat: pass parent")) }
        let parentId: UUID
        switch resolveParent(parentRef) {
        case .success(let p): parentId = p
        case .failure(let e): return fail(e)
        }
        let kind: LeafKind = agent == .codex ? .codex : agent == .claude ? .claude : config.defaultAgent
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines) + Self.subSessionPromptSuffix
        switch await spawnSubSession(parent: parentId, name: name, prompt: text, kind: kind, worktree: worktree, base: base, branch: branch) {
        case .failure(let e): return fail(e)
        case .success(let taskId):
            guard let task = state.tasks.first(where: { $0.id == taskId }) else { return fail(ControlError(code: .failed, message: "sub-session is gone")) }
            let note = "\(kind.rawValue) may ask to trust the folder on first open; the user answers that in the tab (check with tabs read). "
                + "It works in parallel; nothing is sent to this chat. When it has fully finished the user is notified; to get its result, call sessions_wait"
            return .ok(id, SpawnResult(task: taskInfo(task), link: subSessionLink(task.id), note: note))
        }
    }

    /// A parent: a tab or leaf id of an open chat (the caller's `HANGAR_LEAF_ID`, chats without a project included), else a session ref.
    func resolveParent(_ ref: String) -> Result<UUID, ControlError> {
        if let uuid = UUID(uuidString: ref), let loc = location(ofLeaf: uuid) ?? location(ofTab: uuid).map({ (task: $0, tab: uuid) }),
           state.tasks.contains(where: { $0.id == loc.task && !$0.archived }) {
            return .success(loc.task)
        }
        if let uuid = UUID(uuidString: ref), let task = state.tasks.first(where: { !$0.archived && $0.drawer.leaf?.id == uuid }) {
            return .success(task.id)
        }
        return resolveTask(ref)
    }

    /// `tabs send` on a running leaf (Pane #302/#723/#945): Enter into a working codex is refused, into a working
    /// claude it is queued by claude; `wait` waits for claude's UserPromptSubmit hook (status working).
    private func send(_ id: Int, _ target: (tab: UUID, leaf: UUID), text: String?, keys raw: [SendKey], wait: Bool) async -> ControlResponse {
        let kind = leaf(id: target.leaf)?.kind ?? .shell
        let agent = kind == .claude || kind == .codex
        let keys = raw.map { $0 == .interrupt ? (agent ? .escape : .ctrlC) : $0 }
        let submits = keys.contains(.enter), working = state(ofLeaf: target.leaf) == .working
        if kind == .codex, submits, working || codexBusy(terminals?.read(target.leaf)) {
            return ControlResponse(id: id, body: .failure(ControlError(code: .busy, message:
                "codex is working; Enter now may queue or drop the message. Retry when the tab's status is done, or send keys [interrupt] first")))
        }
        terminals?.send(target.leaf, text, keys)
        var result = SendResult(tab: target.tab, leaf: target.leaf)
        guard submits else { return .ok(id, result) }
        if kind == .claude, working {
            result.status = "queued"
            result.hint = "claude was working; the message runs after the current turn (keys [interrupt] stop it)"
        } else if wait, kind == .claude {
            if await waitForWorking(target.leaf) {
                result.status = "started"
            } else {
                result.status = "not-started-yet"
                result.hint = "no turn start within \(ControlMethod.sendWaitSeconds) s: check the screen with tabs read (a dialog may be open, or Hangar's Claude hooks are not installed)"
            }
        } else if wait, kind == .codex {
            result.hint = "codex reports no turn start; check the screen with tabs read"
        }
        return .ok(id, result)
    }

    /// The «Удалённый проект» sheet without the sheet: connect (with the server check), `pwd -P` on the server, add.
    /// Nothing is installed here; what the server lacks comes back as warnings. A failure lets go of a host no project uses.
    private func addRemote(_ id: Int, path: String, host raw: String) async -> ControlResponse {
        guard let host = validSSHHost(raw) else { return ControlResponse(id: id, body: .failure(ControlError(code: .badParams, message: "invalid host"))) }
        func fail(_ code: ControlErrorCode, _ message: String) -> ControlResponse {
            releaseUnusedHost(host)
            return ControlResponse(id: id, body: .failure(ControlError(code: code, message: message)))
        }
        guard await remote.connect(host) == .connected, let info = remote.hosts[host], let home = info.home else {
            let info = remote.hosts[host]
            if info?.authFailed == true { return fail(.failed, "auth failed: run ssh \(host) in Terminal, then retry") }
            if info?.unsupportedShell != nil { return fail(.failed, "unsupported login shell (csh/tcsh)") }
            return fail(.failed, "host not connected")
        }
        guard let real = await remoteRealPath(path, home: home, runner: remote.runner(host)) else {
            return fail(.notFound, "folder not found on server")
        }
        let added = !state.projects.contains { $0.location == .ssh(host: host, path: real) }
        let project = project(addRemoteProject(host: host, path: real))!
        return .ok(id, ProjectAddResult(project: projectInfo(project), added: added, warnings: remoteAddWarnings(remote.hosts[host] ?? info)))
    }

    /// A never-started leaf is started hidden first (a `--prompt`-less tab may never have been shown).
    private func leafState(_ target: (tab: UUID, leaf: UUID)) -> LeafState {
        guard let terminals else { return .notStarted }
        let state = terminals.state(target.leaf)
        if state != .notStarted { return state }
        terminals.start(target.tab)
        return terminals.state(target.leaf)
    }

    /// `--tab`: a tab id (→ its focused leaf), a leaf id or a drawer leaf id (its own tab, like its HANGAR_TAB_ID),
    /// among non-archived tasks.
    private func resolveLeaf(_ ref: String) -> Result<(tab: UUID, leaf: UUID), ControlError> {
        let tasks = state.tasks.filter { !$0.archived }
        var targets: [UUID: (tab: UUID, leaf: UUID)] = [:]
        for tab in tasks.flatMap(\.tabs) {
            targets[tab.id] = (tab.id, tab.focusedLeafId)
            for leaf in tab.root.leaves { targets[leaf.id] = (tab.id, leaf.id) }
        }
        for leaf in tasks.compactMap(\.drawer.leaf) { targets[leaf.id] = (leaf.id, leaf.id) }
        return resolveRef(ref, in: targets.keys.sorted { $0.uuidString < $1.uuidString }.map { RefCandidate(id: $0, names: []) })
            .map { targets[$0]! }
            .mapError { refError($0, ref, "tab") }
    }

    private func leafKind(_ kind: TabKind) -> LeafKind {
        switch kind {
        case .claude: .claude
        case .codex: .codex
        case .editor: .editor
        case .shell: .shell
        }
    }

    func taskInfo(_ task: HangarTask) -> TaskInfo {
        let project = project(task.projectId)
        var path = project?.path ?? (state.isFreeChatTask(task) ? state.chatsFolder : ""), base: String?
        var mode = "main-folder"
        if case .worktree(let p, _, let b) = task.mode { (path, base, mode) = (p, b, "worktree") }
        var info = TaskInfo(id: task.id, name: task.name, project: task.projectId, projectName: project?.name ?? "",
                        status: displayState(of: task).rawValue, mode: mode, path: path, branch: task.branch, base: base,
                        tabs: task.tabs.map(tabInfo),
                        drawer: task.drawer.leaf.map { LeafInfo(id: $0.id, kind: tabKind($0.kind), status: displayState(ofLeaf: $0.id, kind: $0.kind).rawValue) })
        info.parent = task.parentTaskId
        info.note = task.note
        return info
    }

    private func tabInfo(_ tab: Tab) -> TabInfo {
        let leaves = tab.root.leaves.map {
            LeafInfo(id: $0.id, kind: tabKind($0.kind), status: displayState(ofLeaf: $0.id, kind: $0.kind).rawValue)
        }
        let focused = leaves.first { $0.id == tab.focusedLeafId } ?? leaves[0]
        return TabInfo(id: tab.id, kind: focused.kind, title: tabLabel(tab), status: focused.status, leaves: leaves)
    }

    private func tabKind(_ kind: LeafKind) -> TabKind {
        switch kind {
        case .claude: .claude
        case .codex: .codex
        case .editor: .editor
        case .shell: .shell
        case .browser: .editor // shortcut: the wire has no page kind; add one when an agent needs to tell them apart
        case .choose: .shell // shortcut: CLI has no chooser kind; add one when CLI gets splits (spec §8)
        }
    }

    private func projectInfo(_ p: Project) -> ProjectInfo {
        ProjectInfo(id: p.id, name: p.name, path: p.path, exists: isAvailable(p), host: p.host)
    }

    func resolveProject(_ ref: String) -> Result<UUID, ControlError> {
        resolveRef(ref, in: state.projects.map { RefCandidate(id: $0.id, names: [$0.name, $0.path]) })
            .mapError { refError($0, ref, "project") }
    }

    /// Archived tasks are never found (decision HD-045), except by `tasks.restore`, which finds only them.
    /// Hosts' terminals (HD-064, not in `tasks list`) are never found; chats without a project only as sub-sessions.
    func resolveTask(_ ref: String, archived: Bool = false) -> Result<UUID, ControlError> {
        resolveRef(ref, in: state.tasks.filter { t in t.archived == archived && (!isOutsideProjects(t) || t.parentTaskId != nil && state.isFreeChatTask(t)) }
            .map { RefCandidate(id: $0.id, names: [$0.name]) })
            .mapError { refError($0, ref, archived ? "archived session" : "session") }
    }

    /// `tasks.list --git`: per task, in parallel. The inspector's loaded changes of the shown task are reused;
    /// a task whose git fails (not a repository, host offline) just gets no git fields.
    private func addingGitStatus(_ infos: [TaskInfo]) async -> [TaskInfo] {
        var jobs: [(index: Int, git: Git, base: String?, cached: ChangeSet?)] = []
        for (i, info) in infos.enumerated() {
            guard let task = state.tasks.first(where: { $0.id == info.id }), let project = project(task.projectId) else { continue }
            let mode: DiffMode = info.base.map { .base($0) } ?? .uncommitted
            let cached = inspector.shownTaskId == info.id && inspector.changes?.mode == mode ? inspector.changes : nil
            jobs.append((i, git(for: project, repo: info.path), info.base, cached))
        }
        var out = infos
        await withTaskGroup(of: (Int, TaskGitStatus?).self) { group in
            for job in jobs {
                group.addTask { (job.index, try? await taskGitStatus(job.git, base: job.base, cached: job.cached)) }
            }
            for await (i, status) in group {
                guard let status else { continue }
                out[i].changes = status.changes
                out[i].dirty = status.dirty
                out[i].ahead = status.ahead
                out[i].behind = status.behind
            }
        }
        return out
    }

    func refError(_ e: RefError, _ ref: String, _ what: String) -> ControlError {
        switch e {
        case .notFound: ControlError(code: .notFound, message: "no \(what) \"\(ref)\"")
        case .ambiguous(let ids):
            ControlError(code: .ambiguous, message: "\"\(ref)\" matches: \(ids.prefix(5).map(\.uuidString).joined(separator: ", "))")
        }
    }

    /// The new-task sheet's path without the sheet (decision HD-045): fetch, branch check, worktree path, copy; a failed fetch fails.
    func worktreeMode(_ project: Project, base: String?, branch: String?) async -> Result<(TaskMode, setup: String?, made: MadeBranch?), ControlError> {
        typealias R = Result<(TaskMode, setup: String?, made: MadeBranch?), ControlError>
        let failed = { (message: String) in R.failure(ControlError(code: .failed, message: message)) }
        if let branch, branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(ControlError(code: .badParams, message: "branch is empty"))
        }
        let model = copyModel(project)
        await model.load()
        switch model.availability {
        case .notRepository: return failed("not a git repository")
        case .noCommits: return failed("repository has no commits")
        case .hostOffline(let host): return failed(RemoteHostError.notConnected(host).description)
        case .unreadable(let message): return failed(message)
        case .loading, .ready: break
        }
        if let base {
            guard model.branches.contains(where: { $0.name == base }) else {
                return .failure(ControlError(code: .notFound, message: "no branch \"\(base)\""))
            }
            model.base = base
        }
        guard model.base != nil else { return failed("no default branch; pass base") }
        model.worktree = true
        if let branch { model.nameBranch(branch) }
        if let mode = await model.create(skipFetch: false) { return .success((mode, model.setupScript, model.madeBranch)) }
        var fetchError: String?
        if case .failed(let message) = model.fetch { fetchError = message }
        // branchError is L10n text for the sheet; the wire gets fixed English.
        let branchError = model.branchError.map { _ in branchProblemMessage(model.copyBranch) }
        return failed(model.createError ?? branchError ?? fetchError ?? "worktree was not created")
    }
}

struct TaskGitStatus {
    var changes: ChangesInfo
    var dirty: Bool
    var ahead: Int?
    var behind: Int?
}

/// The inspector's Changes count (vs the merge-base with `base`, else HEAD), dirty from `status`, ahead/behind `base`.
func taskGitStatus(_ git: Git, base: String?, cached: ChangeSet?) async throws -> TaskGitStatus {
    let status = try await git.status(prefix: git.location().prefix)
    let set: ChangeSet
    if let cached { set = cached } else { set = try await git.changedFiles(base.map { .base($0) } ?? .uncommitted, status: status) }
    // Git's numbers: the inspector's cached set also counts untracked files' lines (its «+N»), which git leaves out.
    let tracked = set.files.filter { $0.change != .untracked }
    let changes = ChangesInfo(added: tracked.reduce(0) { $0 + ($1.added ?? 0) }, removed: tracked.reduce(0) { $0 + ($1.deleted ?? 0) },
                              files: set.files.count)
    let counts = base == nil ? nil : try? await git.aheadBehind(base: base!)
    return TaskGitStatus(changes: changes, dirty: !status.entries.isEmpty, ahead: counts?.ahead, behind: counts?.behind)
}

/// `projects.add --host`: the sidebar warning's reasons (`HostInfo.needsAttention`) as fixed English lines.
func remoteAddWarnings(_ info: HostInfo) -> [String] {
    guard let r = info.report else { return [] }
    let install = "; open Hangar → Server to install"
    var out = r.missingRequired.map { "\($0.rawValue) missing on server" + install }
    if r.remoteOutdated(current: hangarRemoteVersion) { out.append("hangar-remote missing or outdated on server" + install) }
    if r.socketClient == nil { out.append("no socket client (python3, socat or nc -U) on server, agent statuses unavailable" + install) }
    switch info.socket {
    case .ready?: break
    case .refused?: out.append("socket forwarding refused by server, agent statuses unavailable")
    case .late?, nil: out.append("socket forwarding not ready in time, agent statuses unavailable for now")
    }
    if info.hooksMissing { out.append("agent hooks could not be installed on server, agent statuses unavailable; see Hangar → Settings → Integrations") }
    return out
}

/// English counterpart of `NewTaskModel`'s branch problems (empty, already exists, else invalid).
func branchProblemMessage(_ branch: CopyBranch) -> String {
    if case .checkedOut(let name, let path) = branch { return "branch \"\(name)\" is already checked out at \(path)" }
    return "invalid branch name \"\(branch.name)\""
}

/// Codex has no turn-start event (decision HD-043), so its working state is read off the screen.
/// shortcut: matches codex's status line "esc to interrupt"; change when codex gets hooks.
func codexBusy(_ screen: String?) -> Bool {
    guard let screen else { return false }
    return screenTail(screen, lines: 15).text.lowercased().contains("esc to interrupt")
}

/// `tabs.read`: the last `lines` lines without trailing blank ones, at most 512 KiB (cut from the start).
func screenTail(_ screen: String, lines: Int) -> (text: String, lines: Int, truncated: Bool) {
    var all = screen.split(separator: "\n", omittingEmptySubsequences: false)
    while let last = all.last, last.allSatisfy({ $0 == " " || $0 == "\r" }) { all.removeLast() }
    var truncated = all.count > lines
    var text = all.suffix(lines).joined(separator: "\n")
    let maxBytes = 524_288
    if text.utf8.count > maxBytes {
        truncated = true
        var bytes = text.utf8.suffix(maxBytes)
        while let first = bytes.first, first & 0xC0 == 0x80 { bytes = bytes.dropFirst() }  // not mid-character
        text = String(decoding: bytes, as: UTF8.self)
    }
    return (text, text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count, truncated)
}
