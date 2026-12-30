import AgentStatus
import AppKit
import ControlServer
import Exec
import Foundation
import SwiftUI
import Testing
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

    @Test func theAccountLimitSaysUntilWhen() {
        let w = World(at: start); defer { w.end() }
        _ = w.app.usage.update(.claude, windows: [UsageWindow(kind: .session, usedPercent: 100, resetsAt: after(60), updatedAt: start)], plan: nil, now: start)
        w.app.refreshUsageClock()
        let line = w.app.chatLine(of: w.task, now: start)
        #expect(line.plain == "На лимите до \(rowClock(after(60), now: start))")
        #expect(line.tone == .waiting)
    }

    /// The saved end speaks after a restart, in the quiet colour; an older state has only what it has.
    @Test func aRestartKeepsTheWords() throws {
        let w = World(at: start); defer { w.end() }
        #expect(w.app.chatLine(of: w.task, now: start).plain.isEmpty)
        w.hook(.prompt)
        w.hook(.stopFailure) { $0.error = "server_error" }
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
    }

    // MARK: Heights

    /// Subagents come and go without moving a row; unfolded they take what `blockHeight` tells the drag.
    @Test func foldedSubagentsChangeNoHeight() {
        let w = World(at: start); defer { w.end() }
        func height() -> CGFloat {
            NSHostingView(rootView: ChatBlock(ctx: ActionContext(app: w.app), task: w.task, depth: 0, collapsed: false).frame(width: 280)).fittingSize.height
        }
        #expect(height() == Theme.Height.cardRow)
        w.hook(.prompt)
        w.subagents(3)
        #expect(height() == Theme.Height.cardRow && w.app.blockHeight(of: w.task) == Theme.Height.cardRow)
        w.app.toggleSubagents(w.chat)
        #expect(height() == w.app.blockHeight(of: w.task) && height() == Theme.Height.cardRow + 3 * Theme.Height.rowList + Theme.subagentRowsBottom)
        w.hook(.stop) { $0.backgroundTasks = [] }
        #expect(height() == Theme.Height.cardRow && w.task.subagentsShown)  // the next ones unfold again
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

    /// Everything fits — the waiting block has its height, «Новый чат» is right under the last chat; else the block shrinks first,
    /// then the list scrolls; «Новый чат» and what is below never leave.
    @Test func theListAndTheWaitingOnesShareTheHeight() {
        func block(_ room: CGFloat) -> CGFloat { [150, 110, 70].first { $0 <= room } ?? 70 }
        func h(_ list: CGFloat) -> [CGFloat] {
            let r = SidebarColumn.heights(total: 600, list: list, add: 32, rest: 140, waiting: block)
            return [r.list, r.waiting]
        }
        #expect(h(200) == [200, 150] && h(300) == [300, 110] && h(350) == [350, 70] && h(900) == [358, 70])
        #expect(SidebarColumn.heights(total: 100, list: 50, add: 32, rest: 140, waiting: { _ in 0 }).list == 0)
    }
}
