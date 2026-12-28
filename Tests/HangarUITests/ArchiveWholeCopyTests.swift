import Exec
import Foundation
import Testing
import Git
@testable import HangarUI
import Workspace
import TestSupport

/// HD-178: archiving asks once about everything it would lose, and «Отменить» brings the whole folder back.
@MainActor @Suite struct ArchiveWholeCopyTests {
    private final class Calls: @unchecked Sendable {
        var confirms: [(title: String, info: String)] = []
        var errors: [(String, String)] = []
    }

    /// Open worktree chat "x" (branch x, a claude tab) under `<repo>.worktrees/x`; `.env` is ignored on x.
    private func make(answer: Bool = true) async throws -> (TempRepo, AppState, UUID, String, Calls, ActionContext) {
        let t = try await TempRepo.offMain {
            let t = try TempRepo()
            try FileManager.default.createDirectory(atPath: t.worktrees, withIntermediateDirectories: true)
            let wt = t.worktrees + "/x"
            _ = try t.git("worktree", "add", "-q", "-b", "x", wt, "main", in: t.repo)
            try ".env\n".write(toFile: wt + "/.gitignore", atomically: true, encoding: .utf8)
            _ = try t.git("add", ".gitignore", in: wt)
            _ = try t.git("commit", "-q", "-m", "ignore", in: wt)
            return t
        }
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: t.repo)
        let id = s.addTask(projectId: p, name: "x", mode: .worktree(path: t.worktrees + "/x", branch: "x", base: "main"))
        _ = s.addTab(taskId: id, kind: .claude)
        let app = makeApp(t, s)
        let calls = Calls()
        var ctx = ActionContext(app: app)
        ctx.confirm = { m, i, _, then in calls.confirms.append((m, i)); if answer { then() } }
        ctx.showError = { calls.errors.append(($0, $1)) }
        return (t, app, id, t.worktrees + "/x", calls, ctx)
    }

    private func makeApp(_ t: TempRepo, _ s: WorkspaceState) -> AppState {
        let dir = URL(fileURLWithPath: t.root + "/state")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        return app
    }

    private func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }
    private func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }
    private func write(_ text: String, _ p: String) throws { try text.write(toFile: p, atomically: true, encoding: .utf8) }
    private func archived(_ app: AppState, _ id: UUID) -> Bool { app.state.tasks.first { $0.id == id }?.archived == true }
    private func git(_ t: TempRepo, _ args: String..., in dir: String) async throws -> String {
        let r = try await Runner.local.run(["git"] + args, dir)
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    @Test func undoBringsBackUntrackedAndIgnoredFiles() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        try write("edited", wt + "/a.txt")
        try write("new", wt + "/new.txt")
        try write("SECRET=1", wt + "/.env")
        await archiveTask(id, ctx: ctx)
        #expect(calls.confirms.count == 1)
        #expect(await waitUntil { archived(app, id) && app.archivingTasks.isEmpty })
        await restoreArchivedTask(id, ctx: ctx, reselect: true)
        #expect(!archived(app, id) && app.state.selectedTaskId == id)
        #expect(read(wt + "/a.txt") == "edited" && read(wt + "/new.txt") == "new" && read(wt + "/.env") == "SECRET=1")
        #expect(try await git(t, "symbolic-ref", "--short", "HEAD", in: wt) == "x")
        #expect(calls.errors.isEmpty)
    }

    @Test func leftoversGoWithoutWorktreeChatsInTheProject() async throws {
        let (t, _, _, _, _, _) = try await make()
        defer { t.cleanup() }
        var s = WorkspaceState()
        s.addProject(name: "app", path: t.repo)
        let app = makeApp(t, s), old = t.repo + ".worktrees/old.hangar-removing"
        try FileManager.default.createDirectory(atPath: old + "/half", withIntermediateDirectories: true)
        await app.sweepTombstones(host: nil)
        #expect(await waitUntil { !exists(old) && app.worktreeRemovals.items.isEmpty })
    }
}
