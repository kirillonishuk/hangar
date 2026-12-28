import Exec
import Foundation
import Git
import Workspace

/// «Удалить навсегда» for an archived task. Without `alsoWorktree` nothing on disk is touched (decisions HD-039/HD-042).
/// With it: dirty or holding ignored files → ask; the folder goes at once by the rules of any removal (HD-178), then the
/// task, then `branch -d` (an unmerged branch is kept and reported). `shown`: what the user agreed to lose; anything new
/// asks again (HD-154). `runner`: the project's machine — a remote worktree is checked on its server.
/// A check that fails (host down, git error) stops here: guessing "clean" or "missing" could lose files or orphan the worktree.
@MainActor func deleteTaskPermanently(_ id: UUID, alsoWorktree: Bool, ctx: ActionContext, git: Git, runner: Runner = .local,
                                      shown: WorktreeCheck? = nil) async {
    let app = ctx.app
    // After the question only while still archived: CLI/MCP may have restored it meanwhile.
    guard let task = app.state.tasks.first(where: { $0.id == id && (shown == nil || $0.archived) }) else { return }
    // A folder and branch another session (open or archived) still uses stay: only the task goes (HD-131).
    guard alsoWorktree, case .worktree(let path, let branch, _) = task.mode, app.state.worktreeSharers(of: task, openOnly: false).isEmpty else {
        app.perform { $0.deleteTask(id: id) }
        return
    }
    let host = app.project(task.projectId)?.host
    // A removal of this folder under way: after it (then it is simply missing).
    await app.worktreeRemovals.untilMoved(removalKey(host: host, path: path))
    await app.revertProjectStatuslines(host: host, dirs: [StatuslineDir(path: path, name: task.name)])
    let prepared: PreparedRemoval
    do {
        // Checked before the mark: declined, the removal an archive left waiting still finds its own.
        let check = try await checkWorktree(path, git: git, runner: runner)
        prepared = check.isCovered(by: shown)
            ? try await app.prepareRemoval(task, path: path, leaving: [id], accepted: shown, delay: 0, git: git, runner: runner) : .atRisk(check)
    } catch {
        ctx.showError(L10n.worktreeRemoveFailed, error.localizedDescription)
        return
    }
    switch prepared {
    case .missing:
        do { try await app.forgetMissing(path, git: git) } catch {
            ctx.showError(L10n.worktreeRemoveFailed, error.localizedDescription)
            return
        }
        await finishDeletion(task, branch: branch, ctx: ctx, git: git)
    case .atRisk(let check):
        guard case let .atRisk(dirty, ignored, _) = check else { return }
        // Cancel leaves everything as it was.
        ctx.confirm(worktreeRiskTitle(dirty: dirty), worktreeRiskInfo(ignored: ignored), L10n.deleteAnyway) {
            Task { await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: git, runner: runner, shown: check) }
        }
    case .refused(let why): app.showRefused(task, path: path, local: runner.isLocal, why)
    case .ready(let removal):
        guard app.state.tasks.contains(where: { $0.id == id && (shown == nil || $0.archived) }),
              app.state.worktreeSharers(of: task, openOnly: false).isEmpty else {
            try? await git.clearPendingMark(path: removal.realPath)
            return
        }
        do { try app.addRemoval(removal) } catch {
            try? await git.clearPendingMark(path: removal.realPath)
            ctx.showError(L10n.worktreeRemoveFailed, error.localizedDescription)
            return
        }
        // Kept instead: its row says why, and the chat stays.
        app.afterRemoval[removal.id] = { await finishDeletion(task, branch: branch, ctx: ctx, git: git) }
        await app.runRemoval(removal.id)
    }
}

/// The branch stays while another session of the project keeps it (an archived one restores onto it).
@MainActor private func finishDeletion(_ task: HangarTask, branch: String, ctx: ActionContext, git: Git) async {
    let keepers = ctx.app.state.branchKeepers(of: task)
    ctx.app.perform { $0.deleteTask(id: task.id) }
    guard keepers.isEmpty else { return }
    do {
        try await git.deleteBranch(branch)
    } catch {
        ctx.showError(L10n.branchKept(branch), error.localizedDescription)
    }
}

/// What removing a worktree folder would lose; shared by delete and archive (decision HD-057).
enum WorktreeCheck: Equatable {
    /// `changes`: `Git.dirtyFingerprint` — which uncommitted paths, and their content, the check saw.
    case missing, clean, atRisk(dirty: Bool, ignored: [String], changes: [String: String] = [:])

    /// Nothing here at risk beyond `accepted` (HD-154): becoming dirty, a new or further changed uncommitted path, or a new
    /// ignored path is not covered; the same or less is.
    func isCovered(by accepted: WorktreeCheck?) -> Bool {
        guard case let .atRisk(dirty, ignored, changes) = self else { return true }
        guard case let .atRisk(okDirty, okIgnored, okChanges)? = accepted else { return false }
        return (!dirty || okDirty) && Set(ignored).isSubset(of: okIgnored) && changes.allSatisfy { okChanges[$0.key] == $0.value }
    }
}

/// `runner`: the project's machine. Throws when the check itself fails (host down, git error).
/// Reinstallable folders and setup's identical copies of main-folder files are not at risk (`Git.ignoredAtRisk`).
func checkWorktree(_ path: String, git: Git, runner: Runner) async throws -> WorktreeCheck {
    guard try await isDirectory(path, runner: runner) else { return .missing }
    let changes = try await git.dirtyFingerprint(path: path)
    let dirty = !changes.isEmpty
    var ignored = try await git.ignoredFiles(path: path)
    if !ignored.isEmpty { ignored = try await git.ignoredAtRisk(ignored, worktree: path, top: try await git.toplevel()) }
    return dirty || !ignored.isEmpty ? .atRisk(dirty: dirty, ignored: ignored, changes: changes) : .clean
}

/// `test -d` on the project's machine; 255 means ssh itself failed, not `test`.
func isDirectory(_ path: String, runner: Runner) async throws -> Bool {
    let probe = try await runner.run(["test", "-d", path], "/")
    guard probe.status != 255 else { throw DeletionCheckFailed(message: probe.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return probe.status == 0
}

@MainActor func worktreeRiskTitle(dirty: Bool) -> String { dirty ? L10n.worktreeDirty : L10n.worktreeIgnored }

/// Up to 5 ignored names (`.env`, local databases), ones missing from the main folder first, so the user sees what goes.
@MainActor func worktreeRiskInfo(ignored: [String]) -> String {
    let shown = ignored.prefix(5).joined(separator: ", ") + (ignored.count > 5 ? ", …" : "")
    return ignored.isEmpty ? L10n.worktreeDirtyInfo : L10n.worktreeIgnoredInfo(shown)
}

private struct DeletionCheckFailed: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
