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
    case refused(KeptReason)
    /// Marked; to be recorded with `addRemovals`.
    case ready(PendingRemoval)
}

enum CancelledRemoval: Equatable {
    case none, inTime, tooLate
    /// Git forgot the copy while it was moved aside: it can't be a copy again, the folder stays there, whole, with its row.
    case leftAside(String)
}

/// Where the folder of a removal is, by the disk alone.
private enum RemovalPlace {
    case inPlace
    /// Moved for the last look. `whole`: git still has its record, so it can go back.
    case aside(whole: Bool)
    /// Looked at and forgotten by git: being deleted.
    case givenUp
}

/// The wipe of a copy its chat left (HD-178): the folder waits in its place, then everything is checked again, and any
/// difference or failure leaves it where it is.
extension AppState {
    func pendingRemoval(_ id: UUID) -> PendingRemoval? { state.pendingRemovals.first { $0.id == id } }

    /// The removal of the folder at `path`, whatever way it is named (symlinks: this Mac only).
    func pendingRemoval(host: String?, path: String) -> PendingRemoval? {
        state.pendingRemoval(host: host, path: path) ?? (host == nil ? state.pendingRemoval(host: nil, path: realPath(path)) : nil)
    }

    /// The record is still a promise to the user: the folder waits, is kept with a row, or may yet come back. Only once it is
    /// given up is the record Hangar's own, there to finish the wipe, however often that fails.
    func isPromise(_ r: PendingRemoval) -> Bool { !givenUpRemovals.contains(r.id) }

    private func runner(host: String?) -> Runner { host.map(remote.runner) ?? .local }

    /// Marks the copy, then checks it: whatever changes afterwards shows against the mark at the end of the wait.
    func prepareRemoval(_ task: HangarTask, path: String, leaving: [UUID], accepted: WorktreeCheck?, delay: TimeInterval,
                        git: Git, runner: Runner) async throws -> PreparedRemoval {
        guard try await isDirectory(path, runner: runner) else { return .missing }
        guard let real = try await linkedWorktree(path, mainFolder: git.repo, runner: runner) else {
            return .refused(.notACopy)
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
            var removal = PendingRemoval(id: id, projectId: task.projectId, taskIds: leaving, name: task.name, host: project(task.projectId)?.host,
                                         path: path, realPath: real, mainFolder: git.repo, deadline: Date() + delay, fingerprint: fingerprint,
                                         lockAgreed: check.own.lock != nil)
            removal.branch = await branchToGo(of: task.id, path: path, check: check, real: real, runner: runner)
            return .ready(removal)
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
    func showRefused(_ task: HangarTask, path: String, local: Bool, _ why: KeptReason) {
        worktreeRemovals.keep(UUID(), name: task.name, path: path, local: local, reason: keptText(why, at: path), retry: nil) {}
    }

    /// Chats ask for their folders back. Saved at once, at every stage, before anything is tried: a folder that can still be put
    /// back is then never wiped, whatever happens next (a quit too). The check of one stops, one moved aside goes back. What is
    /// returned ends the claim: a folder whose chat could not come back stays, with a row saying so.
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
        if state.pendingRemovals.contains(where: { mine.contains($0.id) && $0.keptReason == nil }) {
            perform { s in
                for i in s.pendingRemovals.indices where mine.contains(s.pendingRemovals[i].id) && s.pendingRemovals[i].keptReason == nil {
                    s.pendingRemovals[i].refuse(.restoreFailed)
                }
            }
            saveNow()
        }
        // Their rows go until it is known how it ends: «Повторить» on one would take the request back.
        for id in claimed { worktreeRemovals.finish(id) }
        for id in chats + mine { runningChecks[id]?() }
        return { [weak self] in
            guard let self else { return }
            // An archive still under way must not take one that could not come back: it lets go of them itself.
            returningTasks.subtract(returning.subtracting(archivingTasks))
            cancelledRemovals.subtract(claimed)
            for r in state.pendingRemovals where claimed.contains(r.id) {
                if r.stage == .removing {
                    Task { await self.runRemoval(r.id) }  // returns the folder, or goes on deleting it: too late
                } else {
                    showKept(r.id)
                }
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

    /// Asks the machine; throws when it can't tell.
    private func place(_ r: PendingRemoval, git: Git, runner: Runner) async throws -> RemovalPlace {
        if try await isDirectory(r.tombstone, runner: runner) { return .givenUp }
        guard try await isDirectory(r.movedAside, runner: runner) else { return .inPlace }
        return .aside(whole: try await git.pendingMark(movedTo: r.movedAside) == r.id)
    }

    /// Git forgot the folder while it was aside: nobody deletes it, its row says where it is until «×».
    private func leaveAside(_ r: PendingRemoval, runner: Runner) async throws {
        try await putGitLinkAway(r.movedAside, runner: runner)
        keep(r.id, .forgotten, aside: true)
    }

    /// A chat of this folder opens again: its removal is called off, the mark first — without it nothing is ever wiped.
    /// `tooLate`: the folder is gone. Throws when the mark can't be removed (the caller keeps the folder then).
    func cancelRemoval(host: String?, path: String) async throws -> CancelledRemoval {
        guard let r = pendingRemoval(host: host, path: path) else { return .none }
        let runner = runner(host: host), git = Git(repo: r.mainFolder, runner: runner)
        switch try await place(r, git: git, runner: runner) {
        case .givenUp: return .tooLate  // its record finishes that
        case .aside(whole: false):
            try await leaveAside(r, runner: runner)
            return .leftAside(r.movedAside)
        case .aside(whole: true): try await renameFolder(r.movedAside, to: r.realPath, runner: runner)
        case .inPlace: break
        }
        guard try await isWorktree(r.realPath, runner: runner) else {
            if try await git.pendingMark(path: r.realPath) == r.id {
                try await forgetMissing(r.realPath, git: git, mark: r.id, unlock: r.lockAgreed)
            }
            dropRemoval(r.id)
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
    /// At launch the rows of every server too: one whose projects are gone is never connected again.
    func resumeRemovals(host: String?) {
        if host == nil {
            for r in state.pendingRemovals where r.host != nil && r.keptReason != nil { showKept(r.id) }
        }
        for task in state.tasks where task.halfCopy != nil && project(task.projectId)?.host == host { Task { await noteHalfCopy(task.id) } }
        for r in state.pendingRemovals where r.host == host {
            // One asked back goes to its place now if it can.
            if r.stage == .removing || (r.isAside && r.keptReason != nil) {
                Task { await runRemoval(r.id) }
            } else if r.isKept {
                showKept(r.id)
            } else {
                scheduleRemoval(r)
            }
        }
    }

    /// Checks the copy again and wipes it. True: the folder left its place; false: it is still there (kept, claimed by an
    /// open chat, or its host is away — then the next connect goes on).
    @discardableResult
    func runRemoval(_ id: UUID) async -> Bool {
        guard let r = pendingRemoval(id), !r.isKept || r.isAside, runningRemovals.insert(id).inserted else { return false }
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
        guard let now = pendingRemoval(id), !cancelledRemovals.contains(id) else { return false }
        worktreeRemovals.startMoving(key)
        defer { worktreeRemovals.doneMoving(key) }
        /// Brings a folder moved aside back to its place while git knows it; the others stay where they are.
        func settle() async throws -> RemovalPlace {
            let place = try await place(r, git: git, runner: runner)
            switch place {
            case .givenUp: return place
            case .aside(whole: false):
                try await leaveAside(r, runner: runner)
                return place
            case .aside(whole: true):
                do { try await renameFolder(r.movedAside, to: r.realPath, runner: runner) } catch {
                    if await !away() { keepFailed(id, error, aside: true) }
                    return place
                }
            case .inPlace: break
            }
            if pendingRemoval(id)?.isAside == true {
                perform { s in
                    guard let i = s.pendingRemovals.firstIndex(where: { $0.id == id }) else { return }
                    s.pendingRemovals[i].keptAside = nil
                    s.pendingRemovals[i].stage = .waiting
                }
            }
            return .inPlace
        }
        func inUse() -> Bool { !openSessions(at: [r.path, r.realPath], host: r.host, deeper: true).isEmpty }
        /// Nobody wants the folder: no open chat works in it, none asked for it back.
        func mayGo() -> Bool { pendingRemoval(id).map { !$0.isKept } == true && !inUse() }
        /// In its place and not wiped: an open chat's now, or its row says why (a restore under way tells that itself).
        func stay(_ why: KeptReason? = nil) {
            if inUse() { return dropRemoval(id) }
            guard !cancelledRemovals.contains(id), let kept = pendingRemoval(id) else { return }
            if kept.isKept { showKept(id) } else if let why { keep(id, why) }
        }
        do {
            switch try await settle() {
            case .aside: return false
            case .givenUp: break
            case .inPlace:
                if pendingRemoval(id)?.isKept == true { stay(); return false }
                guard try await isDirectory(r.realPath, runner: runner) else {
                    try await forgetMissing(r.realPath, git: git, mark: id, unlock: r.lockAgreed)
                    dropRemoval(id)
                    return true
                }
                // Moved and wiped before a crash, and the path is in use again: not the folder this record is about.
                if now.stage == .removing, try await git.pendingMark(path: r.realPath) != id {
                    dropRemoval(id)
                    return false
                }
                if let reason = try await stoppable([id], { try await self.reasonToKeep(r, git: git, runner: runner) }) {
                    keep(id, reason)
                    return false
                }
                guard mayGo() else { stay(); return false }
                do {
                    perform { s in s.pendingRemovals.firstIndex { $0.id == id }.map { s.pendingRemovals[$0].stage = .removing } }
                    try saveState()
                    try await moveWorktreeAside(r.realPath, to: r.movedAside, git: git, runner: runner)
                    // Nobody finds the folder by its path any more: what was written up to the move shows now.
                    let late = try await stoppable([id]) { try await self.changed(r, git: git, movedTo: r.movedAside) }
                    guard late == nil, mayGo() else {
                        if case .inPlace = try await settle() { stay(late) }
                        return false
                    }
                    try await git.giveUp(path: r.realPath, aside: r.movedAside, tombstone: r.tombstone, mark: id, unlock: r.lockAgreed)
                } catch {
                    switch try await settle() {
                    case .inPlace: throw error
                    case .aside: return false
                    case .givenUp: break
                    }
                }
            }
        } catch {
            if cancelledRemovals.contains(id) { return false }
            if await away() { return false }
            keepFailed(id, error, aside: pendingRemoval(id)?.isAside == true)
            return false
        }
        givenUpRemovals.insert(id)
        await deleteUnusedBranch(r, git: git)
        Task { await deleteGivenUp(r, runner: runner) }
        return true
    }

    /// The chats that had this copy, and the rest of those working in its repository.
    private func chats(of r: PendingRemoval) -> (own: [HangarTask], others: [HangarTask]) {
        let projects = Set(state.projects.filter { $0.host == r.host && ($0.id == r.projectId || $0.path == r.mainFolder) }.map(\.id))
        let keys = [worktreeKey(r.path), worktreeKey(r.realPath)]
        let all = state.tasks.filter { projects.contains($0.projectId) }
        func inCopy(_ t: HangarTask) -> Bool { if case .worktree(let path, _, _) = t.mode { keys.contains(worktreeKey(path)) } else { false } }
        return (all.filter(inCopy), all.filter { !inCopy($0) })
    }

    /// The branch Hangar made for the copy, while the copy is on it under that name and holds nothing uncommitted.
    private func branchToGo(of id: UUID, path: String, check: WorktreeCheck, real: String, runner: Runner) async -> MadeBranch? {
        guard let task = state.tasks.first(where: { $0.id == id }),
              let made = ([task] + state.worktreeSharers(of: task, openOnly: false)).compactMap(\.madeBranch).first, task.branch == made.name else { return nil }
        var own = check.own
        own.lock = nil  // agreed to, and no work
        guard check.changes.isEmpty, own == CopyRisks(), (try? await Git(repo: real, runner: runner).currentBranch()) == made.name else { return nil }
        return made
    }

    /// The copy is gone: its branch goes too if nothing was done on it (HD-205). Anything in doubt keeps it, without a word. The
    /// commit it was on is on disk first: a chat that comes back gets the branch again.
    private func deleteUnusedBranch(_ r: PendingRemoval, git: Git) async {
        guard let made = r.branch else { return }
        let (own, others) = chats(of: r)
        guard !others.contains(where: { if case .worktree(_, let branch, let base) = $0.mode { branch == made.name || base == made.name } else { false } }),
              !state.projects.contains(where: { $0.id == r.projectId && $0.lastBaseBranch == made.name }) else { return }
        let ids = own.filter { $0.branch == made.name }.map(\.id)
        do {
            guard let tip = try await git.unusedBranch(made.name, madeAt: made.commit, base: made.base),
                  // Noted before a quit: another commit under this name is somebody else's branch.
                  own.allSatisfy({ $0.branchTip == nil || $0.branchTip == tip }) else { return }
            perform { $0.setBranchTip(tip, taskIds: ids) }
            try saveState()
            try await git.deleteBranch(made.name, at: tip)
        } catch {
            uiLog.info("branch kept: \(error.localizedDescription, privacy: .public)")
            // Not when nobody can tell: the commit is what brings it back.
            if (try? await git.hasBranch(made.name)) == true {
                perform { $0.setBranchTip(nil, taskIds: ids) }
                saveNow()
            }
        }
    }

    /// Before the chat's copy is made again from its branch: one that went unused is back where it was. Its commit gone too, the
    /// restore says that the branch is.
    func bringBackBranch(_ branch: String, of id: UUID, git: Git) async throws {
        guard let task = state.tasks.first(where: { $0.id == id }), let tip = task.branchTip else { return }
        if try await !git.hasBranch(branch), try await !git.recreateBranch(branch, at: tip) { return }
        let ids = [id] + state.worktreeSharers(of: task, openOnly: false).map(\.id)
        perform { $0.setBranchTip(nil, taskIds: ids) }
    }

    /// nil: this very copy, unchanged since the user agreed. The commits no ref holds are saved on the way.
    private func reasonToKeep(_ r: PendingRemoval, git: Git, runner: Runner) async throws -> KeptReason? {
        guard try await linkedWorktree(r.realPath, mainFolder: r.mainFolder, runner: runner) == r.realPath else { return .notACopy }
        guard try await git.pendingMark(path: r.realPath) == r.id else { return .noMark }
        guard try await git.copyFingerprint(path: r.realPath) == r.fingerprint else { return try await changed(r, git: git) ?? .changed }
        if let commit = try await git.copyRisks(path: r.realPath).looseCommit { try await git.saveCommit(commit) }
        return try await changed(r, git: git)
    }

    private func changed(_ r: PendingRemoval, git: Git, movedTo aside: String? = nil) async throws -> KeptReason? {
        guard let what = try await git.changedSinceMark(path: r.realPath, movedTo: aside) else { return nil }
        return what.hasPrefix("./") ? .changedFile((what as NSString).lastPathComponent) : .changed
    }

    /// The folder stays for good; the row says why until the user closes it or restores the chat.
    /// `aside`: it stays under the name it was moved to.
    func keep(_ id: UUID, _ reason: KeptReason, aside: Bool = false) {
        rest(id, aside: aside) { $0.refuse(reason) }
    }

    /// The attempt failed: the folder stays until «Повторить». One refused before stays refused.
    func keepFailed(_ id: UUID, _ error: any Error, aside: Bool = false) {
        rest(id, aside: aside) { $0.failure = error.localizedDescription }
    }

    private func rest(_ id: UUID, aside: Bool, _ why: (inout PendingRemoval) -> Void) {
        perform { s in
            guard let i = s.pendingRemovals.firstIndex(where: { $0.id == id }) else { return }
            s.pendingRemovals[i].stage = .waiting
            s.pendingRemovals[i].keptAside = aside ? true : nil
            why(&s.pendingRemovals[i])
        }
        showKept(id)
    }

    func keptText(_ why: KeptReason, at path: String) -> String {
        switch why {
        case .declined: L10n.keptDeclined
        case .halfMade: L10n.keptHalfMade
        case .notACopy: L10n.keptNotACopy
        case .noMark: L10n.keptNoMark
        case .changed: L10n.keptChanged
        case .changedFile(let name): L10n.keptChangedFile(name)
        case .forgotten: L10n.keptForgotten(path)
        case .restoreFailed: L10n.keptRestoreFailed
        case .unknown(let text): text
        }
    }

    /// The rows on screen in the language chosen now.
    func rewordKept() { for item in worktreeRemovals.items where pendingRemoval(item.id)?.isKept == true { showKept(item.id) } }

    /// The row about a kept folder, by its record now; its buttons too act on the record as it is when they are clicked.
    func showKept(_ id: UUID) {
        guard let r = pendingRemoval(id), let reason = r.keptReason.map({ keptText($0, at: r.movedAside) }) ?? r.failure else { return }
        let retry: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            worktreeRemovals.finish(id)
            perform { s in s.pendingRemovals.firstIndex { $0.id == id }.map { s.pendingRemovals[$0].failure = nil } }
            Task { await self.runRemoval(id) }
        }
        worktreeRemovals.keep(id, name: r.name, path: r.folder, local: r.host == nil, reason: reason,
                              retry: r.keptReason == nil ? retry : nil) { [weak self] in
            guard let self, let r = pendingRemoval(id) else { return }
            guard r.isAside else { return dropRemoval(id) }
            // The user's folder from here on, and a new copy may take over the git record it names.
            let runner = runner(host: r.host)
            Task {
                try? await putGitLinkAway(r.movedAside, runner: runner)
                self.dropRemoval(id)
            }
        }
    }

    /// The record goes once the folder is deleted: until then a launch finishes the job.
    private func deleteGivenUp(_ r: PendingRemoval, runner: Runner) async {
        let item = worktreeRemovals.begin(name: r.name, path: r.tombstone, local: runner.isLocal)
        await deleteTombstoneTracked(r.tombstone, item: item, runner: runner) { [weak self] in self?.dropRemoval(r.id) }
    }
}
