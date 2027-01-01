import Foundation
import Git
import Testing
import TestSupport
@testable import HangarUI
import Workspace

/// A chat's branch goes with its copy when nothing was done on it, and comes back with the chat (HD-205).
@MainActor @Suite struct UnusedBranchUITests {
    @MainActor private struct World {
        let t: TempRepo, app: AppState, project: UUID, id: UUID
        var chat: HangarTask { app.state.tasks.first { $0.id == id }! }
        var copy: String { t.repo + ".worktrees/worktree-1" }
        var git: Git { Git(repo: t.repo) }
        var saved: HangarTask? {
            guard case .loaded(let s) = StateStore(directory: URL(fileURLWithPath: t.root + "/state")).load() else { return nil }
            return s.tasks.first { $0.id == id }
        }
    }

    /// A chat in its new copy; `branch`: named by the user.
    private func make(branch: String? = nil, _ prepare: @escaping @Sendable (TempRepo) throws -> Void = { _ in }) async throws -> World {
        let t = try await TempRepo.offMain {
            let t = try TempRepo()
            try prepare(t)
            return t
        }
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: t.repo)
        let dir = URL(fileURLWithPath: t.root + "/state")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        app.removalTimer = { _, _ in }
        let made = try await app.worktreeMode(app.project(p)!, base: nil, branch: branch).get()
        let id = app.createTask(projectId: p, name: "x", firstMessage: "", mode: made.0, made: made.made).task
        return World(t: t, app: app, project: p, id: id)
    }

    /// Archived, and the two minutes are over.
    private func leave(_ w: World, force: Bool = false) async throws {
        #expect(await w.app.archiveRemovingWorktree(w.id, force: force) == .archived(worktreeRemoved: true))
        let r = try #require(w.app.state.pendingRemovals.first)
        #expect(await w.app.runRemoval(r.id))
        #expect(!FileManager.default.fileExists(atPath: w.copy))
    }

    @Test func anUntouchedChatLeavesNothingAndComesBack() async throws {
        let w = try await make(); defer { w.t.cleanup() }
        let commit = try await w.t.git("rev-parse", "origin/main", in: w.t.repo)
        #expect(w.chat.madeBranch == MadeBranch(name: "worktree-1", commit: commit, base: "origin/main"))
        #expect(await w.app.archiveRemovingWorktree(w.id, force: false) == .archived(worktreeRemoved: true))
        #expect(try await w.git.hasBranch("worktree-1"))  // it waits with the folder
        #expect(await w.app.restoreFromArchive(w.id) == .restored)
        for _ in 1...2 {  // and once more after a restore
            try await leave(w)
            #expect(try await !w.git.hasBranch("worktree-1"))
            #expect(w.chat.branchTip == commit && w.saved?.branchTip == commit)
            #expect(await w.app.restoreFromArchive(w.id) == .restored)
            #expect(w.chat.branchTip == nil && !w.chat.archived)
            #expect(try await w.t.git("rev-parse", "HEAD", in: w.copy) == commit)
            #expect(try await w.t.git("symbolic-ref", "--short", "HEAD", in: w.copy) == "worktree-1")
        }
    }

    enum Kept: CaseIterable { case commit, renamed, uncommitted, otherChatFromIt, settingsBase, older, existing, typed, typedLikeOurs }

    @Test(arguments: Kept.allCases) func itStays(why: Kept) async throws {
        let typed: [Kept: String] = [.existing: "mine", .typed: "fix/map", .typedLikeOurs: "worktree-1"]
        let w = try await make(branch: typed[why]) { if why == .existing { try $0.git("branch", "mine", in: $0.repo) } }
        defer { w.t.cleanup() }
        var name = "worktree-1", force = false
        switch why {
        case .commit: let (t, copy) = (w.t, w.copy); try await onThread { Result { try t.commit(file: "w.txt", on: "worktree-1", in: copy) } }.get()
        case .renamed: name = "fix/map"; try await w.t.git("branch", "-m", name, in: w.copy)
        case .uncommitted: force = true; try "x".write(toFile: w.copy + "/new.txt", atomically: true, encoding: .utf8)
        case .otherChatFromIt: w.app.perform { _ = $0.addTask(projectId: w.project, name: "y", mode: .worktree(path: w.copy + "-y", branch: "y", base: "worktree-1")) }
        case .settingsBase: w.app.perform { $0.rememberBaseBranch(projectId: w.project, "worktree-1") }
        case .older: w.app.perform { $0.setMadeBranch(taskId: w.id, nil) }
        case .existing, .typed, .typedLikeOurs: name = try #require(typed[why]); #expect(w.chat.madeBranch == nil)
        }
        try await leave(w, force: force)
        #expect(try await w.git.hasBranch(name))
        #expect(w.chat.branchTip == nil && w.chat.branch == name)
    }

    /// A parent and its sub-chat had one copy: whichever comes back first brings the branch.
    @Test func aSharedCopy() async throws {
        let w = try await make(); defer { w.t.cleanup() }
        var sub: UUID?
        w.app.perform { sub = $0.addSubSession(parent: w.id, name: "sub", kind: .shell)?.task }
        let child = try #require(sub)
        try await leave(w)
        #expect(try await !w.git.hasBranch("worktree-1"))
        #expect(await w.app.restoreFromArchive(child) == .restored)
        #expect(try await w.git.hasBranch("worktree-1"))
        #expect(w.app.state.tasks.allSatisfy { $0.branchTip == nil })
    }

    /// The commit was pruned meanwhile: the restore says that the branch is gone.
    @Test func aPrunedCommitIsSaid() async throws {
        let w = try await make(); defer { w.t.cleanup() }
        try await leave(w)
        w.app.perform { $0.setBranchTip(String(repeating: "1", count: 40), taskIds: [w.id]) }
        #expect(await w.app.restoreFromArchive(w.id) == .branchMissing("worktree-1"))
        #expect(w.chat.archived)
    }

    /// Quit between the note on disk and the deletion: the launch finishes it, unless the name is another branch by now.
    @Test(arguments: [false, true]) func aQuitInBetween(another: Bool) async throws {
        let w = try await make(); defer { w.t.cleanup() }
        #expect(await w.app.archiveRemovingWorktree(w.id, force: false) == .archived(worktreeRemoved: true))
        let r = try #require(w.app.state.pendingRemovals.first), tip = try #require(w.chat.madeBranch?.commit)
        w.app.perform { $0.pendingRemovals[0].stage = .removing; $0.setBranchTip(another ? String(repeating: "1", count: 40) : tip, taskIds: [w.id]) }
        try FileManager.default.moveItem(atPath: r.realPath, toPath: r.movedAside)
        try await w.git.giveUp(path: r.realPath, aside: r.movedAside, tombstone: r.tombstone, mark: r.id, unlock: false)
        #expect(await w.app.runRemoval(r.id))
        #expect(try await w.git.hasBranch("worktree-1") == another)
    }

    /// «Удалить навсегда» with the copy: no second word about a branch that is gone already.
    @Test func deletedForGood() async throws {
        let w = try await make(); defer { w.t.cleanup() }
        w.app.perform { $0.archiveTask(id: w.id) }
        var errors: [String] = []
        var ctx = ActionContext(app: w.app)
        ctx.showError = { errors.append($0 + $1) }
        await deleteTaskPermanently(w.id, alsoWorktree: true, ctx: ctx, git: w.git)
        #expect(w.app.state.tasks.isEmpty && errors.isEmpty)
        #expect(try await !w.git.hasBranch("worktree-1"))
    }
}
