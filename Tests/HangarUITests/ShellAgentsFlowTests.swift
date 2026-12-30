import AgentStatus
import ControlServer
import Foundation
import Testing
@testable import HangarUI
import TestSupport
import Workspace

/// A claude run by hand in a shell (HD-181), on the RemoteHostsTests harness (fake ssh only).
@MainActor @Suite struct ShellAgentsFlowTests {
    typealias Harness = RemoteHostsTests.Harness

    private func shell(_ h: Harness, _ project: String) throws -> (tab: UUID, leaf: UUID) {
        let task = try #require(h.app.state.tasks.first { $0.name == project }).id
        h.app.perform { $0.addTab(taskId: task, kind: .shell) }
        let tab = try #require(h.app.state.tasks.first { $0.id == task }?.tabs.last)
        return (tab.id, tab.root.leaves[0].id)
    }

    private func send(_ h: Harness, _ s: (tab: UUID, leaf: UUID), _ kind: HookKind, _ session: String, pid: Int32?, source: String? = nil,
                      tool: String? = nil, command: String? = nil) {
        var m = EventMessage(tab: s.tab, leaf: s.leaf, kind: kind, session: session, source: source, tool: tool, command: command)
        m.claudePid = pid
        h.app.handle(.event(m))
    }

    /// A background subagent's row, which only its own claude's hooks (or its end) can take away.
    private func launch(_ h: Harness, _ s: (tab: UUID, leaf: UUID), _ session: String, pid: Int32?) {
        for kind in [HookKind.subagentStart, .tool] {
            var m = EventMessage(tab: s.tab, leaf: s.leaf, kind: kind, session: session, tool: kind == .tool ? "Agent" : nil)
            (m.claudePid, m.toolUseId, m.agentId, m.title) = (pid, "t-\(session)", "a-\(session)", session)
            m.backgrounded = kind == .tool
            h.app.handle(.event(m))
        }
    }

    /// Another claude leads: the rows of the dead one go, whichever way the shell changed hands.
    @Test func aTakeoverClearsTheRows() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        h.app.processAlive = { _ in false }
        for pid: (Int32?, Int32?) in [(7, 9), (nil, nil)] {  // a dead pid; claude without pids
            let s = try shell(h, "local")
            send(h, s, .prompt, "s1", pid: pid.0)
            launch(h, s, "s1", pid: pid.0)
            send(h, s, .stop, "s1", pid: pid.0)
            #expect(h.app.subagents[s.leaf]?.shown.map(\.title) == ["s1"])
            send(h, s, .sessionStart, "s2", pid: pid.1, source: "startup")
            #expect(h.app.statuses.status(s.leaf).shellSession == "s2" && h.app.subagents[s.leaf] == nil)
        }
        // SessionStart was lost: its first prompt takes over just the same.
        let s = try shell(h, "local")
        send(h, s, .prompt, "s1", pid: 7)
        launch(h, s, "s1", pid: 7)
        send(h, s, .prompt, "s2", pid: 9)
        #expect(h.app.statuses.status(s.leaf).shellSession == "s2" && h.app.subagents[s.leaf] == nil)
        let t = try shell(h, "local")
        send(h, t, .prompt, "s1", pid: nil)
        launch(h, t, "s1", pid: nil)
        for _ in 0..<2 { send(h, t, .prompt, "s2", pid: nil) }
        #expect(h.app.statuses.status(t.leaf).shellSession == "s2" && h.app.subagents[t.leaf] == nil)
    }

    @Test func aRemoteTakeoverClearsTheRows() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let s = try shell(h, "dev")
        let dead = try await deadPid()
        send(h, s, .prompt, "s1", pid: dead)
        launch(h, s, "s1", pid: dead)
        // Under parallel load the fake ssh may miss the bounded wait: each prompt asks again.
        for _ in 0..<5 where h.app.statuses.status(s.leaf).shellSession == "s1" {
            #expect(h.app.subagents[s.leaf]?.shown.count == 1)
            send(h, s, .prompt, "s2", pid: 9)
            #expect(await waitUntil { h.app.heldHooks[s.leaf] == nil })
        }
        #expect(h.app.statuses.status(s.leaf).shellSession == "s2" && h.app.subagents[s.leaf] == nil)
    }

    /// A pid nobody has (any more).
    private func deadPid() async throws -> Int32 {
        try await RemoteHostsTests.offMain {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try p.run()
            p.waitUntilExit()
            return p.processIdentifier
        }
    }

    /// Killed mid-turn on this Mac: the next claude there takes the shell with its first event.
    @Test func localTakeover() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "local")
        var dead: Set<Int32> = []
        h.app.processAlive = { !dead.contains($0) }
        send(h, s, .prompt, "s1", pid: 7)
        send(h, s, .permissionRequest, "s1", pid: 7, tool: "Bash", command: "make")
        // A nested `claude -p` of a living leader: nothing of it counts, not even for `tabs_wait`.
        let ends = h.app.turnEnds[s.leaf]
        for kind in [HookKind.sessionStart, .prompt, .stop, .sessionEnd] { send(h, s, kind, "nested", pid: 8, source: "startup") }
        #expect(h.app.state(ofLeaf: s.leaf) == .waiting && h.app.turnEnds[s.leaf] == ends)
        dead = [7]
        send(h, s, .sessionStart, "s2", pid: 9, source: "startup")
        #expect(h.app.state(ofLeaf: s.leaf) == .idle && h.app.statuses.status(s.leaf).shellSession == "s2")
        send(h, s, .prompt, "s2", pid: 9)
        #expect(h.app.state(ofLeaf: s.leaf) == .working)
    }

    @Test func aProcessOfAnotherUserIsAlive() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(h.app.processAlive(1))
        #expect(!h.app.processAlive(try await deadPid()))
    }

    /// On a server the answer takes time: what came meanwhile is applied afterwards, in order.
    @Test func remoteTakeoverKeepsEventsInFlight() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: try await deadPid())
        send(h, s, .sessionStart, "s2", pid: 9, source: "startup")
        send(h, s, .prompt, "s2", pid: 9)
        send(h, s, .permissionRequest, "s2", pid: 9, tool: "Bash", command: "make")
        #expect(h.app.heldHooks[s.leaf]?.agents.first?.events.count == 3 && h.app.state(ofLeaf: s.leaf) == .working)
        #expect(await waitUntil { h.app.heldHooks[s.leaf] == nil })
        // Under parallel load the fake ssh may miss the bounded wait: then the next prompt asks again.
        if h.app.statuses.status(s.leaf).shellSession == "s1" {
            send(h, s, .prompt, "s2", pid: 9)
            send(h, s, .permissionRequest, "s2", pid: 9, tool: "Bash", command: "make")
            #expect(await waitUntil { h.app.heldHooks[s.leaf] == nil })
        }
        let status = h.app.statuses.status(s.leaf)
        #expect(status.shellSession == "s2" && status.state == .waiting && status.inTurn && status.attention?.command == "make")
    }

    @Test func remoteLeaderAliveOrUnknownKeepsTheShell() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        // Not connected: no answer, so whose turn it is stays open.
        send(h, s, .prompt, "s2", pid: 9)
        #expect(await waitUntil { h.app.state(ofLeaf: s.leaf) == .unknown })
        #expect(h.app.statuses.status(s.leaf).shellSession == "s1")
        #expect(await h.remote.connect("dev") == .connected)
        send(h, s, .prompt, "s2", pid: 9)
        #expect(h.app.heldHooks[s.leaf] != nil)
        #expect(await waitUntil { h.app.heldHooks[s.leaf] == nil })
        send(h, s, .stop, "s2", pid: 9)  // asks nothing
        #expect(h.app.heldHooks[s.leaf] == nil)
        #expect(h.app.statuses.status(s.leaf).shellSession == "s1" && h.app.state(ofLeaf: s.leaf) == .working)
    }

    /// The server does not say whether the first claude is alive (HD-200): what the second one asks shows, the rest is unknown.
    @Test func aRequestSurvivesASilentServer() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        var told: [Attention?] = []
        h.app.onAttention = { told.append($1) }
        send(h, s, .prompt, "s1", pid: try await deadPid())
        send(h, s, .prompt, "s2", pid: 9)
        send(h, s, .permissionRequest, "s2", pid: 9, tool: "Bash", command: "make")
        try #require(await waitUntil { h.app.state(ofLeaf: s.leaf) == .waiting })
        let asked = try #require(h.app.statuses.status(s.leaf).attention)
        #expect(asked.command == "make" && !h.app.statuses.status(s.leaf).canAllow(asked.requestKey) && h.app.workingLeafCount == 0)
        // Answered there: nobody is known to work or to wait.
        send(h, s, .tool, "s2", pid: 9, tool: "Bash", command: "make")
        #expect(h.app.state(ofLeaf: s.leaf) == .unknown && h.app.attentionItems.isEmpty)
        send(h, s, .permissionRequest, "s2", pid: 9, tool: "Bash", command: "test")
        let key = try #require(h.app.statuses.status(s.leaf).attention?.requestKey)
        // The server answers at last: the first is dead, the second leads, its request is the same one and is not announced again.
        #expect(await h.remote.connect("dev") == .connected)
        let before = told.count
        for _ in 0..<5 where h.app.statuses.status(s.leaf).shellSession == "s1" {
            send(h, s, .subagentStop, "s2", pid: 9)
            #expect(await waitUntil { h.app.heldHooks[s.leaf]?.asking != true })
        }
        let status = h.app.statuses.status(s.leaf)
        #expect(status.shellSession == "s2" && status.state == .waiting && status.inTurn && h.app.heldHooks[s.leaf] == nil)
        #expect(status.attention?.requestKey == key && told.count == before)
    }

    /// Keeps asking until the server's answer is in (under load the fake ssh may miss one).
    private func untilAnswered(_ h: Harness, _ s: (tab: UUID, leaf: UUID), _ session: String, pid: Int32) async {
        for _ in 0..<5 where h.app.heldHooks[s.leaf] != nil {
            #expect(await waitUntil { h.app.heldHooks[s.leaf]?.asking != true })
            if h.app.heldHooks[s.leaf] != nil { send(h, s, .subagentStop, session, pid: pid) }
        }
    }

    /// A third claude there does not push out the second one, whose dialog waits.
    @Test func everySessionsRequestIsKept() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: try await deadPid())
        send(h, s, .prompt, "s2", pid: getpid())
        send(h, s, .permissionRequest, "s2", pid: getpid(), tool: "Bash", command: "make")
        try #require(await waitUntil { h.app.state(ofLeaf: s.leaf) == .waiting })
        let key = h.app.statuses.status(s.leaf).attention?.requestKey
        send(h, s, .sessionStart, "s3", pid: 10, source: "startup")
        send(h, s, .prompt, "s3", pid: 10)
        #expect(h.app.statuses.status(s.leaf).attention?.requestKey == key && h.app.state(ofLeaf: s.leaf) == .waiting)
        send(h, s, .permissionRequest, "s2", pid: getpid(), tool: "Bash", command: "test")
        #expect(h.app.statuses.status(s.leaf).attention?.command == "test")
        // The first is dead, the second leads and lives: the third was nested in it.
        #expect(await waitUntil { h.app.heldHooks[s.leaf]?.asking != true })
        #expect(await h.remote.connect("dev") == .connected)
        send(h, s, .subagentStop, "s2", pid: getpid())
        await untilAnswered(h, s, "s3", pid: 10)
        let status = h.app.statuses.status(s.leaf)
        #expect(h.app.heldHooks[s.leaf] == nil && status.shellSession == "s2" && status.state == .waiting)
        #expect(status.requests.map(\.attention.command) == ["make", "test"])
    }

    /// Only the newest events are kept; a question among the older ones is still open.
    @Test func aRequestOutlivesTheLimit() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: try await deadPid())
        send(h, s, .prompt, "s2", pid: 9)
        send(h, s, .permissionRequest, "s2", pid: 9, tool: "Bash", command: "make")
        for _ in 0..<HeldAgent.limit + 8 { send(h, s, .subagentStop, "s2", pid: 9) }
        await untilAnswered(h, s, "s2", pid: 9)
        let status = h.app.statuses.status(s.leaf)
        #expect(status.shellSession == "s2" && status.state == .waiting && status.attention?.command == "make" && status.inTurn)
    }

    /// Bounded: the quiet ones give way, a question does not.
    @Test func heldAgentsAreBounded() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        send(h, s, .permissionRequest, "asks", pid: 100, tool: "Bash", command: "make")  // alone it is held too
        for n in 0..<Int32(20) { send(h, s, .prompt, "q\(n)", pid: 101 + n) }
        let held = try #require(h.app.heldHooks[s.leaf])
        #expect(held.agents.count == HeldHooks.agentLimit && held.agents.first?.pid == 100 && held.agents.last?.pid == 120)
        #expect(await waitUntil { h.app.statuses.status(s.leaf).attention?.command == "make" })
    }

    /// The selection in the dialog may have moved while it was held: «Разрешить» must not press ↩ after the hand-over.
    @Test func aHandedOverRequestIsNotAllowedBlindly() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        send(h, s, .prompt, "s2", pid: 9)
        send(h, s, .permissionRequest, "s2", pid: 9, tool: "Bash", command: "make")
        h.app.typed(leafId: s.leaf)
        send(h, s, .sessionEnd, "s1", pid: getpid(), source: "prompt_input_exit")
        let status = h.app.statuses.status(s.leaf)
        #expect(status.shellSession == "s2" && status.attention?.command == "make" && !status.canAllow(status.attention?.requestKey))
    }

    /// The leader's own unseen answer is not replaced by that of a `claude -p` that came and went.
    @Test(arguments: [true, false]) func anEndedChildDoesNotHideTheLeadersResult(killed: Bool) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        if killed { #expect(await h.remote.connect("dev") == .connected) }
        let s = try shell(h, "dev"), leader = killed ? try await deadPid() : getpid()
        for kind in [HookKind.prompt, .stop] { send(h, s, kind, "s1", pid: leader) }
        let key = try #require(h.app.statuses.status(s.leaf).attention?.requestKey)
        for kind in [HookKind.prompt, .stop, .sessionEnd] { send(h, s, kind, "child", pid: 9, source: "other") }
        if killed {
            for _ in 0..<5 where h.app.heldHooks[s.leaf] != nil {
                #expect(await waitUntil { h.app.heldHooks[s.leaf]?.asking != true })
                if h.app.heldHooks[s.leaf] != nil { send(h, s, .sessionEnd, "child", pid: 9, source: "other") }
            }
        } else {
            send(h, s, .sessionEnd, "s1", pid: leader, source: "other")
        }
        let status = h.app.statuses.status(s.leaf)
        #expect(h.app.heldHooks[s.leaf] == nil && status.attention?.requestKey == key)
        #expect(status.state == .done && status.unseen && status.shellSession == nil)
    }

    /// Full: who ended goes before who only has no question.
    @Test func endedHeldAgentsGiveWayFirst() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        for n in 0..<Int32(HeldHooks.agentLimit) { send(h, s, .prompt, "q\(n)", pid: 100 + n) }
        send(h, s, .sessionEnd, "q3", pid: 103, source: "other")
        send(h, s, .prompt, "new", pid: 200)
        #expect(h.app.heldHooks[s.leaf]?.agents.map(\.pid) == [100, 101, 102, 104, 105, 106, 107, 200])
        send(h, s, .prompt, "next", pid: 201)
        #expect(h.app.heldHooks[s.leaf]?.agents.map(\.pid) == [101, 102, 104, 105, 106, 107, 200, 201])
    }

    /// The leader speaks while the server is still being asked: the answer is no longer needed.
    @Test func aLeaderHeardMeanwhileStaysKnown() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        send(h, s, .prompt, "s2", pid: 9)
        send(h, s, .permissionRequest, "s1", pid: getpid(), tool: "Bash", command: "make")
        #expect(h.app.heldHooks[s.leaf] == nil)
        try await Task.sleep(for: .milliseconds(500))  // no answer comes at once here: not connected
        let status = h.app.statuses.status(s.leaf)
        #expect(status.state == .waiting && status.canAllow(status.attention?.requestKey))
    }

    /// It ends instead: the shell is the other one's, with what it asked.
    @Test func aLeadersEndHandsTheShellOver() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        send(h, s, .prompt, "s2", pid: 9)
        send(h, s, .permissionRequest, "s2", pid: 9, tool: "Bash", command: "make")
        send(h, s, .sessionEnd, "s1", pid: getpid(), source: "prompt_input_exit")
        let status = h.app.statuses.status(s.leaf)
        #expect(h.app.heldHooks[s.leaf] == nil && status.shellSession == "s2" && status.attention?.command == "make" && status.inTurn)
    }

    /// The first claude speaks up, or the server says it lives: the second was nested in it, and nothing of it is left.
    @Test(arguments: [true, false]) func aLivingLeaderTakesItsStateBack(heard: Bool) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        send(h, s, .prompt, "s2", pid: 9)
        send(h, s, .permissionRequest, "s2", pid: 9, tool: "Bash", command: "make")
        try #require(await waitUntil { h.app.state(ofLeaf: s.leaf) == .waiting })
        if heard {
            send(h, s, .tool, "s1", pid: getpid(), tool: "Read")
        } else {
            #expect(await h.remote.connect("dev") == .connected)
            for _ in 0..<5 where h.app.heldHooks[s.leaf] != nil {
                send(h, s, .subagentStop, "s2", pid: 9)
                #expect(await waitUntil { h.app.heldHooks[s.leaf]?.asking != true })
            }
        }
        #expect(h.app.heldHooks[s.leaf] == nil && h.app.attentionItems.isEmpty)
        #expect(h.app.state(ofLeaf: s.leaf) == .working && h.app.statuses.status(s.leaf).shellSession == "s1")
    }

    /// Events kept for an answer belong to that process of the tab.
    @Test func aRelaunchForgetsHeldEvents() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        send(h, s, .prompt, "s2", pid: 9)
        #expect(await waitUntil { h.app.state(ofLeaf: s.leaf) == .unknown })
        h.app.signal(.relaunched, leaf: s.leaf)
        #expect(h.app.heldHooks[s.leaf] == nil && h.app.state(ofLeaf: s.leaf) == .idle)
    }

    @Test func heldEventsAreBounded() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        send(h, s, .prompt, "s2", pid: 9)
        for _ in 0..<100 { send(h, s, .tool, "s2", pid: 9, tool: "Bash") }
        #expect(h.app.heldHooks[s.leaf]?.agents.first?.events.count == HeldAgent.limit)
        #expect(await waitUntil { h.app.heldHooks[s.leaf] == nil })
    }

    /// The installed hook in a claude tab carries `CLAUDE_PID`: its events count as before (HD-119 pids are another field).
    @Test func installedHookInAClaudeTab() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let t = h.leaf("local")
        send(h, (t.tab, t.leaf), .prompt, "main", pid: 7)
        #expect(h.app.state(ofLeaf: t.leaf) == .working && h.app.statuses.status(t.leaf).agentPid == nil)
        send(h, (t.tab, t.leaf), .stop, "nested", pid: 8)
        #expect(h.app.state(ofLeaf: t.leaf) == .working)
        send(h, (t.tab, t.leaf), .stop, "main", pid: 7)
        #expect(h.app.state(ofLeaf: t.leaf) == .done)
    }
}
