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
        #expect(h.app.heldHooks[s.leaf]?.events.count == 3 && h.app.state(ofLeaf: s.leaf) == .working)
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
        // Not connected: no answer.
        send(h, s, .prompt, "s2", pid: 9)
        #expect(await waitUntil { h.app.heldHooks[s.leaf] == nil })
        #expect(h.app.statuses.status(s.leaf).shellSession == "s1")
        #expect(await h.remote.connect("dev") == .connected)
        send(h, s, .prompt, "s2", pid: 9)
        #expect(h.app.heldHooks[s.leaf] != nil)
        #expect(await waitUntil { h.app.heldHooks[s.leaf] == nil })
        send(h, s, .stop, "s2", pid: 9)  // asks nothing
        #expect(h.app.heldHooks[s.leaf] == nil)
        #expect(h.app.statuses.status(s.leaf).shellSession == "s1" && h.app.state(ofLeaf: s.leaf) == .working)
    }

    @Test func heldEventsAreBounded() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let s = try shell(h, "dev")
        send(h, s, .prompt, "s1", pid: getpid())
        send(h, s, .prompt, "s2", pid: 9)
        for _ in 0..<100 { send(h, s, .tool, "s2", pid: 9, tool: "Bash") }
        #expect(h.app.heldHooks[s.leaf]?.events.count == HeldHooks.limit)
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
