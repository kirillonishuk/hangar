import Exec
import Foundation
import Git
import Workspace

/// «Удалить навсегда» of a closed chat (HD-192) with all around its sheet. The copy, if ticked, goes first and at once, by the
/// rules of any removal (HD-178); kept, the chat stays too, and the copy's row says why. Then the chat; only then `branch -d`
/// (an unmerged branch is kept and reported). Without the tick nothing of the copy is touched (HD-039/HD-042).
@MainActor final class ChatDeletion {
    private(set) var model: DeleteChatModel!
    private let ctx: ActionContext
    private let task: HangarTask
    private let git: Git?
    private let runner: Runner
    /// Also when an earlier try took the copy and the chat stayed: its branch still goes with the chat.
    private var copyGone = false
    private var outcome: DeleteChatModel.End?
    private var copyError: String?

    /// nil: no such closed chat. `close` closes the sheet, then `finish` has the rest.
    init?(_ id: UUID, ctx: ActionContext, git: Git? = nil, close: @escaping @MainActor () -> Void) {
        let app = ctx.app
        guard let task = app.state.tasks.first(where: { $0.id == id && $0.archived }) else { return nil }
        let project = app.project(task.projectId)
        self.ctx = ctx
        self.task = task
        if let git { self.git = git } else { self.git = project.map { app.git(for: $0) } }
        runner = project.map { app.runner(for: $0) } ?? .local
        var own = false
        // A folder and branch another chat (open or closed) still uses stay: only the chat goes (HD-131).
        if case .worktree = task.mode, project != nil { own = app.state.worktreeSharers(of: task, openOnly: false).isEmpty }
        var remove: (@MainActor () async -> Bool)?
        if own { remove = { [weak self] in await self?.removeCopy() ?? false } }
        model = DeleteChatModel(app: app, task: task, removeCopy: remove) { [weak self] how in
            self?.outcome = how
            close()
        }
    }

    /// Once the sheet is gone.
    func finish() async {
        if let copyError { ctx.showError(L10n.worktreeRemoveFailed, copyError) }
        guard case .deleted(let withConversations) = outcome else { return }
        ctx.toast(withConversations ? L10n.chatDeletedWithConversations : L10n.chatDeleted)
        // The branch stays while another chat of the project keeps it (a closed one restores onto it).
        guard copyGone, let git, case .worktree(_, let branch, _) = task.mode, ctx.app.state.branchKeepers(of: task).isEmpty else { return }
        // Gone with the copy already: nothing was done on it (HD-205).
        if (try? await git.hasBranch(branch)) == false { return }
        do { try await git.deleteBranch(branch) } catch { ctx.showError(L10n.branchKept(branch), error.localizedDescription) }
    }

    private func removeCopy() async -> Bool {
        do { copyGone = try await copyGoes() || copyGone } catch { copyError = error.localizedDescription }
        return copyGone && copyError == nil
    }

    /// True only once the folder is given up (or was not there). Dirty or holding ignored files → asks; what was not in that
    /// question asks again (HD-154). A check that fails (host down, git error) throws: guessing "clean" or "missing" could
    /// lose files or orphan the copy.
    private func copyGoes() async throws -> Bool {
        let app = ctx.app
        guard let git, case .worktree(let path, _, _) = task.mode else { return false }
        let host = app.project(task.projectId)?.host
        /// CLI/MCP may have opened the chat, or another one in its copy, meanwhile.
        func stillOurs() -> Bool {
            app.state.tasks.contains { $0.id == task.id && $0.archived } && app.state.worktreeSharers(of: task, openOnly: false).isEmpty
        }
        // A removal of this folder under way: after it (then it is simply missing).
        await app.worktreeRemovals.untilMoved(removalKey(host: host, path: path))
        await app.revertProjectStatuslines(host: host, dirs: [StatuslineDir(path: path, name: task.name)])
        var shown: WorktreeCheck?
        while stillOurs() {
            // Checked before the mark: declined, everything stays as it was.
            let check = try await checkWorktree(path, git: git, runner: runner)
            let prepared = check.isCovered(by: shown)
                ? try await app.prepareRemoval(task, path: path, leaving: [task.id], accepted: shown, delay: 0, git: git, runner: runner) : .atRisk(check)
            switch prepared {
            case .missing:
                try await app.forgetMissing(path, git: git)
                return true
            case .atRisk(let check):
                guard await ctx.ask(L10n.deleteRiskTitle(task.name), check.text(header: L10n.riskGoesNow), L10n.deleteAnyway) else { return false }
                shown = check
            case .refused(let why):
                app.showRefused(task, path: path, local: runner.isLocal, why)
                return false
            case .ready(let removal):
                guard stillOurs() else {
                    try? await git.clearPendingMark(path: removal.realPath)
                    return false
                }
                do { try app.addRemovals([removal]) } catch {
                    try? await git.clearPendingMark(path: removal.realPath)
                    throw error
                }
                return await app.runRemoval(removal.id)
            }
        }
        return false
    }
}

/// `test -d` on the project's machine; 255 means ssh itself failed, not `test`.
func isDirectory(_ path: String, runner: Runner) async throws -> Bool {
    let probe = try await runner.run(["test", "-d", path], "/")
    guard probe.status != 255 else { throw DeletionCheckFailed(message: probe.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return probe.status == 0
}

private struct DeletionCheckFailed: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
