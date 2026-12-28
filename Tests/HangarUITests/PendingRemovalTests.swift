import Exec
import Foundation
import Testing
import Git
@testable import HangarUI
import Workspace
import TestSupport

/// The two minutes between «В архив» and the wipe (HD-178), one test per failure row of the plan: at every point the
/// folder is either whole and the chat can come back, or gone with its branch kept.
@MainActor @Suite struct PendingRemovalTests {
    @MainActor private struct Setup {
        let t: TempRepo, app: AppState, id: UUID, wt: String
        var record: PendingRemoval? { app.state.pendingRemovals.first }
        var archived: Bool { app.state.tasks.first { $0.id == id }?.archived == true }
        var git: Git { Git(repo: t.repo) }
    }

    /// Open worktree chat "x" (branch x) under `<repo>.worktrees/x`; `.env`, `node_modules` are ignored on x, `.env` is
    /// there as in the main folder (so nothing is asked). Timers are collected, not run.
    private func make(archive: Bool = true) async throws -> Setup {
        let t = try await TempRepo.offMain {
            let t = try TempRepo(), wt = t.worktrees + "/x"
            try FileManager.default.createDirectory(atPath: t.worktrees, withIntermediateDirectories: true)
            _ = try t.git("worktree", "add", "-q", "-b", "x", wt, "main", in: t.repo)
            try ".env\nnode_modules/\n".write(toFile: wt + "/.gitignore", atomically: true, encoding: .utf8)
            _ = try t.git("add", ".gitignore", in: wt)
            _ = try t.git("commit", "-q", "-m", "ignore", in: wt)
            for dir in [t.repo, wt] { try "SECRET=1".write(toFile: dir + "/.env", atomically: true, encoding: .utf8) }
            return t
        }
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: t.repo)
        let id = s.addTask(projectId: p, name: "x", mode: .worktree(path: t.worktrees + "/x", branch: "x", base: "main"))
        let setup = Setup(t: t, app: makeApp(t, s), id: id, wt: t.worktrees + "/x")
        if archive { #expect(await setup.app.archiveRemovingWorktree(id, force: true) == .archived(worktreeRemoved: true)) }
        return setup
    }

    private func makeApp(_ t: TempRepo, _ s: WorkspaceState, dir: String = "/state") -> AppState {
        let dir = URL(fileURLWithPath: t.root + dir)
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        app.removalTimer = { _, _ in }
        return app
    }

    /// What the next launch reads from disk.
    private func relaunch(_ x: Setup) throws -> Setup {
        guard case .loaded(let state) = StateStore(directory: URL(fileURLWithPath: x.t.root + "/state")).load() else { throw CancellationError() }
        return Setup(t: x.t, app: makeApp(x.t, state), id: x.id, wt: x.wt)
    }

    /// Archives with a yes to everything, as the window's question does.
    private func archive(_ x: Setup) async {
        guard case .atRisk(let risks) = await x.app.archiveRemovingWorktree(x.id, force: false) else { return }
        #expect(await x.app.archiveRemovingWorktree(x.id, force: true, shown: risks) == .archived(worktreeRemoved: true))
    }

    private func chmod(_ mode: Int, _ path: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }
    private func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }
    private func write(_ text: String, _ p: String) throws { try text.write(toFile: p, atomically: true, encoding: .utf8) }
    private func registered(_ x: Setup) async throws -> Bool { try await x.t.git("worktree", "list", "--porcelain", in: x.t.repo).contains("/x\n") }
    private func text(_ why: KeptReason) -> String? {
        switch why {
        case .noMark: L10n.keptNoMark
        case .changed: L10n.keptChanged
        case .changedFile(let name): L10n.keptChangedFile(name)
        case .restoreFailed: L10n.keptRestoreFailed
        default: nil
        }
    }
    /// The folder stayed, the row says why, the chat can be restored into it.
    private func expectKept(_ x: Setup, _ reason: KeptReason? = nil) async {
        #expect(await !x.app.wipeNow())
        #expect(exists(x.wt + "/a.txt") && x.record?.isKept == true)
        if let reason { #expect(x.record?.keptReason == reason && x.app.worktreeRemovals.visible.first?.failure == text(reason)) }
    }

    @Test func folderStaysWithBothTracesThenGoes() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        #expect(exists(x.wt + "/.env") && x.archived && r.taskIds == [x.id] && r.stage == .waiting)
        #expect(try await x.git.pendingMark(path: x.wt) == r.id)
        #expect(try relaunch(x).record == r)  // already on disk
        #expect(await x.app.wipeNow())
        #expect(try FileManager.default.contentsOfDirectory(atPath: x.t.worktrees).isEmpty)
        #expect(try await !registered(x))
        #expect(try await x.t.git("branch", "--list", "x", in: x.t.repo) != "")
        #expect(try relaunch(x).archived)
    }

    /// Rows 1, 25: what is left of the wait after a launch, within 0…120 s whatever the clock says.
    @Test func relaunchGoesOnWithTheRest() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let next = try relaunch(x)
        var delays: [TimeInterval] = []
        next.app.removalTimer = { delay, _ in delays.append(delay) }
        next.app.resumeRemovals(host: nil)
        next.app.resumeRemovals(host: nil)  // one timer per record
        #expect(delays.count == 1 && delays[0] > 60 && delays[0] <= removalDelay)
        var r = try #require(x.record)
        r.deadline = Date(timeIntervalSinceNow: 86_400)
        #expect(r.remaining(at: Date(), limit: removalDelay) == removalDelay)
        r.deadline = Date(timeIntervalSinceNow: -86_400)
        #expect(r.remaining(at: Date(), limit: removalDelay) == 0)
        next.app.perform { $0.pendingRemovals[0].deadline = r.deadline }
        let late = makeApp(x.t, next.app.state)
        late.removalTimer = { delay, run in delays.append(delay); run() }
        late.resumeRemovals(host: nil)
        #expect(delays.last == 0)
        #expect(await waitUntil { !exists(x.wt) && late.state.pendingRemovals.isEmpty })
    }

    /// Row 2: a mark without a record (a crash in between) wipes nothing.
    @Test func markAloneIsHarmless() async throws {
        let x = try await make(archive: false); defer { x.t.cleanup() }
        try await x.git.markPending(UUID(), path: x.wt)
        await x.app.sweepTombstones(host: nil)
        #expect(await x.app.wipeNow() && exists(x.wt + "/.env"))
        #expect(await x.app.archiveRemovingWorktree(x.id, force: true) == .archived(worktreeRemoved: true))
        #expect(await x.app.wipeNow() && !exists(x.wt))
    }

    /// Row 3: either trace can't be written — the chat is back, nothing is pending.
    @Test func failedTraceBringsTheChatBack() async throws {
        let x = try await make(archive: false); defer { x.t.cleanup() }
        let fm = FileManager.default, dir = x.t.repo + "/.git/worktrees/x"
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir)
        guard case .failed = await x.app.archiveRemovingWorktree(x.id, force: true) else { Issue.record("mark"); return }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)
        #expect(!x.archived && x.record == nil)

        try? fm.removeItem(atPath: x.t.root + "/state")
        try write("not a folder", x.t.root + "/state")
        guard case .failed = await x.app.archiveRemovingWorktree(x.id, force: true) else { Issue.record("state"); return }
        #expect(!x.archived && x.record == nil && exists(x.wt + "/.env"))
        #expect(try await x.git.pendingMark(path: x.wt) == nil)
    }

    /// Row 4: undone, but state.json still has the record: without the mark nothing is wiped.
    @Test func undoLostFromStateKeepsTheFolder() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let old = try relaunch(x)
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
        await expectKept(old, .noMark)
        #expect(await old.app.restoreFromArchive(x.id) == .restored)
        #expect(old.record == nil && old.app.worktreeRemovals.items.isEmpty && exists(x.wt + "/.env"))
    }

    /// Row 5: the mark can't be removed — an error, and no wipe either.
    @Test func undoThatFailsKeepsTheFolder() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let dir = x.t.repo + "/.git/worktrees/x"
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir) }
        guard case .failed = await x.app.restoreFromArchive(x.id) else { Issue.record("restored"); return }
        #expect(x.archived && x.record?.keptReason == .restoreFailed)
        await expectKept(x, .restoreFailed)
        #expect(try relaunch(x).record?.keptReason == nil || exists(x.wt))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
    }

    /// A copy made within the two minutes gets another folder. While the folder is being deleted only the record holds its
    /// number: the chat was removed, git's entry and the folder are gone, the branch has another name.
    @Test func newCopyKeepsOffTheWaitingFolder() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: t.repo)
        let app = makeApp(t, s)
        func copy(_ branch: String) async -> TaskMode? {
            guard case .success(let made) = await app.worktreeMode(app.project(p)!, base: "main", branch: branch) else { return nil }
            return made.0
        }
        let mode = try #require(await copy("feat/x")), wt = t.repo + ".worktrees/worktree-"
        #expect(mode == .worktree(path: wt + "1", branch: "feat/x", base: "main"))
        let id = app.createTask(projectId: p, name: "x", firstMessage: "", mode: mode).task
        #expect(await app.archiveRemovingWorktree(id, force: true) == .archived(worktreeRemoved: true))
        #expect(exists(wt + "1") && app.state.pendingRemovals.count == 1)
        #expect(await copy("feat/y") == .worktree(path: wt + "2", branch: "feat/y", base: "main"))

        app.perform { $0.pendingRemovals[0].stage = .removing; $0.deleteTask(id: id) }
        #expect(app.state.pendingRemovals.count == 1)
        for n in ["1", "2"] { try await t.git("worktree", "remove", "--force", wt + n, in: t.repo) }
        #expect(await copy("feat/z") == .worktree(path: wt + "2", branch: "feat/z", base: "main"))
    }

    /// Row 6: quit after «removing» was saved, before the move: everything is checked again.
    @Test func quitBeforeTheMoveChecksAgain() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        x.app.perform { $0.pendingRemovals[0].stage = .removing }
        try write("late", x.wt + "/late.txt")
        x.app.resumeRemovals(host: nil)
        #expect(await waitUntil { x.record?.keptReason == .changedFile("late.txt") })
        #expect(exists(x.wt + "/late.txt"))
    }

    /// Row 7: quit right after the move: the launch drops git's record (an agreed lock too) and deletes the folder.
    @Test(arguments: [false, true]) func quitAfterTheMoveIsFinished(locked: Bool) async throws {
        let x = try await make(archive: false); defer { x.t.cleanup() }
        if locked { _ = try await x.t.git("worktree", "lock", x.wt, in: x.t.repo) }
        await archive(x)
        let r = try #require(x.record)
        #expect(r.lockAgreed == locked)
        x.app.perform { $0.pendingRemovals[0].stage = .removing }
        try FileManager.default.moveItem(atPath: r.realPath, toPath: r.movedAside)
        await x.app.sweepTombstones(host: nil)
        #expect(await waitUntil { x.record == nil && !exists(r.movedAside) })
        #expect(try await !registered(x))
    }

    /// The same quit, but the chat is restored first: the folder is whole, it comes back.
    @Test func restoreTakesTheMovedFolderBack() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        x.app.perform { $0.pendingRemovals[0].stage = .removing }
        try FileManager.default.moveItem(atPath: r.realPath, toPath: r.movedAside)
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
        #expect(exists(x.wt + "/.env") && !exists(r.movedAside) && x.record == nil)
    }

    /// Row 8: a new folder sits at the path by then: never touched, not even by git. The moved one was not looked at the last
    /// time and can't go back: it stays, and its row and «Убрать проект» name where it is.
    @Test func newFolderAtThePathIsNotTouched() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        x.app.perform { $0.pendingRemovals[0].stage = .removing }
        try FileManager.default.moveItem(atPath: r.realPath, toPath: r.movedAside)
        try FileManager.default.createDirectory(atPath: x.wt, withIntermediateDirectories: true)
        try write("theirs", x.wt + "/.env")
        await x.app.sweepTombstones(host: nil)
        #expect(await waitUntil { x.app.worktreeRemovals.visible.first?.path == r.movedAside })
        #expect(try String(contentsOfFile: x.wt + "/.env", encoding: .utf8) == "theirs")
        #expect(exists(r.movedAside + "/a.txt") && x.record?.keptAside == true)
        var info = ""
        Action.removeProject.perform(.project(r.projectId), context(x) { info = $1 })
        #expect(info.contains(r.movedAside))
    }

    /// Rows 9, 17: after the deadline but before the wipe everything comes back; the old timer then finds nothing to do.
    @Test func lateRestoreAndArchiveAgain() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let first = try #require(x.record)
        x.app.perform { $0.pendingRemovals[0].deadline = .distantPast }
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
        #expect(exists(x.wt + "/.env") && x.record == nil)
        #expect(try await x.git.pendingMark(path: x.wt) == nil)
        #expect(await x.app.archiveRemovingWorktree(x.id, force: true) == .archived(worktreeRemoved: true))
        #expect(x.record != nil && x.record?.id != first.id)
        #expect(await !x.app.runRemoval(first.id))
        #expect(exists(x.wt + "/.env"))
    }

    /// Row 10: asked back while the wipe runs: before the move it is called off, after it the chat gets a new copy and a word.
    @Test func restoreDuringTheWipe() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let id = try #require(x.record?.id)
        async let wiped = x.app.runRemoval(id)
        while !x.app.runningRemovals.contains(id) { await Task.yield() }
        let outcome = await x.app.restoreFromArchive(x.id)
        #expect(await !wiped)
        #expect(outcome == .restored && exists(x.wt + "/.env") && x.record == nil)

        await archive(x)
        let r = try #require(x.record)
        try await giveUp(x)
        #expect(await x.app.restoreFromArchive(x.id) == .restoredTooLate(branch: "x"))
        #expect(!x.archived && exists(x.wt + "/.gitignore") && !exists(x.wt + "/.env"))
        x.app.resumeRemovals(host: nil)
        #expect(await waitUntil { x.record == nil && !exists(r.tombstone) })
        #expect(exists(x.wt + "/.gitignore"))
    }

    /// Row 11: a chat opened in the folder (or deeper) owns it.
    @Test(arguments: ["", "/sub"]) func newChatInTheFolderKeepsIt(sub: String) async throws {
        let x = try await make(); defer { x.t.cleanup() }
        x.app.perform { s in
            let p = s.addProject(name: "copy", path: x.wt + sub)
            _ = s.addTask(projectId: p, name: "here")
        }
        #expect(await x.app.wipeNow())
        #expect(exists(x.wt + "/.env") && x.record == nil)
    }

    /// An unrelated archived chat of the same path does not take the folder over while it waits (its branch would be rewritten).
    @Test func anotherChatDoesNotTakeTheWaitingFolder() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let p = x.app.state.projects[0].id
        var other = UUID()
        x.app.perform { s in
            other = s.addTask(projectId: p, name: "old", mode: .worktree(path: x.wt, branch: "old", base: "main"))
            s.archiveTask(id: other)
        }
        _ = try await x.t.git("branch", "old", "main", in: x.t.repo)
        #expect(await x.app.restoreFromArchive(other) == .heldByRemoval(name: "x", branch: "x"))
        #expect(x.record?.keptReason == nil && x.app.state.tasks.first { $0.id == other }?.branch == "old")
        #expect(await x.app.wipeNow())
        #expect(await x.app.restoreFromArchive(other) == .restored)
    }

    /// Row 12: anything changed in the folder keeps it.
    @Test(arguments: ["new", "edit", "commit", "ignored", "moved in", "deleted", "branch"]) func anyChangeKeepsTheFolder(kind: String) async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let named = ["new": "new.txt", "edit": "a.txt", "ignored": ".env", "deleted": ".env"]
        switch kind {
        case "new": try write("n", x.wt + "/new.txt")
        case "edit": try write("e", x.wt + "/a.txt")
        case "commit": _ = try await x.t.git("commit", "-q", "--allow-empty", "-m", "late", in: x.wt)
        case "ignored":  // its old date put back
            let h = try #require(FileHandle(forWritingAtPath: x.wt + "/.env"))
            try h.write(contentsOf: Data("SECRET=2".utf8)); try h.close()
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: x.wt + "/.env")
        case "moved in":
            try write("SECRET=9", x.t.root + "/outside")
            try FileManager.default.removeItem(atPath: x.wt + "/.env")
            try FileManager.default.moveItem(atPath: x.t.root + "/outside", toPath: x.wt + "/.env")
        case "deleted": try FileManager.default.removeItem(atPath: x.wt + "/.env")
        default: _ = try await x.t.git("checkout", "-q", "-b", "y", in: x.wt)
        }
        await expectKept(x, kind == "moved in" ? nil : named[kind].map(KeptReason.changedFile) ?? .changed)
        #expect(try await registered(x))
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
        #expect(x.app.worktreeRemovals.items.isEmpty)
    }

    /// Row 13: a process that goes on writing keeps the folder; one that only fills a cache does not.
    @Test(arguments: [true, false]) func writerLeftBehind(cache: Bool) async throws {
        let x = try await make(archive: false); defer { x.t.cleanup() }
        try FileManager.default.createDirectory(atPath: x.wt + "/node_modules", withIntermediateDirectories: true)
        let target = x.wt + (cache ? "/node_modules/log" : "/.env")
        let p = Process()  // ends by itself after minutes: a killed test run would leave it writing for good
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", #"i=0; while [ -d "${1%/*}" ] && [ $i -lt 2400 ]; do i=$((i + 1)); echo x >> "$1"; sleep 0.05; done"#, "sh", target]
        p.detachOutput()
        try p.run()
        defer { p.terminate() }
        #expect(await waitUntil { exists(target) })
        await archive(x)
        try await Task.sleep(for: .milliseconds(200))
        if cache {
            #expect(await x.app.wipeNow() && !exists(x.wt + "/a.txt"))
        } else {
            await expectKept(x, .changedFile(".env"))
        }
    }

    /// Row 14: a check that can't run keeps the folder.
    @Test func failedCheckKeepsTheFolder() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let index = x.t.repo + "/.git/worktrees/x/index"
        try write("broken", index)
        await expectKept(x)
        #expect(x.app.worktreeRemovals.visible.first?.canRetry == true)
    }

    /// Row 18: a lock put on it meanwhile keeps it; one agreed to stays until the wipe.
    @Test func lockMeanwhileKeepsAndAnAgreedOneSurvivesUndo() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        _ = try await x.t.git("worktree", "lock", "--reason", "mine", x.wt, in: x.t.repo)
        await expectKept(x, .changed)
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
        await archive(x)
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
        #expect(try await x.t.git("worktree", "list", "--porcelain", in: x.t.repo).contains("locked mine"))
        await archive(x)
        #expect(await x.app.wipeNow() && !exists(x.wt))
        #expect(try await !registered(x))
    }

    /// Row 19: a commit no branch holds: undo is back on it; after the wipe a branch keeps it.
    @Test func looseCommitSurvives() async throws {
        let x = try await make(archive: false); defer { x.t.cleanup() }
        _ = try await x.t.git("checkout", "-q", "--detach", in: x.wt)
        _ = try await x.t.git("commit", "-q", "--allow-empty", "-m", "loose", in: x.wt)
        func head(_ ref: String, _ dir: String) async throws -> String {
            try await x.t.git("rev-parse", ref, in: dir).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let sha = try await head("HEAD", x.wt)
        await archive(x)
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
        #expect(try await head("HEAD", x.wt) == sha)
        await archive(x)
        #expect(await x.app.wipeNow() && !exists(x.wt))
        #expect(try await head(Git.savedBranch(for: sha), x.t.repo) == sha)
    }

    /// Row 16: the branch that must hold such a commit can't be made: the folder stays.
    @Test func unsavedLooseCommitKeepsTheFolder() async throws {
        let x = try await make(archive: false); defer { x.t.cleanup() }
        _ = try await x.t.git("checkout", "-q", "--detach", in: x.wt)
        _ = try await x.t.git("commit", "-q", "--allow-empty", "-m", "loose", in: x.wt)
        let sha = try await x.t.git("rev-parse", "HEAD", in: x.wt).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await x.t.git("branch", Git.savedBranch(for: sha) + "/taken", "main", in: x.t.repo)
        await archive(x)
        await expectKept(x)
        #expect(try await registered(x))
    }

    /// Row 24: two Macs archive one folder of a server: only the one whose id is in the mark wipes it.
    @Test func onlyTheMarksOwnerWipes() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let otherMac = try relaunch(x)
        otherMac.app.perform { $0.pendingRemovals = [] ; $0.restoreTask(id: x.id) }
        _ = await otherMac.app.archiveRemovingWorktree(x.id, force: true)
        await expectKept(x, .noMark)
        #expect(await otherMac.app.wipeNow() && !exists(x.wt))
    }

    /// The folder deleted by hand meanwhile: git's record of it goes, and only that one.
    @Test func folderDeletedByHand() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let other = x.t.worktrees + "/other"
        _ = try await x.t.git("worktree", "add", "-q", "-b", "other", other, "main", in: x.t.repo)
        try FileManager.default.removeItem(atPath: other)
        try FileManager.default.removeItem(atPath: x.wt)
        #expect(await x.app.wipeNow() && x.record == nil)
        #expect(try await !registered(x))
        #expect(try await x.t.git("worktree", "list", in: x.t.repo).contains("[other]"))
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
    }

    /// «×» on a kept folder: Hangar forgets it, it stays; a launch before that shows the row again.
    @Test func keptRowComesBackUntilClosed() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        try write("n", x.wt + "/new.txt")
        await expectKept(x)
        x.app.saveNow()
        let next = try relaunch(x)
        next.app.resumeRemovals(host: nil)
        let row = try #require(next.app.worktreeRemovals.visible.first)
        #expect(!row.canRetry && row.path == x.record?.realPath)
        next.app.worktreeRemovals.dismiss(row.id)
        #expect(next.record == nil && next.app.worktreeRemovals.items.isEmpty && exists(x.wt + "/new.txt"))
    }

    /// Row 15: the move fails, «Повторить» checks and goes on.
    @Test func failedMoveIsRetried() async throws {
        let x = try await make()
        defer { try? chmod(0o755, x.t.worktrees); x.t.cleanup() }
        try chmod(0o555, x.t.worktrees)
        await expectKept(x)
        let row = try #require(x.app.worktreeRemovals.visible.first)
        #expect(row.canRetry && row.path == x.record?.realPath)
        try chmod(0o755, x.t.worktrees)
        x.app.worktreeRemovals.retry(row.id)
        #expect(await waitUntil { x.record == nil && !exists(x.wt) })
        #expect(try await !registered(x))
    }

    /// The stage can't be saved: a crash after the move would leave nobody to finish, so nothing moves.
    @Test func stageIsOnDiskBeforeTheMove() async throws {
        let x = try await make(), dir = x.t.root + "/state"
        defer { try? chmod(0o755, dir); x.t.cleanup() }
        try chmod(0o555, dir)
        await expectKept(x)
        #expect(try await registered(x))
    }

    /// Written after the last look at the folder in its place, before the move: seen once it is aside, and it goes back.
    @Test(arguments: ["edit", "commit", "chat"]) func changeRightBeforeTheMove(kind: String) async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let project = x.app.state.projects[0].id
        var done = false
        x.app.didChange = {
            guard !done, x.record?.stage == .removing else { return }
            done = true
            switch kind {
            case "edit": if let h = FileHandle(forWritingAtPath: x.wt + "/.env") { try? h.write(contentsOf: Data("SECRET=2".utf8)); try? h.close() }
            case "commit": _ = try? x.t.git("commit", "-q", "--allow-empty", "-m", "late", in: x.wt) as String
            default: x.app.perform { _ = $0.addTask(projectId: project, name: "y", mode: .worktree(path: x.wt, branch: "x", base: "main")) }
            }
        }
        #expect(await !x.app.runRemoval(try #require(x.record).id))
        #expect(done && exists(x.wt + "/a.txt"))
        #expect(try await registered(x))
        switch kind {
        case "edit": #expect(x.record?.keptReason == .changedFile(".env") && x.record?.stage == .waiting)
        case "commit": #expect(x.record?.keptReason == .changed)
        default: #expect(x.record == nil)
        }
    }

    /// Quit after the move, before the last look: the folder goes back and is checked again, not deleted.
    @Test func quitBeforeTheLastLook() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        x.app.perform { $0.pendingRemovals[0].stage = .removing }
        try FileManager.default.moveItem(atPath: r.realPath, toPath: r.movedAside)
        try write("SECRET=2", r.movedAside + "/.env")
        #expect(await !x.app.wipeNow())
        #expect(x.record?.keptReason == .changedFile(".env") && exists(x.wt + "/.env") && !exists(r.movedAside))
    }

    /// The folder as a quit during the last look leaves it: moved, «removing» on disk.
    private func movedAside(_ x: Setup) throws -> PendingRemoval {
        x.app.perform { $0.pendingRemovals[0].stage = .removing }
        try x.app.saveState()
        let r = try #require(x.record)
        try FileManager.default.moveItem(atPath: r.realPath, toPath: r.movedAside)
        return r
    }

    /// The next moment of a removal: git forgot the folder, it is being deleted.
    private func giveUp(_ x: Setup) async throws {
        let r = try movedAside(x)
        try await x.git.giveUp(path: r.realPath, aside: r.movedAside, tombstone: r.tombstone, mark: r.id, unlock: false)
        #expect(exists(r.tombstone) && !exists(r.movedAside))
    }

    /// The chat was asked back during the last look, then a quit: the launch returns the folder and wipes nothing.
    @Test func askedBackDuringTheLastLookThenQuit() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x)
        try write("late", r.movedAside + "/late.txt")  // not looked at: the request is the reason, whatever changed
        _ = x.app.claimRemovals(of: [x.id])
        let next = try relaunch(x)
        next.app.resumeRemovals(host: nil)
        #expect(await waitUntil { next.app.worktreeRemovals.visible.first?.failure == L10n.keptRestoreFailed || next.record == nil })
        #expect(exists(x.wt + "/.env") && !exists(r.movedAside) && next.record?.stage == .waiting)
        #expect(await !next.app.runRemoval(r.id))
        #expect(await next.app.restoreFromArchive(x.id) == .restored)
        #expect(next.app.worktreeRemovals.items.isEmpty)
    }

    /// Quit before the last look, then `git worktree prune`: nobody looked, so the moved folder stays, also with a new one at
    /// its path. The chat comes back from its branch and the message names the folder.
    @Test(arguments: [false, true]) func prunedBeforeTheLastLook(taken: Bool) async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x)
        try write("SECRET=2", r.movedAside + "/.env")
        _ = try await x.t.git("worktree", "prune", in: x.t.repo)
        if taken { try FileManager.default.createDirectory(atPath: x.wt, withIntermediateDirectories: true) }
        let next = try relaunch(x)
        await next.app.sweepTombstones(host: nil)
        #expect(await waitUntil { next.app.worktreeRemovals.visible.first?.path == r.movedAside || !exists(r.movedAside) })
        #expect(try String(contentsOfFile: r.movedAside + "/.env", encoding: .utf8) == "SECRET=2")
        #expect(await !next.app.runRemoval(r.id))
        #expect(next.record?.keptAside == true && exists(r.movedAside + "/.env"))
        #expect(await next.app.restoreFromArchive(x.id) == .restoredLeaving(folder: r.movedAside, orphan: nil))
        await next.app.sweepTombstones(host: nil)
        #expect(exists(r.movedAside + "/.env") && exists(x.wt + "/a.txt") && next.record?.id == r.id)
    }

    /// Its branch is open in another copy, so the chat can't come back: the folder left aside keeps its record and its row, and
    /// nothing run in it reaches the git record of the copy made later under the same name. Only «×» ends that.
    @Test func folderLeftAsideStaysInSight() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x)
        try write("mine", r.movedAside + "/a.txt")
        _ = try await x.t.git("worktree", "prune", in: x.t.repo)
        _ = try await x.t.git("worktree", "add", "-q", x.t.worktrees + "/other", "x", in: x.t.repo)
        let next = try relaunch(x)
        func inSight(_ app: AppState) -> Bool {
            app.state.pendingRemovals.map(\.id) == [r.id] && app.worktreeRemovals.visible.map(\.path) == [r.movedAside]
        }
        guard case .failed = await next.app.restoreFromArchive(x.id) else { Issue.record("restored"); return }
        #expect(inSight(next.app) && exists(r.movedAside + "/a.txt"))

        _ = try await x.t.git("worktree", "remove", x.t.worktrees + "/other", in: x.t.repo)
        let outcome = await next.app.restoreFromArchive(x.id)
        #expect(!next.archived && exists(x.wt + "/.gitignore") && inSight(next.app))
        #expect(outcome == .restoredLeaving(folder: r.movedAside, orphan: nil))
        #expect((try? await x.t.git("checkout", ".", in: r.movedAside)) == nil)
        #expect(try String(contentsOfFile: r.movedAside + "/a.txt", encoding: .utf8) == "mine")
        #expect(try await x.t.git("status", "--porcelain", in: x.wt) == "")

        // The new copy waits and goes on its own.
        #expect(await next.app.archiveRemovingWorktree(x.id, force: true) == .archived(worktreeRemoved: true))
        let second = try #require(next.app.state.pendingRemovals.last)
        #expect(next.app.state.pendingRemovals.count == 2 && second.id != r.id)
        #expect(await next.app.runRemoval(second.id))
        #expect(await waitUntil { inSight(next.app) } && !exists(x.wt))

        // Its chat deleted, its project removed, a launch: still there.
        next.app.perform { $0.deleteTask(id: x.id); $0.removeProject(id: r.projectId) }
        try next.app.saveState()
        let last = try relaunch(x)
        await last.app.sweepTombstones(host: nil)
        #expect(await waitUntil { inSight(last.app) })
        last.app.worktreeRemovals.dismiss(r.id)
        #expect(await waitUntil { last.record == nil })
        #expect( exists(r.movedAside + "/a.txt"))
    }

    /// Asked back in vain, and the folder can't go back either: no «Повторить» that would wipe it, and the next launch that can
    /// returns it. The same for one that failed for another reason first and had its «Повторить».
    @Test func refusedStaysRefused() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x)
        defer { try? chmod(0o755, x.t.worktrees) }
        x.app.keepFailed(r.id, CancellationError(), aside: true)
        try chmod(0o555, x.t.worktrees)
        guard case .failed = await x.app.restoreFromArchive(x.id) else { Issue.record("restored"); return }
        #expect(await !x.app.runRemoval(r.id))
        let row = try #require(x.app.worktreeRemovals.visible.first)
        #expect(!row.canRetry && row.failure == L10n.keptRestoreFailed && row.path == r.movedAside && x.record?.keptReason != nil)
        try chmod(0o755, x.t.worktrees)
        try x.app.saveState()
        let next = try relaunch(x)
        next.app.resumeRemovals(host: nil)
        #expect(await waitUntil { exists(x.wt + "/.env") && next.app.worktreeRemovals.visible.first?.path == r.realPath })
        #expect(!exists(r.movedAside) && next.record?.keptReason != nil)
    }

    /// The state keeps the kind of reason, not a text: the row follows the language, at once and after a relaunch.
    @Test func keptRowSpeaksTheLanguageOfTheMoment() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        defer { L10n.language = .system }
        L10n.language = .ru
        await archive(x)
        let r = try #require(x.record)
        x.app.keep(r.id, .changedFile("a.txt"))
        func row(_ y: Setup) -> String? { y.app.worktreeRemovals.visible.first?.failure }
        #expect(row(x) == "изменилось «a.txt»")
        try x.app.setLanguage(.en)
        #expect(row(x) == "“a.txt” changed")
        try x.app.saveState()
        let next = try relaunch(x)
        L10n.language = .ru
        next.app.resumeRemovals(host: nil)
        #expect(await waitUntil { row(next) == "изменилось «a.txt»" })
    }

    /// «Повторить» pressed while the chat is being brought back: it must not take the request away.
    @Test func retryDuringARestoreDoesNothing() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        x.app.keepFailed(r.id, CancellationError())
        let release = x.app.claimRemovals(of: [x.id])
        x.app.worktreeRemovals.retry(r.id)
        release()
        #expect(x.record?.keptReason != nil && x.app.worktreeRemovals.visible.map(\.canRetry) == [false])
        #expect(await !x.app.wipeNow() && exists(x.wt + "/.env"))
    }

    /// The project removed while the folder is aside: it comes back and stays.
    @Test func projectRemovedWhileTheFolderIsAside() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x)
        Action.removeProject.perform(.project(r.projectId), context(x))
        try x.app.saveState()
        let next = try relaunch(x)
        next.app.resumeRemovals(host: nil)
        #expect(await waitUntil { next.record?.stage != .removing })
        #expect(exists(x.wt + "/.env") && next.record?.keptReason != nil && next.app.worktreeRemovals.visible.map(\.path) == [r.realPath])
    }

    /// A row with «Повторить» is on screen when the chat is deleted without its copy, or the project removed: it says so at
    /// once, and a click that was on its way wipes nothing.
    @Test(arguments: ["chat", "project"]) func retryAfterTheFolderWasDeclined(what: String) async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x)
        x.app.keepFailed(r.id, CancellationError(), aside: true)
        #expect(x.app.worktreeRemovals.visible.map(\.canRetry) == [true])
        if what == "chat" {
            // The sheet refuses it while the record stands (HD-192): the state's own rule, for whatever else takes a chat.
            await deleteTaskPermanently(x.id, alsoWorktree: false, ctx: context(x), git: x.git)
            #expect(x.app.state.tasks.contains { $0.id == x.id } && x.app.worktreeRemovals.visible.map(\.canRetry) == [true])
            x.app.perform { $0.deleteTask(id: x.id) }
        } else {
            Action.removeProject.perform(.project(r.projectId), context(x))
        }
        #expect(x.app.worktreeRemovals.visible.map(\.canRetry) == [false])
        x.app.worktreeRemovals.retry(r.id)
        #expect(await waitUntil { x.app.runningRemovals.isEmpty })
        #expect(await !x.app.runRemoval(r.id))
        #expect(exists(x.wt + "/.env") && x.record?.id == r.id)
    }

    /// The project of a server is removed, so nothing connects it again: the row about a folder left there still shows.
    @Test func rowOfAServerNobodyConnects() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x)
        x.app.perform { s in
            s.pendingRemovals[0].host = "srv"
            s.removeProject(id: r.projectId)
        }
        try x.app.saveState()
        let next = try relaunch(x)
        await next.app.sweepTombstones(host: nil)
        #expect(next.app.worktreeRemovals.visible.map(\.id) == [r.id] && next.app.worktreeRemovals.visible.first?.local == false)
    }

    /// The branch is held by git's record of a folder deleted by hand, alone or with all the copies: the chat comes back. Away
    /// from the project such a place may be a disk that is not connected: refused, and the message names the folder.
    @Test(arguments: ["elsewhere", "all copies", "all copies in a folder set for them", "maybe a disk"]) func branchHeldByADeletedFolder(what: String) async throws {
        let x = try await make(archive: false); defer { x.t.cleanup() }
        let fm = FileManager.default, copies = ["elsewhere", "all copies"].contains(what) ? x.t.repo + ".worktrees" : x.t.worktrees, home = copies + "/x"
        try fm.createDirectory(atPath: copies, withIntermediateDirectories: true)
        if home != x.wt { _ = try await x.t.git("worktree", "move", x.wt, home, in: x.t.repo) }
        x.app.perform { s in
            s.tasks[0].mode = .worktree(path: home, branch: "x", base: "main")
            if what.hasSuffix("set for them") { s.projects[0].worktreeRoot = copies }
            s.archiveTask(id: x.id)
        }
        if what == "elsewhere" {
            _ = try await x.t.git("worktree", "move", home, copies + "/moved", in: x.t.repo)
            try fm.removeItem(atPath: copies + "/moved")
        } else {
            try fm.removeItem(atPath: copies)
        }
        let outcome = await x.app.restoreFromArchive(x.id)
        guard what == "maybe a disk" else {
            #expect(outcome == .restored && exists(home + "/.gitignore"))
            return
        }
        #expect(x.archived && outcome == .failed(L10n.restoreFolderLost("x", realPath(x.t.root) + String(home.dropFirst(x.t.root.count)))))
    }

    /// The command in the message runs as it is, whatever is in the path.
    @Test func adviceQuotesThePath() {
        let path = #"/a "b" $(touch c) `d` it's"#
        #expect(L10n.restoreFolderLost("x", path).hasSuffix("git worktree remove -f -f " + shellQuote(path)))
    }

    /// Another chat's copy made again: git forgets the old record of that one only, not of a folder that is aside.
    @Test func restoreOfAnotherChatLeavesTheRecordsAlone() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x), y = x.t.worktrees + "/y", project = x.app.state.projects[0].id
        _ = try await x.t.git("worktree", "add", "-q", "-b", "y", y, "main", in: x.t.repo)
        try FileManager.default.removeItem(atPath: y)  // by hand: its record would block the new one
        var id = UUID()
        x.app.perform { s in
            id = s.addTask(projectId: project, name: "y", mode: .worktree(path: y, branch: "y", base: "main"))
            s.archiveTask(id: id)
        }
        #expect(await x.app.restoreFromArchive(id) == .restored)
        #expect(try await x.git.pendingMark(movedTo: r.movedAside) == r.id && exists(y + "/a.txt"))
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
        #expect(exists(x.wt + "/.env"))
    }

    /// A name so long that only the shorter of the two suffixes fits: the move is refused before git forgets anything.
    @Test func nameTooLongToGiveUpStays() async throws {
        let t = try TempRepo(); defer { t.cleanup() }
        let wt = t.worktrees + "/" + String(repeating: "n", count: 204)
        _ = try await t.git("worktree", "add", "-q", "-b", "long", wt, "main", in: t.repo)
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: t.repo)
        let id = s.addTask(projectId: p, name: "long", mode: .worktree(path: wt, branch: "long", base: "main"))
        let app = makeApp(t, s)
        #expect(await app.archiveRemovingWorktree(id, force: true) == .archived(worktreeRemoved: true))
        let r = try #require(app.state.pendingRemovals.first)
        #expect(await !app.runRemoval(r.id))
        #expect(exists(wt + "/a.txt") && app.state.pendingRemovals.first?.keptAside == nil)
        #expect(try await Git(repo: t.repo).pendingMark(path: r.realPath) == r.id)
        #expect(await app.restoreFromArchive(id) == .restored)
    }

    /// A sub-chat of the same copy that was archived before its parent: asked back, it saves the folder too.
    @Test func chatOfASharedCopySavesIt() async throws {
        let x = try await make(archive: false); defer { x.t.cleanup() }
        let project = x.app.state.projects[0].id
        var sub = UUID()
        x.app.perform { s in
            sub = s.addTask(projectId: project, name: "sub", mode: .worktree(path: x.wt, branch: "x", base: "main"))
            s.tasks.indices.filter { s.tasks[$0].id == sub }.forEach { s.tasks[$0].parentTaskId = x.id }
            s.archiveTask(id: sub)
        }
        await archive(x)
        #expect(x.record?.taskIds == [x.id])
        x.app.claimRemovals(of: [sub])()
        #expect(x.record?.keptReason == .restoreFailed)
    }

    /// Hangar 0.25.0 deletes at launch whatever its own search finds next to the copies: nothing that was not given up.
    @Test func olderVersionDeletesNoFolderKept() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try movedAside(x)
        let search = #"for d; do for t in "$d"/*.hangar-removing; do [ -d "$t" ] && printf '%s\n' "$t"; done; done; exit 0"#
        let found = try await Runner.local.run(["sh", "-c", search, "sh", x.t.worktrees], "/")
        #expect(found.stdout == "" && exists(r.movedAside + "/.env"))
        try await x.git.giveUp(path: r.realPath, aside: r.movedAside, tombstone: r.tombstone, mark: r.id, unlock: false)
        #expect(try await Runner.local.run(["sh", "-c", search, "sh", x.t.worktrees], "/").stdout.hasSuffix("/" + (r.tombstone as NSString).lastPathComponent + "\n"))
    }

    /// Asked back while the folder is being moved, and the restore failed before the move ended: the saved refusal still holds.
    @Test func failedRestoreDuringTheMove() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        var asked = false
        x.app.didChange = {
            guard !asked, x.record?.stage == .removing else { return }
            asked = true
            x.app.claimRemovals(of: [x.id])()
        }
        #expect(await !x.app.runRemoval(r.id))
        #expect(asked && exists(x.wt + "/.env") && !exists(r.movedAside))
        #expect(x.record?.keptReason == .restoreFailed && x.record?.stage == .waiting)
        #expect(x.app.worktreeRemovals.visible.first?.failure == L10n.keptRestoreFailed)
    }

    /// Given up: the deletion finishes whatever comes, and only it.
    @Test(arguments: ["quit", "project removed", "asked back", "archived again"]) func deletionGoesOn(event: String) async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        try await giveUp(x)
        let next = try relaunch(x)
        if event == "project removed" { next.app.perform { $0.removeProject(id: r.projectId) } }
        if event == "quit" || event == "project removed" {
            next.app.resumeRemovals(host: nil)
        } else {
            #expect(await next.app.restoreFromArchive(x.id) == .restoredTooLate(branch: "x"))
            if event == "archived again" {
                #expect(await next.app.archiveRemovingWorktree(x.id, force: true) == .archived(worktreeRemoved: true))
            }
        }
        #expect(await waitUntil { !exists(r.tombstone) && !next.app.state.pendingRemovals.contains { $0.id == r.id } })
        #expect(exists(x.wt + "/a.txt") == (event != "quit" && event != "project removed"))
        #expect(next.app.state.pendingRemovals.count == (event == "archived again" ? 1 : 0))
        if event == "archived again" { #expect(await next.app.wipeNow() && !exists(x.wt)) }
    }

    /// «Повторить» for a folder left aside: the user may have worked in it, so it goes back and is checked like any other.
    @Test func retryOfAFolderLeftAsideChecksItAgain() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        try FileManager.default.moveItem(atPath: r.realPath, toPath: r.movedAside)
        x.app.keepFailed(r.id, CancellationError(), aside: true)
        try write("mine", r.movedAside + "/mine.txt")
        x.app.worktreeRemovals.retry(r.id)
        #expect(await waitUntil { x.record?.keptReason == .changedFile("mine.txt") })
        #expect(exists(x.wt + "/mine.txt") && !exists(r.movedAside) && x.record?.keptAside == nil)
        #expect(await x.app.restoreFromArchive(x.id) == .restored)
    }

    /// Moved aside, git keeps its record and the way back is taken: the row points where the folder is, and no launch deletes it.
    @Test func folderThatCannotGoBackIsNeverSwept() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record), admin = x.t.repo + "/.git/worktrees/x"
        defer { try? chmod(0o755, x.t.repo + "/.git/worktrees") }
        x.app.perform { $0.pendingRemovals[0].stage = .removing }
        try FileManager.default.moveItem(atPath: r.realPath, toPath: r.movedAside)
        try await x.git.forgetWorktree(path: r.realPath, mark: UUID(), unlock: false)  // another's mark: not touched
        _ = try await x.t.git("worktree", "lock", "--reason", "late", x.wt, in: x.t.repo)  // `remove` refuses
        try chmod(0o555, x.t.worktrees)  // and so does the way back
        #expect(await !x.app.runRemoval(r.id))
        try chmod(0o755, x.t.worktrees)
        let row = try #require(x.app.worktreeRemovals.visible.first)
        #expect(row.path == r.movedAside && row.canRetry && exists(row.path + "/.env") && exists(admin))
        #expect(await waitUntil { (try? relaunch(x).record?.keptAside) == true })
        let next = try relaunch(x)
        next.app.resumeRemovals(host: nil)
        await next.app.sweepTombstones(host: nil)
        #expect(next.app.worktreeRemovals.visible.first?.path == r.movedAside)
        next.app.worktreeRemovals.dismiss(r.id)
        #expect(await waitUntil { next.record == nil })
        await next.app.sweepTombstones(host: nil)
        #expect(next.app.worktreeRemovals.items.isEmpty && exists(r.movedAside + "/.env"))
        // The user's from here on: what is run in it must not reach the copy made later under its name.
        _ = try await x.t.git("worktree", "unlock", x.wt, in: x.t.repo)
        #expect(await next.app.restoreFromArchive(x.id) == .restored)
        try write("old", r.movedAside + "/old.txt")
        #expect((try? await x.t.git("add", "old.txt", in: r.movedAside)) == nil)
        #expect(try await x.t.git("status", "--porcelain", in: x.wt) == "")
    }

    // MARK: The chat or its project goes meanwhile

    private func context(_ x: Setup, _ asked: @escaping (String, String) -> Void = { _, _ in }) -> ActionContext {
        var ctx = ActionContext(app: x.app)
        ctx.confirm = { title, info, _, then in asked(title, info); then() }
        return ctx
    }

    /// Row 20: the project removed: nothing is wiped, the question names the copy; a row about a kept one goes too.
    @Test(arguments: [false, true]) func removedProjectKeepsTheCopy(kept: Bool) async throws {
        let x = try await make(); defer { x.t.cleanup() }
        if kept {
            try write("n", x.wt + "/new.txt")
            await expectKept(x)
        }
        let r = try #require(x.record)
        var info = ""
        Action.removeProject.perform(.project(r.projectId), context(x) { info = $1 })
        #expect(info.contains(L10n.removeProjectCopies) && info.contains(r.realPath))
        #expect(x.app.state.projects.isEmpty && x.record == nil && x.app.worktreeRemovals.items.isEmpty)
        #expect(await !x.app.runRemoval(r.id))
        #expect(exists(x.wt + "/.env"))
    }

    /// Rows 21, 22: while its copy waits, or is kept with a row, the chat is not deleted, with the folder or without (HD-192).
    @Test(arguments: [false, true]) func chatWhoseCopyWaitsIsNotDeleted(kept: Bool) async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let r = try #require(x.record)
        if kept { x.app.keep(r.id, .changed) }
        let before = x.record
        for withCopy in [false, true] { await deleteTaskPermanently(x.id, alsoWorktree: withCopy, ctx: context(x), git: x.git) }
        #expect(x.app.state.tasks.map(\.id) == [x.id] && x.record == before && exists(x.wt + "/.env"))
        #expect(try await x.git.pendingMark(path: x.wt) == r.id)
        // «×» on its row: nothing is promised any more.
        guard kept else { return }
        x.app.worktreeRemovals.dismiss(r.id)
        await deleteTaskPermanently(x.id, alsoWorktree: false, ctx: context(x), git: x.git)
        #expect(x.app.state.tasks.isEmpty && x.record == nil && exists(x.wt + "/.env"))
    }

    /// The branch is busy while the copy waits: the refusal says whose it is.
    @Test func branchInTheWaitingCopyIsExplained() async throws {
        let x = try await make(); defer { x.t.cleanup() }
        let p = x.app.state.projects[0].id, r = try #require(x.record)
        let expected = L10n.branchInArchivedCopy("x", "x")
        #expect(x.app.branchMessage(.checkedOutElsewhere(branch: "x", path: r.realPath), projectId: p) == expected)
        #expect(x.app.branchHolder("x", at: x.wt, projectId: p) == expected)
        #expect(await x.app.wipeNow())
        #expect(x.app.branchHolder("x", at: x.wt, projectId: p) == nil)
    }
}
