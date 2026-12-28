import AgentStatus
import Exec
import Foundation
import Git
import Workspace

/// Worktrees agents make and enter on their own (decision HD-134). Hangar adapts to them and only offers actions: nothing
/// on disk changes unless the user clicks «Скрыть от git локально» in the project's settings.
extension AppState {
    /// How this project's paths compare with git's list: real paths on this Mac, as written on a server.
    func pathNormalizer(_ project: Project) -> @Sendable (String) -> String {
        if project.host == nil { return { realPath($0) } }
        return { $0 }
    }

    /// A hook of the tab's own agent said where it works. A new place asks git once (the worktree list), never polls.
    /// shortcut: cwds of closed tabs stay in memory until quit (a few strings); prune if it ever matters.
    func noteAgentCwd(leaf leafId: UUID, _ cwd: String) {
        guard agentCwds[leafId] != cwd, let taskId = location(ofLeaf: leafId)?.task,
              let task = state.tasks.first(where: { $0.id == taskId }) else { return }
        agentCwds[leafId] = cwd
        if isFreeChatTask(taskId) { return }  // no repository of its own
        if agentElsewhere[taskId] == nil, cwd == path(of: .task(taskId)) { return }  // at home: nothing to ask
        checkWorktrees(projectId: task.projectId)
    }

    /// A project's worktree list arrived (`checkWorktrees`): recorded branches follow git, agents' places are updated.
    func took(_ list: [WorktreeEntry]?, projectId: UUID) {
        guard let list else {
            if worktreeLists[projectId] == nil { worktreeLists[projectId] = [] }  // not a repository: not asked again on appear
            return
        }
        guard let project = project(projectId) else { return }
        if worktreeLists[projectId] != list {
            worktreeLists[projectId] = list
            checkIgnored(projectId: projectId, list: list)
        }
        let normalize = pathNormalizer(project)
        // An agent's `branch -m` / `checkout -b`: the chat's branch is the one git has there now (archive, restore, lookups).
        for task in state.tasks where task.projectId == projectId && !task.archived {
            guard case .worktree(let path, let branch, _) = task.mode, worktreePlaces[task.id] == .inPlace,
                  let now = registeredBranch(at: path, in: list, normalize: normalize), now != branch else { continue }
            perform { $0.setWorktreeBranch(taskId: task.id, now) }
        }
        updateAgentPlaces(projectId: projectId, list: list, normalize: normalize)
    }

    /// The other copy this pane's agent works in; nil — in the chat's own folder, or not known.
    func agentCopy(ofLeaf leaf: UUID, in task: HangarTask) -> WorktreeEntry? {
        guard let project = project(task.projectId), let list = worktreeLists[project.id], let folder = path(of: .task(task.id)) else { return nil }
        return agentCopy(ofLeaf: leaf, folder: folder, list: list, normalize: pathNormalizer(project))
    }

    private func agentCopy(ofLeaf leaf: UUID, folder: String, list: [WorktreeEntry], normalize: (String) -> String) -> WorktreeEntry? {
        agentCwds[leaf].flatMap { otherWorktree(cwd: $0, chatFolder: folder, in: list, normalize: normalize) }
    }

    private func updateAgentPlaces(projectId: UUID, list: [WorktreeEntry], normalize: (String) -> String) {
        var changed = false
        for task in state.tasks where task.projectId == projectId {
            var found: WorktreeEntry?
            if !task.archived, let folder = path(of: .task(task.id)) {
                let agents = task.tabs.flatMap(\.root.leaves).filter { $0.kind == .claude || $0.kind == .codex }
                found = agents.compactMap { self.agentCopy(ofLeaf: $0.id, folder: folder, list: list, normalize: normalize) }.first
            }
            if agentElsewhere[task.id] != found {
                agentElsewhere[task.id] = found
                changed = true
            }
        }
        if changed { didChange?() }
    }

    /// The selected chat's agent works in another copy and the bar was not hidden for that copy.
    var selectedAgentElsewhere: (task: HangarTask, entry: WorktreeEntry)? {
        guard let task = selectedTask, let entry = agentElsewhere[task.id],
              !hiddenAgentPlaces.contains(agentPlaceKey(task.id, entry.path)) else { return nil }
        return (task, entry)
    }

    func agentPlaceKey(_ task: UUID, _ path: String) -> String { task.uuidString + "|" + path }

    /// «Скрыть»: this chat, this copy; until quit.
    /// shortcut: in memory only — after a restart the agent starts in the chat's own folder anyway; persist if it nags.
    func hideAgentPlace(_ task: UUID) {
        guard let entry = agentElsewhere[task] else { return }
        hiddenAgentPlaces.insert(agentPlaceKey(task, entry.path))
        didChange?()
    }

    /// «Сделать чатом этой копии»: the chat becomes the worktree chat of that copy — toolbar, Changes, Files, new tabs
    /// and resume follow; its claude conversations are copied over at their next launch, as on «Обновить путь» (HD-122).
    /// Running terminals and every file stay as they are.
    func adoptAgentWorktree(_ id: UUID) {
        guard let entry = agentElsewhere[id], let branch = entry.branch,
              let task = state.tasks.first(where: { $0.id == id }), let project = project(task.projectId) else { return }
        let base: String
        if case .worktree(_, _, let b) = task.mode { base = b } else {
            base = project.lastBaseBranch ?? worktreeLists[project.id]?.first?.branch ?? branch
        }
        perform { $0.adoptWorktree(taskId: id, path: entry.path, branch: branch, base: base) }
        editorsFollow(id)
        worktreePlaces[id] = .inPlace
        agentElsewhere[id] = nil
        branchModel.forget(id)
        refreshHead(taskId: id)
        didChange?()
    }

    /// Nested worktrees of the same repository inside `root` (relative): separate checkouts the search skips.
    func nestedCheckouts(in root: String) -> [String] {
        var out: [String] = []
        for list in worktreeLists.values {
            for rel in nestedWorktrees(in: root, list: list, normalize: { realPath($0) }) where !out.contains(rel) { out.append(rel) }
        }
        return out
    }

    /// The main checkout's git (the repository's top level: nested paths and `info/exclude` lines are relative to it).
    private func topGit(_ projectId: UUID) -> Git? {
        guard let project = project(projectId), let top = worktreeLists[projectId]?.first?.path else { return nil }
        return Git(repo: top, runner: runner(for: project))
    }

    /// Worktrees inside the repository that git doesn't ignore (they show in `git add -A`, search, formatters): one
    /// `check-ignore` when the list changed and has nested ones. Reads only.
    func checkIgnored(projectId: UUID, list: [WorktreeEntry]) {
        guard let project = project(projectId), let top = list.first?.path, let git = topGit(projectId) else { return }
        let nested = nestedWorktrees(in: top, list: list, normalize: pathNormalizer(project))
        guard !nested.isEmpty else {
            if unignoredCopies[projectId] != nil { unignoredCopies[projectId] = nil }
            return
        }
        Task { [weak self] in
            let unignored = (try? await git.notIgnored(nested)) ?? []
            guard let self, self.worktreeLists[projectId] == list else { return }
            let value = unignored.isEmpty ? nil : unignored
            if self.unignoredCopies[projectId] != value { self.unignoredCopies[projectId] = value }
        }
    }

    /// «Скрыть от git локально»: appends the lines the user was shown to the repository's `info/exclude` (local, never
    /// committed) — the only write here, and only on that click. nil — done; else why not.
    func hideCopiesFromGit(_ projectId: UUID) async -> String? {
        guard let copies = unignoredCopies[projectId], let git = topGit(projectId), let list = worktreeLists[projectId] else { return nil }
        do {
            try await git.appendToExclude(excludeLines(for: copies))
        } catch {
            return error.localizedDescription
        }
        checkIgnored(projectId: projectId, list: list)
        return nil
    }
}
