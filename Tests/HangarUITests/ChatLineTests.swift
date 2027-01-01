import AgentStatus
import AppKit
import ControlServer
import Exec
import Foundation
import SwiftUI
import Testing
import TestSupport
@testable import HangarUI
import Usage
import Workspace

/// A chat row's words and time (HD-204).
@MainActor @Suite struct ChatLineTests {
    private let start = Date(timeIntervalSince1970: 1_798_600_000)

    @MainActor private final class World {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-line-\(UUID())")
        let app: AppState
        let project: UUID
        let chat: UUID

        init(_ kinds: [LeafKind] = [.claude], state: WorkspaceState? = nil, at: Date) {
            var s = WorkspaceState()
            let p = s.addProject(name: "p", path: "/tmp"), t = s.addTask(projectId: p, name: "Чат")
            for k in kinds { s.addTab(taskId: t, kind: k) }
            s.select(tab: .project(p))
            if let state { s = state }
            (project, chat) = (s.projects[0].id, s.tasks[0].id)
            app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("c.toml"),
                           socketPath: "/tmp/hg-test/hangar.sock")
            app.codexRead = nil
            app.keepAwake = .inert()
            app.clock = { at }
            L10n.language = .ru
        }

        var task: HangarTask { app.state.tasks.first { $0.id == chat }! }
        func leaf(_ n: Int = 0) -> UUID { task.tabs[n].root.leaves[0].id }
        func hook(_ kind: HookKind, tab n: Int = 0, _ change: (inout EventMessage) -> Void = { _ in }) {
            var e = EventMessage(tab: task.tabs[n].id, leaf: leaf(n), kind: kind)
            change(&e)
            app.handle(.event(e))
        }
        func subagents(_ n: Int) {
            for i in 0..<n { hook(.subagentStart) { $0.toolUseId = "t\(i)"; $0.agentType = "Explore"; $0.title = "Дело \(i)" }; hook(.subagentRun) { $0.agentId = "a\(i)" } }
        }
        func end() { L10n.language = .system; try? FileManager.default.removeItem(at: dir) }
    }

    private func after(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    @Test func workingSaysTheLastFinishedAction() {
        let w = World(at: start); defer { w.end() }
        w.hook(.prompt)
        var line = w.app.chatLine(of: w.task, now: after(12))
        #expect(line.plain == "Работает" && line.slot == "12 мин" && !line.dim)
        w.app.perform { $0.setNote(taskId: w.chat, "Шаг 2 из 5") }
        #expect(w.app.chatLine(of: w.task, now: start).plain == "Шаг 2 из 5")
        w.hook(.tool) { $0.tool = "Edit"; $0.step = AgentStep(kind: .edit, detail: "checkout.ts") }
        #expect(w.app.chatLine(of: w.task, now: start).plain == "Изменил checkout.ts")
        w.subagents(3)
        line = w.app.chatLine(of: w.task, now: after(125))
        #expect(line.plain == "3 субагента · изменил checkout.ts" && line.slot == "2 ч")
        w.app.toggleSubagents(w.chat)
        #expect(w.app.chatLine(of: w.task, now: start).plain == "Изменил checkout.ts")  // they stand below
        #expect(w.app.chatLine(of: w.task, nests: false, now: start).plain == "3 субагента · изменил checkout.ts")
    }

    @Test func anUnknownStartClaimsNoTime() {
        let w = World(at: start); defer { w.end() }
        w.hook(.tool) { $0.tool = "Read" }
        #expect(w.app.chatLine(of: w.task, now: after(5)).slot == nil && !w.app.rowTicks(w.task))
        w.hook(.prompt)
        #expect(w.app.rowTicks(w.task))
        w.app.signal(.lost(.connection), leaf: w.leaf())
        let line = w.app.chatLine(of: w.task, now: start)
        #expect(line.plain == "Неизвестно · работал" && line.dim && line.slot == rowClock(start, now: start) && !w.app.rowTicks(w.task))
        w.hook(.tool) { $0.tool = "Read" }
        #expect(w.app.chatLine(of: w.task, now: after(5)).slot == nil)
    }

    @Test func waitingSaysWhatFor() {
        let w = World(at: start); defer { w.end() }
        w.hook(.prompt)
        w.subagents(2)
        w.hook(.permissionRequest) { $0.tool = "Bash"; $0.command = "npm run\n\u{1B}migrate" }
        var line = w.app.chatLine(of: w.task, now: after(4))
        #expect(line.lead == "Ждёт разрешения" && line.tone == .waiting && line.slot == "4 мин" && line.prefix.isEmpty)
        #expect(!line.plain.unicodeScalars.contains { $0.properties.generalCategory == .control })
        w.hook(.stop)
        w.hook(.prompt)
        w.hook(.permissionRequest) { $0.tool = "Edit"; $0.message = "/very/long/path/to/a.ts" }
        #expect(w.app.chatLine(of: w.task, now: start).plain == "Ждёт разрешения: a.ts")
        w.hook(.stop)
        w.hook(.prompt)
        w.hook(.permissionRequest) { $0.tool = "AskUserQuestion"; $0.message = "Какой раздел первым?" }
        line = w.app.chatLine(of: w.task, now: start)
        #expect(line.plain == "Спрашивает: Какой раздел первым?" && line.slot == "<1 мин")
    }

    @Test func theAnswerStaysThenGoesQuiet() {
        let w = World(at: start); defer { w.end() }
        w.hook(.prompt)
        w.hook(.stop) { $0.message = "## Готово\n**Сортировка** исправлена" }
        var line = w.app.chatLine(of: w.task, now: after(1))
        #expect(line.plain == "Готово" && !line.dim && line.slot == rowClock(start, now: after(1)))
        w.app.statuses.markSeen(w.leaf())
        #expect(w.app.chatLine(of: w.task, now: after(1)).dim)
        w.hook(.prompt)
        w.hook(.stop) { $0.message = "ok"; $0.backgroundTasks = [BackgroundTask(id: "sh", kind: .command)] }
        line = w.app.chatLine(of: w.task, now: after(1))
        #expect(line.plain == "В фоне: 1 команда · ok")
    }

    @Test(arguments: [("server_error", "Ошибка: сервер агента не ответил"), ("billing_error", "Ошибка: проблема с оплатой"), ("brand_new", "Ошибка: API Error: 1")])
    func failuresAreInWords(_ code: String, _ words: String) {
        let w = World(at: start); defer { w.end() }
        w.hook(.prompt)
        w.hook(.stopFailure) { $0.error = code; $0.message = "API Error: 1" }
        let line = w.app.chatLine(of: w.task, now: start)
        #expect(line.plain == words && line.tone == .failed && line.slot != nil)
    }

    @Test func aCrashAndAnInterruptedTurn() {
        let w = World([.claude, .claude], at: start); defer { w.end() }
        w.hook(.prompt)
        w.hook(.interrupt)
        #expect(w.app.chatLine(of: w.task, now: start).plain == "Прервано")
        w.app.exited(leafId: w.leaf(1), code: 2)
        #expect(w.app.chatLine(of: w.task, now: start).plain.hasPrefix("Ошибка: "))
    }

    /// Two agents: the row says the worst state and that agent's words (one state per chat).
    @Test func theWorstStateSpeaks() {
        let w = World([.claude, .claude], at: start); defer { w.end() }
        w.hook(.prompt)
        w.hook(.tool) { $0.step = AgentStep(kind: .search) }
        w.hook(.prompt, tab: 1)
        w.hook(.stop, tab: 1) { $0.message = "Второй готов" }
        #expect(w.app.chatLine(of: w.task, now: start).plain == "Искал в файлах")
        w.hook(.permissionRequest, tab: 1) { $0.tool = "Bash"; $0.command = "make" }
        #expect(w.app.chatLine(of: w.task, now: start).plain == "Ждёт разрешения: make")
    }

    /// The limit is said by the chat whose turn it stopped; the others keep their last result (HD-204).
    @Test func onlyTheStoppedChatIsAtTheLimit() {
        let w = World(at: start); defer { w.end() }
        w.hook(.prompt)
        w.hook(.stop) { $0.message = "Всё собрано" }
        _ = w.app.usage.update(.claude, windows: [UsageWindow(kind: .session, usedPercent: 100, resetsAt: after(60), updatedAt: start)], plan: nil, now: start)
        w.app.refreshUsageClock()
        #expect(w.app.chatLine(of: w.task, now: start).plain == "Всё собрано")
        w.hook(.prompt)
        w.hook(.stopFailure) { $0.error = "rate_limit" }
        let line = w.app.chatLine(of: w.task, now: start)
        #expect(line.plain == "На лимите до \(rowClock(after(60), now: start))" && line.tone == .waiting)
    }

    /// The saved end speaks after a restart, in the quiet colour; an older state has only what it has.
    @Test func aRestartKeepsTheWords() throws {
        let w = World(at: start); defer { w.end() }
        #expect(w.app.chatLine(of: w.task, now: start).plain.isEmpty)
        w.hook(.prompt)
        w.hook(.stopFailure) { $0.error = "server_error" }
        w.app.activitySeen([w.leaf()])  // looked at before the quit
        let saved = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(w.app.state))
        let again = World(state: saved, at: start); defer { again.end() }
        var line = again.app.chatLine(of: again.task, now: after(60 * 24))
        #expect(line.plain == "Ошибка: сервер агента не ответил" && line.dim && line.tone == .normal && line.slot == "вчера")
        again.hook(.prompt)
        let third = World(state: again.app.state, at: start); defer { third.end() }
        line = third.app.chatLine(of: third.task, now: after(60 * 24))
        #expect(line.plain == "вчера" && line.slot == nil)  // its end was never heard: only when it was
    }

    @Test func aFoldedSubChatThatCallsTakesTheLine() {
        let w = World(at: start); defer { w.end() }
        var child = UUID()
        w.app.perform {
            child = $0.addSubSession(parent: w.chat, name: "sub", kind: .claude)!.task
            $0.setSubsCollapsed(taskId: w.chat, true)
        }
        #expect(w.app.chatLine(of: w.task, now: start).plain == "1 подчат")
        let tab = w.app.state.tasks.first { $0.id == child }!.tabs[0]
        var e = EventMessage(tab: tab.id, leaf: tab.root.leaves[0].id, kind: .permissionRequest)
        e.tool = "Bash"
        w.app.handle(.event(e))
        let line = w.app.chatLine(of: w.task, now: start)
        #expect(line.plain == "1 подчат ждёт" && line.tone == .waiting && line.slot == nil)
        // The parent's own error is less urgent.
        w.hook(.stopFailure) { $0.error = "server_error" }
        #expect(w.app.chatLine(of: w.task, now: start).plain == "1 подчат ждёт" && w.app.railState(of: w.task) == .waiting)
    }

    // MARK: Outline and background work (HD-206)

    /// Who works, failed or waits has a line round the card; the rest have none.
    @Test func theOutlineOfEachState() {
        let expected: [AgentState: StateOutline] = [.working: .working, .failed: .failed, .waiting: .waiting]
        for state in AgentState.allCases {
            #expect(StateOutline(state, seen: true) == expected[state], "\(state)")
            #expect(StateOutline(state, seen: false) == (state == .done ? .done : expected[state]), "\(state)")
        }
        #expect(StateOutline.allCases.map { StateOutline.opacity($0, increaseContrast: false) } == [Theme.Opacity.outline, Theme.Opacity.outline, Theme.Opacity.outlineFailed, 1])
        #expect(StateOutline.allCases.allSatisfy { StateOutline.opacity($0, increaseContrast: true) == 1 })
        // Only who waits is filled, chosen or not.
        #expect(StateOutline.allCases.filter { HoverPalette.rest($0, selected: false) != nil } == [.waiting])
        #expect(HoverPalette.rest(nil, selected: false) == nil && HoverPalette.rest(.working, selected: true) == Theme.ui.selected)
        #expect(HoverPalette.rest(.waiting, selected: true) != Theme.ui.selected)
    }

    /// A new answer is framed until the chat is viewed; while its subagents run it is work (HD-206).
    @Test func aNewAnswerIsFramedUntilViewed() {
        let w = World(at: start); defer { w.end() }
        func outlines() -> [StateOutline?] { [true, false].map { w.app.outline(of: w.task, nests: $0) } }
        #expect(outlines() == [nil, nil])
        w.hook(.prompt)
        w.subagents(1)
        stopWith(w, running(0))
        #expect(outlines() == [.working, .working] && !w.app.doneSeen(w.task))
        w.hook(.subagentStop) { $0.agentId = "a0" }
        #expect(outlines() == [.done, .done])
        w.app.statuses.markSeen(w.leaf())
        #expect(outlines() == [nil, nil])
        w.app.markUnread(taskId: w.chat)
        #expect(outlines() == [.done, .done])
    }

    /// A folded sub-chat's new answer is no news of the parent: no check there, no frame.
    @Test func aFoldedSubChatsAnswerDoesNotFrameTheParent() throws {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/tmp"), parent = s.addTask(projectId: p, name: "Чат")
        let added = s.addSubSession(parent: parent, name: "Подчат", kind: .claude), sub = try #require(added).task
        s.select(tab: .project(p))
        s.setSubsCollapsed(taskId: parent, true)
        let w = World(state: s, at: start); defer { w.end() }
        let task = try #require(w.app.state.tasks.first { $0.id == sub }), tab = task.tabs[0], leaf = tab.root.leaves[0].id
        w.app.handle(.event(EventMessage(tab: tab.id, leaf: leaf, kind: .prompt)))
        w.app.handle(.event(EventMessage(tab: tab.id, leaf: leaf, kind: .stop)))
        #expect(w.app.outline(of: task, nests: true) == .done && w.app.outline(of: w.task, nests: true) == nil)
    }

    private func stopWith(_ w: World, _ tasks: [AgentStatus.BackgroundTask]?, _ message: String = "Готово") { w.hook(.stop) { $0.message = message; $0.backgroundTasks = tasks } }
    private func running(_ ids: Int...) -> [AgentStatus.BackgroundTask] { ids.map { BackgroundTask(id: "a\($0)", kind: .subagent) } }

    /// The agent answered, its subagents run on: the row and the project work, the agent itself is done.
    @Test func subagentsBehindAnAnswerAreWork() {
        let w = World(at: start); defer { w.end() }
        let tab = WindowTab.project(w.project)
        w.hook(.prompt)
        w.subagents(2)
        w.app.clock = { self.after(6) }
        stopWith(w, running(0, 1), "Жду проверку")
        var line = w.app.chatLine(of: w.task, now: after(6))
        #expect(line.plain == "Дело 0 · 2 субагента в фоне" && line.slot == "6 мин" && !line.dim && w.app.rowTicks(w.task))
        #expect(w.app.shownState(of: w.task) == .working && w.app.outline(of: w.task, nests: true) == .working && w.app.outline(of: w.task, nests: false) == .working)
        // Unseen: the tab shows the answer first and tells of the work in words.
        #expect(w.app.tabStates(tab) == [.done, .working] && w.app.tabStatusLine(tab).hasSuffix(" · работает"))
        // The notification, the inbox and what asks about the agent itself: done.
        #expect(w.app.displayState(of: w.task) == .done && w.app.state(of: w.task) == .done && w.app.attentionItems.map(\.attention.reason) == [.done])
        w.app.statuses.markSeen(w.leaf())
        #expect(w.app.tabBadge(tab) == ProjectBadge(state: .working))
        // Unfolded they stand below by name: the row has the answer.
        w.app.toggleSubagents(w.chat)
        #expect(w.app.chatLine(of: w.task, now: after(6)).plain == "Жду проверку")
        w.app.toggleSubagents(w.chat)
        // One is done: the other's task. The next turn: the agent's own work again.
        w.hook(.subagentStop) { $0.agentId = "a0" }
        line = w.app.chatLine(of: w.task, now: after(6))
        #expect(line.plain == "Дело 1 · 1 субагент в фоне")
        w.hook(.prompt)
        #expect(w.app.chatLine(of: w.task, now: after(6)).plain == "1 субагент · работает")
    }

    @Test func whoNeedsTheUserOutranksTheWorkBehind() {
        let w = World([.claude, .claude], at: start); defer { w.end() }
        w.hook(.prompt)
        w.subagents(1)
        stopWith(w, running(0))
        w.hook(.prompt, tab: 1)
        w.hook(.permissionRequest, tab: 1)
        #expect(w.app.outline(of: w.task, nests: true) == .waiting && w.app.tabBadge(.project(w.project)) == ProjectBadge(state: .waiting))
        w.hook(.stopFailure, tab: 1) { $0.error = "server_error" }
        #expect(w.app.outline(of: w.task, nests: true) == .failed && w.app.tabBadge(.project(w.project)) == ProjectBadge(state: .failed))
    }

    /// A dev server or a schedule goes on for days: it is told, but it is not work.
    @Test func aBackgroundCommandAloneIsNotWork() {
        let w = World(at: start); defer { w.end() }
        w.hook(.prompt)
        w.hook(.stop) { $0.message = "ok"; $0.backgroundTasks = [BackgroundTask(id: "sh", kind: .command)]; $0.scheduled = 1 }
        w.app.statuses.markSeen(w.leaf())
        let line = w.app.chatLine(of: w.task, now: start)
        #expect(line.plain == "В фоне: 1 команда, 1 по расписанию · ok" && line.dim)
        #expect(w.app.shownState(of: w.task) == .done && w.app.outline(of: w.task, nests: true) == nil && !w.app.rowTicks(w.task))
        #expect(w.app.tabBadge(.project(w.project)) == ProjectBadge(state: .done, seen: true))
    }

    /// A subagent's own API error or limit names it (`agent_id`): its row ends without SubagentStop, the retry brings it back.
    @Test(arguments: ["server_error", "rate_limit"]) func aSubagentThatFailedIsNotWork(_ error: String) {
        let w = World(at: start); defer { w.end() }
        func inside(_ kind: HookKind) { w.hook(kind) { ($0.fromAgent, $0.inSubagent, $0.tool) = ("a0", true, "Read"); if kind == .stopFailure { $0.error = error } } }
        w.hook(.prompt)
        w.subagents(1)
        stopWith(w, running(0))
        inside(.stopFailure)
        #expect(w.app.shownState(of: w.task) == .done && w.app.outline(of: w.task, nests: true) == .done && w.app.workingLeafCount == 0)
        inside(.tool)
        #expect(w.app.shownState(of: w.task) == .working && w.app.outline(of: w.task, nests: true) == .working)
        inside(.stopFailure)
        w.hook(.subagentStop) { $0.agentId = "a0" }
        #expect(w.app.shownState(of: w.task) == .done && w.app.workingLeafCount == 0)
    }

    /// The word of a folded parent and of a project in «⌄» count the subagents behind an answer too.
    @Test func workBehindAnAnswerIsToldByTheParentAndTheMenu() throws {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/tmp"), other = s.addProject(name: "other", path: "/tmp/o")
        let parent = s.addTask(projectId: p, name: "Чат")
        let added = s.addSubSession(parent: parent, name: "Подчат", kind: .claude), sub = try #require(added).task
        s.setSubsCollapsed(taskId: parent, true)
        s.select(tab: .project(other))
        let w = World(state: s, at: start); defer { w.end() }
        let tab = try #require(w.app.state.tasks.first { $0.id == sub }).tabs[0], leaf = tab.root.leaves[0].id
        func hook(_ kind: HookKind, _ change: (inout EventMessage) -> Void = { _ in }) {
            var e = EventMessage(tab: tab.id, leaf: leaf, kind: kind)
            change(&e)
            w.app.handle(.event(e))
        }
        hook(.prompt)
        hook(.subagentStart) { $0.toolUseId = "t0"; $0.title = "Дело" }
        hook(.subagentRun) { $0.agentId = "a0" }
        hook(.stop) { $0.backgroundTasks = self.running(0) }
        #expect(w.app.chatLine(of: w.task, now: start).plain == "1 подчат · 1 работает")
        let item = try #require(w.app.projectMenu("", now: start).compactMap(\.item).first { $0.title == "p" })
        #expect(item.status == ProjectBadge(state: .done) && item.moreStatuses == [.working])
    }

    /// Whatever ends a subagent without a word of its own ends the chat's work too.
    @Test(arguments: ["list", "exit", "relaunch", "limit", "lost", "hidden"]) func aDeadSubagentNeverKeepsAChatWorking(_ end: String) {
        let w = World(at: start); defer { w.end() }
        w.hook(.prompt)
        w.subagents(1)
        stopWith(w, running(0))
        #expect(w.app.shownState(of: w.task) == .working)
        switch end {
        case "list": w.hook(.prompt); stopWith(w, [])
        case "exit": w.app.exited(leafId: w.leaf(), code: 0)
        case "relaunch": w.app.signal(.relaunched, leaf: w.leaf())
        case "limit": w.hook(.prompt); w.hook(.stopFailure) { $0.error = "rate_limit" }
        case "lost": w.app.signal(.lost(.connection), leaf: w.leaf())
        default: w.app.hideSubagents(w.app.subagentRows(of: w.task))
        }
        #expect(w.app.shownState(of: w.task) != .working && w.app.outline(of: w.task, nests: true) != .working, "\(end)")
        #expect(!w.app.tabStates(.project(w.project)).contains(.working))
        #expect(w.app.workingLeafCount == 0)
    }

    // MARK: Heights

    /// Subagents come and go without moving a row; unfolded they take what `blockHeight` tells the drag.
    @Test func foldedSubagentsChangeNoHeight() {
        let w = World(at: start); defer { w.end() }
        func height() -> CGFloat {
            NSHostingView(rootView: ChatBlock(ctx: ActionContext(app: w.app), task: w.task, depth: 0, collapsed: false).frame(width: 280)).fittingSize.height
        }
        // The gap to the next card is there in every state.
        let folded = Theme.Height.cardRow + Theme.chatGap
        #expect(Theme.dropLineWidth < Theme.chatGap)  // the line of a drag stands clear of the outlines
        #expect(height() == folded)
        w.hook(.prompt)
        w.subagents(3)
        #expect(height() == folded && w.app.blockHeight(of: w.task) == folded)
        w.hook(.permissionRequest)
        #expect(height() == folded)
        w.app.toggleSubagents(w.chat)
        #expect(height() == w.app.blockHeight(of: w.task) && height() == folded + 3 * Theme.Height.rowList + Theme.subagentRowsBottom)
        w.hook(.stop) { $0.backgroundTasks = [] }
        #expect(height() == folded && w.task.subagentsShown)  // the next ones unfold again
    }

    @Test func theMinuteRunsOnlyForARowThatSaysHowLong() {
        let idle = MinutesWhile(active: false).entries(from: start, mode: .normal), on = MinutesWhile(active: true).entries(from: start, mode: .normal)
        #expect(idle.next() == start && idle.next() == nil)
        _ = on.next()
        #expect(on.next().map { $0.timeIntervalSince(start) <= 60 } == true)
    }

    // MARK: Archive

    @Test func theArchiveListsTheProjectsLastClosed() {
        let w = World(at: start); defer { w.end() }
        #expect(w.app.archivedChats(w.project).isEmpty)
        var other = UUID()
        w.app.perform { s in
            for i in 0..<7 { s.archiveTask(id: s.addTask(projectId: w.project, name: "c\(i)"), at: after(Double(i))) }
            other = s.addProject(name: "q", path: "/q")
            s.archiveTask(id: s.addTask(projectId: other, name: "q"), at: after(99))
        }
        #expect(w.app.archivedChats(w.project).map(\.name) == ["c6", "c5", "c4", "c3", "c2", "c1", "c0"])
        w.app.toggleArchive(w.project)
        #expect(w.app.archiveShown == w.project && w.app.archiveShown != other)
        w.app.toggleArchive(w.project)
        #expect(w.app.archiveShown == nil)
    }

    @Test func timesAreOneFigure() {
        defer { L10n.language = .system }
        L10n.language = .ru
        #expect(rowElapsed(since: start, now: start.addingTimeInterval(-5)) == "<1 мин")  // the clock was set back
        #expect(rowElapsed(since: start, now: after(59)) == "59 мин" && rowElapsed(since: start, now: after(64)) == "1 ч")
        L10n.language = .en
        #expect(rowElapsed(since: start, now: after(130)) == L10n.freeTimeHours(2))
        #expect(ChatRow.short("docs-site") == "docs-site" && ChatRow.short(String(repeating: "a", count: 40)).count == Theme.rowPlaceMax)
    }

    /// Chats from before HD-204: the conversation's own date, once; a known end is never replaced.
    @Test func anOlderChatHasTheDateOfItsConversation() throws {
        let w = World(at: start); defer { w.end() }
        let id = "0f3c7f5e-1111-4222-8333-444455556666"
        let leaf = w.task.tabs[0].root.leaves[0]
        w.app.perform { $0.setAgentSessionId(leafId: leaf.id, id) }
        w.app.claudeSettingsURL = w.dir.appendingPathComponent("claude/settings.json")
        w.app.recallActivity()
        #expect(w.task.activity == nil)
        let folder = w.dir.appendingPathComponent("claude/projects/" + (try #require(claudeProjectFolder(leaf.cwd))))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(id + ".jsonl")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(-86400)], ofItemAtPath: file.path)
        w.app.recallActivity()
        #expect(w.app.chatLine(of: w.task, now: start).plain == L10n.sessionsYesterday)
        w.hook(.stop) { $0.message = "Готово, тесты зелёные" }
        w.app.recallActivity()
        #expect(w.task.activity?.text == "Готово, тесты зелёные")
    }

    /// Ended unseen before the quit: new again after it — mark, inbox, the Dock's rule — with no notification; the agent's start
    /// does not end it, looking does, for the next launch too.
    @Test(arguments: [AgentState.done, .failed]) func anUnseenEndIsNewAfterARestart(_ end: AgentState) throws {
        let w = World(at: start); defer { w.end() }
        w.hook(.prompt)
        w.hook(end == .done ? .stop : .stopFailure) { $0.message = "Итог"; $0.error = end == .done ? nil : "server_error" }
        let saved = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(w.app.state))
        let again = World(state: saved, at: after(60)); defer { again.end() }
        var told = 0
        again.app.onAttention = { _, a in if a != nil { told += 1 } }
        func isNew() -> Bool { again.app.displayState(of: again.task) == end && again.app.attentionItems.map(\.attention.since) == [start] }
        #expect(isNew() && again.app.doneSeen(again.task) == (end != .done))
        #expect(attentionCount(again.app.attentionItems) == (end == .failed ? 1 : 0))
        again.hook(.sessionStart) { $0.source = "resume" }
        #expect(isNew() && told == 0)
        again.app.perform { $0.select(taskId: again.chat) }
        again.app.screenShown = { true }
        again.app.refreshSeen()
        #expect(again.task.activity?.unseen == [] && again.app.doneSeen(again.task))
        again.hook(.sessionStart) { $0.source = "resume" }
        #expect(again.app.displayState(of: again.task) == .idle && again.app.chatLine(of: again.task, now: start).dim)
        let third = World(state: again.app.state, at: start); defer { third.end() }
        #expect(third.app.displayState(of: third.task) == .idle && third.app.attentionItems.isEmpty)
    }

    /// An error without a text keeps only its code: words in the row and in «Входящие», before and after a restart, also once
    /// another agent's turn replaced the record.
    @Test(arguments: ["server_error", "rate_limit", "unknown", "brand_new"], [false, true]) func anErrorsCodeIsNeverShown(_ code: String, _ replaced: Bool) throws {
        let w = World([.claude, .claude], at: start); defer { w.end() }
        w.hook(.prompt)
        w.hook(.stopFailure) { $0.error = code }
        if replaced { w.hook(.prompt, tab: 1); w.hook(.interrupt, tab: 1) }
        let saved = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(w.app.state))
        let again = World(state: saved, at: after(60)); defer { again.end() }
        for world in [w, again] {
            let item = try #require(world.app.attentionItems.first { $0.leafId == w.leaf() })
            let shown = [world.app.chatLine(of: world.task, now: start).plain, notice(for: item, app: world.app).body]
            #expect(shown.allSatisfy { !$0.contains(code) }, "\(shown)")
            if code == "server_error" { #expect(shown.allSatisfy { $0.contains("сервер агента не ответил") }, "\(shown)") }
            if code == "unknown" || code == "brand_new" { #expect(shown.allSatisfy { $0.contains("агент остановился") }, "\(shown)") }
        }
    }

    /// 0.27.0 saved a limit's code as its text.
    @Test func aSavedLimitCodeIsDropped() throws {
        let w = World(at: start); defer { w.end() }
        let leaf = w.leaf()
        w.app.perform { s in
            var ended = ChatActivity(at: start, end: .limit, error: "rate_limit")
            ended.unseen = [.init(leaf: leaf, at: start, end: .limit, text: "rate_limit")]
            s.setActivity(taskId: w.chat, ended)
        }
        let again = World(state: w.app.state, at: after(60)); defer { again.end() }
        let item = try #require(again.app.attentionItems.first)
        #expect(item.attention.reason == .limit && item.attention.text == nil && !notice(for: item, app: again.app).body.contains("rate_limit"))
    }

    /// Two agents in one chat: what one ended unseen stays new, whatever the other does after it.
    @Test(arguments: [HookKind.prompt, .stop, .interrupt]) func anotherAgentDoesNotHideAnUnseenEnd(_ next: HookKind) throws {
        let w = World([.claude, .claude], at: start); defer { w.end() }
        let tabs = w.task.tabs.map(\.id)
        w.hook(.prompt)
        w.hook(.stopFailure) { $0.message = "Итог"; $0.error = "server_error" }
        w.app.perform { $0.select(taskId: w.chat); $0.tasks[0].activeTabId = tabs[1] }
        w.app.screenShown = { true }
        w.app.refreshSeen()
        w.hook(.prompt, tab: 1)
        if next != .prompt { w.hook(next, tab: 1) }
        let saved = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(w.app.state))
        let again = World(state: saved, at: after(60)); defer { again.end() }
        #expect(again.app.attentionItems.map(\.leafId) == [w.leaf()] && again.app.attentionItems.first?.attention.text == "Итог")
        #expect(again.app.displayState(of: again.task) == .failed)
        again.app.perform { $0.select(taskId: w.chat); $0.tasks[0].activeTabId = tabs[0] }
        again.app.screenShown = { true }
        again.app.refreshSeen()
        let third = World(state: again.app.state, at: after(61)); defer { third.end() }
        #expect(third.app.attentionItems.isEmpty)
    }

    @Test func anEndInViewIsNoNews() {
        let w = World(at: start); defer { w.end() }
        w.app.perform { $0.select(taskId: w.chat) }
        w.app.screenShown = { true }
        w.app.refreshSeen()
        w.hook(.prompt)
        w.hook(.stop)
        #expect(w.task.activity?.end == .done && w.task.activity?.unseen == [])
        w.app.markUnread(taskId: w.chat)
        #expect(w.task.activity?.unseen.map(\.leaf) == [w.leaf()])
    }

    /// A chat of this tab that waits is in the block only while its row is out of sight; a folded sub-chat counts by its parent's.
    @Test func aWaitingRowOutOfSightIsInTheBlock() {
        let w = World(at: start); defer { w.end() }
        w.hook(.permissionRequest)
        #expect(w.app.waitingElsewhere().isEmpty)
        w.app.setOutOfSight(w.chat, true, row: w.chat)
        #expect(w.app.waitingElsewhere().map(\.id) == [w.chat] && w.app.waitingTitle(w.app.waitingElsewhere()) == "Ждут")
        w.app.setOutOfSight(w.chat, false, row: w.chat)
        #expect(w.app.waitingElsewhere().isEmpty && w.app.waitingTitle([]) == "Ждут в других вкладках")
        w.hook(.prompt)
        var child = UUID()
        w.app.perform { child = $0.addSubSession(parent: w.chat, name: "sub", kind: .claude)!.task; $0.setSubsCollapsed(taskId: w.chat, true) }
        let tab = w.app.state.tasks.first { $0.id == child }!.tabs[0]
        w.app.handle(.event(EventMessage(tab: tab.id, leaf: tab.root.leaves[0].id, kind: .permissionRequest)))
        #expect(w.app.waitingElsewhere().isEmpty)
        w.app.setOutOfSight(w.chat, true, row: w.chat)
        #expect(w.app.waitingElsewhere().map(\.id) == [child])
    }

    /// The chat's own row reports it: scrolled away in the real sidebar, back when it is picked.
    @Test func theSidebarNoticesARowScrolledAway() async throws {
        let w = World(at: start); defer { w.end() }
        w.app.perform { s in for i in 0..<20 { s.addTask(projectId: w.project, name: "c\(i)") }; let last = s.addTask(projectId: w.project, name: "last"); s.addTab(taskId: last, kind: .claude) }
        let last = w.app.state.tasks.first { $0.name == "last" }!
        w.app.handle(.event(EventMessage(tab: last.tabs[0].id, leaf: last.tabs[0].root.leaves[0].id, kind: .permissionRequest)))
        let window = sidebarWindow(w.app); defer { window.contentView = nil; window.close() }
        #expect(await waitUntil(polls: 300) { window.contentView?.layoutSubtreeIfNeeded(); return w.app.waitingElsewhere().map(\.id) == [last.id] })
        // A higher window shows it, a lower one hides it again: no scrolling in between.
        for (height, hidden) in [(CGFloat(1200), false), (500, true)] {
            window.setContentSize(NSSize(width: 280, height: height))
            #expect(await waitUntil(polls: 300) { window.contentView?.layoutSubtreeIfNeeded(); return w.app.waitingElsewhere().isEmpty != hidden }, "\(height)")
        }
        w.app.perform { $0.select(taskId: last.id) }
        #expect(await waitUntil(polls: 300) { window.contentView?.layoutSubtreeIfNeeded(); return w.app.waitingElsewhere().isEmpty })
    }

    private func sidebarWindow(_ app: AppState) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: SidebarView(app: app, ctx: ActionContext(app: app)))
        view.sizingOptions = []
        window.contentView = view
        return window
    }

    /// A pinned chat has a row on «Чаты» and one in its project: either reports, and going from one tab to the other loses nothing.
    @Test func aPinnedRowScrolledAwayIsInTheBlockOnBothTabs() async throws {
        let w = World(at: start); defer { w.end() }
        w.app.perform { s in
            for i in 0..<20 { s.setPinned(taskId: s.addTask(projectId: w.project, name: "c\(i)"), true) }
            let last = s.addTask(projectId: w.project, name: "last"); s.addTab(taskId: last, kind: .claude); s.setPinned(taskId: last, true)
            s.select(tab: .chats)
        }
        let last = w.app.state.tasks.first { $0.name == "last" }!
        w.app.handle(.event(EventMessage(tab: last.tabs[0].id, leaf: last.tabs[0].root.leaves[0].id, kind: .permissionRequest)))
        let window = sidebarWindow(w.app); defer { window.contentView = nil; window.close() }
        for tab in [WindowTab.chats, .project(w.project), .chats, .project(w.project)] {
            w.app.perform { $0.select(tab: tab) }
            // The new list is laid out, then its word stays.
            for _ in 0..<15 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            #expect(await waitUntil(polls: 300) { window.contentView?.layoutSubtreeIfNeeded(); return w.app.waitingElsewhere().map(\.id) == [last.id] }, "\(tab)")
        }
    }

    /// The minutes run while any part of a tall block shows; a row counts as noticed from a quarter on.
    @Test func aLineInSightIsEnoughForTheMinutes() {
        let size = CGSize(width: 280, height: 240), edge = CGRect(x: 0, y: 216, width: 280, height: 400)
        #expect(InSight.isVisible(size, in: edge, margin: 0) && !InSight.isVisible(size, in: edge, margin: Theme.rowNoticedMargin))
        #expect(!InSight.isVisible(size, in: edge.offsetBy(dx: 0, dy: 24), margin: 0))
    }

    /// The block's coming never makes the list higher: a row that scrolled away would come into sight, the block would go, and so
    /// on. With the real archive, whose rows come and go by whole steps.
    @Test(arguments: [1, 3, 6, 9]) func theBlockNeverMakesTheListHigher(archived: Int) {
        let w = World(at: start); defer { w.end() }
        w.app.perform { s in
            for i in 0..<archived { let t = s.addTask(projectId: w.project, name: "a\(i)"); s.archiveTask(id: t, at: start) }
            let other = s.addProject(name: "other", path: "/tmp")
            for i in 0..<5 { s.addTab(taskId: s.addTask(projectId: other, name: "w\(i)"), kind: .claude) }
        }
        w.app.archiveShown = w.project
        for t in w.app.state.tasks where t.name.hasPrefix("w") {
            w.app.handle(.event(EventMessage(tab: t.tabs[0].id, leaf: t.tabs[0].root.leaves[0].id, kind: .permissionRequest)))
        }
        let ctx = ActionContext(app: w.app)
        let archive = NSHostingController(rootView: SidebarArchive(ctx: ctx, project: w.app.state.projects[0], collapsed: false))
        let block = NSHostingController(rootView: WaitingElsewhere(ctx: ctx, collapsed: false))
        func height(_ view: NSHostingController<some View>, _ room: CGFloat) -> CGFloat { view.sizeThatFits(in: CGSize(width: 280, height: max(room, 1))).height }
        #expect(archived == 1 || height(archive, 1000) > height(archive, 1))
        #expect(height(block, 1000) > height(block, 1) && height(block, 1) == Theme.waitingBlockMin)
        for list in [CGFloat(40), 120, 900] {
            for total in stride(from: CGFloat(300), through: 640, by: 6) {
                func shown(_ waiting: (CGFloat) -> CGFloat) -> CGFloat {
                    SidebarColumn.heights(total: total, list: list, add: 36, waiting: waiting, rest: { height(archive, $0 - 44) + 44 }).list
                }
                let (without, with) = (shown { _ in 0 }, shown { height(block, $0) })
                #expect(with <= without, "\(archived) \(list) \(total)")
            }
        }
    }

    /// Everything fits — the waiting block has its height, «Новый чат» is right under the last chat; else the block shrinks first,
    /// then the list scrolls; «Новый чат» and what is below never leave.
    @Test func theListAndTheWaitingOnesShareTheHeight() {
        func block(_ room: CGFloat) -> CGFloat { [150, 110, 70].first { $0 <= room } ?? 70 }
        func h(_ list: CGFloat) -> [CGFloat] {
            let r = SidebarColumn.heights(total: 600, list: list, add: 32, waiting: block, rest: { _ in 140 })
            return [r.list, r.waiting]
        }
        #expect(h(200) == [200, 150] && h(300) == [300, 110] && h(350) == [350, 70] && h(900) == [358, 70])
        // A low window: the open archive (140 with 5 rows, 28 less each) gives way, nothing overlaps.
        for total in stride(from: CGFloat(320), through: 700, by: 20) {
            let r = SidebarColumn.heights(total: total, list: 400, add: 32, waiting: block, rest: { room in [250, 194, 166, 138].first { $0 <= room } ?? 110 })
            #expect(r.list + 32 + r.waiting + r.rest <= total && r.list >= Theme.Height.cardRow)
        }
    }
}
