import AgentStatus
import AppKit
import ControlServer
import Exec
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

    /// ⇧⌘[ and ⇧⌘] stay in the tab: a project's chats, or on «Чаты» those without a project — never a pinned one of a project.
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
        for _ in 0..<4 { app.selectTask(offset: -1); #expect(free.prefix(2).contains(app.state.selectedTaskId!) && app.state.selectedTab == .chats) }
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
        app.selectTab(.chats)
        #expect(Set(app.orderedTasks.map(\.id)) == Set(app.tabChats(.chats).map(\.id)))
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

    // MARK: Who waits elsewhere

    /// Four failed before it, the last to stop, and still first: a waiting chat is never behind «Ещё N»; then the longest first.
    @Test func whoWaitsComesFirstThenTheLimitThenFailures() {
        var p = UUID(), chats: [UUID] = []
        let app = make { s in
            p = s.addProject(name: "p", path: "/p")
            chats = (0..<7).map { s.addTask(projectId: p, name: "c\($0)") }
            for (i, id) in chats.enumerated() { _ = s.addTab(taskId: id, kind: i == 4 ? .claude : .codex) }
            _ = s.addFreeChat(name: "f", kind: .claude, autoNamed: false)
        }
        defer { cleanup() }
        var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        app.clock = { now }
        func stop(_ i: Int, _ kind: HookKind, type: String? = nil, error: String? = nil) {
            let tab = app.state.tasks.first { $0.id == chats[i] }!.tabs[0]
            app.handle(.event(EventMessage(tab: tab.id, leaf: tab.root.leaves[0].id, kind: kind, notificationType: type, message: "m", error: error)))
            now += 60
        }
        for i in 0..<4 { stop(i, .stopFailure, error: "boom") }
        stop(4, .stopFailure, error: "rate_limit")
        stop(6, .notification, type: "permission_prompt")
        stop(5, .notification, type: "permission_prompt")
        let order = app.waitingElsewhere().map(\.id)
        #expect(order == [chats[6], chats[5], chats[4]] + chats[0..<4])
    }

    /// Failures and limits have their own time, whatever the order the chats were made in.
    @Test(arguments: ["boom", "rate_limit"]) func theOldestFailureIsFirst(error: String) {
        var chats: [UUID] = []
        let app = make { s in
            let p = s.addProject(name: "p", path: "/p")
            chats = (0..<4).map { s.addTask(projectId: p, name: "c\($0)") }
            for id in chats { _ = s.addTab(taskId: id, kind: .claude) }
            _ = s.addFreeChat(name: "f", kind: .claude, autoNamed: false)
        }
        defer { cleanup() }
        var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        app.clock = { now }
        let order = [3, 1, 0, 2]
        for i in order {
            let tab = app.state.tasks.first { $0.id == chats[i] }!.tabs[0]
            app.handle(.event(EventMessage(tab: tab.id, leaf: tab.root.leaves[0].id, kind: .stopFailure, error: error)))
            now += 60
        }
        #expect(app.waitingElsewhere().map(\.id) == order.map { chats[$0] })
    }

    /// The row above the limits: a missing folder, a server given up on, a server to check; else none.
    @Test func whatIsWrongWithTheProject() throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let app = make { s in
            _ = s.addProject(name: "here", path: dir.path)
            _ = s.addProject(name: "gone", path: dir.path + "/gone")
            _ = s.addRemoteProject(name: "srv", host: "dev", path: "/srv")
        }
        let p = app.state.projects
        #expect(app.projectProblem(p[0]) == nil && app.projectProblem(p[2]) == nil)
        #expect(app.projectProblem(p[1]) == ProjectProblem(text: L10n.folderMissing, help: L10n.folderMissing(dir.path + "/gone")))
        var info = HostInfo()
        info.state = .unreachable("refused")
        let lost = try #require(serverProblem("dev", info))
        #expect(lost.text == "dev" && lost.word == hostStatusLabel(info) && !lost.check && lost.help.hasPrefix("dev · "))
        info.state = .connected
        #expect(!info.hasProblem)
        info.report = parseServerReport("HANGAR home /home/u\nHANGAR end\n")
        #expect(serverProblem("dev", info) == ProjectProblem(text: "dev", word: L10n.checkServer, check: true, help: "dev · " + L10n.checkServer))
    }

    /// shortcut: looked up in the source, a test opens no window: the rail's tile, the settings' worktree list, the empty area's button.
    @Test func theViewsAskTheModel() throws {
        func source(_ name: String) throws -> String {
            try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/HangarUI/\(name)"), encoding: .utf8)
        }
        #expect(try source("ChatRow.swift").contains("nests ? app.railState(of: task) : dot"))
        let window = try source("MainWindow.swift")
        let settings = try #require(window.range(of: "func showProjectSettings"))
        #expect(window[settings.upperBound...].prefix(400).contains("app.loadWorktrees(projectId: id)"))
        #expect(window.contains("app.emptyAreaButton { self.presentConnectHost() }"))
    }

    /// With the account at its limit a chat whose agent did nothing is not called for by a shell that ended with a code.
    @Test func aFailedShellBesideAnIdleAgentCallsNobody() {
        var a = UUID(), b = UUID()
        let app = make { s in
            let p = s.addProject(name: "p", path: "/p")
            a = s.addTask(projectId: p, name: "a")
            b = s.addTask(projectId: p, name: "b")
            for id in [a, b] { _ = s.addTab(taskId: id, kind: .claude) }
            _ = s.addTab(taskId: a, kind: .shell)
        }
        defer { cleanup() }
        let tabs = { (id: UUID) in app.state.tasks.first { $0.id == id }!.tabs }
        app.handle(.event(EventMessage(tab: tabs(b)[0].id, leaf: tabs(b)[0].root.leaves[0].id, kind: .stopFailure, error: "rate_limit")))
        app.exited(leafId: tabs(a)[1].root.leaves[0].id, code: 1)
        #expect(app.displayState(of: app.state.tasks.first { $0.id == a }!) == .limit)
        #expect(app.attentionGroups().flatMap(\.tasks).map(\.id) == [b])
    }

    // MARK: Double click

    /// A pinned chat's click on «Чаты» replaces the list; the second press lands on another chat's row, which must not react.
    @Test func theSecondClickNeverReachesARowThatCameUnderThePointer() throws {
        #expect(rowClick(count: 1, gotFirst: false, owns: true) == .single)
        #expect(rowClick(count: 2, gotFirst: true, owns: true) == .double)
        #expect(rowClick(count: 2, gotFirst: false, owns: true) == nil && rowClick(count: 3, gotFirst: false, owns: true) == nil)
        // Lists that stay in place take any second click, also when the first one redrew the row.
        #expect(rowClick(count: 2, gotFirst: false, owns: false) == .double)
        // shortcut: the sidebar's switch is looked up in its source; SwiftUI gives a test no click with a count.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/HangarUI/SidebarView.swift")
        #expect(try String(contentsOf: source, encoding: .utf8).contains(".environment(\\.rowOwnsDoubleClick, true)"))
    }
}
