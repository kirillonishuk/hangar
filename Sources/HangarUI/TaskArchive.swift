import Exec
import Foundation
import Git
import Workspace

/// Archive leaves a worktree task's folder whole for `removalDelay`, then removes it; its branch stays unless nothing was done on it (HD-057, HD-178, HD-205);
/// restore opens the chat in that folder, or checks the branch out again once it is gone.
enum ArchiveOutcome: Equatable {
    /// `worktreeRemoved`: the folder goes after `removalDelay` (or was gone already).
    case archived(worktreeRemoved: Bool)
    /// Archived, but the folder is not Hangar's to remove: it stays (restore just unarchives).
    case worktreeKept(String)
    /// Nothing changed: archiving would lose or stop these; ask, then call again with what was `shown`.
    case atRisk(ArchiveRisks)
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
    /// Nothing changed (HD-180): the project's own folder is gone from its path, so nobody can tell whose the session's is.
    case projectMissing(path: String)
    /// Nothing changed (HD-180): an unrelated open session works in the folder, on another branch (nil — detached HEAD).
    case heldBySession(name: String, branch: String?)
    /// Nothing changed: the folder still belongs to another archived session and waits for its removal (HD-178).
    case heldByRemoval(name: String, branch: String?)
    /// Restored from the branch in a new copy; the old folder with what was not committed stays in `folder` (HD-178).
    /// `orphan`: as in `restoredKeeping`, something else sat at the path too.
    case restoredLeaving(folder: String, orphan: String?)
    /// Restored from the branch: the folder had been removed by then, what was not committed is gone (HD-178).
    case restoredTooLate(branch: String)
    /// Nothing done: it is being brought back already.
    case underWay
}

extension AppState {
    /// Archives the chat and its open sub-chats (HD-128) together or not at all (HD-178). Everything at risk is looked up
    /// first, with nothing stopped (HD-154), and asked about once. Then the tabs stop (surfaces close, remote tmux sessions
    /// are killed and awaited), so nothing writes into the copies while they are checked the second time; at risk or failed
    /// there — all unarchived again, the tabs relaunch lazily as after a restart. `shown`: what the user agreed to; `force`
    /// without it (CLI/MCP) agrees to what the first check finds but unsaved text and a lock. Anything new on either check asks again.
    /// `stopped`: the chats are gone from the list, their copies are being checked; from here on a restore of one (HD-178) stops that.
    /// A copy another open session still works in (a sub-chat shares its parent's, HD-131) is left alone.
    func archiveRemovingWorktree(_ id: UUID, force: Bool, shown: ArchiveRisks? = nil, caller: UUID? = nil,
                                  stopped: () -> Void = {}) async -> ArchiveOutcome {
        guard let top = state.tasks.first(where: { $0.id == id && !$0.archived }) else { return .failed("session not found") }
        let leaving = state.withSubSessions([top], expandedOnly: false).map(\.task)
        let ids = leaving.map(\.id)
        // The checks below await (seconds over ssh): a second archive meanwhile would stop and remove twice.
        guard archivingTasks.isDisjoint(with: ids) else { return .inProgress }
        archivingTasks.formUnion(ids)
        defer {
            archivingTasks.subtract(ids)
            returningTasks.subtract(ids)
            // For sure now: what they had unsaved goes.
            if state.tasks.contains(where: { ids.contains($0.id) && $0.archived }) { perform { _ in } }
        }
        let copies = leavingCopies(leaving)
        for copy in copies {
            // Offline: the check can't run; stopping first would only queue kills for tabs that stay.
            if let host = copy.project.host, remote.hosts[host]?.state != .connected { return .failed(RemoteHostError.notConnected(host).description) }
            // A removal of this folder under way (archived, restored, archived again): after it.
            await worktreeRemovals.untilMoved(removalKey(host: copy.project.host, path: copy.path))
        }
        // Hangar's status line override is its own file in the copy: out while it is checked, or it would count as at risk.
        await takeStatuslinesOut(copies)
        var risks = ArchiveRisks()
        do {
            for copy in copies {
                risks.copies[copy.path] = try await checkWorktree(copy.path, git: git(for: copy.project), runner: runner(for: copy.project))
            }
        } catch {
            for copy in copies { syncStatuslines(task: copy.task.id) }
            return .failed(error.localizedDescription)
        }
        noteTabs(of: leaving, in: &risks, caller: caller)  // after the awaits: as things are now
        let accepted: ArchiveRisks? = force ? (shown ?? risks.forced) : nil
        guard risks.isCovered(by: accepted) else {
            for copy in copies { syncStatuslines(task: copy.task.id) }
            return .atRisk(risks)
        }
        // Gone or restored, or a new sub-chat meanwhile: never archived without having been looked at.
        guard state.tasks.first(where: { $0.id == id && !$0.archived }).map({ state.withSubSessions([$0], expandedOnly: false).map(\.task.id) }) == ids else {
            for copy in copies { syncStatuslines(task: copy.task.id) }
            return .failed(L10n.archiveChanged)
        }
        let selected = ids.first { state.selectedTaskId == $0 }
        var kills: [Task<Void, Never>] = []
        for t in ids {
            if isFreeChatTask(t) { sleepFreeChat(t) } else { archive(taskId: t) }
            kills += lastKills
        }
        if !copies.isEmpty { stopped() }
        for kill in kills { await kill.value }
        return await leave(copies, chats: ids, accepted: accepted, selected: selected)
    }

    /// A copy nobody open stays in once these sessions are archived.
    private struct LeavingCopy { let task: HangarTask, path: String, project: Project, chats: [UUID] }

    private func leavingCopies(_ leaving: [HangarTask]) -> [LeavingCopy] {
        var copies: [LeavingCopy] = []
        let ids = Set(leaving.map(\.id))
        for task in leaving {
            guard case .worktree(let path, _, _) = task.mode, let project = project(task.projectId),
                  !copies.contains(where: { $0.chats.contains(task.id) }) else { continue }
            // Someone stays in the folder: it is theirs now; no check, nothing removed, the status line override stays.
            let sharers = Set(openSessions(at: [path], host: project.host).map(\.id)).union([task.id])
            if sharers.isSubset(of: ids) { copies.append(LeavingCopy(task: task, path: path, project: project, chats: ids.intersection(sharers).sorted { $0.uuidString < $1.uuidString })) }
        }
        return copies
    }

    /// False: restored meanwhile («Сессии» already lists it as closed), or a session opened in the folder: it is theirs again.
    private func left(_ copy: LeavingCopy) -> Bool {
        copy.chats.allSatisfy { t in !returningTasks.contains(t) && state.tasks.contains { $0.id == t && $0.archived } }
            && openSessions(at: [copy.path], host: copy.project.host).isEmpty
    }

    private func takeStatuslinesOut(_ copies: [LeavingCopy]) async {
        for copy in copies { await revertProjectStatuslines(host: copy.project.host, dirs: [StatuslineDir(path: copy.path, name: copy.task.name)]) }
    }

    /// The archived chats' copies: marked, checked again, recorded in one save with the archive.
    private func leave(_ copies: [LeavingCopy], chats: [UUID], accepted: ArchiveRisks?, selected: UUID?) async -> ArchiveOutcome {
        // Closed terminals' shells and agents leave the folders before those are checked (only waited for, never killed).
        for copy in copies where copy.project.host == nil && left(copy) { await waitForProcessesToLeave(copy.path) }
        await takeStatuslinesOut(copies.filter(left))  // the hook of an agent that was still running may have put it back
        var ready: [(copy: LeavingCopy, removal: PendingRemoval)] = [], missing: [LeavingCopy] = []
        var refused: String?
        func undoMarks() async {
            for r in ready { try? await git(for: r.copy.project).clearPendingMark(path: r.removal.realPath) }
        }
        // Its line was taken out while it was archived; the chat is open again.
        defer { for copy in copies where !left(copy) { syncStatuslines(task: copy.task.id) } }
        do {
            for copy in copies where left(copy) {
                let git = git(for: copy.project), runner = runner(for: copy.project)
                let prepared: PreparedRemoval
                do {
                    prepared = try await stoppable(copy.chats) {
                        // Before the mark: git may refresh a submodule's index here, which would look like a change afterwards.
                        // The branch restore checks out again is the one git has there now: an agent may have renamed it (HD-134).
                        await self.followRegisteredBranch(copy.task.id, path: copy.path, git: git, project: copy.project)
                        // «Сессии» shows the closed session's +N −M; afterwards only the branch is left.
                        if case .worktree(_, _, let base) = copy.task.mode, let stat = try? await Git(repo: copy.path, runner: runner).diffStat(base: base) {
                            self.perform { s in for t in copy.chats { s.setArchivedChanges(id: t, LineChanges(added: stat.added, deleted: stat.deleted)) } }
                        }
                        return try await self.prepareRemoval(copy.task, path: copy.path, leaving: copy.chats, accepted: accepted?.copies[copy.path],
                                                             delay: removalDelay, git: git, runner: runner)
                    }
                } catch {
                    guard !left(copy) else { throw error }
                    try? await git.clearPendingMark(path: copy.path)  // stopped by an undo: the check could not do it itself
                    continue
                }
                switch prepared {
                case .ready(let removal): ready.append((copy, removal))
                case .missing: missing.append(copy)
                case .refused(let why):
                    showRefused(copy.task, path: copy.path, local: runner.isLocal, why)
                    refused = keptText(why, at: copy.path)
                case .atRisk where !left(copy): continue
                case .atRisk(let check):
                    await undoMarks()
                    unarchiveKept(chats, selected: selected)
                    // With what was agreed to, the agent and the text too: the next question names all of it again.
                    var again = accepted ?? ArchiveRisks()
                    again.copies[copy.path] = check
                    return .atRisk(again)
                }
            }
            for r in ready where !left(r.copy) { try? await git(for: r.copy.project).clearPendingMark(path: r.removal.realPath) }
            ready.removeAll { !left($0.copy) }
            missing.removeAll { !left($0) }
            try addRemovals(ready.map(\.removal))
        } catch {
            await undoMarks()
            unarchiveKept(chats, selected: selected)
            return .failed(error.localizedDescription)
        }
        for r in ready { scheduleRemoval(r.removal) }
        for copy in missing {
            do { try await forgetMissing(copy.path, git: git(for: copy.project)) } catch { refused = error.localizedDescription }
        }
        guard !returningTasks.contains(chats[0]), state.tasks.contains(where: { $0.id == chats[0] && $0.archived }) else { return .undone }
        if let refused { return .worktreeKept(refused) }
        return .archived(worktreeRemoved: !ready.isEmpty || !missing.isEmpty)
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
            return try await isDirectory(git.repo, runner: runner(for: project)) ? .otherRepository(path: path, repo: repo) : .projectMissing(path: git.repo)
        }
        let holder = openSessions(at: [path], host: project.host).first { !state.sameFamily(task, $0) }
        let pending = state.pendingRemoval(host: project.host, path: path).flatMap { $0.keptAside == true || ownsRemoval(task, $0) ? nil : $0 }
        guard holder != nil || pending != nil else { return nil }
        let normalize = pathNormalizer(project), place = normalize(path)
        // Listed without a branch — detached: nobody's branch. Not listed — what the holder was opened on.
        let entry = try await git.worktrees().first { !$0.prunable && worktreeKey(normalize($0.path)) == worktreeKey(place) }
        let now = entry.map(\.branch) ?? holder?.branch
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
        for id in ids where !returningTasks.contains(id) && state.tasks.contains(where: { $0.id == id && $0.archived }) {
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
        guard restoring.insert(id).inserted else { return .underWay }
        defer { restoring.remove(id) }
        if withoutWorktree {
            perform { $0.detachWorktree(taskId: id) }
            guard state.tasks.contains(where: { $0.id == id && $0.archived }) else { return .restored }
            restore(taskId: id, fresh: true)
            return .restored
        } else if case .worktree(var path, var branch, _) = task.mode, let project = project(task.projectId) {
            let git = git(for: project), runner = runner(for: project)
            // Its folder was left whole and moved since (HD-207).
            if let key = task.copyKey, state.pendingRemoval(host: project.host, path: path) == nil,
               let now = (try? await git.copyPlaces())?[key], now != path, now != (project.host == nil ? realPath(path) : await git.resolvedPath(path)) {
                perform { $0.relinkWorktree(taskId: id, to: now, key: key) }
                path = now
            }
            // Mid removal: the folder is either there or gone, never half (revive then adds it back from the branch).
            // Asked back: even if it can't be, the folder is not wiped at its time.
            let release = claimRemovals(of: [id])
            defer { release() }
            await worktreeRemovals.untilMoved(removalKey(host: project.host, path: path))
            do {
                // Before the branch follows the folder (HD-180): someone else's folder would rewrite this session's branch.
                if try await repairedWorktree(path, git: git, runner: runner),
                   let refusal = try await folderTaken(task, path: path, branch: branch, git: git, project: project) { return refusal }
                // Before the chat opens (HD-178): no removal of its folder is left behind it.
                let cancelled = try await cancelRemoval(host: project.host, path: path)
                // A folder still registered (kept by a failed removal) is found by its path, whatever its branch is called now.
                branch = await followRegisteredBranch(id, path: path, git: git, project: project) ?? branch
                try await bringBackBranch(branch, of: id, git: git)
                var outcome = try await reviveWorktree(path, branch: branch, copies: project.worktreeRoot, keeping: state.pendingRemovals.map(\.id), git: git, runner: runner)
                switch outcome {
                case .restored:
                    if cancelled == .tooLate { outcome = .restoredTooLate(branch: branch) }
                    if case .leftAside(let folder) = cancelled { outcome = .restoredLeaving(folder: folder, orphan: nil) }
                case .restoredKeeping(let orphan):
                    if case .leftAside(let folder) = cancelled { outcome = .restoredLeaving(folder: folder, orphan: orphan) }
                case .restoredTooLate, .restoredLeaving: break
                case .branchMissing, .failed, .otherRepository, .projectMissing, .heldBySession, .heldByRemoval, .underWay: return outcome
                }
                guard state.tasks.contains(where: { $0.id == id && $0.archived }) else { return outcome }
                restore(taskId: id)
                return outcome
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        guard state.tasks.contains(where: { $0.id == id && $0.archived }) else { return .restored }
        restore(taskId: id)
        return .restored
    }
}

/// Menu, ⌘⇧W: archive; at risk → one question naming everything, then only what it listed (new risk asks again).
/// The undo toast shows once archived; a chat without a project just sleeps in its row, no toast.
@MainActor func archiveTask(_ id: UUID, ctx: ActionContext, shown: ArchiveRisks? = nil) async {
    guard let task = ctx.app.state.tasks.first(where: { $0.id == id }) else { return }
    // Before anything awaits: the same chats `archiveRemovingWorktree` takes.
    let leaving = ctx.app.state.withSubSessions([task], expandedOnly: false).map(\.task.id)
    let selected = leaving.first { $0 == ctx.app.state.selectedTaskId }
    let chats = ArchivedChats(ids: leaving, selected: selected), toast = !ctx.app.isFreeChatTask(id)
    // «Отменить» is there while the copies are still being checked (a big one takes seconds).
    let outcome = await ctx.app.archiveRemovingWorktree(id, force: shown != nil, shown: shown, stopped: { if toast { ctx.archiving(chats) } })
    switch outcome {
    // The removal's own row shows a folder that stays (HD-132).
    case .archived, .worktreeKept: if toast { ctx.didArchive(chats) }
    case .atRisk(let risks):
        ctx.didNotArchive(chats)
        ctx.confirm(L10n.archiveRiskTitle(task.name), ctx.app.riskText(risks, of: task), L10n.archiveAnyway) {
            Task { await archiveTask(id, ctx: ctx, shown: risks) }
        }
    case .failed(let details):
        ctx.didNotArchive(chats)
        ctx.showError(L10n.archiveFailed, details)
    case .undone: ctx.didNotArchive(chats)
    case .inProgress: break
    }
}

/// The toast's «Отменить»: every chat that archive took comes back into its own folder (HD-178), then the one that was on
/// screen is selected, in its own tab; another chat open by now stays, and a toast says where the first one is (HD-184).
/// One that can't is named with the reason, and its folder is not wiped any more.
@MainActor func undoArchive(_ chats: ArchivedChats, ctx: ActionContext) async {
    let app = ctx.app, reselect = app.selectedTask == nil
    defer {
        if !reselect, let back = app.state.tasks.first(where: { chats.ids.contains($0.id) && !$0.archived }), app.state.tab(of: back) != app.state.selectedTab {
            app.showToast?(L10n.chatBack(back.name, in: app.placeName(of: back)))
        }
    }
    if chats.ids.count == 1, let id = chats.ids.first { return await restoreArchivedTask(id, ctx: ctx, reselect: reselect) }
    // All at once and on disk: a quit while one chat is brought back (seconds over ssh) must not cost another its folder.
    let release = app.claimRemovals(of: chats.ids)
    var problems: [String] = []
    for id in chats.ids {
        guard let name = app.state.tasks.first(where: { $0.id == id })?.name else { continue }
        let outcome = await app.restoreFromArchive(id)
        if app.state.tasks.contains(where: { $0.id == id && !$0.archived }) { app.syncStatuslines(task: id) }
        if let problem = restoreProblem(outcome) { problems.append("\(name): \(problem.title). \(problem.info)") }
    }
    release()
    if reselect, let id = ([chats.selected].compactMap { $0 } + chats.ids).first(where: { id in app.state.tasks.contains { $0.id == id && !$0.archived } }) {
        app.select(taskId: id)
    }
    if !problems.isEmpty { ctx.showError(L10n.undoIncomplete, problems.joined(separator: "\n\n")) }
}

/// What to tell about a restore; nil — it went as asked.
@MainActor private func restoreProblem(_ outcome: RestoreOutcome) -> (title: String, info: String)? {
    switch outcome {
    case .restored, .underWay: nil
    case .restoredKeeping(let orphan): (L10n.orphanKept, orphan)
    case let .restoredLeaving(folder, orphan):
        (L10n.restoredLeaving, L10n.restoredLeavingInfo(folder) + (orphan.map { "\n\n" + L10n.orphanKept + " " + $0 } ?? ""))
    case .restoredTooLate(let branch): (L10n.restoredTooLate, L10n.restoredTooLateInfo(branch))
    case .branchMissing(let branch): (L10n.restoreFailed, L10n.branchGone(branch))
    case let .otherRepository(path, repo): (L10n.restoreOtherRepo, path == repo ? L10n.restoreOtherRepoHere(path) : L10n.restoreOtherRepoInfo(path, repo))
    case .projectMissing(let path): (L10n.restoreNoProject, L10n.restoreNoProjectInfo(path))
    case let .heldBySession(name, branch): (L10n.restoreHeld(name), L10n.restoreHeldInfo(branch))
    case let .heldByRemoval(name, branch): (L10n.restoreHeld(name), L10n.restoreHeldByRemoval(branch))
    case .failed(let details): (L10n.restoreFailed, details)
    }
}

/// Menu «Восстановить»: this chat alone (HD-128). `reselect`: it was the selected one.
@MainActor func restoreArchivedTask(_ id: UUID, ctx: ActionContext, reselect: Bool = false, withoutWorktree: Bool = false) async {
    let outcome = await ctx.app.restoreFromArchive(id, withoutWorktree: withoutWorktree)
    switch outcome {
    case .restored, .restoredKeeping, .restoredLeaving, .restoredTooLate:
        ctx.app.syncStatuslines(task: id)
        if reselect { ctx.app.select(taskId: id) }
    case .branchMissing(let branch):
        ctx.confirm(L10n.branchGone(branch), L10n.branchGoneInfo, L10n.restoreWithoutWorktree) {
            Task { await restoreArchivedTask(id, ctx: ctx, reselect: reselect, withoutWorktree: true) }
        }
        return
    default: break
    }
    if let problem = restoreProblem(outcome) { ctx.showError(problem.title, problem.info) }
}
