import Foundation
import Testing
import Git
@testable import HangarUI
import Workspace
import TestSupport

/// «Удалить навсегда» as the window runs it, the sheet answered at once: `alsoWorktree` ticks the copy, the question about what
/// it holds goes to `ctx.confirm`, which answers within the call.
@MainActor func deleteTaskPermanently(_ id: UUID, alsoWorktree: Bool, ctx: ActionContext, git: Git? = nil) async {
    var ctx = ctx
    let confirm = ctx.confirm
    ctx.ask = { message, info, button in
        var yes = false
        confirm(message, info, button) { yes = true }
        return yes
    }
    var closed = false
    guard let deletion = ChatDeletion(id, ctx: ctx, git: git, close: { closed = true }), let model = deletion.model else { return }
    model.start()
    _ = await waitUntil { !model.isChecking }
    if model.canDelete {
        model.copyTicked = alsoWorktree && model.offersCopy
        await model.delete()
    } else {
        model.cancel()  // refused: «OK»
    }
    #expect(closed)
    await deletion.finish()
}

@MainActor @Suite struct TaskDeletionTests {
    private final class Calls: @unchecked Sendable {
        var confirms: [String] = []
        var infos: [String] = []
        var errors: [(String, String)] = []
    }

    /// Archived worktree task "x" on branch x with a real worktree under `<repo>.worktrees/x`.
    private func make(answer: Bool = true) async throws -> (TempRepo, AppState, UUID, String, Calls, ActionContext) {
        let t = try await TempRepo.offMain {
            let t = try TempRepo()
            try FileManager.default.createDirectory(atPath: t.worktrees, withIntermediateDirectories: true)
            try t.git("worktree", "add", "-q", "-b", "x", t.worktrees + "/x", "main", in: t.repo)
            return t
        }
        let wt = t.worktrees + "/x"
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: t.repo)
        let id = s.addTask(projectId: p, name: "x", mode: .worktree(path: wt, branch: "x", base: "main"))
        s.archiveTask(id: id)
        let dir = URL(fileURLWithPath: t.root + "/state")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        let calls = Calls()
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, i, _, then in calls.confirms.append(m); calls.infos.append(i); if answer { then() } }
        ctx.showError = { calls.errors.append(($0, $1)) }
        return (t, app, id, wt, calls, ctx)
    }

    private func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }

    @Test func withoutCheckboxKeepsWorktreeAndBranch() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        await deleteTaskPermanently(id, alsoWorktree: false, ctx: ctx, git: Git(repo: t.repo))
        #expect(!app.state.tasks.contains { $0.id == id })
        #expect(exists(wt))
        #expect(try await t.git("branch", "--list", "x", in: t.repo) != "")
        #expect(calls.confirms.isEmpty && calls.errors.isEmpty)
    }

    /// A worktree and branch another session still uses (a sub-chat in its parent's, HD-131) are never deleted with one of them.
    @Test func sharedWorktreeAndBranchStay() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        var sub: UUID?
        app.perform { sub = $0.addSubSession(parent: id, name: "sub", kind: .shell)?.task }
        let other = try #require(sub)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(!app.state.tasks.contains { $0.id == id })
        #expect(exists(wt) && app.state.tasks.contains { $0.id == other })
        #expect(try await t.git("branch", "--list", "x", in: t.repo) != "")
        #expect(calls.confirms.isEmpty && calls.errors.isEmpty)
    }

    @Test func cleanWorktreeAndMergedBranchRemoved() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(!app.state.tasks.contains { $0.id == id })
        #expect(!exists(wt))
        #expect(try await t.git("branch", "--list", "x", in: t.repo) == "")
        #expect(calls.confirms.isEmpty && calls.errors.isEmpty)
    }

    /// A task whose worktree path is the main checkout: delete refuses, nothing is moved, the task stays.
    @Test func mainCheckoutIsNeverRemoved() async throws {
        let (t, app, _, _, calls, ctx) = try await make()
        defer { t.cleanup() }
        let pid = app.state.projects[0].id
        var bad = UUID()
        app.perform { bad = $0.addTask(projectId: pid, name: "bad", mode: .worktree(path: t.repo, branch: "main", base: "main")); $0.archiveTask(id: bad) }
        await deleteTaskPermanently(bad, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        // The removal's own row says why, with «Повторить» (HD-132); no alert on top.
        #expect(calls.errors.isEmpty && app.worktreeRemovals.items.count == 1 && app.worktreeRemovals.items[0].failure != nil)
        #expect(app.state.tasks.contains { $0.id == bad })
        #expect(exists(t.repo + "/a.txt") && exists(t.repo + "/.git") && !exists(t.repo + ".hangar-removing"))
    }

    @Test func dirtyAsksThenForces() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: true)
        defer { t.cleanup() }
        try "u".write(toFile: wt + "/untracked.txt", atomically: true, encoding: .utf8)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(calls.confirms == [L10n.deleteRiskTitle("x")])
        // The forced removal runs in a Task started by the confirm callback.
        _ = await waitUntil { !app.state.tasks.contains { $0.id == id } }
        #expect(!exists(wt) && !app.state.tasks.contains { $0.id == id })
    }

    /// HD-154: «Удалить всё равно» deletes only what the question listed. A file written while it was open asks again;
    /// a session restored meanwhile (CLI/MCP) keeps its folder.
    @Test func forcedDeleteRechecksAfterTheDialog() async throws {
        let (t, app, id, wt, calls, ctx0) = try await make(answer: false)
        defer { t.cleanup() }
        try "u".write(toFile: wt + "/untracked.txt", atomically: true, encoding: .utf8)
        var ctx = ctx0
        ctx.confirm = { m, _, _, then in
            calls.confirms.append(m)
            guard calls.confirms.count == 1 else { return }  // the second question: declined
            try? "agent".write(toFile: wt + "/untracked.txt", atomically: true, encoding: .utf8)
            then()
        }
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(await waitUntil { calls.confirms.count == 2 })
        #expect(exists(wt + "/untracked.txt") && app.state.tasks.contains { $0.id == id })

        var restoring = ctx0
        restoring.confirm = { _, _, _, then in app.perform { $0.restoreTask(id: id) }; then() }
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: restoring, git: Git(repo: t.repo))
        for _ in 0..<50 { await Task.yield() }
        #expect(exists(wt + "/untracked.txt") && app.state.tasks.contains { $0.id == id && !$0.archived })
    }

    @Test func dirtyDeclinedChangesNothing() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        try "u".write(toFile: wt + "/untracked.txt", atomically: true, encoding: .utf8)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(calls.confirms == [L10n.deleteRiskTitle("x")])
        #expect(exists(wt) && app.state.tasks.contains { $0.id == id })
        #expect(try await t.git("branch", "--list", "x", in: t.repo) != "")
    }

    /// `.env`-style file: ignored, so `status --porcelain` is clean but `worktree remove` would delete it silently.
    private func addIgnored(_ t: TempRepo, _ wt: String) async throws {
        try ".env\n".write(toFile: t.repo + "/.gitignore", atomically: true, encoding: .utf8)
        try await t.git("add", ".gitignore", in: t.repo)
        try await t.git("commit", "-q", "-m", "ignore", in: t.repo)
        try await t.git("merge", "-q", "main", in: wt)
        try "secret".write(toFile: wt + "/.env", atomically: true, encoding: .utf8)
    }

    @Test func ignoredOnlyAsksThenForces() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: true)
        defer { t.cleanup() }
        try await addIgnored(t, wt)
        #expect(try await Git(repo: t.repo).isDirty(path: wt) == false)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(calls.confirms == [L10n.deleteRiskTitle("x")])
        #expect(calls.infos.first?.contains(".env") == true)
        _ = await waitUntil { !app.state.tasks.contains { $0.id == id } }
        #expect(!exists(wt) && !app.state.tasks.contains { $0.id == id })
    }

    @Test func ignoredDeclinedChangesNothing() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        try await addIgnored(t, wt)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(calls.confirms == [L10n.deleteRiskTitle("x")])
        #expect(exists(wt + "/.env") && app.state.tasks.contains { $0.id == id })
        #expect(try await t.git("branch", "--list", "x", in: t.repo) != "")
    }

    /// The branch goes only with the chat: here the chat's own removal fails after the copy is gone.
    @Test func branchWaitsForTheChat() async throws {
        let (t, app, id, wt, _, ctx) = try await make()
        defer { t.cleanup() }
        var closed = 0
        guard let deletion = ChatDeletion(id, ctx: ctx, git: Git(repo: t.repo), close: { closed += 1 }) else { Issue.record("no chat"); return }
        deletion.model.start()
        #expect(await waitUntil { deletion.model.canDelete })
        deletion.model.copyTicked = true
        app.removalStep = { step in if step == .state { throw CocoaError(.fileWriteOutOfSpace) } }
        await deletion.model.delete()
        guard case .failed(let text, _) = deletion.model.phase else { Issue.record("deleted"); return }
        #expect(text.contains(L10n.deleteCopyGone) && closed == 0 && !exists(wt))
        deletion.model.cancel()
        await deletion.finish()
        #expect(app.state.tasks.contains { $0.id == id })
        #expect(try await t.git("branch", "--list", "x", in: t.repo) != "")
        // Again: the folder is simply missing by now, and the branch goes too.
        app.removalStep = { _ in }
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(!app.state.tasks.contains { $0.id == id })
        #expect(try await t.git("branch", "--list", "x", in: t.repo) == "")
    }

    @Test func toastSaysWhatWentAndASharedCopyIsNotOffered() async throws {
        let (t, app, id, _, _, ctx0) = try await make()
        defer { t.cleanup() }
        var toasts: [String] = [], ctx = ctx0
        ctx.toast = { toasts.append($0) }
        app.perform { s in _ = s.addSubSession(parent: id, name: "sub", kind: .shell) }
        #expect(ChatDeletion(id, ctx: ctx, close: {})?.model.offersCopy == false)
        await deleteTaskPermanently(id, alsoWorktree: false, ctx: ctx, git: Git(repo: t.repo))
        #expect(toasts == [L10n.chatDeleted])
        #expect(ChatDeletion(id, ctx: ctx, close: {}) == nil)
    }

    @Test func unmergedBranchIsKept() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        try await t.commit(file: "b.txt", on: "x", in: wt)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(!app.state.tasks.contains { $0.id == id } && !exists(wt))
        #expect(try await t.git("branch", "--list", "x", in: t.repo) != "")
        #expect(calls.errors.map(\.0) == [L10n.branchKept("x")])
    }

    @Test func missingWorktreeFolderIsPruned() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        try FileManager.default.removeItem(atPath: wt)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(!app.state.tasks.contains { $0.id == id })
        #expect(!(try await t.git("worktree", "list", in: t.repo)).contains("/x"))
        #expect(try await t.git("branch", "--list", "x", in: t.repo) == "")
        #expect(calls.errors.isEmpty && calls.confirms.isEmpty)
    }

    @Test func archiveAndRemoveProjectKeepWorktree() async throws {
        let (t, app, id, wt, _, _) = try await make()
        defer { t.cleanup() }
        app.restore(taskId: id)
        app.archive(taskId: id)
        let project = app.state.projects[0].id
        app.perform { $0.removeProject(id: project) }
        #expect(exists(wt))
        #expect(try await t.git("branch", "--list", "x", in: t.repo) != "")
    }

    /// A locked worktree goes with its branch (HD-132: unlocked first, no stale registration blocks `branch -d`); a branch
    /// another session keeps for its restore stays.
    @Test func lockedWorktreeGoesBranchKeptForAnotherSession() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        _ = try await t.git("worktree", "lock", wt, in: t.repo)
        let pid = app.state.projects[0].id
        var other = UUID()
        app.perform { s in
            other = s.addTask(projectId: pid, name: "y", mode: .worktree(path: t.worktrees + "/y", branch: "x", base: "main"))
            s.archiveTask(id: other)
        }
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(calls.confirms == [L10n.deleteRiskTitle("x")] && calls.infos == [L10n.riskLockedNoReason])  // someone's lock: asked
        #expect(await waitUntil { !app.state.tasks.contains { $0.id == id } && !exists(wt) })
        #expect(try await !t.git("worktree", "list", in: t.repo).contains("/x "))
        #expect(try await t.git("branch", "--list", "x", in: t.repo) != "")
        #expect(calls.errors.isEmpty)
        app.perform { $0.deleteTask(id: other) }
    }
}
