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
        #expect(groups.map(\.project) == [nil, app, web])
        #expect(groups.map(\.title) == [L10n.sectionChats, "app", "web"])
        #expect(groups.map { $0.tasks.map(\.id) } == [[free], [waiting, failed], [pinned]])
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
        #expect(L10n.help(L10n.attentionOnly, .attentionFilter).hasSuffix("— ⌥⌘F"))
    }
}
