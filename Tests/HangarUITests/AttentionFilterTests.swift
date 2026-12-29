import AgentStatus
import AppKit
import Foundation
import Testing
@testable import HangarUI
import Workspace

/// «Все, кто ждёт» (HD-067): the list over every tab.
@MainActor @Suite struct AttentionFilterTests {
    @Test func everyTabsWaitingAndFailedInTabOrder() {
        var s = WorkspaceState()
        let app = s.addProject(name: "app", path: "/a")
        let quiet = s.addProject(name: "quiet", path: "/q")
        let web = s.addProject(name: "web", path: "/w")
        let waiting = s.addTask(projectId: app, name: "waiting")
        let working = s.addTask(projectId: app, name: "working")
        let failed = s.addTask(projectId: app, name: "failed")
        _ = s.addTask(projectId: quiet, name: "done")
        let pinned = s.addTask(projectId: web, name: "pinned")
        s.setPinned(taskId: pinned, true)
        let archived = s.addTask(projectId: web, name: "archived")
        s.archiveTask(id: archived)
        s.hideTab(web)
        let free = s.addFreeChat(name: "free", kind: .claude, autoNamed: false).task
        let asleep = s.addFreeChat(name: "asleep", kind: .claude, autoNamed: false).task
        s.sleepFreeChat(taskId: asleep)
        let states: [UUID: AgentState] = [waiting: .waiting, working: .working, failed: .failed, pinned: .waiting, archived: .waiting, free: .failed, asleep: .waiting]

        let groups = attentionGroups(s) { states[$0.id] ?? .done }
        #expect(groups.map(\.tab) == [.chats, .project(app), .project(web)])
        #expect(groups.map(\.title) == [L10n.sectionChats, "app", "web"])
        #expect(groups.map { $0.tasks.map(\.id) } == [[free], [waiting, failed], [pinned]])
    }

    @Test func limitAndServersCountToo() {
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: "/a")
        let limited = s.addTask(projectId: p, name: "limited")
        let shell = s.openHostShell(host: "dev").task
        let free = s.addFreeChat(name: "free", kind: .claude, autoNamed: false).task
        let states: [UUID: AgentState] = [limited: .limit, shell: .waiting, free: .waiting]
        let groups = attentionGroups(s) { states[$0.id] ?? .idle }
        #expect(groups.map(\.title) == [L10n.sectionChats, L10n.sectionSSHHosts, "app"])
        #expect(groups.map { $0.tasks.map(\.id) } == [[free], [shell], [limited]])
        #expect(Set(groups.map(\.id)).count == 3)
    }

    /// Whoever needs the user is either on the selected tab or in the block under it: any state, any place, any tab.
    /// Only chats of one name need their projects beside them (HD-197).
    @Test func namesakesAreFound() {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/p"), q = s.addProject(name: "q", path: "/q")
        for (project, name) in [(p, "Чат 1"), (q, "Чат 1"), (q, "Чат 2")] { _ = s.addTask(projectId: project, name: name) }
        #expect(s.tasks.map { hasNamesake($0, in: s.tasks) } == [true, true, false])
    }

    /// A row of another tab is compared with the selected tab's own rows too: its open chats, in «Чаты» the pinned ones.
    @Test func namesakesOnTheSelectedTab() {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/p"), q = s.addProject(name: "q", path: "/q")
        let open = s.addTask(projectId: p, name: "Чат 1"), archived = s.addTask(projectId: p, name: "Чат 2")
        let other = s.addTask(projectId: q, name: "Чат 1"), pinned = s.addTask(projectId: q, name: "Чат 2")
        s.archiveTask(id: archived)
        s.setPinned(taskId: pinned, true)
        let free = s.addFreeChat(name: "Чат 1", kind: .claude, autoNamed: false).task
        s.select(tab: .project(p))
        #expect(selectedTabChats(s).map(\.id) == [open])
        #expect(s.tasks.filter { [other, pinned].contains($0.id) }.map { hasNamesake($0, in: selectedTabChats(s)) } == [true, false])
        s.select(tab: .chats)
        #expect(Set(selectedTabChats(s).map(\.id)) == [pinned, free])
    }

    @Test(arguments: [AgentState.waiting, .failed, .limit]) func nobodyWaitsUnseen(state: AgentState) {
        var s = WorkspaceState()
        let shown = s.addProject(name: "shown", path: "/a"), closed = s.addProject(name: "closed", path: "/b")
        var all: [UUID] = []
        for p in [shown, closed] {
            let parent = s.addTask(projectId: p, name: "parent")
            let pinned = s.addTask(projectId: p, name: "pinned")
            s.setPinned(taskId: pinned, true)
            let sub = s.addSubSession(parent: parent, name: "sub", kind: .claude)!.task
            let subOfPinned = s.addSubSession(parent: pinned, name: "subOfPinned", kind: .claude)!.task
            all += [parent, pinned, sub, subOfPinned]
        }
        s.hideTab(closed)
        let free = (0..<9).map { s.addFreeChat(name: "f\($0)", kind: .claude, autoNamed: false).task }
        let shell = s.openHostShell(host: "dev").task
        all += free + [shell]
        let groups = attentionGroups(s) { _ in state }
        #expect(Set(groups.flatMap(\.tasks).map(\.id)) == Set(all))
        for tab in [WindowTab.project(shown), .project(closed), .chats, .servers] {
            let below = waitingElsewhere(groups, selected: tab).map(\.id)
            let own = s.tasks.filter { s.tab(of: $0) == tab || (tab == .chats && $0.pinned) }.map(\.id)
            #expect(Set(below).isDisjoint(with: own) && Set(below).union(own) == Set(all))
            #expect(below.count == Set(below).count)
        }
        #expect(waitingElsewhere(attentionGroups(s) { _ in .working }, selected: .project(shown)).isEmpty)
    }

    @Test func nothingWaitingIsEmpty() {
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: "/a")
        _ = s.addTask(projectId: p, name: "t")
        #expect(attentionGroups(s) { _ in .idle }.isEmpty)
        #expect(attentionGroups(WorkspaceState()) { _ in .waiting }.isEmpty)
    }

    @Test func optionCommandFTogglesByKeyCode() {
        // keyCode 3 is the F key in any layout (А in Russian).
        #expect(shortcut(keyCode: 3, modifiers: [.command, .option]) == .attentionFilter)
        #expect(Shortcut.attentionFilter.label == "⌥⌘F")
        #expect(L10n.help(L10n.allWaiting, .attentionFilter).hasSuffix("— ⌥⌘F"))
    }
}
