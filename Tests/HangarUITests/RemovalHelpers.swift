import Exec
import Git
@testable import HangarUI
import TestSupport

extension AppState {
    /// The end of every wait now (HD-178); true once the folders are deleted, false when one was kept.
    func wipeNow() async -> Bool {
        for r in state.pendingRemovals { await runRemoval(r.id) }
        guard state.pendingRemovals.allSatisfy({ $0.keptReason == nil }) else { return false }
        return await waitUntil { state.pendingRemovals.isEmpty && worktreeRemovals.items.isEmpty }
    }
}

/// Moves the copy aside, drops git's record of it and deletes it.
func wipeAside(_ path: String, git: Git, runner: Runner) async throws {
    let aside = path + ".hangar-removing"
    try await moveWorktreeAside(path, to: aside, git: git, runner: runner)
    try await git.forgetWorktree(path: path, unlock: true)
    try await deleteTombstone(aside, runner: runner)
}
