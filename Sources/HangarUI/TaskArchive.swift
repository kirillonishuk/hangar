import Exec
import Foundation
import Git
import Workspace

/// Archive leaves a worktree task's folder whole for `removalDelay`, then removes it and keeps its branch (HD-057, HD-178);
/// restore opens the chat in that folder, or checks the branch out again once it is gone.
enum ArchiveOutcome: Equatable {
    /// `worktreeRemoved`: the folder goes after `removalDelay` (or was gone already).
    case archived(worktreeRemoved: Bool)
    /// Archived, but the folder is not Hangar's to remove: it stays (restore just unarchives).
    case worktreeKept(String)
    /// Nothing changed: removing the folder would lose these; ask, then call again with `force`.
    case atRisk(dirty: Bool, ignored: [String], changes: [String: String])
    /// Nothing changed (host down, git error, task gone).
    case failed(String)
    /// Nothing changed: an archive of this session is already under way (double ⌘⇧W, CLI and UI at once).
    case inProgress
    /// Restored (or a session opened in its folder) before the folder went: nothing removed, nothing to report.
    case undone
}

enum RestoreOutcome: Equatable {
    case restored
    /// Nothing changed: the kept branch is gone, the worktree can't be re-created.
    case branchMissing(String)
    case failed(String)
    /// Restored; a non-empty folder without `.git` that sat at the path was kept under this name (never deleted).
    case restoredKeeping(String)
    /// Nothing changed (HD-180): a checkout of another repository (its main folder) sits at the session's path.
    case otherRepository(path: String, repo: String)
    /// Nothing changed (HD-180): an unrelated open session works in the folder, on another branch.
    case heldBySession(name: String, branch: String)
    /// Nothing changed: the folder still belongs to another archived session and waits for its removal (HD-178).
    case heldByRemoval(name: String, branch: String)
    /// Restored from the branch: the folder had been removed by then, what was not committed is gone (HD-178).
    case restoredTooLate(branch: String)
}

extension AppState {
    /// The task's tabs stop first (archived: surfaces close, remote tmux sessions are killed and awaited), so nothing
    /// writes into the folder while it is checked. The folder is checked once before that, so a risk is asked about with
    /// nothing stopped (HD-154); at risk only on the second check, or a failed check (host down, git error): unarchived
    /// again, its tabs relaunch lazily as after a restart. `force` deletes only what was agreed to: `shown` (the dialog's
    /// list), or without it what the first check finds (CLI/MCP `--force`); anything new on either check asks again.
    /// Its open sub-sessions follow a parent into the archive, each by the same rules (HD-128); one at risk stays open.
    /// A worktree another open session still works in (a sub-chat shares its parent's, HD-131) is left alone: only the last
    /// session to leave it checks and removes it; sub-sessions archived along with it count as leaving.
    func archiveRemovingWorktree(_ id: UUID, force: Bool, shown: WorktreeCheck? = nil) async -> ArchiveOutcome {
        guard let task = state.tasks.first(where: { $0.id == id && !$0.archived }) else { return .failed("session not found") }
        let descendants = state.withSubSessions([task], expandedOnly: false).dropFirst().map(\.task.id)
        let outcome = await archiveOne(id, force: force, shown: shown, leaving: Set(descendants))
        switch outcome {
        case .archived, .worktreeKept:
            // Parents first; one that left with its parent's worktree is already archived, one whose parent stayed (at risk) stays too.
            for child in descendants {
                guard let t = state.tasks.first(where: { $0.id == child && !$0.archived }),
                      state.tasks.first(where: { $0.id == t.parentTaskId })?.archived != false else { continue }
                _ = await archiveOne(child, force: force, shown: shown, leaving: Set(descendants))
            }
        case .atRisk, .failed, .undone, .inProgress: break
        }
        return outcome
    }

    /// `leaving`: sessions about to be archived with this one; those sharing its worktree go with it (stopped before the
    /// check, back again if it does not go ahead).
    private func archiveOne(_ id: UUID, force: Bool, shown: WorktreeCheck?, leaving: Set<UUID>) async -> ArchiveOutcome {
        // A removal of this folder under way (archived, restored, archived again): after it.
        if let t = state.tasks.first(where: { $0.id == id }), case .worktree(let path, _, _) = t.mode, let p = project(t.projectId) {
            await worktreeRemovals.untilMoved(removalKey(host: p.host, path: path))
        }
        guard let task = state.tasks.first(where: { $0.id == id && !$0.archived }) else { return .failed("session not found") }
        // The checks below await (seconds over ssh): a second archive meanwhile would stop and remove the folder twice.
        guard archivingTasks.insert(id).inserted else { return .inProgress }
        defer { archivingTasks.remove(id) }
        guard case .worktree(let path, _, _) = task.mode, let project = project(task.projectId) else {
            archive(taskId: id)
            return .archived(worktreeRemoved: false)
        }
        let sharers = state.worktreeSharers(of: task, openOnly: true).map(\.id)
        // Someone stays in the folder: it is theirs now; no check, nothing removed, the status line override stays.
        if sharers.contains(where: { !leaving.contains($0) }) {
            archive(taskId: id)
            return .archived(worktreeRemoved: false)
        }
        // Offline: the check can't run; stopping first would only queue kills for tabs that stay.
        if let host = project.host, remote.hosts[host]?.state != .connected { return .failed(RemoteHostError.notConnected(host).description) }
        let group = [id] + sharers
        let selected = group.first { state.selectedTaskId == $0 }
        let runner = runner(for: project)
        // Ask before anything changes (HD-154): a session that left the sidebar and came back with the question looked lost.
        // The check after the tabs stop stays: the agent may write in between. Forced too: the dialog may be stale.
        await revertProjectStatuslines(host: project.host, dirs: [StatuslineDir(path: path, name: task.name)])
        let early: WorktreeCheck
        do { early = try await checkWorktree(path, git: git(for: project), runner: runner) } catch {
            syncStatuslines(task: id)
            return .failed(error.localizedDescription)
        }
        let accepted: WorktreeCheck? = force ? (shown ?? early) : nil
        if case let .atRisk(dirty, ignored, changes) = early, !early.isCovered(by: accepted) {
            syncStatuslines(task: id)
            return .atRisk(dirty: dirty, ignored: ignored, changes: changes)
        }
        var kills: [Task<Void, Never>] = []
        for t in group {
            archive(taskId: t)
            kills += lastKills
        }
        for kill in kills { await kill.value }
        // Closed terminals' shells and agents leave the folder before it is checked (only waited for, never killed).
        if runner.isLocal { await waitForProcessesToLeave(path) }
        // Hangar's status line override is its own file in the worktree: out first, or it would count as at risk.
        await revertProjectStatuslines(host: project.host, dirs: [StatuslineDir(path: path, name: task.name)])
        let git = git(for: project)
        // Before the mark: git may refresh a submodule's index here, which would look like a change afterwards.
        if early != .missing {
            // The branch restore checks out again is the one git has there now: an agent may have renamed it (HD-134).
            await followRegisteredBranch(id, path: path, git: git, project: project)
            // «Сессии» shows the closed session's +N −M; afterwards only the branch is left.
            if case .worktree(_, _, let base) = task.mode, let stat = try? await Git(repo: path, runner: runner).diffStat(base: base) {
                perform { s in for t in group { s.setArchivedChanges(id: t, LineChanges(added: stat.added, deleted: stat.deleted)) } }
            }
        }
        let prepared: PreparedRemoval
        do {
            prepared = try await prepareRemoval(task, path: path, leaving: group, accepted: accepted, delay: removalDelay, git: git, runner: runner)
        } catch {
            unarchiveKept(group, selected: selected)
            return .failed(error.localizedDescription)
        }
        // Restored meanwhile («Сессии» already lists it as closed), or a session opened in this folder: it is theirs again.
        let left = group.allSatisfy { t in state.tasks.contains { $0.id == t && $0.archived } } && state.worktreeSharers(of: task, openOnly: true).isEmpty
        switch prepared {
        case .atRisk(let check):
            unarchiveKept(group, selected: selected)
            guard case let .atRisk(dirty, ignored, changes) = check else { return .undone }
            return .atRisk(dirty: dirty, ignored: ignored, changes: changes)
        case .missing:
            guard left else { return .undone }
            do { try await forgetMissing(path, git: git) } catch { return .worktreeKept(error.localizedDescription) }
            return .archived(worktreeRemoved: true)
        case .refused(let why):
            showRefused(task, path: path, local: runner.isLocal, why)
            return .worktreeKept(why)
        case .ready(let removal):
            guard left else {
                try? await git.clearPendingMark(path: removal.realPath)
                return .undone
            }
            do { try addRemoval(removal) } catch {
                try? await git.clearPendingMark(path: removal.realPath)
                unarchiveKept(group, selected: selected)
                return .failed(error.localizedDescription)
            }
            scheduleRemoval(removal)
            return .archived(worktreeRemoved: true)
        }
    }

    /// The branch git has checked out at the chat's worktree now, recorded when it differs (HD-134); nil — not listed.
    @discardableResult
    private func followRegisteredBranch(_ id: UUID, path: String, git: Git, project: Project) async -> String? {
        guard let list = try? await git.worktrees(),
              let now = registeredBranch(at: path, in: list, normalize: pathNormalizer(project)) else { return nil }
        if state.tasks.first(where: { $0.id == id })?.branch != now { perform { $0.setWorktreeBranch(taskId: id, now) } }
        return now
    }

    /// Why the checkout at an archived session's path is not its to take (HD-180); nil — it is: its own, its family's
    /// (HD-131), or nobody's (then the session follows its branch, HD-134).
    private func folderTaken(_ task: HangarTask, path: String, branch: String, git: Git, project: Project) async throws -> RestoreOutcome? {
        if let repo = try await otherRepository(path, mainFolder: git.repo, runner: runner(for: project)) {
            return .otherRepository(path: path, repo: repo)
        }
        let holder = openSessions(at: [path], host: project.host).first { !state.sameFamily(task, $0) }
        let pending = state.pendingRemoval(host: project.host, path: path).flatMap { ownsRemoval(task, $0) ? nil : $0 }
        guard holder != nil || pending != nil else { return nil }
        let normalize = pathNormalizer(project), place = normalize(path)
        // Listed without a branch — detached: nobody's branch. Not listed — what the holder was opened on.
        let entry = try await git.worktrees().first { !$0.prunable && worktreeKey(normalize($0.path)) == worktreeKey(place) }
        let now = entry.map { $0.branch ?? "HEAD" } ?? holder?.branch ?? "HEAD"
        guard now != branch else { return nil }
        if let holder { return .heldBySession(name: holder.name, branch: now) }
        return pending.map { .heldByRemoval(name: $0.name, branch: now) }
    }

    /// Open sessions working in a folder at one of `paths` on that machine, whatever way each of them names it (symlinks:
    /// this Mac only). `deeper`: in its subfolders too.
    func openSessions(at paths: [String], host: String?, deeper: Bool = false) -> [HangarTask] {
        func key(_ path: String) -> String { worktreeKey(host == nil ? realPath(path) : path) }
        let places = paths.map(key)
        return state.tasks.filter { t in
            guard !t.archived, let own = project(t.projectId), own.host == host else { return false }
            let folder = if case .worktree(let path, _, _) = t.mode { key(path) } else { key(own.path) }
            return places.contains { deeper ? pathIsInside(folder, folder: $0) : folder == $0 }
        }
    }

    /// The archive didn't go ahead: the tasks are back (one that something else unarchived meanwhile is left as it is).
    /// `selected`: the one of them that was selected.
    private func unarchiveKept(_ ids: [UUID], selected: UUID?) {
        for id in ids where state.tasks.contains(where: { $0.id == id && $0.archived }) {
            let leaves = Set(state.tasks.filter { $0.id == id }.flatMap { $0.tabs.flatMap(\.root.leaves).map(\.id) + [$0.drawer.leaf?.id].compactMap { $0 } })
            // A kill that failed waits for the reconnect; these tabs are live again.
            for host in pendingKills.keys { pendingKills[host]?.subtract(leaves) }
            restore(taskId: id)
            if selected == id { select(taskId: id) }
        }
        if let first = ids.first { syncStatuslines(task: first) }
    }

    /// A worktree folder that is gone (removed by archive) is added back from its branch first (`reviveWorktree`); tabs reopen on unarchive.
    /// `withoutWorktree`: the branch is gone and the user agreed to restore the task in the project folder.
    func restoreFromArchive(_ id: UUID, withoutWorktree: Bool = false) async -> RestoreOutcome {
        guard let task = state.tasks.first(where: { $0.id == id && $0.archived }) else { return .restored }
        if withoutWorktree {
            perform { $0.detachWorktree(taskId: id) }
            guard state.tasks.contains(where: { $0.id == id && $0.archived }) else { return .restored }
            restore(taskId: id, fresh: true)
            return .restored
        } else if case .worktree(let path, var branch, _) = task.mode, let project = project(task.projectId) {
            let git = git(for: project), runner = runner(for: project)
            // Mid removal: the folder is either there or gone, never half (revive then adds it back from the branch).
            let release = await claimRemoval(host: project.host, path: path, by: task)
            defer { release() }
            do {
                // Before the branch follows the folder (HD-180): someone else's folder would rewrite this session's branch.
                if try await repairedWorktree(path, git: git, runner: runner),
                   let refusal = try await folderTaken(task, path: path, branch: branch, git: git, project: project) { return refusal }
                // Before the chat opens (HD-178): no removal of its folder is left behind it.
                let tooLate = try await cancelRemoval(host: project.host, path: path) == .tooLate
                // A folder still registered (kept by a failed removal) is found by its path, whatever its branch is called now.
                branch = await followRegisteredBranch(id, path: path, git: git, project: project) ?? branch
                var outcome = try await reviveWorktree(path, branch: branch, git: git, runner: runner)
                switch outcome {
                case .restored: if tooLate { outcome = .restoredTooLate(branch: branch) }
                case .restoredKeeping, .restoredTooLate: break
                case .branchMissing, .failed, .otherRepository, .heldBySession, .heldByRemoval: return outcome
                }
                guard state.tasks.contains(where: { $0.id == id && $0.archived }) else { return outcome }
                restore(taskId: id)
                return outcome
            } catch {
                // Asked back but not reachable: it must not be wiped at its time either.
                if let r = pendingRemoval(host: project.host, path: path), r.stage == .waiting { keep(r.id, L10n.keptRestoreFailed, retry: false) }
                return .failed(error.localizedDescription)
            }
        }
        guard state.tasks.contains(where: { $0.id == id && $0.archived }) else { return .restored }
        restore(taskId: id)
        return .restored
    }
}

/// Menu, ⌘⇧W: archive; at risk → the delete flow's confirmation, then forced for what it listed (new risk asks again).
/// The undo toast shows once archived.
@MainActor func archiveTask(_ id: UUID, ctx: ActionContext, shown: WorktreeCheck? = nil) async {
    switch await ctx.app.archiveRemovingWorktree(id, force: shown != nil, shown: shown) {
    case .archived: ctx.didArchive(id)
    // The removal's own row shows the failure with «Повторить» (HD-132).
    case .worktreeKept: ctx.didArchive(id)
    case let .atRisk(dirty, ignored, changes):
        ctx.confirm(worktreeRiskTitle(dirty: dirty), worktreeRiskInfo(ignored: ignored), L10n.archiveAnyway) {
            Task { await archiveTask(id, ctx: ctx, shown: .atRisk(dirty: dirty, ignored: ignored, changes: changes)) }
        }
    case .failed(let details): ctx.showError(L10n.archiveFailed, details)
    case .undone, .inProgress: break
    }
}

/// Menu «Восстановить» and the undo toast. `reselect`: the toast's task was the selected one.
@MainActor func restoreArchivedTask(_ id: UUID, ctx: ActionContext, reselect: Bool = false, withoutWorktree: Bool = false) async {
    let outcome = await ctx.app.restoreFromArchive(id, withoutWorktree: withoutWorktree)
    if case .restored = outcome { ctx.app.syncStatuslines(task: id) }
    if case .restoredKeeping = outcome { ctx.app.syncStatuslines(task: id) }
    if case .restoredTooLate = outcome { ctx.app.syncStatuslines(task: id) }
    switch outcome {
    case .restored: if reselect { ctx.app.select(taskId: id) }
    case .restoredKeeping(let orphan):
        if reselect { ctx.app.select(taskId: id) }
        ctx.showError(L10n.orphanKept, orphan)
    case .restoredTooLate(let branch):
        if reselect { ctx.app.select(taskId: id) }
        ctx.showError(L10n.restoredTooLate, L10n.restoredTooLateInfo(branch))
    case .branchMissing(let branch):
        ctx.confirm(L10n.branchGone(branch), L10n.branchGoneInfo, L10n.restoreWithoutWorktree) {
            Task { await restoreArchivedTask(id, ctx: ctx, reselect: reselect, withoutWorktree: true) }
        }
    case let .otherRepository(path, repo): ctx.showError(L10n.restoreOtherRepo, L10n.restoreOtherRepoInfo(path, repo))
    case let .heldBySession(name, branch): ctx.showError(L10n.restoreHeld(name), L10n.restoreHeldInfo(branch))
    case let .heldByRemoval(name, branch): ctx.showError(L10n.restoreHeld(name), L10n.restoreHeldByRemoval(branch))
    case .failed(let details): ctx.showError(L10n.restoreFailed, details)
    }
}
