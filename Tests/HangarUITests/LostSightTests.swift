import AgentStatus
import ControlServer
import Exec
import Foundation
import Testing
@testable import HangarUI
import TestSupport
import Workspace

/// «Неизвестно» (HD-191): the agent of a server's tab may go on where no hook reaches Hangar. Fake ssh only.
@MainActor @Suite struct LostSightTests {
    typealias Harness = RemoteHostsTests.Harness

    private func hook(_ h: Harness, _ l: (tab: UUID, leaf: UUID), _ kind: HookKind, _ fill: (inout EventMessage) -> Void = { _ in }) {
        var m = EventMessage(tab: l.tab, leaf: l.leaf, kind: kind, session: "s")
        fill(&m)
        h.app.handle(.event(m))
    }

    private func task(_ h: Harness, _ l: (tab: UUID, leaf: UUID)) -> HangarTask { h.app.task(ofAgentLeaf: l.leaf)! }

    @Test func aWaitingAgentIsUnknownAfterALoss() async throws {
        defer { L10n.language = .system }
        L10n.language = .ru
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev"), local = h.leaf("local")
        for l in [dev, local] { hook(h, l, .prompt) }
        hook(h, dev, .permissionRequest) { $0.tool = "Bash"; $0.command = "make" }
        let key = h.app.statuses.status(dev.leaf).attention?.requestKey
        #expect(h.app.statuses.status(dev.leaf).canAllow(key))
        h.app.perform { $0.select(tab: .chats) }
        #expect(h.app.waitingElsewhere().map(\.name) == ["dev"])
        h.killMaster()
        #expect(await waitUntil { h.app.state(ofLeaf: dev.leaf) == .unknown })
        L10n.language = .ru  // global: another suite may have changed it during the wait
        // Nowhere does it claim to wait or to work; the entry stays, marked and without «Разрешить».
        let t = task(h, dev)
        #expect(h.app.longestWait(of: t) == nil)
        #expect(h.app.waitingElsewhere().isEmpty && h.app.tabBadge(.project(t.projectId)) == ProjectBadge(state: .unknown))
        #expect(h.app.projectWord(t.projectId) == nil && h.app.workingLeafCount == 1)
        let item = try #require(h.app.attentionItems.first { $0.leafId == dev.leaf })
        #expect(item.uncertain && item.attention.requestKey == key && !h.app.statuses.status(dev.leaf).canAllow(key))
        #expect(h.app.inboxLostMark(item) == "нет связи, могло измениться")
        #expect(h.app.sessionStatus(of: t).text.hasPrefix("неизвестно: нет связи\nПоследнее: ждал разрешения, "))
        // Known to have worked: the host is reconnected in the background.
        #expect(h.app.hasWorking(host: "dev"))
        #expect(h.app.state(ofLeaf: local.leaf) == .working)
        // Back: a subagent proves nothing about the main agent, whose own event does.
        #expect(await h.remote.connect("dev") == .connected)
        L10n.language = .ru
        #expect(h.app.sessionStatus(of: t).text.hasPrefix("неизвестно: связь прерывалась\n"))
        hook(h, dev, .tool) { $0.tool = "Read"; $0.fromAgent = "a1"; $0.inSubagent = true }
        #expect(h.app.state(ofLeaf: dev.leaf) == .unknown)
        hook(h, dev, .stop)
        #expect(h.app.state(ofLeaf: dev.leaf) == .done && h.app.attentionItems.allSatisfy { !$0.uncertain })
    }

    /// Every tab, the rail and «Ждут в других вкладках» with an agent out of sight (HD-184, HD-185).
    @Test func unknownOnTheTabsAndInTheRail() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let shell = try #require(h.app.openHostShell("dev"))
        var free = UUID(), sub = UUID()
        h.app.perform { free = $0.addFreeChat(name: "free", kind: .claude, autoNamed: false).task }
        func leaf(_ id: UUID) throws -> (tab: UUID, leaf: UUID) {
            let tab = try #require(h.app.state.tasks.first { $0.id == id }?.tabs.first)
            return (tab.id, tab.root.leaves[0].id)
        }
        let ssh = try leaf(shell.task), chat = try leaf(free), dev = h.leaf("dev"), local = h.leaf("local")
        for l in [ssh, chat, dev] {
            hook(h, l, .prompt)
            hook(h, l, .permissionRequest) { $0.tool = "Bash"; $0.command = "make" }
        }
        let project = WindowTab.project(task(h, dev).projectId)
        for tab in [WindowTab.chats, .servers, project] { #expect(h.app.tabBadge(tab) == ProjectBadge(state: .waiting)) }
        for l in [ssh, chat, dev] { h.app.signal(.lost(.connection), leaf: l.leaf) }
        for tab in [WindowTab.chats, .servers, project] {
            #expect(h.app.tabBadge(tab) == ProjectBadge(state: .unknown))
            h.app.perform { $0.select(tab: tab) }
            #expect(h.app.waitingElsewhere().isEmpty && h.app.attentionGroups().isEmpty)
        }
        #expect(h.app.railState(of: task(h, dev)) == .unknown && h.app.railState(of: task(h, chat)) == .unknown)
        // Only who surely waits is listed, and one of them outweighs the unknown on the tab.
        hook(h, local, .permissionRequest) { $0.tool = "Bash"; $0.command = "make" }
        h.app.perform { $0.select(tab: .servers) }
        #expect(h.app.waitingElsewhere().map(\.id) == [task(h, local).id])
        // An unknown parent folds a sub-chat that waits: the rail's tile calls for the sub-chat.
        let parent = task(h, dev).id
        h.app.perform { s in
            sub = s.addSubSession(parent: parent, name: "sub", kind: .claude)!.task
            s.setSubsCollapsed(taskId: parent, true)
        }
        let below = try leaf(sub)
        #expect(h.app.railState(of: task(h, dev)) == .unknown)
        hook(h, below, .permissionRequest) { $0.tool = "Bash"; $0.command = "make" }
        #expect(h.app.railState(of: task(h, dev)) == .waiting && h.app.tabBadge(project) == ProjectBadge(state: .waiting))
        h.app.signal(.lost(.connection), leaf: below.leaf)
        #expect(h.app.railState(of: task(h, dev)) == .unknown)
    }

    /// A request that comes while the rest is unknown surely waits; answered, the agent is unknown again.
    @Test func aNewRequestIsKnownToWait() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev")
        hook(h, dev, .prompt)
        h.killMaster()
        #expect(await waitUntil { h.app.state(ofLeaf: dev.leaf) == .unknown })
        func sub(_ kind: HookKind) { hook(h, dev, kind) { ($0.tool, $0.command, $0.fromAgent, $0.inSubagent) = ("Bash", "make", "a1", true) } }
        sub(.permissionRequest)
        #expect(h.app.state(ofLeaf: dev.leaf) == .waiting && h.app.longestWait(of: task(h, dev)) != nil)
        sub(.tool)
        #expect(h.app.state(ofLeaf: dev.leaf) == .unknown)
        hook(h, dev, .tool) { $0.tool = "Bash" }
        #expect(h.app.state(ofLeaf: dev.leaf) == .working)
    }

    /// An agent at its prompt with nothing in the background cannot change unseen; without hooks nothing would end «неизвестно».
    @Test func onlyWhatMayChangeAndCanBeToldIsUnknown() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev")
        h.app.signal(.bell, leaf: dev.leaf)  // no hooks there: waiting by the bell alone
        h.remote.disconnect("dev")
        #expect(h.app.state(ofLeaf: dev.leaf) == .waiting)
        hook(h, dev, .prompt)
        hook(h, dev, .stop)
        #expect(await h.remote.connect("dev") == .connected)
        h.remote.disconnect("dev")
        #expect(h.app.state(ofLeaf: dev.leaf) == .done)
        hook(h, dev, .stop) { $0.backgroundTasks = [BackgroundTask(id: "a1", kind: .subagent, title: "Job")] }
        #expect(h.app.subagentRows(of: task(h, dev)).count == 1)
        #expect(await h.remote.connect("dev") == .connected)
        h.remote.disconnect("dev")
        // The rows are hidden and hold nothing until a Stop checks them.
        #expect(h.app.state(ofLeaf: dev.leaf) == .unknown && h.app.backgroundLine(of: task(h, dev)) == nil && h.app.workingLeafCount == 0)
        hook(h, dev, .prompt)
        #expect(h.app.state(ofLeaf: dev.leaf) == .working && h.app.subagentRows(of: task(h, dev)).isEmpty)
        hook(h, dev, .stop) { $0.backgroundTasks = [BackgroundTask(id: "a1", kind: .subagent, title: "Job")] }
        #expect(h.app.subagentRows(of: task(h, dev)).map(\.item.title) == ["Job"])
    }

    /// Giving up on the host keeps «неизвестно» (the agent lives on in tmux); a tab without hooks is reset as before.
    @Test func givingUpKeepsUnknown() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev")
        hook(h, dev, .prompt)
        h.app.remote.onUnreachable?("dev")
        #expect(h.app.state(ofLeaf: dev.leaf) == .unknown)
        h.app.signal(.exited(code: 0), leaf: dev.leaf)
        #expect(h.app.state(ofLeaf: dev.leaf) == .idle)
        h.app.signal(.relaunched, leaf: dev.leaf)
        h.app.signal(.bell, leaf: dev.leaf)
        h.app.remote.onUnreachable?("dev")
        #expect(h.app.state(ofLeaf: dev.leaf) == .idle)
    }

    /// Hangar relaunched: an agent alive in the server's tmux is unknown until heard, one without a session and a local one are idle.
    @Test(arguments: [true, false]) func aSurvivorIsUnknownAfterARelaunch(hooks: Bool) async throws {
        defer { L10n.language = .system }
        L10n.language = .ru
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.leaf("dev"), local = h.leaf("local")
        // The same host, the same hooks: only its session is gone.
        let ended = try restored(h, .claude, in: dev)
        try await tmux(h, sessions: [dev.leaf], hooks: hooks)
        #expect(await h.remote.connect("dev") == .connected)
        await h.app.findSurvivors(host: "dev")
        #expect(h.app.state(ofLeaf: dev.leaf) == (hooks ? .unknown : .idle))
        #expect(h.app.state(ofLeaf: ended) == .idle && h.app.state(ofLeaf: local.leaf) == .idle)
        guard hooks else { return }
        #expect(h.app.sessionStatus(of: task(h, dev)).text == "неизвестно: Hangar перезапущен")
        // A new process there tells of itself.
        hook(h, dev, .sessionStart) { $0.source = "resume" }
        #expect(h.app.state(ofLeaf: dev.leaf) == .idle)
        await h.app.findSurvivors(host: "dev")
        #expect(h.app.state(ofLeaf: dev.leaf) == .idle)
    }

    /// Connected, the restored tabs start: a new process is no survivor. Codex tells nothing of its start, so nothing would end it.
    @Test func aTabStartedByTheConnectionIsNoSurvivor() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let codex = try restored(h, .codex, in: h.leaf("dev"))
        let list = try await tmux(h, sessions: [])
        var started = false
        h.app.onHostConnected = { _ in
            try? remoteSessionName(codex).write(toFile: list, atomically: true, encoding: .utf8)
            started = true
        }
        #expect(await h.remote.connect("dev") == .connected)
        #expect(await waitUntil { started })
        try await Task.sleep(nanoseconds: 300_000_000)  // a look that came too late would end by now
        #expect(h.app.state(ofLeaf: codex) == .idle)
    }

    /// A list that hangs holds the tabs back for a while only; the agent it did not name is found by its own hook.
    @Test func aHangingListDoesNotHoldTheTabs() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.leaf("dev")
        try await tmux(h, sessions: [dev.leaf])
        try "".write(toFile: h.root + "/hang-list", atomically: true, encoding: .utf8)
        h.app.survivorsTimeout = 0.5
        var started = false
        h.app.onHostConnected = { _ in started = true }
        #expect(await h.remote.connect("dev") == .connected)
        #expect(await waitUntil { started })
        #expect(h.app.state(ofLeaf: dev.leaf) == .idle)
    }

    /// Hangar relaunched, and a hook comes before the list (or there is none): not the start of a process, so it lived on
    /// unseen and a dialog may have been missed.
    @Test func aHookOfASurvivorAllowsNothingBlindly() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.leaf("dev")
        func remote(_ kind: HookKind, _ fill: (inout EventMessage) -> Void = { _ in }) {
            var m = EventMessage(tab: dev.tab, leaf: dev.leaf, kind: kind, session: "s")
            fill(&m)
            h.app.handleRemote(host: "dev", .event(m))
        }
        func allowed() -> Bool {
            let s = h.app.statuses.status(dev.leaf)
            return s.canAllow(s.attention?.requestKey)
        }
        remote(.permissionRequest) { $0.tool = "Bash"; $0.command = "make" }
        #expect(h.app.state(ofLeaf: dev.leaf) == .waiting && !allowed())
        remote(.stop) { $0.backgroundTasks = [] }
        remote(.prompt)
        remote(.permissionRequest) { $0.tool = "Bash"; $0.command = "make" }
        #expect(allowed())
        // A new process is seen from its start.
        h.app.signal(.relaunched, leaf: dev.leaf)
        remote(.sessionStart) { $0.source = "startup" }
        remote(.permissionRequest) { $0.tool = "Bash"; $0.command = "make" }
        #expect(allowed())
    }

    /// `/clear` and a compaction are told as a SessionStart too, by the process that lived on.
    @Test(arguments: ["compact", "clear"]) func aNewConversationOfASurvivorIsNoStart(source: String) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.leaf("dev")
        func remote(_ kind: HookKind, _ fill: (inout EventMessage) -> Void) {
            var m = EventMessage(tab: dev.tab, leaf: dev.leaf, kind: kind, session: "s")
            fill(&m)
            h.app.handleRemote(host: "dev", .event(m))
        }
        remote(.sessionStart) { $0.source = source }
        remote(.permissionRequest) { ($0.tool, $0.command, $0.fromAgent, $0.inSubagent) = ("Bash", "make", "a1", true) }
        let s = h.app.statuses.status(dev.leaf)
        #expect(s.state == .waiting && !s.canAllow(s.attention?.requestKey))
    }

    private func restored(_ h: Harness, _ kind: LeafKind, in l: (tab: UUID, leaf: UUID)) throws -> UUID {
        let t = task(h, l)
        var tab = UUID()
        h.app.perform { tab = $0.addTab(taskId: t.id, kind: kind) }
        let leaf = try #require(task(h, l).tabs.first { $0.id == tab }).root.leaves[0].id
        h.app.restoredLeaves.insert(leaf)
        return leaf
    }

    /// A tmux on the fake server that lists `sessions` (a file, its path returned); the agents' hooks are on, nothing is installed.
    @discardableResult private func tmux(_ h: Harness, sessions: [UUID], hooks: Bool = true) async throws -> String {
        h.app.autoUpgradeRemote = false
        try h.app.setConfig("claude_integration", flag: true) { $0.claudeIntegration = true }
        try h.app.setConfig("claude_hooks", flag: hooks) { $0.claudeHooks = hooks }
        try h.app.setConfig("codex_integration", flag: true) { $0.codexIntegration = true }
        h.app.setHostDecision("dev", connect: true)
        let tmux = h.bin + "/tmux", list = h.root + "/sessions"
        try sessions.map(remoteSessionName).joined(separator: "\n").write(toFile: list, atomically: true, encoding: .utf8)
        try writeScript("#!/bin/sh\nb=${0%/*}\n[ \"$3\" = list-sessions ] && [ -f \"${b%/*}/hang-list\" ] && { echo $$ > \"${b%/*}/tool.pid\"; exec sleep 300; }\n[ \"$3\" = list-sessions ] && cat \"${b%/*}/sessions\" || echo 'tmux 3.4'\n", to: tmux)
        try await RemoteHostsTests.run(tmux, ["-V"])
        return list
    }

    /// A dialog that opened out of sight may still be on screen: «Разрешить» stays off until a Stop, though the agent was heard.
    @Test(arguments: [LostSight.Reason.connection, .relaunch]) func nothingIsAllowedBlindlyAfterALoss(reason: LostSight.Reason) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.leaf("dev")
        func allowed(_ agent: String?) -> Bool {
            hook(h, dev, .permissionRequest) { ($0.tool, $0.command, $0.fromAgent, $0.inSubagent) = ("Bash", "make", agent, agent == nil ? nil : true) }
            let s = h.app.statuses.status(dev.leaf)
            defer { hook(h, dev, .tool) { ($0.tool, $0.command, $0.fromAgent, $0.inSubagent) = ("Bash", "make", agent, agent == nil ? nil : true) } }
            return s.canAllow(s.attention?.requestKey)
        }
        func jobs(_ ids: String...) -> (inout EventMessage) -> Void {
            { $0.backgroundTasks = ids.map { BackgroundTask(id: $0, kind: .subagent, title: $0) } }
        }
        hook(h, dev, .prompt)
        #expect(allowed("a1"))
        h.app.signal(.lost(reason), leaf: dev.leaf)
        #expect(!allowed("a1"))
        #expect(!allowed(nil) && h.app.state(ofLeaf: dev.leaf) == .working)
        #expect(!allowed("a1"))
        // Claude starts a turn of its own while a subagent's dialog is open.
        hook(h, dev, .prompt)
        #expect(!allowed("a1"))
        // The main agent's dialog is over; one of a subagent that lived then may not be.
        hook(h, dev, .stop, jobs("a1"))
        #expect(!allowed("a2"))
        hook(h, dev, .prompt)
        hook(h, dev, .stop, jobs())
        hook(h, dev, .prompt)
        #expect(allowed(nil) && allowed("a3"))
    }

    /// No socket forwarded or no client for it there: no hook can come, so nothing would end «неизвестно». What is unknown already
    /// stays: idle would be a guess, and closing would then stop the agent without a question.
    @Test func aServerThatCannotTellAddsNoUnknown() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.leaf("dev")
        try h.flag("noforward")
        #expect(await h.remote.connect("dev") == .connected)
        hook(h, dev, .prompt)
        h.killMaster()
        #expect(await waitUntil { h.lost == ["dev"] })
        #expect(h.app.state(ofLeaf: dev.leaf) == .working)
        try FileManager.default.removeItem(atPath: h.fakeDir + "/noforward")
        #expect(await h.remote.connect("dev") == .connected)
        h.remote.disconnect("dev")
        #expect(h.app.state(ofLeaf: dev.leaf) == .unknown)
        #expect(await h.remote.connect("dev") == .connected)
        hook(h, dev, .permissionRequest) { $0.tool = "Bash"; $0.command = "make" }
        h.remote.disconnect("dev")
        // Back, but refused this time; then given up on.
        try h.flag("noforward")
        #expect(await h.remote.connect("dev") == .connected)
        for step in ["connected", "given up"] {
            if step == "given up" { h.app.remote.onUnreachable?("dev") }
            #expect(h.app.state(ofLeaf: dev.leaf) == .unknown, "\(step)")
            #expect(h.app.attentionItems.contains { $0.leafId == dev.leaf && $0.uncertain }, "\(step)")
        }
        // Archiving and closing ask first.
        var risks = ArchiveRisks()
        h.app.noteTabs(of: [task(h, dev)], in: &risks)
        #expect(risks.agents[dev.leaf] != nil)
        var asked: [String] = []
        var ctx = ActionContext(app: h.app)
        ctx.confirm = { title, _, _, _ in asked.append(title) }
        Action.closeTab.perform(.tab(task: task(h, dev).id, tab: dev.tab), ctx)
        #expect(asked == [L10n.paneAgentWorking] && h.app.statuses.leaves[dev.leaf] != nil)
        // tabs_wait goes on: it is neither at its prompt nor waiting for all we know.
        let wait = await h.app.waitForTab(dev, for: .any, timeout: .milliseconds(50))
        #expect(wait.status == "still-running")
        hook(h, dev, .stop)
        #expect(h.app.state(ofLeaf: dev.leaf) == .done)
        var info = try #require(h.remote.hosts["dev"])
        info.socket = .ready
        #expect(info.canHear)
        info.report?.socketClient = nil
        #expect(!info.canHear)
    }

    @Test func unknownNeverClaimsMore() {
        #expect(taskState([.unknown, .done, .idle]) == .unknown && taskState([.working, .unknown]) == .working)
        #expect(!needsAction(.unknown) && StatusMark.icon(.unknown) == .unknown)
        for f in [TabWaitFor.any, .idle, .waiting] { #expect(!tabWaitOver(.unknown, for: f)) }
        #expect(subSessionStatus(SubSessionWatch(created: .distantPast), state: .unknown, detached: nil, screenBusy: false, now: Date()) == .running)
    }
}
