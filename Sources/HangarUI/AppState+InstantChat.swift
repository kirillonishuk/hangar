import AgentStatus
import Foundation
import Git
import Workspace

/// The one row over the selected chat's terminals, the most important first.
enum ChatNotice: Equatable {
    /// Its copy was moved or is gone (HD-122).
    case worktree(HangarTask, WorktreePlace)
    /// Its agent works in another copy of the project (HD-134).
    case elsewhere(HangarTask, WorktreeEntry)
    /// Another chat's agent works in the same folder (HD-183); `copy`: a copy can be made here.
    case folderBusy(HangarTask, copy: Bool)
}

/// ⌘N and every «+»: a chat at once, no sheet (HD-183), in its own copy unless the project's setting is off (HD-205).
extension AppState {
    /// A «Чат N» with the default agent, selected; its first prompt names it (HD-116). In a copy the agent starts once that is made.
    /// nil: the selected tab's project, on «Чаты» and «Серверы» a chat without one, on «Чаты». The sheet's remembered base stays as it was.
    /// No folder or no connection: nothing is created, the reason is shown.
    @discardableResult func newChat(in projectId: UUID? = nil) -> UUID? {
        guard let project = (projectId ?? state.selectedProjectId).flatMap({ project($0) }) else { return newFreeChat() }
        if let host = project.host {
            // The known state, no wait: a chat made now would open on a dead terminal. ⌘N again is the retry.
            guard remote.hosts[host]?.state == .connected else {
                connectForNewChat(host)
                return nil
            }
        } else if !isAvailable(project) {
            showToast?(L10n.newChatNoFolder(abbreviatedHomePath(project.path)))
            return nil
        }
        let name = chatName(name: "", message: "", existing: state.tasks.filter { $0.projectId == project.id }.map(\.name))
        var created = UUID()
        sessionsViewVisible = false
        perform { s in
            created = s.addTask(projectId: project.id, name: name)
            if let i = s.tasks.firstIndex(where: { $0.id == created }) { s.tasks[i].autoNamed = true }
            s.select(taskId: created)
            if project.newChatsInCopy { s.awaitCopy(taskId: created) } else { s.addTab(taskId: created, kind: config.defaultAgent) }
        }
        if project.newChatsInCopy { makeCopy(for: created) } else { watchFolder(of: created, project) }
        return created
    }

    /// From here on the row may say that another agent works in its folder.
    func watchFolder(of id: UUID, _ project: Project) {
        freshChats[id] = false
        Task {
            if await probeRepository(project)?.availability == .ready, freshChats[id] != nil { freshChats[id] = true }
        }
    }

    /// Says why there is no chat, at once when the server has already refused and again when this attempt is refused too.
    private func connectForNewChat(_ host: String) {
        showToast?(hostRefusal(host) ?? L10n.hostNotConnected(host))
        Task {
            await remote.connect(host)
            if let reason = hostRefusal(host) { showToast?(reason) }
        }
    }

    /// «Нет соединения с dev: Не удалось войти без пароля…»; nil unless the host was given up on.
    private func hostRefusal(_ host: String) -> String? {
        guard let info = remote.hosts[host], case .unreachable = info.state else { return nil }
        return L10n.hostRefused(host, hostFailure(host, info).text)
    }

    var selectedNotice: ChatNotice? {
        if let problem = selectedWorktreeProblem { return .worktree(problem.task, problem.place) }
        if let elsewhere = selectedAgentElsewhere { return .elsewhere(elsewhere.task, elsewhere.entry) }
        guard let task = selectedTask, let copy = freshChats[task.id], folderIsBusy(besides: task) else { return nil }
        return .folderBusy(task, copy: copy)
    }

    /// An agent of another open chat works or waits (or may, HD-191) in this chat's folder. Asked per pane: one that moved to its own copy
    /// (HD-134) leaves the folder to the others of its chat.
    private func folderIsBusy(besides task: HangarTask) -> Bool {
        guard let project = project(task.projectId) else { return false }
        return openSessions(at: [project.path], host: project.host).contains { other in
            other.id != task.id && other.tabs.flatMap(\.root.leaves).contains {
                ($0.kind == .claude || $0.kind == .codex) && [.working, .waiting, .unknown].contains(state(ofLeaf: $0.id))
                    && agentCopy(ofLeaf: $0.id, in: other) == nil
            }
        }
    }
}
