import AppKit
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
    private func leaf(_ app: AppState, _ id: UUID) throws -> UUID {
        try #require(app.state.tasks.first { $0.id == id }?.tabs.first?.root.leaves.first?.id)
    }
    private func git(_ t: TempRepo, _ args: String..., in dir: String) async throws -> String {
        let r = try await Runner.local.run(["git"] + args, dir)
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// HEAD detached with a commit no ref holds; returns it.
    private func detach(_ t: TempRepo, _ wt: String) async throws -> String {
        _ = try await t.git("checkout", "-q", "--detach", in: wt)
        try write("loose", wt + "/loose.txt")
        _ = try await t.git("add", "loose.txt", in: wt)
        _ = try await t.git("commit", "-q", "-m", "loose", in: wt)
        return try await git(t, "rev-parse", "HEAD", in: wt)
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

    /// «Отменить» after going to another tab: with nothing open there the chat's own tab comes back, its closed one too;
    /// a chat open there stays, and a toast says where the other one is (HD-184).
    @Test(arguments: ["empty tab", "closed tab", "open chat", "same tab"]) func undoFromAnotherTab(_ now: String) async throws {
        let (t, app, id, _, calls, ctx) = try await make()
        defer { t.cleanup() }
        var said: [String] = [], toast: ArchivedChats?, own = UUID(), other = UUID(), reading = UUID()
        app.showToast = { said.append($0) }
        app.perform { s in
            own = s.projects[0].id
            other = s.addProject(name: "other", path: t.root)
            reading = s.addTask(projectId: now == "same tab" ? own : other, name: "y")
        }
        app.select(taskId: id)
        var ctx1 = ctx
        ctx1.didArchive = { toast = $0 }
        await archiveTask(id, ctx: ctx1)
        try #require(await waitUntil { toast != nil && app.archivingTasks.isEmpty })
        if now == "closed tab" { app.perform { $0.hideTab(own) } }
        switch now {
        case "open chat", "same tab": app.select(taskId: reading)
        default:
            app.selectProject(other)
            app.perform { $0.select(taskId: nil) }
        }
        await undoArchive(try #require(toast), ctx: ctx1)
        #expect(!archived(app, id) && calls.errors.isEmpty)
        if ["open chat", "same tab"].contains(now) {
            #expect(app.state.selectedTaskId == reading)
            #expect(said == (now == "same tab" ? [] : [L10n.chatBack("x", in: "app")]))
        } else {
            #expect(app.state.selectedTaskId == id && app.state.selectedTab == .project(own) && app.project(own)?.tabHidden == false && said.isEmpty)
        }
    }

    @Test func workingAgentIsAskedAbout() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        app.signal(.hook(.prompt, session: nil, notificationType: nil), leaf: try leaf(app, id))
        await archiveTask(id, ctx: ctx)
        #expect(calls.confirms.count == 1)
        #expect(!archived(app, id) && exists(wt))
    }

    @Test func unsavedEditorFileIsAskedAbout() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        var editor = UUID()
        app.perform { s in
            _ = s.addTab(taskId: id, kind: .editor)
            editor = s.tasks.first { $0.id == id }!.tabs.last!.root.leaves[0].id
        }
        app.editorUnsaved = { $0 == editor ? [wt + "/a.txt"] : [] }
        await archiveTask(id, ctx: ctx)
        #expect(calls.confirms.count == 1 && calls.confirms.first?.info.contains("a.txt") == true)
        #expect(!archived(app, id) && exists(wt))
    }

    @Test func commitsHeldByNoRefAreAskedAbout() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        _ = try await detach(t, wt)
        await archiveTask(id, ctx: ctx)
        #expect(calls.confirms.count == 1)
        #expect(!archived(app, id) && exists(wt))
    }

    @Test func foreignLockIsAskedAbout() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        _ = try await t.git("worktree", "lock", "--reason", "on a usb disk", wt, in: t.repo)
        await archiveTask(id, ctx: ctx)
        #expect(calls.confirms.count == 1 && calls.confirms.first?.info.contains("on a usb disk") == true)
        #expect(!archived(app, id) && exists(wt))
        #expect(try await git(t, "worktree", "list", "--porcelain", in: t.repo).contains("locked on a usb disk"))
    }

    /// Every kind of loss is named in the one question; each is checked alone, by its own line.
    @Test(arguments: ["uncommitted", "ignored", "hidden", "loose", "submodule", "nested", "operation", "lock"]) func eachRiskIsNamed(kind: String) async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        var expected = ""
        switch kind {
        case "uncommitted":
            for n in 1...7 { try write("n", wt + "/new\(n).txt") }
            expected = L10n.riskUncommitted("new1.txt, new2.txt, new3.txt, new4.txt, new5.txt " + L10n.riskMore(2))
        case "ignored":
            try write("SECRET=1", wt + "/.env")
            expected = L10n.riskIgnored(".env")
        case "hidden":
            _ = try await t.git("update-index", "--skip-worktree", "a.txt", in: wt)
            try write("mine", wt + "/a.txt")
            expected = L10n.riskHidden("a.txt")
        case "loose": expected = L10n.riskSaved(Git.savedBranch(for: try await detach(t, wt)))
        case "submodule":
            let lib = t.root + "/lib"
            _ = try await t.git("init", "-q", "-b", "main", lib, in: t.root)
            try await t.commit(file: "l.txt", on: "main", in: lib)
            _ = try await t.git("submodule", "--quiet", "add", lib, "sub", in: wt)
            _ = try await t.git("commit", "-qm", "sub", in: wt)
            try write("stashed", wt + "/sub/l.txt")
            _ = try await t.git("stash", "-q", in: wt + "/sub")
            expected = L10n.riskSubmodules("sub")
        case "nested":
            _ = try await t.git("clone", "-q", t.origin, wt + "/clone", in: t.root)
            try write("n", wt + "/clone/n.txt")
            expected = L10n.riskNested("clone")
        case "operation":
            _ = try await t.git("bisect", "start", in: wt)
            expected = L10n.riskOperation("bisect")
        default:
            _ = try await t.git("worktree", "lock", wt, in: t.repo)
            expected = L10n.riskLockedNoReason
        }
        await archiveTask(id, ctx: ctx)
        #expect(calls.confirms.count == 1 && calls.confirms.first?.info.contains(expected) == true, "\(calls.confirms)")
        #expect(!archived(app, id) && exists(wt) && calls.errors.isEmpty)
    }

    /// Everything at once is still one question; agreed to, undo brings all of it back, the lock too.
    @Test func manyRisksOneQuestion() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        let sha = try await detach(t, wt)
        try write("n", wt + "/new.txt")
        try write("SECRET=1", wt + "/.env")
        _ = try await t.git("worktree", "lock", "--reason", "usb", wt, in: t.repo)
        app.signal(.hook(.prompt, session: nil, notificationType: nil), leaf: try leaf(app, id))
        await archiveTask(id, ctx: ctx)
        #expect(await waitUntil { archived(app, id) && app.archivingTasks.isEmpty })
        #expect(calls.confirms.count == 1)
        for part in ["new.txt", ".env", "usb", Git.savedBranch(for: sha), L10n.riskAgent("x")] {
            #expect(calls.confirms.first?.info.contains(part) == true, "\(part)")
        }
        await restoreArchivedTask(id, ctx: ctx)
        #expect(read(wt + "/new.txt") == "n" && read(wt + "/.env") == "SECRET=1")
        #expect(try await git(t, "rev-parse", "HEAD", in: wt) == sha)
        #expect(try await git(t, "worktree", "list", "--porcelain", in: t.repo).contains("locked usb"))
    }

    /// Something new after the answer: asked again, with all of it; nothing stopped meanwhile.
    @Test func newRiskAfterTheAnswerAsksAgain() async throws {
        let (t, app, id, wt, calls, ctx0) = try await make()
        defer { t.cleanup() }
        try write("SECRET=1", wt + "/.env")
        var ctx = ctx0
        ctx.confirm = { m, i, _, then in
            calls.confirms.append((m, i))
            guard calls.confirms.count == 1 else { return }
            try? "late".write(toFile: wt + "/late.txt", atomically: true, encoding: .utf8)
            then()
        }
        await archiveTask(id, ctx: ctx)
        #expect(await waitUntil { calls.confirms.count == 2 && app.archivingTasks.isEmpty })
        #expect(calls.confirms.last?.info.contains("late.txt") == true && calls.confirms.last?.info.contains(".env") == true)
        #expect(!archived(app, id) && app.state.pendingRemovals.isEmpty)
    }

    /// Written while the tabs stop, after the first check found nothing: the second one asks.
    @Test func fileWrittenWhileTheTabsStopIsAskedAbout() async throws {
        let (t, app, id, wt, _, _) = try await make()
        defer { t.cleanup() }
        app.didChange = { if self.archived(app, id), !self.exists(wt + "/late.txt") { try? self.write("late", wt + "/late.txt") } }
        guard case .atRisk(let risks) = await app.archiveRemovingWorktree(id, force: false) else { Issue.record("not asked"); return }
        #expect(risks.copies[wt]?.changes.keys.map { $0 } == ["late.txt"])
        #expect(!archived(app, id) && app.state.pendingRemovals.isEmpty && exists(wt + "/late.txt"))
        #expect(try await Git(repo: t.repo).pendingMark(path: wt) == nil)
    }

    /// A sub-chat made while the copy is checked was not asked about: nothing is archived.
    @Test func newSubChatDuringTheCheckStopsTheArchive() async throws {
        let (t, app, id, _, _, _) = try await make()
        defer { t.cleanup() }
        async let outcome = app.archiveRemovingWorktree(id, force: true)
        while app.archivingTasks.isEmpty { await Task.yield() }
        let child = try sub(app, id)
        #expect(await outcome == .failed(L10n.archiveChanged))
        #expect(!archived(app, id) && !archived(app, child) && app.state.pendingRemovals.isEmpty)
    }

    /// Text typed in an editor lives until the archive is certain: asked again (with the agent and the text named) or
    /// failed, it is still there.
    @Test(arguments: ["asked again", "not saved", "archived"]) func unsavedTextWaitsForTheOutcome(end: String) async throws {
        let (t, app, id, wt, calls, ctx0) = try await make()
        let state = t.root + "/state"
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: state); t.cleanup() }
        app.select(taskId: id)
        app.signal(.hook(.prompt, session: nil, notificationType: nil), leaf: try leaf(app, id))
        app.openInEditor(path: wt + "/a.txt", line: nil)
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let area = TerminalArea(app: app)
        defer { window.close() }
        area.frame = window.contentView!.bounds
        window.contentView!.addSubview(area)
        area.sync()
        let pane = try #require(area.shownEditor), leafId = pane.leafId
        #expect(await waitUntil { pane.session.files[wt + "/a.txt"]?.refused == false })
        await pane.session.handle(.changed(file: wt + "/a.txt", dirty: true))
        app.didChange = {
            area.sync()
            guard self.archived(app, id) else { return }
            if end == "asked again" { try? self.write("late", wt + "/late.txt") }
            if end == "not saved" { try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: state) }
        }
        var ctx = ctx0
        let toast = ArchiveUndo(schedule: { _, _ in })
        ctx.didArchive = { toast.finish($0) }
        ctx.archiving = { toast.announce($0) }
        ctx.didNotArchive = { toast.withdraw($0) }
        ctx.confirm = { m, i, _, then in calls.confirms.append((m, i)); if calls.confirms.count == 1 { then() } }
        await archiveTask(id, ctx: ctx)
        #expect(await waitUntil { app.archivingTasks.isEmpty && (calls.confirms.count == 2 || !calls.errors.isEmpty || archived(app, id)) })
        #expect((toast.taskId == id) == (end == "archived"))
        if end == "archived" {
            #expect(archived(app, id) && area.leafViews[leafId] == nil)
            return
        }
        #expect(!archived(app, id) && area.shownEditor === pane && pane.unsaved == [wt + "/a.txt"] && !pane.isHiddenOrHasHiddenAncestor)
        #expect(calls.confirms.count == (end == "asked again" ? 2 : 1) && calls.errors.count == (end == "asked again" ? 0 : 1))
        if end == "asked again" {
            try #require(calls.confirms.count == 2)
            for part in ["late.txt", L10n.riskUnsaved("a.txt"), L10n.riskAgent("x")] { #expect(calls.confirms[1].info.contains(part), "\(part)") }
        }
    }

    /// A clean submodule's ignored file is asked about, on archive and on «Удалить навсегда».
    @Test func ignoredFileInASubmoduleIsAskedAbout() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        let lib = t.root + "/lib"
        _ = try await t.git("init", "-q", "-b", "main", lib, in: t.root)
        try write(".env\nnode_modules/\n", lib + "/.gitignore")
        _ = try await t.git("add", "-A", in: lib)
        _ = try await t.git("commit", "-qm", "1", in: lib)
        _ = try await t.git("submodule", "--quiet", "add", lib, "sub", in: wt)
        _ = try await t.git("commit", "-qm", "sub", in: wt)
        try FileManager.default.createDirectory(atPath: wt + "/sub/node_modules", withIntermediateDirectories: true)
        try write("1", wt + "/sub/node_modules/x")
        #expect(try await checkWorktree(wt, git: Git(repo: t.repo), runner: .local).isClean)
        try write("SECRET=1", wt + "/sub/.env")
        await archiveTask(id, ctx: ctx)
        #expect(calls.confirms.count == 1 && calls.confirms.first?.info.contains(L10n.riskIgnored("sub/.env")) == true && !archived(app, id))
        app.archive(taskId: id)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx, git: Git(repo: t.repo))
        #expect(calls.confirms.count == 2 && calls.confirms.last?.info.contains(L10n.riskIgnored("sub/.env")) == true)
        #expect(read(wt + "/sub/.env") == "SECRET=1")
    }

    private func sub(_ app: AppState, _ parent: UUID) throws -> UUID {
        var made: UUID?
        app.perform { made = $0.addSubSession(parent: parent, name: "sub", kind: .claude)?.task }
        return try #require(made)
    }

    /// A sub-chat in its open parent's copy: the folder stays and is not asked about, its working agent is.
    @Test func subChatInTheParentsCopyAsksAboutItsAgentOnly() async throws {
        let (t, app, id, wt, calls, ctx) = try await make()
        defer { t.cleanup() }
        try write("n", wt + "/new.txt")
        let child = try sub(app, id)
        app.signal(.hook(.prompt, session: nil, notificationType: nil), leaf: try leaf(app, child))
        await archiveTask(child, ctx: ctx)
        #expect(await waitUntil { archived(app, child) })
        #expect(calls.confirms.map(\.info) == [L10n.riskAgent("sub")])
        #expect(!archived(app, id) && exists(wt + "/new.txt") && app.state.pendingRemovals.isEmpty)
    }

    /// The parent with a sub-chat in a copy of its own: one question for both, declined — both stay, agreed — both go.
    @Test func parentAndItsSubChatsAreOneQuestion() async throws {
        let (t, app, id, wt, calls, ctx) = try await make(answer: false)
        defer { t.cleanup() }
        let child = try sub(app, id), own = t.worktrees + "/child"
        _ = try await t.git("worktree", "add", "-q", "-b", "child", own, "main", in: t.repo)
        app.perform { s in
            for i in s.tasks.indices where s.tasks[i].id == child { s.tasks[i].mode = .worktree(path: own, branch: "child", base: "main") }
        }
        try write("mine", own + "/child.txt")
        app.signal(.hook(.prompt, session: nil, notificationType: nil), leaf: try leaf(app, child))
        await archiveTask(id, ctx: ctx)
        #expect(calls.confirms.count == 1)
        let info = try #require(calls.confirms.first?.info)
        #expect(info.contains(L10n.riskGoesLaterIn("sub")) && info.contains("child.txt") && info.contains(L10n.riskAgent("sub")))
        #expect(!archived(app, id) && !archived(app, child))
        var yes = ctx
        yes.confirm = { _, _, _, then in then() }
        await archiveTask(id, ctx: yes)
        #expect(await waitUntil { app.state.pendingRemovals.count == 2 })
        #expect(archived(app, id) && archived(app, child) && exists(own + "/child.txt") && exists(wt))
        #expect(await app.wipeNow() && !exists(own) && !exists(wt))
    }

    /// The parent and a sub-chat, each in its own copy with a file of its own, archived; what the toast then holds.
    private func archivedPair() async throws -> (t: TempRepo, app: AppState, id: UUID, child: UUID, wt: String, own: String, calls: Calls, ctx: ActionContext, toast: ArchivedChats) {
        let (t, app, id, wt, calls, ctx0) = try await make()
        let child = try sub(app, id), own = t.worktrees + "/child"
        _ = try await t.git("worktree", "add", "-q", "-b", "child", own, "main", in: t.repo)
        app.perform { s in
            for i in s.tasks.indices where s.tasks[i].id == child { s.tasks[i].mode = .worktree(path: own, branch: "child", base: "main") }
        }
        try write("mine", own + "/child.txt")
        try write("n", wt + "/new.txt")
        app.select(taskId: child)
        var ctx = ctx0, toast: ArchivedChats?
        ctx.didArchive = { toast = $0 }
        await archiveTask(id, ctx: ctx)
        #expect(await waitUntil { toast != nil && app.archivingTasks.isEmpty })
        return (t, app, id, child, wt, own, calls, ctx, try #require(toast))
    }

    /// «Отменить» brings back every chat that archive took, each into its whole folder, and the one that was on screen.
    @Test func undoBringsBackTheSubChatsToo() async throws {
        let x = try await archivedPair()
        defer { x.t.cleanup() }
        #expect(x.toast == ArchivedChats(ids: [x.id, x.child], selected: x.child) && x.app.state.pendingRemovals.count == 2)
        await undoArchive(x.toast, ctx: x.ctx)
        // On disk at once: a crash right after must not bring the wait back.
        guard case .loaded(let saved) = StateStore(directory: URL(fileURLWithPath: x.t.root + "/state")).load() else { Issue.record("no state"); return }
        #expect(saved.pendingRemovals.isEmpty)
        #expect(!archived(x.app, x.id) && !archived(x.app, x.child) && x.app.state.selectedTaskId == x.child)
        #expect(x.app.state.pendingRemovals.isEmpty && x.calls.errors.isEmpty)
        #expect(await x.app.wipeNow())
        #expect(read(x.own + "/child.txt") == "mine" && read(x.wt + "/new.txt") == "n")
    }

    /// One of them can't come back (its folder's mark can't be removed): named, the other is back, its folder is never wiped.
    @Test func undoNamesTheOneThatStays() async throws {
        let x = try await archivedPair()
        let dir = x.t.repo + "/.git/worktrees/child"
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir); x.t.cleanup() }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir)
        await undoArchive(x.toast, ctx: x.ctx)
        #expect(!archived(x.app, x.id) && archived(x.app, x.child))
        #expect(x.calls.errors.count == 1 && x.calls.errors.first?.0 == L10n.undoIncomplete && x.calls.errors.first?.1.hasPrefix("sub: ") == true)
        #expect(await !x.app.wipeNow())
        #expect(read(x.own + "/child.txt") == "mine" && x.app.state.pendingRemovals.first?.keptReason == L10n.keptRestoreFailed)
    }

    /// While one chat is being brought back, the other's time may come. Asked back, its folder is never wiped by itself again.
    @Test func undoHoldsTheOtherWaits() async throws {
        let x = try await archivedPair()
        defer { x.t.cleanup() }
        let r = try #require(x.app.state.pendingRemovals.first { $0.taskIds == [x.child] })
        let release = x.app.claimRemovals(of: x.toast.ids)
        #expect(await !x.app.runRemoval(r.id))
        release()
        #expect(await !x.app.runRemoval(r.id))
        #expect(exists(x.own + "/child.txt") && x.app.worktreeRemovals.visible.contains { $0.id == r.id && $0.failure == L10n.keptRestoreFailed })
    }

    /// Parent and sub-chat in copies of their own: one brought back says nothing about the other's folder, which goes in time.
    @Test(arguments: [false, true]) func restoreOfOneLeavesTheOthersWait(child: Bool) async throws {
        let x = try await archivedPair()
        defer { x.t.cleanup() }
        #expect(await x.app.restoreFromArchive(child ? x.child : x.id) == .restored)
        let left = try #require(x.app.state.pendingRemovals.first)
        #expect(x.app.state.pendingRemovals.count == 1 && left.taskIds == [child ? x.id : x.child] && left.keptReason == nil)
        #expect(x.app.worktreeRemovals.items.isEmpty)
        #expect(await x.app.runRemoval(left.id))
        #expect(exists(child ? x.own : x.wt) && !exists(child ? x.wt : x.own))
    }

    /// The toast of an archive that takes long: not back over another chat's, nor after «×»; it waits for the end to hide.
    @Test func toastOfALongArchive() {
        var hides: [DispatchWorkItem] = []
        let toast = ArchiveUndo(schedule: { hides.append($1) })
        let a = ArchivedChats(ids: [UUID()]), b = ArchivedChats(ids: [UUID()])
        toast.announce(a)
        #expect(toast.chats == a && hides.isEmpty)
        toast.finish(a)
        #expect(toast.chats == a && hides.count == 1)
        toast.announce(a)
        toast.finish(b)  // nothing to check: shown at the end only
        toast.finish(a)
        #expect(toast.chats == b)
        toast.announce(a)
        toast.dismiss()
        toast.finish(a)
        #expect(toast.chats == nil)
        toast.finish(a)
        #expect(toast.chats == a)
    }

    /// Hangar stops right after the first chat is back: the next launch wipes none of the others.
    @Test func quitInTheMiddleOfUndo() async throws {
        let x = try await archivedPair()
        defer { x.t.cleanup() }
        var saved: WorkspaceState?
        x.app.didChange = {
            guard saved == nil, !self.archived(x.app, x.id), self.archived(x.app, x.child),
                  case .loaded(let s) = StateStore(directory: URL(fileURLWithPath: x.t.root + "/state")).load() else { return }
            saved = s
        }
        await undoArchive(x.toast, ctx: x.ctx)
        let next = makeApp(x.t, try #require(saved))
        let r = try #require(next.state.pendingRemovals.first { $0.taskIds == [x.child] })
        // As the crash left it: the mark still there.
        try await Git(repo: x.t.repo).markPending(r.id, path: x.own)
        next.resumeRemovals(host: nil)
        #expect(await !next.runRemoval(r.id))
        #expect(read(x.own + "/child.txt") == "mine")
        #expect(next.worktreeRemovals.visible.map(\.failure).contains(L10n.keptRestoreFailed))
    }

    /// git in the copy hangs while `<root>/slow` is there; `<root>/asked` — it was asked, `<root>/waited` — someone let it finish.
    private func slowGit(_ t: TempRepo) async throws {
        try writeScript("""
        #!/bin/sh
        R=$(cat "$(dirname "$0")/root")
        [ -e "$R/slow" ] || exit 1
        : > "$R/asked"; sleep 30; : > "$R/waited"; exit 1
        """, to: t.root + "/hook")
        try write(t.root, t.root + "/root")
        _ = try await t.git("config", "core.fsmonitor", "'" + t.root + "/hook'", in: t.repo)
    }

    /// «Отменить» does not wait for a long check: the one at the end of the wait, or the archive's own after the answer.
    @Test(arguments: [false, true]) func undoStopsTheCheck(archiving: Bool) async throws {
        let (t, app, id, wt, calls, ctx0) = try await make()
        defer { t.cleanup() }
        try await slowGit(t)
        try write("n", wt + "/new.txt")
        app.select(taskId: id)
        var ctx = ctx0, toasts: [ArchivedChats] = []
        ctx.didArchive = { toasts.append($0) }
        ctx.archiving = { toasts.append($0); if archiving { try? self.write("", t.root + "/slow") } }
        await archiveTask(id, ctx: ctx)
        var wipe: Task<Bool, Never>?
        if !archiving {
            try #require(await waitUntil { toasts.count == 2 })
            try write("", t.root + "/slow")
            let r = try #require(app.state.pendingRemovals.first)
            wipe = Task { await app.runRemoval(r.id) }
        }
        try #require(await waitUntil { exists(t.root + "/asked") })
        #expect(toasts.first == ArchivedChats(ids: [id], selected: id) && archived(app, id))
        try FileManager.default.removeItem(atPath: t.root + "/slow")
        await undoArchive(try #require(toasts.first), ctx: ctx)
        #expect(!archived(app, id) && app.state.selectedTaskId == id)
        #expect(await waitUntil { app.archivingTasks.isEmpty && app.returningTasks.isEmpty && app.runningChecks.isEmpty })
        if let wipe { #expect(await !wipe.value) }
        #expect(!exists(t.root + "/waited") && calls.errors.isEmpty && calls.confirms.count == 1)
        #expect(app.state.pendingRemovals.isEmpty && app.worktreeRemovals.items.isEmpty && read(wt + "/new.txt") == "n")
        #expect(try await Git(repo: t.repo).pendingMark(path: wt) == nil)
        #expect(toasts.count == (archiving ? 1 : 2))
    }

    /// «Восстановить» in «История» is for that chat alone (HD-128).
    @Test func restoreFromHistoryBringsOneChat() async throws {
        let x = try await archivedPair()
        defer { x.t.cleanup() }
        await restoreArchivedTask(x.id, ctx: x.ctx)
        #expect(!archived(x.app, x.id) && archived(x.app, x.child) && x.app.state.pendingRemovals.map(\.taskIds) == [[x.child]])
    }

    /// A chat in the project folder and one without a project: agent and text only.
    @Test(arguments: [false, true]) func chatsWithoutACopyAskToo(free: Bool) async throws {
        let (t, app, _, _, calls, ctx) = try await make()
        defer { t.cleanup() }
        try write("n", t.repo + "/new.txt")
        let project = app.state.projects[0].id
        app.perform { s in
            if free { _ = s.addFreeChatTask(name: "chat", autoNamed: false) } else { _ = s.addTask(projectId: project, name: "chat") }
        }
        let id = try #require(app.state.tasks.first { $0.name == "chat" }?.id)
        app.perform { s in if s.tasks.first(where: { $0.id == id })?.tabs.isEmpty == true { _ = s.addTab(taskId: id, kind: .claude) } }
        app.signal(.hook(.prompt, session: nil, notificationType: nil), leaf: try leaf(app, id))
        app.diffUnsavedPath = { $0 == id ? "/repo/b.txt" : nil }
        await archiveTask(id, ctx: ctx)
        #expect(await waitUntil { archived(app, id) })
        #expect(calls.confirms.map(\.info) == [L10n.riskUnsaved("b.txt") + "\n\n" + L10n.riskAgent("chat")])
        #expect(exists(t.repo + "/new.txt"))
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
