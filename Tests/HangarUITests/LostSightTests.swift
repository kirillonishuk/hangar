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
        h.app.perform { $0.selectProject(nil) }
        #expect(h.app.waitingElsewhere().map(\.name) == ["dev"])
        h.killMaster()
        #expect(await waitUntil { h.app.state(ofLeaf: dev.leaf) == .unknown })
        // Nowhere does it claim to wait or to work; the entry stays, marked and without «Разрешить».
        let t = task(h, dev)
        #expect(h.app.waitingElsewhere().isEmpty && h.app.tabBadge(t.projectId) == ProjectBadge(state: .unknown))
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
        #expect(h.app.sessionStatus(of: t).text.hasPrefix("неизвестно: связь прерывалась\n"))
        hook(h, dev, .tool) { $0.tool = "Read"; $0.fromAgent = "a1"; $0.inSubagent = true }
        #expect(h.app.state(ofLeaf: dev.leaf) == .unknown)
        hook(h, dev, .stop)
        #expect(h.app.state(ofLeaf: dev.leaf) == .done && h.app.attentionItems.allSatisfy { !$0.uncertain })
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
        let dev = h.leaf("dev"), other = h.leaf("other"), local = h.leaf("local")
        try h.app.setConfig("claude_integration", flag: true) { $0.claudeIntegration = true }
        try h.app.setConfig("claude_hooks", flag: hooks) { $0.claudeHooks = hooks }
        for host in ["dev", "other"] { h.app.setHostDecision(host, connect: true) }
        let tmux = h.bin + "/tmux"
        try writeScript("#!/bin/sh\necho 'tmux 3.4'\n[ \"$3\" = list-sessions ] && echo \(remoteSessionName(dev.leaf)) || :\n", to: tmux)
        try await RemoteHostsTests.run(tmux, ["-V"])
        for host in ["dev", "other"] {
            #expect(await h.remote.connect(host) == .connected)
            await h.app.findSurvivors(host: host)
        }
        #expect(h.app.state(ofLeaf: dev.leaf) == (hooks ? .unknown : .idle))
        #expect(h.app.state(ofLeaf: other.leaf) == .idle && h.app.state(ofLeaf: local.leaf) == .idle)
        guard hooks else { return }
        #expect(h.app.sessionStatus(of: task(h, dev)).text == "неизвестно: Hangar перезапущен")
        // A new process there tells of itself.
        hook(h, dev, .sessionStart) { $0.source = "resume" }
        #expect(h.app.state(ofLeaf: dev.leaf) == .idle)
        await h.app.findSurvivors(host: "dev")
        #expect(h.app.state(ofLeaf: dev.leaf) == .idle)
    }

    @Test func unknownNeverClaimsMore() {
        #expect(taskState([.unknown, .done, .idle]) == .unknown && taskState([.working, .unknown]) == .working)
        #expect(!needsAction(.unknown) && StatusMark.icon(.unknown) == .unknown)
        for f in [TabWaitFor.any, .idle, .waiting] { #expect(!tabWaitOver(.unknown, for: f)) }
        #expect(subSessionStatus(SubSessionWatch(created: .distantPast), state: .unknown, detached: nil, screenBusy: false, now: Date()) == .running)
    }
}
