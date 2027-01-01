import AppKit
import Exec
import Foundation
import Testing
import TestSupport
import Git
@testable import HangarUI
import Workspace

/// A worktree chat whose copy was moved out of the main checkout (`git worktree move`) or deleted (HD-122).
@MainActor @Suite struct WorktreePlaceUITests {
    private func real(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }

    /// Main repo on `main`, chat W on `feat/x` in `<repo>/.claude/worktrees/feat-x`.
    private func make() async throws -> (TempRepo, AppState, w: UUID, old: String) {
        let t = try await TempRepo.offMain {
            let t = try TempRepo()
            try t.git("worktree", "add", "-q", "-b", "feat/x", t.repo + "/.claude/worktrees/feat-x", "main", in: t.repo)
            return t
        }
        let old = t.repo + "/.claude/worktrees/feat-x"
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: t.repo)
        let w = s.addTask(projectId: p, name: "w", mode: .worktree(path: old, branch: "feat/x", base: "main"))
        s.addTab(taskId: w, kind: .shell)
        let agent = s.addTab(taskId: w, kind: .claude)
        if let i = s.tasks.firstIndex(where: { $0.id == w }), case .leaf(var leaf) = s.tasks[i].tabs.first(where: { $0.id == agent })!.root {
            leaf.agentSessionId = Self.session
            s.tasks[i].tabs[1].root = .leaf(leaf)
        }
        let dir = URL(fileURLWithPath: t.root + "/state")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        return (t, app, w, old)
    }

    static let session = "0b9e6c55-1f0e-4c1a-9d65-3f1f2d7a8b90"

    private func task(_ app: AppState, _ id: UUID) -> HangarTask { app.state.tasks.first { $0.id == id }! }

    private func check(_ app: AppState, _ w: UUID) async {
        app.recheckWorktree(of: w)
        await app.worktreeChecksIdle()
        app.refreshHead(taskId: w)
        await app.branchModel.idle()
    }

    @Test func movedCopyIsNotTheMainCheckoutAndRelinks() async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        // The tab's claude conversation, recorded in the old folder (a temp claude config, never the real one).
        let config = URL(fileURLWithPath: t.root + "/claude")
        app.claudeSettingsURL = config.appendingPathComponent("settings.json")
        let recorded = config.appendingPathComponent("projects/" + claudeProjectFolder(old)!)
        try FileManager.default.createDirectory(at: recorded, withIntermediateDirectories: true)
        try Data(#"{"type":"user","cwd":"\#(old)"}"#.utf8).write(to: recorded.appendingPathComponent(Self.session + ".jsonl"))
        app.perform { $0.select(taskId: w) }
        // Unchecked: no folder for git yet (never the main checkout by accident).
        #expect(app.gitFolder(of: w) == nil)
        await app.worktreeChecksIdle()
        #expect(app.gitFolder(of: w) == old)
        _ = app.branchModel.request(w)
        await check(app, w)
        #expect(app.head(of: task(app, w)) == .branch("feat/x"))

        let new = t.worktrees + "/feat-x"
        try FileManager.default.createDirectory(atPath: t.worktrees, withIntermediateDirectories: true)
        try await t.git("worktree", "move", old, new, in: t.repo)
        try FileManager.default.createDirectory(atPath: old + "/.claude", withIntermediateDirectories: true)
        // Known by its branch only (a chat of an older Hangar whose copy moved before the first check): a suggestion.
        app.perform { $0.setCopyKey(taskId: w, nil) }
        await check(app, w)
        #expect(app.worktreePlaces[w] == .moved(to: real(new)))
        #expect(app.gitFolder(of: w) == nil)
        // The old folder answers as the main checkout: its `main` is not shown as the chat's branch.
        #expect(app.head(of: task(app, w)) == nil)
        #expect(app.selectedWorktreeProblem?.place == .moved(to: real(new)))
        #expect(app.inspectorNotice == L10n.inspectorWorktreeMoved)
        await #expect(throws: (any Error).self) { try await app.branchChoices(of: task(app, w)) }

        app.relinkWorktree(w)
        // Nothing is copied at the click (claude may still be writing in the old folder): the tab only remembers where.
        var agent = task(app, w).tabs[1].root.leaves[0]
        #expect(agent.relinkedFrom == old)
        #expect(transcriptChoice(id: Self.session, cwd: real(new), configDir: config) == .foreign)
        // Its next launch copies the conversation as it is then (a turn said after the click included) and drops the mark.
        let file = recorded.appendingPathComponent(Self.session + ".jsonl")
        let later = try FileHandle(forWritingTo: file)
        try later.seekToEnd(); try later.write(contentsOf: Data("\n{\"type\":\"assistant\",\"cwd\":\"\(old)\"}".utf8)); try later.close()
        // The launch waits for the copy (off the main thread), then starts again and resumes.
        var synced: [UUID] = []
        app.onTranscriptSynced = { synced.append($0) }
        #expect(app.prepareRelinkedTranscript(agent, restoring: true))
        #expect(app.prepareRelinkedTranscript(agent, restoring: true))  // still copying: still waits
        await app.transcriptSyncsIdle()
        #expect(synced == [agent.id])
        agent = task(app, w).tabs[1].root.leaves[0]
        #expect(agent.relinkedFrom == nil && !app.prepareRelinkedTranscript(agent, restoring: true))
        // Relinked again while the copy ran: the mark stays for the newer place.
        agent.relinkedFrom = old
        app.perform { [agent] s in s.tasks[0].tabs[1].root = .leaf(agent) }
        #expect(app.prepareRelinkedTranscript(agent, restoring: true))
        var moved = agent
        moved.cwd += "-moved"
        app.perform { [moved] s in s.tasks[0].tabs[1].root = .leaf(moved) }
        await app.transcriptSyncsIdle()
        #expect(task(app, w).tabs[1].root.leaves[0].relinkedFrom == old)
        // A launch that won't resume writes nothing into claude's folder.
        var fresh = Leaf(kind: .claude, cwd: real(new) + "/other", agentSessionId: "1b9e6c55-1f0e-4c1a-9d65-3f1f2d7a8b91")
        fresh.relinkedFrom = old
        #expect(!app.prepareRelinkedTranscript(fresh, restoring: false) && app.transcriptSyncs.isEmpty)
        #expect(transcriptChoice(id: Self.session, cwd: real(new), configDir: config) == .resume)
        let copy = config.appendingPathComponent("projects/" + claudeProjectFolder(real(new))! + "/" + Self.session + ".jsonl")
        #expect(try String(contentsOf: copy, encoding: .utf8).contains("assistant"))
        #expect(FileManager.default.fileExists(atPath: file.path))  // the original stays
        #expect(task(app, w).mode == .worktree(path: real(new), branch: "feat/x", base: "main"))
        #expect(task(app, w).tabs[0].root.leaves[0].cwd == real(new))
        #expect(app.selectedWorktreeProblem == nil)
        await check(app, w)
        #expect(app.worktreePlaces[w] == .inPlace)
        #expect(app.head(of: task(app, w)) == .branch("feat/x"))
    }

    /// A stored path typed in another case than the folder on disk (case-insensitive APFS) is in place, not moved.
    @Test func caseDifferingStoredPathIsInPlace() async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        let typed = (old as NSString).deletingLastPathComponent + "/FEAT-X"
        try #require(FileManager.default.fileExists(atPath: typed))  // the volume ignores case
        app.perform { s in s.tasks[0].mode = .worktree(path: typed, branch: "feat/x", base: "main") }
        await check(app, w)
        #expect(app.worktreePlaces[w] == .inPlace)
    }

    /// Asked again while a check runs: it runs once more after, not dropped.
    @Test func recheckDuringACheckRunsAgain() async throws {
        let (t, app, w, _) = try await make()
        defer { t.cleanup() }
        let p = task(app, w).projectId
        app.checkWorktrees(projectId: p)
        app.checkWorktrees(projectId: p)
        #expect(app.worktreeRechecks.contains(p))
        await app.worktreeChecksIdle()
        #expect(app.worktreeRechecks.isEmpty && app.worktreeChecks.isEmpty)
        #expect(app.worktreePlaces[w] == .inPlace)
    }

    /// A slow git: the sheet doesn't wait for it longer than the timeout.
    @Test func sheetProbeTimesOut() async {
        let slow: Int? = await answer(within: .milliseconds(50)) { try? await Task.sleep(for: .seconds(600)); return 1 }
        #expect(slow == nil)  // the timeout's answer: the work's own is 1
        let quick: Int? = await answer(within: .seconds(30)) { 2 }
        #expect(quick == 2)
    }

    @Test func deletedCopyIsMissing() async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        try FileManager.default.removeItem(atPath: old)
        await check(app, w)
        #expect(app.worktreePlaces[w] == .missing)
        #expect(app.gitFolder(of: w) == nil)
        app.perform { $0.select(taskId: w) }
        #expect(app.inspectorNotice == L10n.inspectorWorktreeMissing)
        // Nothing to relink to: the path stays.
        app.relinkWorktree(w)
        #expect(task(app, w).mode == .worktree(path: old, branch: "feat/x", base: "main"))
    }

    // MARK: Following without a click (HD-207)

    private func move(_ t: TempRepo, _ old: String, branch: String? = "fix/map", to name: String = "map") async throws -> String {
        let new = t.worktrees + "/" + name
        try FileManager.default.createDirectory(atPath: t.worktrees, withIntermediateDirectories: true)
        if let branch { try await t.git("branch", "-m", branch, in: old) }
        try await t.git("worktree", "move", old, new, in: t.repo)
        return real(new)
    }

    /// The agent renames the branch and moves the folder in one turn: the chat is there, new tabs open there, a relaunch resumes there.
    @Test func followsItsCopy() async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        var said: [String] = []
        app.showToast = { said.append($0) }
        _ = app.branchModel.request(w)
        await check(app, w)
        #expect(task(app, w).copyKey != nil)
        app.perform { s in
            let tab = s.addTab(taskId: w, kind: .editor)
            guard let i = s.tasks[0].tabs.firstIndex(where: { $0.id == tab }), case .leaf(var leaf) = s.tasks[0].tabs[i].root else { return }
            leaf.openFile = old + "/a.txt"
            s.tasks[0].tabs[i].root = .leaf(leaf)
        }
        // Only the branch: the button and the stored branch follow, nothing is said.
        try await t.git("branch", "-m", "wip", in: old)
        await check(app, w)
        #expect(app.shownBranch(of: task(app, w)) == "wip" && task(app, w).branch == "wip" && said.isEmpty)

        let new = try await move(t, old)
        app.refreshHead(ofLeaf: task(app, w).tabs[1].root.leaves[0].id)  // the agent's `done`
        await app.worktreeChecksIdle()
        await app.worktreeChecksIdle()
        await app.branchModel.idle()
        #expect(task(app, w).mode == .worktree(path: new, branch: "fix/map", base: "main") && app.worktreePlaces[w] == .inPlace)
        #expect(app.shownBranch(of: task(app, w)) == "fix/map" && said == [L10n.copyFollowed("map")])
        let leaves = task(app, w).tabs.map { $0.root.leaves[0] }
        #expect(leaves.allSatisfy { $0.cwd == new } && leaves[1].relinkedFrom == old && leaves[2].openFile == new + "/a.txt")
        app.perform { $0.select(taskId: w) }
        app.addTab(.shell)
        #expect(task(app, w).tabs.last?.root.leaves[0].cwd == new && app.selectedWorktreeProblem == nil)
        await check(app, w)
        #expect(said.count == 1)  // once

        let saved = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(app.state))
        let dir = URL(fileURLWithPath: t.root + "/state2")
        let again = AppState(state: saved, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        #expect(task(again, w).tabs[1].root.leaves[0].cwd == new && again.path(of: .task(w)) == new)
        // Moved again while Hangar was away.
        let third = try await move(t, new, branch: "fix/map-2", to: "map-2")
        await check(again, w)
        #expect(task(again, w).mode == .worktree(path: third, branch: "fix/map-2", base: "main"))
    }

    /// A chat being archived or brought back, or with an unsaved diff, keeps its folder until that is over.
    @Test func waitsWhileTheOldFolderIsNeeded() async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        await check(app, w)
        let new = try await move(t, old)
        app.archivingTasks = [w]
        await check(app, w)
        #expect(app.worktreePlaces[w] == .moved(to: new) && app.path(of: .task(w)) == old)
        app.archivingTasks = []
        app.diffUnsavedPaths = { [old + "/a.txt"] }
        await check(app, w)
        #expect(app.path(of: .task(w)) == old)
        app.diffUnsavedPaths = { [] }
        await check(app, w)
        #expect(app.path(of: .task(w)) == new)
    }

    /// Another copy has the chat's old branch: only a suggestion. So is the copy an agent works in by its own choice (HD-134).
    @Test func aBranchNameAloneOnlySuggests() async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        await check(app, w)
        try await t.git("worktree", "remove", "--force", old, in: t.repo)
        let other = t.worktrees + "/feat-x"
        try FileManager.default.createDirectory(atPath: t.worktrees, withIntermediateDirectories: true)
        try await t.git("worktree", "add", "-q", other, "feat/x", in: t.repo)
        await check(app, w)
        #expect(app.worktreePlaces[w] == .moved(to: real(other)) && app.path(of: .task(w)) == old)
        app.relinkWorktree(w)
        await check(app, w)
        #expect(app.path(of: .task(w)) == real(other) && task(app, w).copyKey != nil)
    }

    /// The copy stayed after the archive (another chat works in it) and was moved: the chat comes back to where it is.
    @Test func restoredIntoTheMovedCopy() async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        await check(app, w)
        app.perform { $0.archiveTask(id: w) }
        let new = try await move(t, old)
        #expect(await app.restoreFromArchive(w) == .restored)
        #expect(task(app, w).mode == .worktree(path: new, branch: "fix/map", base: "main") && !task(app, w).archived)
        #expect(!FileManager.default.fileExists(atPath: old + "/a.txt"))
    }

    /// The selected chat's own file events: seen without a click, a `done` or a focus, the inspector shown or not.
    @Test(arguments: [false, true]) func theMoveItselfIsSeen(inspector: Bool) async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let watch = InspectorWatch(app: app, window: window)
        watch.windowVisible = { true }
        app.perform { $0.inspectorVisible = inspector }
        app.select(taskId: w)
        await check(app, w)
        watch.update()
        #expect(await waitUntil(polls: 1000) { watch.watcher != nil || watch.headWatcher != nil })
        try await t.git("branch", "-m", "wip", in: old)
        #expect(await waitUntil(polls: 1000) { self.task(app, w).branch == "wip" && app.shownBranch(of: self.task(app, w)) == "wip" })
        let new = try await move(t, old)
        #expect(await waitUntil(polls: 1000) { app.path(of: .task(w)) == new && self.task(app, w).branch == "fix/map" })
    }

    /// Nothing is watched under other windows: what an agent did there is seen once the window shows again, by that alone —
    /// no click, no focus. The branch first, then the folder too.
    @Test(arguments: [false, true]) func anUncoveredWindowCatchesUp(inspector: Bool) async throws {
        let (t, app, w, old) = try await make()
        defer { t.cleanup() }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let watch = InspectorWatch(app: app, window: window)
        var visible = true
        watch.windowVisible = { visible }
        func show(_ on: Bool) {
            visible = on
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        app.perform { $0.inspectorVisible = inspector }
        app.select(taskId: w)
        await check(app, w)
        watch.update()
        #expect(await waitUntil(polls: 1000) { watch.watcher != nil || watch.headWatcher != nil })
        show(false)
        #expect(watch.watcher == nil && watch.headWatcher == nil && !app.windowOnScreen)
        try await t.git("branch", "-m", "wip", in: old)
        show(true)
        #expect(await waitUntil(polls: 1000) { self.task(app, w).branch == "wip" && app.shownBranch(of: self.task(app, w)) == "wip" })
        show(false)
        let new = try await move(t, old)
        show(true)
        #expect(await waitUntil(polls: 1000) { app.path(of: .task(w)) == new && self.task(app, w).branch == "fix/map" && app.shownBranch(of: self.task(app, w)) == "fix/map" })
    }
}
