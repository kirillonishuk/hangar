import AgentStatus
import ControlServer
import Foundation
import Testing
@testable import HangarUI
import Workspace

/// A server's tmux keeps the `HANGAR_TAB_ID` its agent was started with, also after the pane moved and Hangar was relaunched (HD-200).
@MainActor @Suite struct MovedRemoteTabTests {
    typealias Harness = RemoteHostsTests.Harness

    private func event(_ l: UUID, tab: UUID, _ kind: HookKind) -> ControlMessage {
        .event(EventMessage(tab: tab, leaf: l, kind: kind, session: "s"))
    }

    @Test func aMovedAgentIsHeardAfterARelaunch() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.leaf("dev"), old = UUID()
        h.app.restoredLeaves.insert(dev.leaf)
        h.app.handleRemote(host: "dev", event(dev.leaf, tab: old, .tool))
        #expect(h.app.state(ofLeaf: dev.leaf) == .working)
        h.app.handleRemote(host: "dev", event(dev.leaf, tab: old, .stop))
        #expect(h.app.state(ofLeaf: dev.leaf) == .done)
        // A bottom terminal is its own tab.
        let task = try #require(h.app.location(ofLeaf: dev.leaf)).task
        h.app.perform { $0.toggleDrawer(taskId: task) }
        let drawer = try #require(h.app.state.tasks.first { $0.id == task }?.drawer.leaf?.id)
        h.app.handleRemote(host: "dev", event(drawer, tab: old, .prompt))
        #expect(h.app.state(ofLeaf: drawer) == .working)
    }

    /// The leaf's host is the check: whatever tab an event names, a server reaches only its own leaves.
    @Test func anotherHostsLeafStaysOutOfReach() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.leaf("dev"), local = h.leaf("local")
        for l in [dev, local] {
            for tab in [l.tab, UUID()] { h.app.handleRemote(host: "other", event(l.leaf, tab: tab, .prompt)) }
            #expect(h.app.statuses.leaves[l.leaf] == nil)
        }
        h.app.handleRemote(host: "dev", event(local.leaf, tab: local.tab, .prompt))
        h.app.handleRemote(host: "dev", event(UUID(), tab: dev.tab, .prompt))
        // On this Mac the tab must still be the leaf's.
        h.app.handle(event(local.leaf, tab: UUID(), .prompt))
        #expect(h.app.statuses.leaves.isEmpty)
    }
}
