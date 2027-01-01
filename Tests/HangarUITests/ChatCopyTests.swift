import AgentStatus
import AppKit
import ControlServer
import Foundation
import Git
import SwiftUI
import Testing
import TestSupport
@testable import HangarUI
import Workspace

/// ⌘N and «+» make the chat a copy of its own (HD-205), on real repositories.
@MainActor @Suite struct ChatCopyTests {
    @MainActor private final class World {
        let repo: TempRepo
        let app: AppState
        let project: UUID
        var said: [String] = []

        init(_ repo: TempRepo, state: WorkspaceState? = nil, change: (inout WorkspaceState) -> Void = { _ in }) {
            self.repo = repo
            var s = state ?? WorkspaceState()
            if state == nil { s.addProject(name: "app", path: repo.repo) }
            project = s.projects[0].id
            change(&s)
            let dir = URL(fileURLWithPath: repo.root + "/state")
            app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
            app.keepAwake = .inert()
            app.beep = {}
            app.showToast = { [weak self] in self?.said.append($0) }
        }

        func chat(_ id: UUID) throws -> HangarTask { try #require(app.state.tasks.first { $0.id == id }) }
        func failure(_ id: UUID) throws -> ChatCopy.Failure? {
            if case .failed(let f) = app.copyPhase(of: try chat(id)) { f } else { nil }
        }
        /// In its copy, or told that there is none.
        func settled(_ id: UUID) async throws {
            #expect(await waitUntil { self.app.chatCopies[id].map { $0.failure != nil } ?? true })
        }
        func copy(_ n: Int) -> String { repo.repo + ".worktrees/worktree-\(n)" }
        func branches() async throws -> [String] {
            let repo = repo
            return try await onThread { Result { try repo.git("branch", "--format=%(refname:short)", in: repo.repo) } }.get().split(separator: "\n").map(String.init)
        }
    }

    /// `post-checkout` runs in the middle of `git worktree add`: it waits while `wait` is there, refuses with `fail`, leaves a file with `litter`.
    private func hook(_ t: TempRepo, _ flags: String...) throws {
        let dir = t.repo + "/.git/hooks"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try writeScript("""
        #!/bin/sh
        d=${0%/*}
        touch "$d/ran"
        n=0; while [ -e "$d/wait" ] && [ $n -lt 1200 ]; do sleep 0.05; n=$((n + 1)); done
        [ -e "$d/litter" ] && echo x > made-by-hook
        if [ -e "$d/fail" ]; then echo "the hook says no" >&2; exit 1; fi
        exit 0
        """, to: dir + "/post-checkout")
        for f in flags { try Data().write(to: URL(fileURLWithPath: dir + "/" + f)) }
    }
    private func unhook(_ t: TempRepo, _ flag: String) throws { try FileManager.default.removeItem(atPath: t.repo + "/.git/hooks/" + flag) }
    private func hookRan(_ t: TempRepo) -> Bool { FileManager.default.fileExists(atPath: t.repo + "/.git/hooks/ran") }

    @Test func theAgentStartsInTheCopyOnly() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try hook(t, "wait")
        let w = World(t)
        var beeps = 0
        w.app.beep = { beeps += 1 }
        let id = try #require(w.app.newChat(in: w.project))
        #expect(w.app.selectedTask?.id == id && w.app.selectedTask?.autoNamed == true)
        try #require(await waitUntil(polls: 600) { self.hookRan(t) })
        // Half-way: it is there, says so, and nothing can open in the project's folder on its behalf.
        #expect(w.app.copyPhase(of: try w.chat(id)) == .creating(entry: nil) && w.app.controlCreating == 1)
        w.app.addTab(.claude)
        w.app.openInEditor(path: t.repo + "/a.txt", line: nil)
        #expect(beeps == 2 && !Action.toggleDrawer.isEnabled(for: .task(id), app: w.app) && !Action.newSubSession.isEnabled(for: .task(id), app: w.app))
        #expect(w.app.inspectorRoot(of: try w.chat(id)) == nil && w.app.gitFolder(of: id) == nil && w.app.path(of: .task(id)) == nil)
        guard case .failure(let tab) = await w.app.respond(1, .tabsOpen(task: id.uuidString, kind: .claude, prompt: nil)).body else { Issue.record("a tab opened"); return }
        #expect(tab.code == .busy)
        guard case .failure(let sub) = await w.app.spawnSubSession(parent: id, name: "s", prompt: "p", kind: .claude, worktree: false, base: nil) else { Issue.record("a sub-chat opened"); return }
        #expect(sub.code == .busy)
        #expect(try w.chat(id).tabs.isEmpty)
        try unhook(t, "wait")
        try await w.settled(id)
        let chat = try w.chat(id)
        #expect(chat.mode == .worktree(path: w.copy(1), branch: "worktree-1", base: "origin/main") && !chat.awaitsCopy)
        try #require(chat.tabs.count == 1)
        #expect(chat.tabs[0].root.leaves.map(\.kind) == [.claude] && chat.tabs[0].root.leaves[0].cwd == w.copy(1))
        #expect(w.app.controlCreating == 0 && w.app.chatCopies.isEmpty && w.app.freshChats.isEmpty)
        #expect(w.app.project(w.project)?.lastBaseBranch == nil)
    }

    /// A server that connects again in the middle of it (or a launch sweep): the copy being made is not a left-over.
    @Test func aReconnectHalfWaySaysNothing() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try hook(t, "wait")
        let w = World(t)
        let id = try #require(w.app.newChat(in: w.project))
        try #require(await waitUntil(polls: 600) { self.hookRan(t) })
        #expect(try w.chat(id).halfCopy == w.copy(1) && FileManager.default.fileExists(atPath: w.copy(1)))
        w.app.resumeRemovals(host: nil)
        await w.app.noteHalfCopy(id)
        #expect(try w.chat(id).halfCopy == w.copy(1))
        try unhook(t, "wait")
        try await w.settled(id)
        #expect(try w.chat(id).branch == "worktree-1" && w.app.state.pendingRemovals.isEmpty && w.app.worktreeRemovals.items.isEmpty)
    }

    @Test func twoAtOnceGetTheirOwn() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        let w = World(t)
        let ids = [try #require(w.app.newChat(in: w.project)), try #require(w.app.newChat(in: w.project)), try #require(w.app.newChat(in: w.project))]
        for id in ids { try await w.settled(id) }
        #expect(Set(try ids.map { try w.chat($0).branch }) == ["worktree-1", "worktree-2", "worktree-3"])
        #expect(try ids.allSatisfy { try w.chat($0).tabs.count == 1 } && Set(try ids.map { try w.chat($0).name }).count == 3)
        #expect(w.app.selectedTask?.id == ids[2])
    }

    /// The project's folder for copies, base, files and command, as from the sheet.
    @Test func theProjectsSettingsHold() async throws {
        let t = try await TempRepo.offMain {
            let t = try TempRepo()
            try t.git("branch", "dev", in: t.repo)
            try ".env\n".write(toFile: t.repo + "/.git/info/exclude", atomically: true, encoding: .utf8)
            try "KEY=1".write(toFile: t.repo + "/.env", atomically: true, encoding: .utf8)
            return t
        }
        defer { t.cleanup() }
        let root = t.root + "/copies"
        let w = World(t) { s in
            s.updateProject(id: s.projects[0].id, name: "app", path: t.repo, baseBranch: "dev", worktreeRoot: root)
            s.setWorktreeSetup(id: s.projects[0].id, copy: [".env"], command: "make deps")
        }
        let id = try #require(w.app.newChat(in: w.project))
        try await w.settled(id)
        let chat = try w.chat(id)
        #expect(chat.mode == .worktree(path: root + "/worktree-1", branch: "worktree-1", base: "dev"))
        #expect(FileManager.default.contents(atPath: root + "/worktree-1/.env") == Data("KEY=1".utf8))
        #expect(chat.tabs.map { $0.root.leaves[0].kind } == [.claude, .shell] && chat.activeTabId == chat.tabs[0].id)
        try #require(chat.tabs.count == 2)
        let shell = chat.tabs[1].root.leaves[0].id
        #expect(w.app.setupLeaves == [shell] && w.app.pendingPrompts[shell] == "make deps")
    }

    /// git's refusal is told with its words; nothing is left, the project's folder is not taken by itself.
    @Test func aFailureWaitsForTheUser() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try hook(t, "fail")
        let w = World(t)
        let id = try #require(w.app.newChat(in: w.project)), other = try #require(w.app.newChat(in: w.project))
        for id in [id, other] {
            try await w.settled(id)
            #expect(try w.failure(id)?.reason == L10n.copyGitFailed && w.failure(id)?.details?.contains("the hook says no") == true)
            #expect(try w.chat(id).tabs.isEmpty)
        }
        #expect(try await w.branches() == ["main"] && !FileManager.default.fileExists(atPath: w.copy(1)))
        #expect(w.said == [L10n.copyNotMadeFor(try w.chat(id).name)])  // the one out of sight
        #expect(w.app.chatLine(of: try w.chat(id), now: Date()).plain == L10n.copyNotMade)
        try unhook(t, "fail")
        w.app.makeCopy(for: id)
        #expect(try w.failure(id) == nil)
        try await w.settled(id)
        #expect(try w.chat(id).branch == "worktree-1" && w.chat(id).tabs.count == 1)
        w.app.startInProjectFolder(other)
        try #require(try w.chat(other).tabs.count == 1)
        #expect(try w.chat(other).mode == .mainFolder && w.chat(other).tabs[0].root.leaves[0].cwd == t.repo && w.app.freshChats[other] != nil)
    }

    /// Being made, the chat is calm: words, no outline, no icon on the tab. Not made, it is an error everywhere a chat's state is
    /// drawn or counted, until the user decides; the row stays as high (HD-206).
    @Test func aCopyBeingMadeIsCalmAndAFailedOneIsAnError() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try hook(t, "fail")
        let w = World(t), tab = WindowTab.project(w.project)
        let id = try #require(w.app.newChat(in: w.project)), other = try #require(w.app.newChat(in: w.project))
        func height() throws -> CGFloat {
            let task = try w.chat(id)
            return NSHostingView(rootView: ChatBlock(ctx: ActionContext(app: w.app), task: task, depth: 0, collapsed: false).frame(width: 260)).fittingSize.height
        }
        #expect(try !w.app.copyFailed(w.chat(id)) && w.app.outline(of: w.chat(id), nests: true) == nil)
        #expect(try w.app.tabStates(tab).isEmpty && w.app.callingState(of: w.chat(id)) == .idle)
        let line = w.app.chatLine(of: try w.chat(id), now: Date())
        #expect(line.plain == L10n.copyBeingMade && line.tone == .normal)
        let calm = try height()
        #expect(calm == Theme.Height.cardRow + Theme.chatGap)

        try await w.settled(id)
        try await w.settled(other)
        #expect(try w.app.outline(of: w.chat(id), nests: true) == .failed && w.app.railState(of: w.chat(id)) == .failed)
        #expect(w.app.tabStates(tab) == [.failed] && w.app.projectWord(w.project)?.tone == .failed)
        #expect(w.app.chatLine(of: try w.chat(id), now: Date()).tone == .failed)
        #expect(try height() == calm)
        // On another tab both are among those who wait for the user.
        w.app.perform { $0.select(tab: .chats) }
        #expect(Set(w.app.waitingElsewhere().map(\.id)) == [id, other])

        // Decided: calm again, and so is a closed one.
        w.app.startInProjectFolder(id)
        #expect(try w.app.outline(of: w.chat(id), nests: true) == nil && w.app.tabStates(tab) == [.failed])
        w.app.perform { $0.archiveTask(id: other) }
        #expect(try w.app.ownState(of: w.chat(other)) == .idle && w.app.outline(of: w.chat(other), nests: true) == nil)
        #expect(w.app.tabStates(tab).isEmpty && w.app.waitingElsewhere().isEmpty)
    }

    /// The reason is a case, its words follow the language.
    @Test func theReasonFollowsTheLanguage() {
        let saved = L10n.language
        defer { L10n.language = saved }
        let failure = ChatCopy.Failure(.baseUnknown(.slow, "origin/new", limit: 10))
        L10n.language = .ru
        let ru = failure.reason
        L10n.language = .en
        #expect(failure.reason != ru && failure.reason == L10n.copyBaseUnknown(.slow, "origin/new", limit: 10))
    }

    /// No copy, then «В папке проекта»: the branch button is there without another selection.
    @Test func theProjectFolderShowsItsBranchAtOnce() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try hook(t, "fail")
        let w = World(t)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let watch = InspectorWatch(app: w.app, window: window)
        watch.windowVisible = { true }
        w.app.didChange = { watch.update() }
        w.app.perform { $0.inspectorVisible = false }
        let id = try #require(w.app.newChat(in: w.project))
        try await w.settled(id)
        watch.update()
        #expect(try w.app.shownBranch(of: w.chat(id)) == nil)
        w.app.startInProjectFolder(id)
        #expect(await waitUntil(polls: 1000) { w.app.shownBranch(of: w.app.state.tasks[0]) == "main" })
    }

    @Test func noCommitsNoBaseNoGitAreSaid() async throws {
        let empty = try await TempRepo.offMain { try TempRepo(emptyWithBranch: "main") }, t = try await TempRepo.offMain()
        defer { empty.cleanup(); t.cleanup() }
        let e = World(empty)
        let first = try #require(e.app.newChat(in: e.project))
        try await e.settled(first)
        #expect(try e.failure(first)?.reason == L10n.copyNeedsCommit)

        let w = World(t) { $0.rememberBaseBranch(projectId: $0.projects[0].id, "origin/gone") }
        let gone = try #require(w.app.newChat(in: w.project))
        try await w.settled(gone)
        #expect(try w.failure(gone)?.reason == L10n.copyBaseGone("origin/gone"))

        // A `.git` git can't read is not «not in git».
        try "nonsense".write(toFile: t.repo + "/.git/HEAD", atomically: true, encoding: .utf8)
        let broken = try #require(w.app.newChat(in: w.project))
        try await w.settled(broken)
        #expect(try w.failure(broken)?.reason == L10n.copyGitRefused && w.failure(broken)?.details?.isEmpty == false)
        #expect(try w.chat(broken).tabs.isEmpty)
    }

    private func ssh(_ t: TempRepo, _ mode: String) async throws -> GitSSH {
        let ssh = try GitSSH(in: t.root, mode: mode)
        try await t.git("config", "core.sshCommand", "'" + ssh.path + "'", in: t.repo)
        try await t.git("remote", "set-url", "origin", "ssh://git@dev/app.git", in: t.repo)
        return ssh
    }

    /// No connection, or no access: the copy is made from what is known here, and that is said with the time of the last fetch.
    @Test(arguments: [("down", .unreachable), ("refused", .refused), ("unknown", .unknownHost)] as [(String, FetchTrouble)])
    func withoutTheServerFromWhatIsHere(mode: String, why: FetchTrouble) async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try await Git(repo: t.repo).fetch(remote: "origin")
        let known = try #require(await Git(repo: t.repo).baseFetched("origin/main", remote: "origin"))
        _ = try await ssh(t, mode)
        let w = World(t)
        for n in 1...2 {  // the second one knows the time too
            let id = try #require(w.app.newChat(in: w.project))
            try await w.settled(id)
            #expect(try w.chat(id).mode == .worktree(path: w.copy(n), branch: "worktree-\(n)", base: "origin/main") && w.chat(id).tabs.count == 1)
        }
        let said = L10n.copyFromKnown(why, "origin/main", known, limit: 10)
        #expect(w.said == [said, said] && said != L10n.copyFromKnown(why, "origin/main", nil, limit: 10))
    }

    /// Never fetched: no time is said. No remote: there is nothing to say at all. A base nobody has here: the true reason.
    @Test func whatIsNotKnownIsNotSaid() async throws {
        let t = try await TempRepo.offMain(), lone = try await TempRepo.offMain {
            let t = try TempRepo(emptyWithBranch: "main")
            try t.commit(file: "a.txt", on: "main")
            return t
        }
        defer { t.cleanup(); lone.cleanup() }
        _ = try await ssh(t, "down")
        let w = World(t), l = World(lone)
        let first = try #require(w.app.newChat(in: w.project)), alone = try #require(l.app.newChat(in: l.project))
        try await w.settled(first)
        try await l.settled(alone)
        #expect(try w.chat(first).branch == "worktree-1" && w.said == [L10n.copyFromKnown(.unreachable, "origin/main", nil, limit: 10)])
        #expect(try l.chat(alone).mode == .worktree(path: l.copy(1), branch: "worktree-1", base: "main") && l.said.isEmpty)

        w.app.perform { $0.rememberBaseBranch(projectId: w.project, "origin/new") }
        let id = try #require(w.app.newChat(in: w.project))
        try await w.settled(id)
        #expect(try w.failure(id)?.reason == L10n.copyBaseUnknown(.unreachable, "origin/new", limit: 10) && w.chat(id).tabs.isEmpty)
        #expect(try w.failure(id)?.details?.contains("Connection refused") == true)
    }

    /// A server that never answers: chats made one after another share one fetch and its limit.
    @Test func aHangingServerHoldsNobodyLong() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        let ssh = try await ssh(t, "hang")
        let w = World(t)
        w.app.copyFetchLimit = 3
        let ids = [try #require(w.app.newChat(in: w.project)), try #require(w.app.newChat(in: w.project)), try #require(w.app.newChat(in: w.project))]
        try #require(await waitUntil { ids.allSatisfy { w.app.chatCopies[$0]?.fetching == true } })
        #expect(w.app.copyPhase(of: try w.chat(ids[0])) == .fetching)
        for id in ids { try await w.settled(id) }
        #expect(Set(try ids.map { try w.chat($0).branch }) == ["worktree-1", "worktree-2", "worktree-3"])
        #expect(ssh.calls == 1 && w.said == Array(repeating: L10n.copyFromKnown(.slow, "origin/main", nil, limit: 3), count: 3))
        #expect(await waitUntil { ssh.running.isEmpty })
    }

    /// Closed while it waits for the server: its fetch goes with the last chat that waits, and the next chat has its own.
    @Test(arguments: [false, true]) func aClosedChatLetsGoOfTheFetch(deleted: Bool) async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        let ssh = try await ssh(t, "hang")
        let w = World(t)
        w.app.copyFetchLimit = 600
        let one = try #require(w.app.newChat(in: w.project)), two = try #require(w.app.newChat(in: w.project))
        try #require(await waitUntil { ssh.running.count == 2 && w.app.chatCopies[two]?.fetching == true })
        w.app.perform { $0.archiveTask(id: one); if deleted { $0.deleteTask(id: one) } }
        try #require(await waitUntil { w.app.chatCopies[one] == nil })
        #expect(ssh.running.count == 2 && w.app.chatCopies[two]?.fetching == true)
        w.app.perform { $0.archiveTask(id: two); if deleted { $0.deleteTask(id: two) } }
        #expect(await waitUntil { w.app.chatCopies.isEmpty && ssh.running.isEmpty })
        try ssh.set("down")
        let id = try #require(w.app.newChat(in: w.project))
        try await w.settled(id)
        #expect(try w.chat(id).branch == "worktree-1" && ssh.calls == 2)
    }

    /// Archived half-way: the copy goes again; back from the archive, the chat offers to make it.
    @Test func closedHalfWay() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try hook(t, "wait")
        let w = World(t)
        let id = try #require(w.app.newChat(in: w.project))
        try #require(await waitUntil(polls: 600) { self.hookRan(t) })
        #expect(await w.app.archiveRemovingWorktree(id, force: false) == .archived(worktreeRemoved: false))
        try unhook(t, "wait")
        #expect(await waitUntil { w.app.chatCopies.isEmpty })
        #expect(try await w.branches() == ["main"] && !FileManager.default.fileExists(atPath: w.copy(1)) && w.app.controlCreating == 0)
        #expect(await w.app.restoreFromArchive(id) == .restored)
        #expect(try w.failure(id)?.reason == L10n.copyInterrupted && w.chat(id).tabs.isEmpty)
        w.app.makeCopy(for: id)
        try await w.settled(id)
        #expect(try w.chat(id).branch == "worktree-1" && w.chat(id).tabs.count == 1)
    }

    /// The chat was on screen before its copy: what the agent then does to the branch and the folder is seen at once (HD-207).
    @Test func theNewCopyIsWatched() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        let w = World(t)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let watch = InspectorWatch(app: w.app, window: window)
        watch.windowVisible = { true }
        w.app.didChange = { watch.update() }
        w.app.perform { $0.inspectorVisible = false }
        let id = try #require(w.app.newChat(in: w.project))
        watch.update()
        try await w.settled(id)
        try #require(await waitUntil(polls: 1000) { watch.headWatcher != nil })
        #expect(w.app.shownBranch(of: try w.chat(id)) == "worktree-1" && w.app.state.tasks[0].copyKey != nil)
        try await t.git("branch", "-m", "fix/map", in: w.copy(1))
        #expect(await waitUntil(polls: 1000) { w.app.shownBranch(of: w.app.state.tasks[0]) == "fix/map" && w.app.state.tasks[0].branch == "fix/map" })
        try await t.git("worktree", "move", w.copy(1), t.repo + ".worktrees/map", in: t.repo)
        #expect(await waitUntil(polls: 1000) { w.app.path(of: .task(id)) == realPath(t.repo + ".worktrees/map") })
    }

    /// What a hook left in it is not Hangar's to delete: the copy stays, with a row until the user closes it.
    @Test func aCopyWithFilesOfItsOwnStays() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try hook(t, "wait", "litter")
        let w = World(t)
        let id = try #require(w.app.newChat(in: w.project))
        try #require(await waitUntil(polls: 600) { self.hookRan(t) })
        w.app.perform { $0.archiveTask(id: id); $0.deleteTask(id: id) }
        #expect(w.app.state.tasks.isEmpty)
        try unhook(t, "wait")
        #expect(await waitUntil { w.app.chatCopies.isEmpty })
        #expect(FileManager.default.fileExists(atPath: w.copy(1) + "/made-by-hook"))
        #expect(w.app.state.pendingRemovals.map(\.path) == [w.copy(1)] && w.app.worktreeRemovals.items.map(\.failure) == [L10n.keptHalfMade])
    }

    /// Hangar went away half-way: no agent anywhere, the chat says so and makes another copy; the half-made one is named and stays.
    @Test func relaunchedHalfWay() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        try hook(t, "wait")
        let before = World(t)
        let id = try #require(before.app.newChat(in: before.project))
        try #require(await waitUntil(polls: 600) { self.hookRan(t) })
        // As on disk: the folder is saved before git starts.
        guard case .loaded(let saved) = StateStore(directory: URL(fileURLWithPath: t.root + "/state")).load() else { Issue.record("not saved"); return }
        #expect(saved.tasks.first { $0.id == id }?.halfCopy == before.copy(1))
        try unhook(t, "wait")
        try await before.settled(id)  // the git of the dead one ends too
        let w = World(t, state: saved)
        #expect(try w.failure(id)?.reason == L10n.copyInterrupted && w.chat(id).tabs.isEmpty)
        w.app.resumeRemovals(host: nil)
        #expect(await waitUntil { w.app.worktreeRemovals.items.map(\.failure) == [L10n.keptHalfMade] && w.app.state.pendingRemovals.map(\.path) == [w.copy(1)] })
        w.app.makeCopy(for: id)
        try await w.settled(id)
        #expect(try w.chat(id).branch == "worktree-2" && w.chat(id).tabs.count == 1 && w.chat(id).halfCopy == nil)
        #expect(FileManager.default.fileExists(atPath: w.copy(1)) && w.app.state.pendingRemovals.count == 1)
    }

    @Test func aFolderOutsideGitIsAsBefore() async throws {
        let t = try await TempRepo.offMain()
        defer { t.cleanup() }
        let plain = t.root + "/plain"
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        let w = World(t) { $0.updateProject(id: $0.projects[0].id, name: "plain", path: plain, baseBranch: nil, worktreeRoot: nil) }
        let id = try #require(w.app.newChat(in: w.project))
        try await w.settled(id)
        #expect(try w.chat(id).mode == .mainFolder && w.chat(id).tabs.map { $0.root.leaves[0].cwd } == [plain] && w.app.freshChats[id] == false)
    }
}
