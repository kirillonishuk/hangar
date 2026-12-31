import AgentStatus
import ControlServer
import Foundation
import Testing
@testable import HangarUI
import TestSupport
import Workspace

/// A claude run by hand in a shell is gone: nothing of it is left but a result nobody has seen (HD-200).
@MainActor @Suite struct ShellExitTests {
    typealias Harness = RemoteHostsTests.Harness

    private func shell(_ h: Harness, _ project: String = "local") throws -> (tab: UUID, leaf: UUID) {
        let task = try #require(h.app.state.tasks.first { $0.name == project }).id
        h.app.perform { $0.addTab(taskId: task, kind: .shell) }
        let tab = try #require(h.app.state.tasks.first { $0.id == task }?.tabs.last)
        return (tab.id, tab.root.leaves[0].id)
    }

    private func send(_ h: Harness, _ s: (tab: UUID, leaf: UUID), _ kind: HookKind, _ session: String = "s1", pid: Int32? = nil,
                      _ fill: (inout EventMessage) -> Void = { _ in }) {
        var m = EventMessage(tab: s.tab, leaf: s.leaf, kind: kind, session: session)
        m.claudePid = pid
        fill(&m)
        h.app.handle(.event(m))
    }

    private func show(_ h: Harness, _ s: (tab: UUID, leaf: UUID), _ on: Bool) throws {
        let task = try #require(h.app.location(ofLeaf: s.leaf)).task
        h.app.perform { $0.select(taskId: task) }
        h.app.screenShown = { on }
        h.app.refreshSeen()
    }

    /// The end of a session that failed, hit the limit or answered shows until it is looked at, then the shell is a shell again.
    @Test(arguments: ["error", "rate_limit", "done"]) func whatIsLeftOfAnEndedClaudeGoesOnceSeen(end: String) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        var cleared = 0
        h.app.onAttention = { if $1 == nil { cleared += 1 } }
        let s = try shell(h)
        try show(h, s, false)
        send(h, s, .prompt)
        send(h, s, end == "done" ? .stop : .stopFailure) { $0.error = end == "done" ? nil : end }
        send(h, s, .sessionEnd) { $0.source = "prompt_input_exit" }
        let left: AgentState = ["error": .failed, "rate_limit": .limit][end] ?? .done
        #expect(h.app.state(ofLeaf: s.leaf) == left && h.app.attentionItems.count == 1)
        try show(h, s, true)
        #expect(h.app.statuses.status(s.leaf) == LeafStatus() && h.app.attentionItems.isEmpty && cleared == 1)
        // In view when it ends: seen at once.
        send(h, s, .prompt)
        send(h, s, end == "done" ? .stop : .stopFailure) { $0.error = end == "done" ? nil : end }
        #expect(h.app.state(ofLeaf: s.leaf) == left)
        send(h, s, .sessionEnd) { $0.source = "prompt_input_exit" }
        #expect(h.app.statuses.status(s.leaf) == LeafStatus())
    }

    private func process() throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["300"]
        try p.run()
        return p
    }

    /// `kill -9`: no SessionEnd comes, the kernel tells of the exit.
    @Test func aKilledClaudeStopsWorking() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        h.app.watchExit = watchProcessExit
        let s = try shell(h), p = try process()
        defer { p.terminate() }
        send(h, s, .prompt, pid: p.processIdentifier)
        send(h, s, .permissionRequest, pid: p.processIdentifier) { $0.tool = "Bash"; $0.command = "make" }
        #expect(h.app.state(ofLeaf: s.leaf) == .waiting)
        kill(p.processIdentifier, SIGKILL)
        #expect(await waitUntil { h.app.statuses.status(s.leaf) == LeafStatus() })
        #expect(h.app.attentionItems.isEmpty && h.app.workingLeafCount == 0)
    }

    /// Gone before Hangar could look (a hook heard after its claude died): the same.
    @Test func aClaudeAlreadyGoneDoesNotWork() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        h.app.watchExit = watchProcessExit
        let s = try shell(h), p = try process()
        kill(p.processIdentifier, SIGKILL)
        #expect(await waitUntil { !p.isRunning })
        send(h, s, .prompt, pid: p.processIdentifier)
        #expect(await waitUntil { h.app.statuses.status(s.leaf) == LeafStatus() })
    }

    /// Only the process that leads now ends the state: not an earlier one, nor an earlier session under the same number.
    @Test func anEarlierProcessEndsNothing() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        var exits: [() -> Void] = [], cancelled = 0
        h.app.watchExit = { _, exited in
            exits.append(exited)
            return { cancelled += 1 }
        }
        let s = try shell(h)
        send(h, s, .prompt, pid: 7)
        send(h, s, .tool, pid: 7)
        #expect(exits.count == 1)
        send(h, s, .sessionEnd, pid: 7) { $0.source = "other" }
        #expect(cancelled == 1 && h.app.shellAgentWatches.isEmpty)
        send(h, s, .prompt, "s2", pid: 7)  // the number went to the next claude
        exits[0]()
        #expect(h.app.state(ofLeaf: s.leaf) == .working)
        exits[1]()
        #expect(h.app.statuses.status(s.leaf) == LeafStatus())
        // A closed tab is watched no more; a server's pid never is.
        send(h, s, .prompt, "s3", pid: 7)
        let task = try #require(h.app.location(ofLeaf: s.leaf)).task
        h.app.perform { $0.closeTab(taskId: task, tabId: s.tab) }
        #expect(h.app.shellAgentWatches.isEmpty && cancelled == 2)
        send(h, try shell(h, "dev"), .prompt, "s4", pid: 7)
        #expect(exits.count == 3)
    }
}
