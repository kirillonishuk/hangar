import AgentStatus
import AppKit
import Foundation
import Testing
@testable import HangarUI
import Workspace

/// The sidebar of the selected tab (HD-185): what it lists, in what order, and that no chat drops out of every list.
@MainActor @Suite struct ProjectSidebarTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-sidebar-\(UUID().uuidString)")
    private func cleanup() { try? FileManager.default.removeItem(at: dir) }

    private func make(_ build: (inout WorkspaceState) -> Void) -> AppState {
        var s = WorkspaceState()
        build(&s)
        let app = AppState(state: s, store: StateStore(directory: dir.appendingPathComponent("state")),
                           config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        return app
    }

    private func names(_ rows: [(task: HangarTask, depth: Int)]) -> [String] { rows.map { String(repeating: "-", count: $0.depth) + $0.task.name } }

    /// Sub-chats stand under their parent wherever it is: among the pinned, among the rest; a pinned, archived or unknown
    /// parent never takes them away.
    @Test func pinnedFirstEachWithItsSubChats() throws {
        var p = UUID(), a = UUID(), b = UUID(), sub = UUID()
        let app = make { s in
            p = s.addProject(name: "app", path: "/a")
            a = s.addTask(projectId: p, name: "a")
            b = s.addTask(projectId: p, name: "b")
            _ = s.addTask(projectId: p, name: "c")
            sub = s.addSubSession(parent: b, name: "b1", kind: .claude)!.task
            _ = s.addSubSession(parent: sub, name: "b2", kind: .claude)
            _ = s.addSubSession(parent: a, name: "a1", kind: .claude)
            s.select(taskId: a)
        }
        defer { cleanup() }
        var rows = app.projectRows(p)
        #expect(rows.pinned.isEmpty && names(rows.rest) == ["a", "-a1", "b", "-b1", "--b2", "c"])
        app.setPinned(b, true)
        rows = app.projectRows(p)
        #expect(names(rows.pinned) == ["b", "-b1", "--b2"] && names(rows.rest) == ["a", "-a1", "c"])
        #expect(app.orderedTasks.map(\.name) == ["b", "b1", "b2", "a", "a1", "c"])
        // Folded: its sub-chats are out of the list and of the keys, not moved elsewhere.
        app.toggleSubsCollapsed(b)
        rows = app.projectRows(p)
        #expect(names(rows.pinned) == ["b"] && names(rows.rest) == ["a", "-a1", "c"])
        // A pinned sub-chat of an unpinned parent stands with the pinned; an archived parent leaves its own at the top.
        app.setPinned(b, false)
        app.toggleSubsCollapsed(b)
        app.setPinned(sub, true)
        rows = app.projectRows(p)
        #expect(names(rows.pinned) == ["b1", "-b2"] && names(rows.rest) == ["a", "-a1", "b", "c"])
        app.archive(taskId: a)
        #expect(names(app.projectRows(p).rest) == ["b", "c", "a1"])
    }

    /// Dragging counts the unpinned top rows; the pinned block and sub-chats stay where they are.
    @Test func reorderKeepsPinnedAndSubChats() {
        var p = UUID(), ids: [UUID] = []
        let app = make { s in
            p = s.addProject(name: "app", path: "/a")
            ids = ["a", "b", "c", "d"].map { s.addTask(projectId: p, name: $0) }
            _ = s.addSubSession(parent: ids[0], name: "a1", kind: .claude)
            _ = s.addSubSession(parent: ids[2], name: "c1", kind: .claude)
            s.setPinned(taskId: ids[0], true)
        }
        defer { cleanup() }
        #expect(names(app.projectRows(p).rest) == ["b", "c", "-c1", "d"])
        app.moveTask(ids[3], toGroupIndex: 0)
        #expect(names(app.projectRows(p).rest) == ["d", "b", "c", "-c1"] && names(app.projectRows(p).pinned) == ["a", "-a1"])
        app.moveTask(ids[2], toGroupIndex: 0)
        #expect(names(app.projectRows(p).rest) == ["c", "-c1", "d", "b"])
        app.moveTask(ids[2], toGroupIndex: 2)
        #expect(names(app.projectRows(p).rest) == ["d", "b", "c", "-c1"])
    }

    /// ⇧⌘[ and ⇧⌘] stay in the tab: a project's chats, or on «Общее» those without a project — never a pinned one of a project.
    @Test func keysWalkTheSelectedTab() {
        var a: [UUID] = [], b = UUID(), free: [UUID] = []
        let app = make { s in
            let p = s.addProject(name: "p", path: "/p"), q = s.addProject(name: "q", path: "/q")
            a = ["a1", "a2"].map { s.addTask(projectId: p, name: $0) }
            b = s.addTask(projectId: q, name: "b")
            s.setPinned(taskId: a[1], true)
            free = ["f1", "f2", "asleep"].map { s.addFreeChat(name: $0, kind: .claude, autoNamed: false).task }
            s.sleepFreeChat(taskId: free[2])
            s.select(taskId: a[0])
        }
        defer { cleanup() }
        var walked: [UUID?] = []
        for _ in 0..<3 { app.selectTask(offset: 1); walked.append(app.state.selectedTaskId) }
        #expect(walked == [a[1], a[0], a[1]])
        app.select(taskId: b)
        app.selectTask(offset: 1)
        #expect(app.state.selectedTaskId == b)
        app.select(taskId: free[0])
        for _ in 0..<4 { app.selectTask(offset: -1); #expect(free.prefix(2).contains(app.state.selectedTaskId!) && app.state.selectedProjectId == nil) }
        // No chat selected on the tab: the first one, or the last.
        app.perform { $0.select(taskId: nil) }
        app.selectTask(offset: 1)
        #expect(app.state.selectedTaskId == app.orderedTasks.first?.id)
    }

    /// Every open chat is a row of its own tab, or folded under a row there.
    @Test func everyOpenChatHasARow() {
        var projects: [UUID] = []
        let app = make { s in
            for n in ["p", "q"] {
                let p = s.addProject(name: n, path: "/" + n)
                projects.append(p)
                let chats = (0..<3).map { s.addTask(projectId: p, name: "\(n)\($0)") }
                let sub = s.addSubSession(parent: chats[0], name: "sub", kind: .claude)!.task
                _ = s.addSubSession(parent: sub, name: "subsub", kind: .claude)
                s.setPinned(taskId: n == "p" ? chats[0] : sub, true)
                s.archiveTask(id: chats[2])
            }
            s.hideTab(projects[1])
            for i in 0..<9 { _ = s.addFreeChat(name: "f\(i)", kind: .claude, autoNamed: false) }
        }
        defer { cleanup() }
        for id in projects {
            app.selectProject(id)
            #expect(Set(app.orderedTasks.map(\.id)) == Set(app.state.tasks(in: id).map(\.id)))
        }
        app.selectProject(nil)
        #expect(Set(app.orderedTasks.map(\.id)) == Set(app.tabChats(nil).map(\.id)))
        #expect(app.pinnedTasks.count == 2)
    }

    /// «Все, кто ждёт» replaces any tab's list until a tab is clicked; opening a chat from it keeps it.
    @Test func aTabClosesTheWaitingList() {
        var p = UUID(), chat = UUID()
        let app = make { s in
            p = s.addProject(name: "p", path: "/p")
            chat = s.addTask(projectId: p, name: "a")
        }
        defer { cleanup() }
        app.perform { $0.attentionOnly = true }
        app.select(taskId: chat)
        #expect(app.state.attentionOnly)
        app.selectProject(p)
        #expect(!app.state.attentionOnly && app.state.selectedTaskId == chat)
    }

    /// A project is renamed on its tab: no field for a closed one.
    @Test func closedTabHasNoRenameField() {
        var p = UUID()
        let app = make { p = $0.addProject(name: "p", path: "/p") }
        defer { cleanup() }
        #expect(Action.rename.isEnabled(for: .project(p), app: app))
        app.perform { $0.hideTab(p) }
        #expect(!Action.rename.isEnabled(for: .project(p), app: app))
    }
}
