import AgentStatus
import ControlServer
import Foundation
import Git
import Testing
import TestSupport
@testable import HangarUI
import Workspace

/// ⌘N and «+»: a chat at once (HD-183), and the row that says another agent works in its folder.
@MainActor @Suite struct InstantChatTests {
    private func app(_ state: WorkspaceState, _ dir: String) -> AppState {
        let dir = URL(fileURLWithPath: dir)
        let app = AppState(state: state, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        return app
    }

    /// A repository with chat «old» (a claude tab) in its folder.
    private func make(_ repo: TempRepo) -> (AppState, project: UUID, old: UUID, leaf: UUID) {
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: repo.repo)
        s.setNewChatsInCopy(projectId: p, false)  // HD-183 as it was; with copies — ChatCopyTests
        let old = s.addTask(projectId: p, name: "old")
        s.addTab(taskId: old, kind: .claude)
        s.select(taskId: old)
        return (app(s, repo.root + "/state"), p, old, s.tasks[0].tabs[0].root.leaves[0].id)
    }

    private func hook(_ app: AppState, _ task: UUID, _ kind: HookKind, message: String? = nil, notification: String? = nil, pid: Int32? = nil) {
        let tab = app.state.tasks.first { $0.id == task }!.tabs[0]
        app.handle(.event(EventMessage(tab: tab.id, leaf: tab.root.leaves[0].id, kind: kind, session: "s-" + task.uuidString, notificationType: notification,
                                         message: message, agentPid: pid)))
    }

    @Test func chatAtOnceInTheSelectedTab() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, p, _, _) = make(t)
        app.perform { s in
            s.rememberBaseBranch(projectId: p, "origin/dev")
            s.select(taskId: nil)
        }
        app.showSessionsView()
        let id = try #require(app.newChat())
        let chat = try #require(app.selectedTask)
        #expect(chat.id == id && chat.projectId == p && chat.mode == .mainFolder && chat.autoNamed && chat.name == L10n.chatNumbered(1))
        #expect(chat.tabs.map(\.root.leaves.first?.kind) == [app.config.defaultAgent] && !app.sessionsViewVisible)
        // The sheet's memory is the sheet's.
        #expect(app.project(p)?.lastBaseBranch == "origin/dev")
        // Two presses, two chats.
        #expect(app.newChat(in: p) != id && app.selectedTask?.name == L10n.chatNumbered(2))
    }

    @Test func chatsTabMakesAChatWithoutAProject() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, p, _, _) = make(t)
        app.perform { $0.select(tab: .chats) }
        let free = try #require(app.newChat())
        #expect(app.state.isFreeChatTask(app.state.tasks.first { $0.id == free }!) && app.freshChats.isEmpty)
        // «+» of a project from there, then its tab and the only other one are gone: «Чаты» again.
        app.perform { _ = $0.addProject(name: "other", path: t.root) }
        app.newChat(in: p)
        #expect(app.state.selectedProjectId == p)
        for id in app.state.projects.map(\.id) { app.perform { $0.removeProject(id: id) } }
        app.newChat()
        #expect(app.selectedTask.map(app.state.isFreeChatTask) == true)
    }

    @Test func missingFolderMakesNothingAndSaysWhy() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, _, old, _) = make(t)
        var said: [String] = []
        app.showToast = { said.append($0) }
        try FileManager.default.moveItem(atPath: t.repo, toPath: t.repo + "-away")
        #expect(app.newChat() == nil)
        #expect(app.state.tasks.count == 1 && app.selectedTask?.id == old && said == [L10n.newChatNoFolder(abbreviatedHomePath(t.repo))])
    }

    /// Never dialled, connecting or given up: no chat, the reason, and a connect in the background; ⌘N again is the retry.
    /// A refusal is named as soon as it is known, at once on the next ⌘N.
    @Test func serverWithoutConnectionMakesNothingAndConnects() async throws {
        let h = try await RemoteHostsTests.Harness()
        defer { h.cleanup() }
        let dev = h.app.state.projects.first { $0.host == "dev" }!, before = h.app.state.tasks.count
        var said: [String] = []
        h.app.showToast = { said.append($0) }
        try h.flag("fail", "auth")
        #expect(h.remote.hosts["dev"]?.state != .connected && h.app.newChat(in: dev.id) == nil)
        #expect(await waitUntil { said.count == 2 })
        guard case .unreachable(let reason) = h.remote.hosts["dev"]?.state else { Issue.record("not refused"); return }
        // In Hangar's words, not ssh's.
        let words = L10n.hostRefused("dev", L10n.sshAuthFailed("dev"))
        #expect(reason.contains("Permission denied") && said == [L10n.hostNotConnected("dev"), words] && !words.contains("Permission denied"))
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        #expect(h.app.newChat(in: dev.id) == nil)
        #expect(h.app.state.tasks.count == before && said.count == 3 && said.last == words)
        #expect(await waitUntil { h.remote.hosts["dev"]?.state == .connected })
        #expect(h.app.newChat(in: dev.id) != nil && said.count == 3)
    }

    @Test func menuOpensTheSheet() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, p, _, _) = make(t)
        var sheet: [UUID?] = []
        var ctx = ActionContext(app: app)
        ctx.newTask = { sheet.append($0) }
        Action.newTask.perform(.project(p), ctx)
        #expect(sheet == [p] && app.state.tasks.count == 1)
    }

    @Test func busyFolderIsSaidUntilTheFirstPrompt() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, _, old, _) = make(t)
        // The other agent is idle: nothing to say.
        let id = try #require(app.newChat())
        #expect(app.selectedNotice == nil)
        hook(app, old, .prompt, message: "work")
        #expect(await waitUntil { app.freshChats[id] == true })
        let chat = try #require(app.selectedTask)
        #expect(chat.id == id && app.selectedNotice == .folderBusy(chat, copy: true))
        // Waiting counts too; a chat that was there before is not told.
        hook(app, old, .notification, notification: "permission_prompt")
        #expect(app.state(ofLeaf: app.state.tasks[0].tabs[0].root.leaves[0].id) == .waiting && app.selectedNotice != nil)
        app.select(taskId: old)
        #expect(app.selectedNotice == nil)
        app.select(taskId: id)
        #expect(app.selectedNotice != nil)
        // The chat itself is untouched by the row; its own first prompt ends it.
        #expect(app.state.tasks.count == 2 && app.selectedTask == chat)
        hook(app, id, .prompt, message: "hello", pid: 7)
        #expect(app.selectedNotice == nil && app.freshChats.isEmpty)
    }

    @Test func busyFolderEndsWithTheOtherAgentAndHides() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, _, old, _) = make(t)
        hook(app, old, .prompt, message: "work")
        let id = try #require(app.newChat())
        #expect(app.selectedNotice != nil)
        hook(app, old, .stop)
        #expect(app.selectedNotice == nil)
        hook(app, old, .prompt, message: "more")
        #expect(app.selectedNotice != nil)
        app.freshChats[id] = nil  // «Скрыть»
        #expect(app.selectedNotice == nil && app.state.tasks.contains { $0.id == id })
    }

    /// The other chat's agent moved to its own copy (HD-134): this folder is free, the row's own rule is not.
    @Test func agentInItsOwnCopyLeavesTheFolderFree() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, p, old, _) = make(t)
        hook(app, old, .prompt, message: "work")
        app.newChat()
        #expect(app.selectedNotice != nil)
        let first = app.state.tasks[0].tabs[0].root.leaves[0].id
        app.worktreeLists[p] = [WorktreeEntry(path: t.repo, branch: "main"), WorktreeEntry(path: t.root + "/copy", branch: "x")]
        app.agentCwds[first] = t.root + "/copy/src"
        #expect(app.selectedNotice == nil)
        // A second agent of that chat, still in the project folder, keeps it busy.
        var tab: UUID?
        app.perform { tab = $0.addTab(taskId: old, kind: .claude) }
        let second = try #require(app.state.tasks[0].tabs.first { $0.id == tab }?.root.leaves[0].id)
        app.handle(.event(EventMessage(tab: try #require(tab), leaf: second, kind: .prompt, session: "s2", notificationType: nil, message: "more")))
        #expect(app.state(ofLeaf: second) == .working && app.selectedNotice != nil)
        app.agentCwds[second] = t.root + "/copy"
        #expect(app.selectedNotice == nil)
    }

    /// The chat's own agent at work is not «another chat»; a hook not from the tab's own agent is not the chat's first prompt.
    @Test func ownAgentIsNotAnotherChat() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, _, old, _) = make(t)
        let id = try #require(app.newChat())
        hook(app, id, .prompt, message: "x")  // no pid: not known to be the tab's own agent
        #expect(app.freshChats[id] != nil)
        hook(app, id, .prompt, message: "hello", pid: 7)  // who it is …
        hook(app, id, .prompt, message: "hello")  // … and the installed hook, which moves the state
        #expect(app.state(ofLeaf: app.selectedTask!.tabs[0].root.leaves[0].id) == .working)
        app.freshChats[id] = false
        #expect(app.selectedNotice == nil)
        hook(app, old, .prompt, message: "work")
        #expect(app.selectedNotice != nil)
    }

    /// A copy needs a repository with a commit: elsewhere the row has no button.
    @Test func noCopyWithoutARepository() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let plain = t.root + "/plain"
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        var s = WorkspaceState()
        let p = s.addProject(name: "plain", path: plain)
        let old = s.addTask(projectId: p, name: "old")
        s.addTab(taskId: old, kind: .claude)
        let app = app(s, t.root + "/state")
        hook(app, old, .prompt, message: "work")
        let id = try #require(app.newChat(in: p))
        #expect(await app.probeRepository(app.project(p)!)?.availability == .notRepository)
        #expect(await waitUntil { app.freshChats[id] != nil })
        #expect(app.selectedNotice == .folderBusy(app.selectedTask!, copy: false) && app.freshChats[id] == false)
    }

    /// An agent out of sight may still work there (HD-191).
    @Test func anUnknownAgentKeepsTheFolderBusy() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, _, old, _) = make(t)
        hook(app, old, .prompt, message: "work")
        let leaf = try #require(app.state.tasks.first { $0.id == old }?.tabs.first?.root.leaves.first?.id)
        app.signal(.lost(.connection), leaf: leaf)
        #expect(app.state(ofLeaf: leaf) == .unknown)
        _ = try #require(app.newChat())
        #expect(await waitUntil { app.selectedNotice == .folderBusy(app.selectedTask!, copy: true) })
    }

    /// One row, the most important: the moved copy, then the agent in another copy, then the busy folder.
    @Test func noticesInOrder() async throws {
        let t = try await TempRepo.offMain { try TempRepo() }
        defer { t.cleanup() }
        let (app, _, old, _) = make(t)
        hook(app, old, .prompt, message: "work")
        let id = try #require(app.newChat())
        #expect(await waitUntil { app.freshChats[id] == true })
        let entry = WorktreeEntry(path: t.root + "/copy", branch: "x")
        app.agentElsewhere[id] = entry
        #expect(app.selectedNotice == .elsewhere(app.selectedTask!, entry))
        app.perform { s in s.tasks[s.tasks.firstIndex { $0.id == id }!].mode = .worktree(path: t.root + "/gone", branch: "x", base: "main") }
        app.worktreePlaces[id] = .missing
        #expect(app.selectedNotice == .worktree(app.selectedTask!, .missing))
        app.worktreePlaces[id] = nil
        #expect(app.selectedNotice == .elsewhere(app.selectedTask!, entry))
        app.agentElsewhere[id] = nil
        #expect(app.selectedNotice == .folderBusy(app.selectedTask!, copy: true))
    }
}
