import Exec
import Foundation
import Git
import Workspace

/// How long an archived chat's copy stays whole (HD-178).
let removalDelay: TimeInterval = 120

/// What `prepareRemoval` found.
enum PreparedRemoval {
    case missing
    /// More than was accepted; nothing is marked.
    case atRisk(WorktreeCheck)
    /// Not a copy of this project: never touched.
    case refused(String)
    /// Marked; to be recorded with `addRemovals`.
    case ready(PendingRemoval)
}

enum CancelledRemoval: Equatable {
    case none, inTime, tooLate
    /// Git forgot the copy while it was moved aside: it can't be a copy again, the folder stays there, whole.
    case leftAside(String)
}

/// The wipe of a copy its chat left (HD-178): the folder waits in its place, then everything is checked again, and any
/// difference or failure leaves it where it is.
extension AppState {
    func pendingRemoval(_ id: UUID) -> PendingRemoval? { state.pendingRemovals.first { $0.id == id } }

    /// The removal of the folder at `path`, whatever way it is named (symlinks: this Mac only).
    func pendingRemoval(host: String?, path: String) -> PendingRemoval? {
        state.pendingRemoval(host: host, path: path) ?? (host == nil ? state.pendingRemoval(host: nil, path: realPath(path)) : nil)
    }

    private func runner(host: String?) -> Runner { host.map(remote.runner) ?? .local }

    /// Marks the copy, then checks it: whatever changes afterwards shows against the mark at the end of the wait.
    func prepareRemoval(_ task: HangarTask, path: String, leaving: [UUID], accepted: WorktreeCheck?, delay: TimeInterval,
                        git: Git, runner: Runner) async throws -> PreparedRemoval {
        guard try await isDirectory(path, runner: runner) else { return .missing }
        guard let real = try await linkedWorktree(path, mainFolder: git.repo, runner: runner) else {
            return .refused("\(path) is not a linked worktree of this project, left in place")
        }
        let id = UUID()
        try await git.markPending(id, path: real)
        do {
            let check = try await checkWorktree(path, git: git, runner: runner)
            guard check.isCovered(by: accepted) else {
                try await git.clearPendingMark(path: real)
                return .atRisk(check)
            }
            let fingerprint = try await git.copyFingerprint(path: real)
            return .ready(PendingRemoval(id: id, projectId: task.projectId, taskIds: leaving, name: task.name, host: project(task.projectId)?.host,
                                         path: path, realPath: real, mainFolder: git.repo, deadline: Date() + delay, fingerprint: fingerprint,
                                         lockAgreed: check.own.lock != nil))
        } catch {
            try? await git.clearPendingMark(path: real)
            throw error
        }
    }

    /// The folder was deleted by hand: git's record of it goes, a commit only it held stays on a branch.
    func forgetMissing(_ path: String, git: Git, mark: UUID? = nil, unlock: Bool = true) async throws {
        if let commit = try await git.copyRisks(path: path).looseCommit { try await git.saveCommit(commit) }
        try await git.forgetWorktree(path: path, mark: mark, unlock: unlock)
    }

    /// The folder is not Hangar's to remove: a row says so.
    func showRefused(_ task: HangarTask, path: String, local: Bool, _ why: String) {
        worktreeRemovals.keep(UUID(), name: task.name, path: path, local: local, reason: why, retry: nil) {}
    }

    /// Chats ask for their folders back. At once and on disk: none of those is wiped any more, whatever happens next (a quit
    /// too), unless it is being deleted already; the check of one stops, and one just moved aside goes back. What is returned
    /// ends the claim: a folder whose chat could not come back stays, with a row saying so.
    func claimRemovals(of chats: [UUID]) -> () -> Void {
        let tasks = state.tasks.filter { chats.contains($0.id) }
        // Their own copies only: a sub-chat's copy goes in time though its parent is back, and the other way round (HD-128).
        let mine = tasks.flatMap { task -> [UUID] in
            var own = state.pendingRemovals.filter { $0.taskIds.contains(task.id) }
            if case .worktree(let path, _, _) = task.mode, let project = project(task.projectId),
               let r = pendingRemoval(host: project.host, path: path), ownsRemoval(task, r) { own.append(r) }
            return own.map(\.id)
        }
        let returning = Set(chats).subtracting(returningTasks), claimed = Set(mine).subtracting(cancelledRemovals)
        returningTasks.formUnion(returning)
        cancelledRemovals.formUnion(claimed)
        if state.pendingRemovals.contains(where: { mine.contains($0.id) && $0.stage != .looked && $0.keptReason == nil }) {
            perform { s in
                for i in s.pendingRemovals.indices where mine.contains(s.pendingRemovals[i].id) && s.pendingRemovals[i].stage != .looked && s.pendingRemovals[i].keptReason == nil {
                    s.pendingRemovals[i].keptReason = L10n.keptRestoreFailed
                    s.pendingRemovals[i].canRetry = false
                }
            }
            saveNow()
        }
        for id in chats + mine { runningChecks[id]?() }
        return { [weak self] in
            guard let self else { return }
            // An archive still under way must not take one that could not come back: it lets go of them itself.
            returningTasks.subtract(returning.subtracting(archivingTasks))
            cancelledRemovals.subtract(claimed)
            for r in state.pendingRemovals where claimed.contains(r.id) {
                if let reason = r.keptReason { showKept(r, reason) }
                // Too late: what was being deleted goes on; or the folder has yet to be returned.
                if r.stage != .waiting { Task { await self.runRemoval(r.id) } }
            }
        }
    }

    /// Runs a check of a copy so that `runningChecks` can stop it (`ids`: the removal, or the copy's chats): it throws then.
    func stoppable<T: Sendable>(_ ids: [UUID], _ check: @escaping @MainActor () async throws -> T) async throws -> T {
        let task = Task { try await check() }
        for id in ids { runningChecks[id] = { task.cancel() } }
        defer { for id in ids { runningChecks[id] = nil } }
        return try await task.value
    }

    /// The chat left this very copy, or is family of one that did (they share it, HD-131).
    func ownsRemoval(_ task: HangarTask, _ r: PendingRemoval) -> Bool {
        r.taskIds.contains(task.id) || state.tasks.contains { r.taskIds.contains($0.id) && state.sameFamily(task, $0) }
    }

    /// A chat of this folder opens again: its removal is called off, the mark first — without it nothing is ever wiped.
    /// `tooLate`: the folder is gone. Throws when the mark can't be removed (the caller keeps the folder then).
    func cancelRemoval(host: String?, path: String) async throws -> CancelledRemoval {
        guard let r = pendingRemoval(host: host, path: path) else { return .none }
        let runner = runner(host: host), git = Git(repo: r.mainFolder, runner: runner)
        var there = try await isWorktree(r.realPath, runner: runner)
        if !there {
            // Deleting starts only once git's record is gone: moved aside with the record there, the folder is whole.
            if try await git.pendingMark(movedTo: r.movedAside) == r.id {
                try await renameFolder(r.movedAside, to: r.realPath, runner: runner)
                there = true
            } else if r.stage != .looked, try await isDirectory(r.movedAside, runner: runner) {
                dropRemoval(r.id)
                saveNow()
                return .leftAside(r.movedAside)
            } else if try await git.pendingMark(path: r.realPath) == r.id {
                try await forgetMissing(r.realPath, git: git, mark: r.id, unlock: r.lockAgreed)
            }
        }
        guard there else {
            // Being deleted: its record finishes that.
            if pendingRemoval(r.id)?.stage != .looked { dropRemoval(r.id) }
            return .tooLate
        }
        try await git.clearPendingMark(path: r.realPath)
        dropRemoval(r.id)
        saveNow()
        return .inTime
    }

    /// The record and the mark agree from here on. Throws when state.json can't be written: nothing is pending then.
    func addRemovals(_ removals: [PendingRemoval]) throws {
        guard !removals.isEmpty else { return }
        let before = state.pendingRemovals
        perform { s in
            for removal in removals {
                if let old = s.pendingRemoval(host: removal.host, path: removal.realPath), !old.isAside { s.pendingRemovals.removeAll { $0.id == old.id } }
                s.pendingRemovals.append(removal)
            }
        }
        do { try saveState() } catch {
            perform { $0.pendingRemovals = before }
            throw error
        }
    }

    func dropRemoval(_ id: UUID) { perform { $0.pendingRemovals.removeAll { $0.id == id } } }

    /// One call at the end of the wait, on a clock that runs during sleep and ignores clock changes.
    func scheduleRemoval(_ removal: PendingRemoval) {
        guard scheduledRemovals.insert(removal.id).inserted else { return }
        removalTimer(removal.remaining(at: Date(), limit: removalDelay)) { [weak self] in
            guard let self else { return }
            scheduledRemovals.remove(removal.id)
            Task { await self.runRemoval(removal.id) }
        }
    }

    /// Launch (local) and host connect: waits go on, a wipe cut short is finished, kept folders are told about again.
    func resumeRemovals(host: String?) {
        for r in state.pendingRemovals where r.host == host {
            if r.stage != .waiting {
                Task { await runRemoval(r.id) }  // asked back before a quit: only returns the folder
            } else if let reason = r.keptReason {
                showKept(r, reason)
            } else {
                scheduleRemoval(r)
            }
        }
    }

    /// Checks the copy again and wipes it. True: the folder left its place; false: it is still there (kept, claimed by an
    /// open chat, or its host is away — then the next connect goes on).
    @discardableResult
    func runRemoval(_ id: UUID) async -> Bool {
        guard let r = pendingRemoval(id), r.keptReason == nil || r.stage == .removing, runningRemovals.insert(id).inserted else { return false }
        defer { runningRemovals.remove(id) }
        let runner = runner(host: r.host), git = Git(repo: r.mainFolder, runner: runner)
        // Asked over the wire too: a connection that just dropped still counts as connected.
        func away() async -> Bool {
            guard let host = r.host else { return false }
            guard remote.hosts[host]?.state == .connected else { return true }
            return (try? await runner.run(["true"], "/"))?.status != 0
        }
        guard await !away() else { return false }
        let key = removalKey(host: r.host, path: r.path)
        await worktreeRemovals.untilMoved(key)
        guard let now = pendingRemoval(id), now.keptReason == nil || now.stage == .removing, !cancelledRemovals.contains(id) else { return false }
        worktreeRemovals.startMoving(key)
        defer { worktreeRemovals.doneMoving(key) }
        /// The folder in its place again; false — it can't be (then its row points to where it is) or the host is away.
        func putBack() async -> Bool {
            do { try await renameFolder(r.movedAside, to: r.realPath, runner: runner) } catch {
                if await !away() { keep(id, error.localizedDescription, retry: true, aside: true) }
                return false
            }
            perform { s in
                guard let i = s.pendingRemovals.firstIndex(where: { $0.id == id }) else { return }
                s.pendingRemovals[i].keptAside = nil
                s.pendingRemovals[i].stage = .waiting
                // Asked back while it was aside: as `claimRemovals` leaves the others.
                if cancelledRemovals.contains(id) { s.pendingRemovals[i].keptReason = L10n.keptRestoreFailed }
            }
            if cancelledRemovals.contains(id) { saveNow() }
            return true
        }
        do {
            if try await isDirectory(r.movedAside, runner: runner) {
                // Moved, and git's record is still there: a quit came before the last look, or the folder could not go back then
                // and its row led the user into it. In its place first, then every check again.
                if try await git.pendingMark(movedTo: r.movedAside) == id {
                    guard await putBack() else { return false }
                } else if now.stage != .looked {
                    // Nobody looked at it since the move, and git no longer knows it (`worktree prune`): not Hangar's to delete.
                    keep(id, L10n.keptNoMark, retry: false, aside: true)
                    return false
                }
            }
            if let reason = pendingRemoval(id)?.keptReason {
                keep(id, reason, retry: false)
                return false
            }
            if try await !isDirectory(r.movedAside, runner: runner) {
                guard try await isDirectory(r.realPath, runner: runner) else {
                    try await forgetMissing(r.realPath, git: git, mark: id, unlock: r.lockAgreed)
                    let finish = afterRemoval.removeValue(forKey: id)
                    dropRemoval(id)
                    await finish?()
                    return true
                }
                // Moved and wiped before a crash, and the path is in use again: not the folder this record is about.
                if now.stage != .waiting, try await git.pendingMark(path: r.realPath) != id {
                    dropRemoval(id)
                    return false
                }
                if let reason = try await stoppable([id], { try await self.reasonToKeep(r, git: git, runner: runner) }) {
                    keep(id, reason, retry: false)
                    return false
                }
                guard !claimed(r) else { return false }
                perform { s in s.pendingRemovals.firstIndex { $0.id == id }.map { s.pendingRemovals[$0].stage = .removing } }
                try saveState()
                try await moveWorktreeAside(r.realPath, to: r.movedAside, git: git, runner: runner)
                // Nobody finds the folder by its path any more: what was written up to the move shows now.
                let late: String?
                do {
                    late = try await stoppable([id]) { try await self.changed(r, git: git, movedTo: r.movedAside) }
                } catch {
                    guard await putBack() else { return false }
                    throw error
                }
                // The saved refusal counts too: a restore that failed has ended its claim by now.
                if late != nil || cancelledRemovals.contains(id) || pendingRemoval(id)?.keptReason != nil || !openSessions(at: [r.path, r.realPath], host: r.host, deeper: true).isEmpty {
                    if await putBack(), !claimed(r), let late { keep(id, late, retry: false) }
                    return false
                }
                perform { s in s.pendingRemovals.firstIndex { $0.id == id }.map { s.pendingRemovals[$0].stage = .looked } }
                do { try saveState() } catch {
                    guard await putBack() else { return false }
                    throw error
                }
            }
            do { try await git.forgetWorktree(path: r.realPath, mark: id, unlock: r.lockAgreed) } catch {
                // git keeps its record: the folder goes back to it, nothing is half removed.
                guard await putBack() else { return false }
                throw error
            }
        } catch {
            if cancelledRemovals.contains(id) { return false }
            if await away() { return false }
            keep(id, error.localizedDescription, retry: true)
            return false
        }
        let finish = afterRemoval.removeValue(forKey: id)
        Task { await deleteMovedAside(r, runner: runner) }
        await finish?()
        return true
    }

    /// An open chat works in the folder (it is the chat's then), or a restore of its own chat waits for this one to end.
    private func claimed(_ r: PendingRemoval) -> Bool {
        if !openSessions(at: [r.path, r.realPath], host: r.host, deeper: true).isEmpty {
            dropRemoval(r.id)
            return true
        }
        return cancelledRemovals.contains(r.id) || pendingRemoval(r.id)?.keptReason != nil
    }

    /// nil: this very copy, unchanged since the user agreed. The commits no ref holds are saved on the way.
    private func reasonToKeep(_ r: PendingRemoval, git: Git, runner: Runner) async throws -> String? {
        guard try await linkedWorktree(r.realPath, mainFolder: r.mainFolder, runner: runner) == r.realPath else { return L10n.keptNotACopy }
        guard try await git.pendingMark(path: r.realPath) == r.id else { return L10n.keptNoMark }
        guard try await git.copyFingerprint(path: r.realPath) == r.fingerprint else { return try await changed(r, git: git) ?? L10n.keptChanged }
        if let commit = try await git.copyRisks(path: r.realPath).looseCommit { try await git.saveCommit(commit) }
        return try await changed(r, git: git)
    }

    private func changed(_ r: PendingRemoval, git: Git, movedTo aside: String? = nil) async throws -> String? {
        guard let what = try await git.changedSinceMark(path: r.realPath, movedTo: aside) else { return nil }
        return what.hasPrefix("./") ? L10n.keptChangedFile((what as NSString).lastPathComponent) : L10n.keptChanged
    }

    /// The folder stays; the row says why until the user closes it or restores the chat.
    /// `aside`: it could not even be put back, so it stays under the name it was moved to.
    func keep(_ id: UUID, _ reason: String, retry: Bool, aside: Bool = false) {
        perform { s in
            guard let i = s.pendingRemovals.firstIndex(where: { $0.id == id }) else { return }
            s.pendingRemovals[i].stage = .waiting
            s.pendingRemovals[i].keptReason = reason
            s.pendingRemovals[i].canRetry = retry
            s.pendingRemovals[i].keptAside = aside ? true : nil
        }
        if let r = pendingRemoval(id) { showKept(r, reason) }
    }

    private func showKept(_ r: PendingRemoval, _ reason: String) {
        let retry: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            worktreeRemovals.finish(r.id)
            perform { s in s.pendingRemovals.firstIndex { $0.id == r.id }.map { s.pendingRemovals[$0].keptReason = nil } }
            Task { await self.runRemoval(r.id) }
        }
        worktreeRemovals.keep(r.id, name: r.name, path: r.folder, local: r.host == nil, reason: reason, retry: r.canRetry ? retry : nil) { [weak self] in
            self?.dropRemoval(r.id)
        }
    }

    /// The record goes once the folder is deleted: until then a launch finishes the job.
    private func deleteMovedAside(_ r: PendingRemoval, runner: Runner) async {
        let item = worktreeRemovals.begin(name: r.name, path: r.movedAside, local: runner.isLocal)
        await deleteTombstoneTracked(r.movedAside, item: item, runner: runner) { [weak self] in self?.dropRemoval(r.id) }
    }
}
