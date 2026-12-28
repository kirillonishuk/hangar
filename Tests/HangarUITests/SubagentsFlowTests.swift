import AgentStatus
import ControlServer
import Foundation
import History
import SwiftUI
import Testing
import TestSupport
@testable import HangarUI
import Workspace

/// Subagents in the app (spec agent-subagents): hooks build a chat's rows; the viewer watches the transcript only while open.
@MainActor @Suite struct SubagentsFlowTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar subagents \(UUID()) ж")

    private func makeApp() throws -> (AppState, task: HangarTask, tab: UUID, leaf: UUID) {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: dir.appendingPathComponent("repo").path)
        let t = s.addTask(projectId: p, name: "Main")
        let tab = s.addTab(taskId: t, kind: .claude)
        let app = AppState(state: s, store: StateStore(directory: dir.appendingPathComponent("state")),
                           config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        app.codexRead = nil
        app.claudeSettingsURL = dir.appendingPathComponent("claude/settings.json")
        app.integrationPathsCache = (app.claudeSettingsURL, dir.appendingPathComponent("codex/config.toml"), dir.appendingPathComponent("claude.json"))
        let task = app.state.tasks.first { $0.id == t }!
        return (app, task, tab, task.tabs[0].root.leaves[0].id)
    }

    private func hook(_ app: AppState, _ tab: UUID, _ leaf: UUID, _ kind: HookKind, _ fill: (inout EventMessage) -> Void = { _ in }) {
        var m = EventMessage(tab: tab, leaf: leaf, kind: kind, session: "sess-1")
        fill(&m)
        app.handle(.event(m))
    }

    @Test func hooksBuildTheChatsRows() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .prompt)
        hook(app, tab, leaf, .tool)  // any other tool: no list at all
        #expect(app.subagents.isEmpty)
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t1"; $0.agentType = "Explore"; $0.title = "Implement Task 2.2"; $0.message = "Do it" }
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a1"; $0.agentType = "Explore" }
        let rows = app.subagentRows(of: task)
        #expect(rows.map(\.item.title) == ["Implement Task 2.2"] && rows.first?.item.agentId == "a1" && rows.first?.leaf == leaf)
        hook(app, tab, leaf, .subagentStop) { $0.agentId = "a1"; $0.message = "Done: 3 files" }
        hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "t1"; $0.agentId = "a1" }
        // Finished: gone from the sidebar at once (HD-149); the list keeps it for its view until the next turn.
        #expect(app.subagentRows(of: task).isEmpty && app.subagent(leaf: leaf, id: "t1")?.result == "Done: 3 files")
        hook(app, tab, leaf, .stop)
        hook(app, tab, leaf, .prompt)
        #expect(app.subagentRows(of: task).isEmpty && app.subagents.isEmpty)
    }

    /// HD-149: the owner's case — the agent's turn ended while a background subagent runs on.
    @Test func backgroundSubagentAfterTheTurn() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .prompt)
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t1"; $0.title = "Write PLAN.md" }
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a1" }
        hook(app, tab, leaf, .subagentStop) { $0.agentId = "a1" }
        hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "t1"; $0.agentId = "a1" }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t2"; $0.agentType = "decision-reviewer"; $0.title = "Decision review" }
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a2"; $0.agentType = "decision-reviewer" }
        hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "t2"; $0.agentId = "a2"; $0.backgrounded = true }
        hook(app, tab, leaf, .stop)
        hook(app, tab, leaf, .tool) { $0.tool = "Read"; $0.inSubagent = true }
        #expect(app.state(of: task) == .done && app.statuses.status(leaf).unseen)
        #expect(app.subagentRows(of: task).map(\.item.title) == ["Decision review"])
        #expect(L10n.subagentsCounter(app.subagentRows(of: task).count).hasPrefix("1 "))
        // Its view stays open after it finished and even after its row left the list.
        app.openSubagentPanel(leaf: leaf, id: "t2")
        hook(app, tab, leaf, .subagentStop) { $0.agentId = "a2"; $0.message = "Approved" }
        #expect(app.subagentRows(of: task).isEmpty)
        hook(app, tab, leaf, .prompt)
        hook(app, tab, leaf, .stop)
        hook(app, tab, leaf, .prompt)
        app.syncSubagentPanel(windowVisible: true)
        let model = try #require(app.subagentPanel)
        #expect(app.subagents.isEmpty && model.item?.state == .done && model.report == "Approved")
        app.closeSubagentPanel()
        #expect(app.subagentPanel == nil)
    }

    /// The owner's case: «2 субагента работают», one of them was interrupted (no SubagentStop); the next Stop's
    /// `background_tasks` lists only the other, so one row is left.
    @Test func stopsBackgroundTasksEndAnInterruptedSubagent() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .prompt)
        for (n, title) in ["Implement LEAD-01", "Implement Task 6"].enumerated() {
            hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t\(n)"; $0.title = title }
            hook(app, tab, leaf, .subagentRun) { $0.agentId = "a\(n)" }
            hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "t\(n)"; $0.agentId = "a\(n)"; $0.backgrounded = true }
        }
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = ["a0", "a1"].map { BackgroundTask(id: $0, kind: .subagent) } }
        #expect(app.subagentRows(of: task).count == 2)
        hook(app, tab, leaf, .prompt)
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = [BackgroundTask(id: "a1", kind: .subagent), BackgroundTask(id: "shell-7", kind: .command)] }
        #expect(app.subagentRows(of: task).map(\.item.title) == ["Implement Task 6"])
        #expect(app.subagent(leaf: leaf, id: "t0")?.state == .failed)
    }

    /// Three in the background, then «готово»: rows and counts; `/clear` keeps them, the next Stop corrects, «Убрать» holds.
    @Test func backgroundWorkBehindTheAnswer() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .prompt)
        for n in 0..<3 {
            hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t\(n)"; $0.title = "Job \(n)" }
            hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "t\(n)"; $0.agentId = "a\(n)"; $0.backgrounded = true }
        }
        func stop(_ agents: [String]) {
            hook(app, tab, leaf, .stop) {
                $0.backgroundTasks = agents.map { BackgroundTask(id: $0, kind: .subagent, title: "Listed") } + [BackgroundTask(id: "sh", kind: .command)]
                $0.scheduled = 1
            }
        }
        stop(["a0", "a1", "a2"])
        #expect(app.state(of: task) == .done && app.subagentRows(of: task).count == 3)
        #expect(app.backgroundWork(of: task) == BackgroundWork(commands: 1, scheduled: 1))
        hook(app, tab, leaf, .sessionStart) { $0.source = "clear"; $0.session = "sess-2" }
        #expect(app.subagentRows(of: task).map(\.item.title) == ["Job 0", "Job 1", "Job 2"])
        #expect(app.subagentRows(of: task).allSatisfy { $0.item.session == "sess-1" })
        app.hideSubagents(app.subagentRows(of: task).filter { $0.item.id == "t0" })
        hook(app, tab, leaf, .prompt) { $0.session = "sess-2" }
        hook(app, tab, leaf, .stop) {
            $0.session = "sess-2"
            $0.backgroundTasks = ["a0", "a2", "a9"].map { BackgroundTask(id: $0, kind: .subagent, title: "Listed") }
        }
        #expect(app.subagentRows(of: task).map(\.item.title) == ["Job 2", "Listed"])
        #expect(app.backgroundWork(of: task) == BackgroundWork())
        app.hideSubagents(app.subagentRows(of: task))
        #expect(app.subagentRows(of: task).isEmpty)
        hook(app, tab, leaf, .subagentRun) { $0.session = "sess-2"; $0.agentId = "a0" }
        #expect(app.subagentRows(of: task).map(\.item.title) == ["Job 0"])
    }

    /// Esc ends the foreground row at once; a wake-up cut by Esc leaves the background one until a Stop.
    @Test func escEndsTheForegroundRows() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .prompt) { $0.promptId = "p1" }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "bg"; $0.title = "Bg" }
        hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "bg"; $0.agentId = "b1"; $0.backgrounded = true }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "fg"; $0.title = "Fg" }
        hook(app, tab, leaf, .interrupt) { $0.promptId = "p1" }
        #expect(app.subagentRows(of: task).map(\.item.title) == ["Bg"])
        hook(app, tab, leaf, .prompt) { $0.promptId = "p2" }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "fg2"; $0.title = "Fg 2" }
        hook(app, tab, leaf, .interrupt) { $0.promptId = "p1" }  // late: not this turn's
        #expect(app.subagentRows(of: task).count == 2)
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = [] }
        #expect(app.subagentRows(of: task).isEmpty)
    }

    /// A claude run by hand in a shell has rows too; they go with it.
    @Test func aShellsClaudeHasRows() throws {
        let (app, task, _, _) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        app.perform { $0.toggleDrawer(taskId: task.id) }
        let leaf = try #require(app.state.tasks.first { $0.id == task.id }?.drawer.leaf?.id)
        func now() -> HangarTask { app.state.tasks.first { $0.id == task.id }! }
        func launch(_ session: String) {
            hook(app, leaf, leaf, .prompt) { $0.session = session }
            hook(app, leaf, leaf, .subagentStart) { $0.session = session; $0.toolUseId = "t-\(session)"; $0.title = session }
        }
        launch("s1")
        #expect(app.subagentRows(of: now()).map(\.item.title) == ["s1"])
        // A `claude -p` inside is not the shell's own.
        hook(app, leaf, leaf, .subagentStart) { $0.session = "nested"; $0.toolUseId = "n"; $0.title = "nested" }
        #expect(app.subagentRows(of: now()).map(\.item.title) == ["s1"])
        // Killed, another one took the shell (no pid: with its second prompt).
        launch("s2")
        launch("s2")
        #expect(app.subagentRows(of: now()).map(\.item.title) == ["s2"])
        hook(app, leaf, leaf, .sessionEnd) { $0.session = "s2"; $0.source = "other" }
        #expect(app.subagentRows(of: now()).isEmpty)
    }

    /// Esc sends no Stop: the next prompt ends the foreground subagent left running; the background one stays.
    @Test func aPromptEndsAForegroundSubagentLeftRunning() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .prompt)
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "bg"; $0.title = "Background" }
        hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "bg"; $0.agentId = "b1"; $0.backgrounded = true }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "fg"; $0.title = "Foreground" }
        #expect(app.subagentRows(of: task).count == 2)
        hook(app, tab, leaf, .prompt)
        #expect(app.subagentRows(of: task).map(\.item.title) == ["Background"])
    }

    /// The open view already reads the transcript: «[Request interrupted by user]» at its end ends the row.
    @Test func anOpenViewSeesTheInterruption() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t1"; $0.title = "Scan" }
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a1" }
        let file = try transcript(app, agent: "a1", "Do it")
        let h = try FileHandle(forWritingTo: file)
        try h.seekToEnd()
        try h.write(contentsOf: Data((#"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"# + "\n").utf8))
        try h.close()
        app.openSubagentPanel(leaf: leaf, id: "t1")
        app.syncSubagentPanel(windowVisible: true)
        #expect(app.subagentRows(of: task).isEmpty && app.subagent(leaf: leaf, id: "t1")?.state == .failed)
        #expect(app.subagentPanel?.item?.state == .failed)
        app.closeSubagentPanel()
    }

    /// claude's folder for the repo: every UTF-16 unit that isn't an ASCII letter or digit becomes `-`.
    private func transcript(_ app: AppState, agent: String, _ text: String) throws -> URL {
        let folder = String(dir.appendingPathComponent("repo").path.utf16.map { u in
            (48...57).contains(u) || (65...90).contains(u) || (97...122).contains(u) ? Character(Unicode.Scalar(UInt8(u))) : "-"
        })
        let subs = app.claudeConfigDir.appendingPathComponent("projects/\(folder)/sess-1/subagents")
        try FileManager.default.createDirectory(at: subs, withIntermediateDirectories: true)
        let file = subs.appendingPathComponent("agent-\(agent).jsonl")
        try (#"{"type":"user","message":{"role":"user","content":"\#(text)"}}"# + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func append(_ file: URL, _ text: String) throws {
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"\#(text)"}]}}"# + "\n"
        let h = try FileHandle(forWritingTo: file)
        try h.seekToEnd()
        try h.write(contentsOf: Data(line.utf8))
        try h.close()
    }

    @Test func panelWatchesOnlyWhileOnScreen() async throws {
        let (app, _, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t1"; $0.title = "Scan"; $0.message = "Hook prompt" }
        app.openSubagentPanel(leaf: leaf, id: "t1")
        let model = try #require(app.subagentPanel)
        #expect(app.state.inspectorVisible && app.subagentPanelJustOpened)
        // Not linked yet: the hook's prompt, no file, no watch.
        app.syncSubagentPanel(windowVisible: true)
        #expect(model.visible && model.watcher == nil && model.url == nil && model.prompt == "Hook prompt")

        let file = try transcript(app, agent: "a1", "Transcript prompt")
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a1" }  // the row got its id while on screen: the file is found
        #expect(model.watcher != nil && model.prompt == "Transcript prompt")

        // An appended step arrives by FSEvents, no polling of ours.
        try append(file, "Working")
        #expect(await waitUntil { model.steps.map(\.text) == ["Working"] })

        // The inspector hidden: no watch, nothing read; shown again — the rest is read once and the watch resumes.
        app.perform { $0.inspectorVisible = false }
        app.syncSubagentPanel(windowVisible: true)
        #expect(app.subagentPanel === model && model.watcher == nil)
        try append(file, "Unseen")
        try await Task.sleep(for: .seconds(1))
        #expect(model.steps.map(\.text) == ["Working"])
        app.perform { $0.inspectorVisible = true }
        app.syncSubagentPanel(windowVisible: true)
        #expect(model.watcher != nil && model.steps.map(\.text) == ["Working", "Unseen"])

        // The window covered or minimised: the same.
        app.syncSubagentPanel(windowVisible: false)
        #expect(model.watcher == nil)
        app.syncSubagentPanel(windowVisible: true)
        #expect(model.watcher != nil)

        // «×» / Esc.
        app.closeSubagentPanel()
        #expect(app.subagentPanel == nil && model.watcher == nil)
    }

    @Test func panelSwitchesAndCloses() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t1"; $0.title = "One" }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t2"; $0.title = "Two" }
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a1" }
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a2" }
        _ = try transcript(app, agent: "a1", "P1")
        _ = try transcript(app, agent: "a2", "P2")

        app.openSubagentPanel(leaf: leaf, id: "t1")
        app.syncSubagentPanel(windowVisible: true)
        let first = try #require(app.subagentPanel)
        #expect(first.watcher != nil && first.prompt == "P1")
        // Another row switches the panel: the first one's watch ends.
        app.openSubagentPanel(leaf: leaf, id: "t2")
        app.syncSubagentPanel(windowVisible: true)
        let second = try #require(app.subagentPanel)
        #expect(second !== first && first.watcher == nil && second.watcher != nil && second.prompt == "P2")
        // The same row again keeps it.
        app.openSubagentPanel(leaf: leaf, id: "t2")
        #expect(app.subagentPanel === second)

        // A segment shortcut: back to the inspector's own view.
        app.showInspector(.files)
        #expect(app.subagentPanel == nil && second.watcher == nil)

        // Another chat selected: closed.
        app.openSubagentPanel(leaf: leaf, id: "t1")
        app.syncSubagentPanel(windowVisible: true)
        let third = try #require(app.subagentPanel)
        var other: UUID?
        app.perform { other = $0.addTask(projectId: task.projectId, name: "Other") }
        app.select(taskId: try #require(other))
        app.syncSubagentPanel(windowVisible: true)
        #expect(app.subagentPanel == nil && third.watcher == nil)

        // A row of a chat that isn't selected selects it.
        app.openSubagentPanel(leaf: leaf, id: "t1")
        #expect(app.selectedTask?.id == task.id && app.subagentPanel?.id == "t1")
        // The row gone (the next turn after they finished): the view stays until closed (HD-149).
        app.syncSubagentPanel(windowVisible: true)
        let fourth = try #require(app.subagentPanel)
        hook(app, tab, leaf, .subagentStop) { $0.agentId = "a1" }
        hook(app, tab, leaf, .subagentStop) { $0.agentId = "a2" }
        hook(app, tab, leaf, .stop)
        hook(app, tab, leaf, .prompt)
        app.syncSubagentPanel(windowVisible: true)
        #expect(app.subagentPanel === fourth && fourth.item?.state == .done)
    }

    @Test func remoteChatsShowTheHookOnlyPanel() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var s = WorkspaceState()
        let p = s.addRemoteProject(name: "api", host: "devbox", path: "/srv/api")
        let t = s.addTask(projectId: p, name: "Main")
        let tab = s.addTab(taskId: t, kind: .claude)
        let app = AppState(state: s, store: StateStore(directory: dir.appendingPathComponent("state")),
                           config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        app.codexRead = nil
        let leaf = app.state.tasks[0].tabs[0].root.leaves[0].id
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t1"; $0.title = "Scan"; $0.message = "Hook prompt" }
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a1" }
        app.openSubagentPanel(leaf: leaf, id: "t1")
        app.syncSubagentPanel(windowVisible: true)
        let model = try #require(app.subagentPanel)
        #expect(model.remote && model.url == nil && model.watcher == nil && model.prompt == "Hook prompt")
        hook(app, tab, leaf, .subagentStop) { $0.agentId = "a1"; $0.message = "All clear" }
        #expect(model.report == "All clear" && model.watcher == nil)
    }

    @Test func escClosesThePanelUnlessATerminalHasTheKeyboard() {
        #expect(subagentEscCloses(.other, inInspector: false, justOpened: false))
        #expect(subagentEscCloses(.text, inInspector: true, justOpened: false))
        #expect(subagentEscCloses(.terminal, inInspector: false, justOpened: true))
        #expect(!subagentEscCloses(.terminal, inInspector: false, justOpened: false))
        #expect(!subagentEscCloses(.text, inInspector: false, justOpened: false))
    }

    @Test func finishedRowsAreQuiet() {
        var s = Subagent(id: "t1", type: "Explore", title: "Scan", started: Date())
        #expect(StatusMark.icon(s.dotState) == .spinner)
        s.state = .done
        #expect(StatusMark.icon(s.dotState) == .check && StatusMark.dimmed(s.dotState, seen: s.dotSeen))
        s.state = .failed
        #expect(StatusMark.icon(s.dotState) == .exclamation && !s.dotSeen)
    }

    @Test func noFileNoTranscript() throws {
        let (app, _, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t1"; $0.title = "Scan" }
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a1" }
        #expect(app.subagentTranscriptURL(leaf: leaf, agentId: "a1") == nil)  // no file
    }

    /// A shell's claude keeps its conversation id apart from the tab's; it may have been started in any folder.
    @Test func aShellsSubagentHasItsTranscript() throws {
        let (app, task, _, _) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        app.perform { $0.toggleDrawer(taskId: task.id); $0.select(taskId: task.id) }
        let leaf = try #require(app.state.tasks.first { $0.id == task.id }?.drawer.leaf?.id)
        hook(app, leaf, leaf, .prompt)
        hook(app, leaf, leaf, .subagentStart) { $0.toolUseId = "t1"; $0.title = "Scan" }
        app.openSubagentPanel(leaf: leaf, id: "t1")
        app.syncSubagentPanel(windowVisible: true)
        let model = try #require(app.subagentPanel)
        #expect(model.note == L10n.subagentPendingNote)
        // It runs, but its transcript is nowhere to be found (another CLAUDE_CONFIG_DIR).
        hook(app, leaf, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "t1"; $0.agentId = "a1"; $0.backgrounded = true }
        #expect(model.url == nil && model.note == L10n.subagentUnavailableNote)
        let subs = app.claudeConfigDir.appendingPathComponent("projects/-elsewhere/sess-1/subagents")
        try FileManager.default.createDirectory(at: subs, withIntermediateDirectories: true)
        try (#"{"type":"user","message":{"role":"user","content":"Go"}}"# + "\n").write(to: subs.appendingPathComponent("agent-a1.jsonl"), atomically: true, encoding: .utf8)
        // Written after its start: the subagent's own next event finds it; others don't search all folders again.
        hook(app, leaf, leaf, .tool) { $0.tool = "Read" }
        hook(app, leaf, leaf, .subagentStart) { $0.toolUseId = "t2"; $0.title = "Other" }
        #expect(model.url == nil)
        hook(app, leaf, leaf, .tool) { $0.tool = "Read"; $0.inSubagent = true; $0.fromAgent = "a1" }
        #expect(model.prompt == "Go" && model.note == nil)
        hook(app, leaf, leaf, .sessionStart) { $0.session = "sess-2"; $0.source = "clear" }
        #expect(app.subagentTranscriptURL(leaf: leaf, agentId: "a1") != nil)
        app.closeSubagentPanel()
    }

    /// Row and request follow one rule: a foreground subagent of a background one outlives the main turn, one of the main agent does not.
    @Test func aRequestLivesAsLongAsItsRow() throws {
        for kind in [HookKind.stop, .stopFailure, .interrupt, .prompt] {
            let (app, task, tab, leaf) = try makeApp()
            defer { try? FileManager.default.removeItem(at: dir) }
            func ask(_ agent: String) {
                hook(app, tab, leaf, .permissionRequest) {
                    ($0.tool, $0.command, $0.fingerprint) = ("Bash", agent, "0123456789abcdef")
                    ($0.fromAgent, $0.inSubagent) = (agent, true)
                }
            }
            hook(app, tab, leaf, .prompt)
            hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "p"; $0.title = "Parent" }
            hook(app, tab, leaf, .subagentRun) { $0.agentId = "P" }
            hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "p"; $0.agentId = "P"; $0.backgrounded = true }
            hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "c"; $0.title = "Child"; $0.fromAgent = "P"; $0.inSubagent = true }
            hook(app, tab, leaf, .subagentRun) { $0.agentId = "C" }
            hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "m"; $0.title = "Main's" }
            hook(app, tab, leaf, .subagentRun) { $0.agentId = "M" }
            ask("C")
            ask("M")
            if kind == .prompt { hook(app, tab, leaf, .prompt) { $0.agentPid = 7; $0.tabAgent = true } }  // Hangar's own hook comes too
            hook(app, tab, leaf, kind) { if kind == .stop { $0.backgroundTasks = [BackgroundTask(id: "P", kind: .subagent)] } }
            #expect(app.subagentRows(of: task).map(\.item.title) == ["Parent", "Child"], "\(kind)")
            #expect(app.statuses.status(leaf).requests.map(\.owner) == ["C"], "\(kind)")
            hook(app, tab, leaf, .stop) { $0.backgroundTasks = [] }
            #expect(app.subagentRows(of: task).isEmpty && app.statuses.status(leaf).requests.isEmpty, "\(kind)")
        }
    }

    /// `/clear` keeps a background subagent and its open request: another one's gets no «Разрешить» meanwhile.
    @Test func clearKeepsTheBackgroundsRequest() throws {
        let ends: [(String, (AppState, UUID, UUID) -> Void)] = [
            ("SubagentStop", { app, tab, leaf in self.hook(app, tab, leaf, .subagentStop) { $0.session = "sess-2"; $0.agentId = "bg" } }),
            ("Stop", { app, tab, leaf in self.hook(app, tab, leaf, .stop) { $0.session = "sess-2"; $0.backgroundTasks = [] } }),
            ("its tool", { app, tab, leaf in
                self.hook(app, tab, leaf, .tool) {
                    ($0.session, $0.tool, $0.fingerprint, $0.fromAgent, $0.inSubagent) = ("sess-2", "Bash", "0123456789abcdef", "bg", true)
                }
            }),
            ("transcript", { app, _, leaf in app.subagentInterrupted(leaf: leaf, agentId: "bg") }),
        ]
        for source in ["clear", "resume"] {
            for (name, end) in ends {
                let (app, _, tab, leaf) = try makeApp()
                defer { try? FileManager.default.removeItem(at: dir) }
                func ask(_ agent: String?, _ session: String) {
                    hook(app, tab, leaf, .permissionRequest) {
                        ($0.session, $0.tool, $0.command) = (session, "Bash", agent ?? "main")
                        $0.fingerprint = agent == "bg" ? "0123456789abcdef" : "fedcba9876543210"
                        ($0.fromAgent, $0.inSubagent) = (agent, agent == nil ? nil : true)
                    }
                }
                hook(app, tab, leaf, .prompt)
                hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t"; $0.title = "Bg" }
                hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "t"; $0.agentId = "bg"; $0.backgrounded = true }
                ask(nil, "sess-1")
                ask("bg", "sess-1")
                hook(app, tab, leaf, .sessionStart) { $0.session = "sess-2"; $0.source = source }
                let s = app.statuses.status(leaf)
                #expect(s.requests.map(\.owner) == ["bg"] && s.state == .waiting && !s.canAllow(s.attention?.requestKey), "\(source)")
                ask("other", "sess-2")
                #expect(!app.statuses.status(leaf).canAllow(app.statuses.status(leaf).attention?.requestKey))
                hook(app, tab, leaf, .subagentStop) { $0.session = "sess-2"; $0.agentId = "other" }
                end(app, tab, leaf)
                #expect(app.statuses.status(leaf).requests.isEmpty && app.state(ofLeaf: leaf) != .waiting, "\(source) \(name)")
            }
        }
    }

    /// Without a list nobody knows what still runs: no count rather than an old one.
    @Test func backgroundCountsAreNeverStale() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        func listed() {
            hook(app, tab, leaf, .prompt)
            hook(app, tab, leaf, .stop) { $0.backgroundTasks = [BackgroundTask(id: "sh", kind: .command)] }
            #expect(app.backgroundWork(of: task) == BackgroundWork(commands: 1))
        }
        for kind in [HookKind.stop, .stopFailure, .interrupt] {
            listed()
            hook(app, tab, leaf, .prompt)
            hook(app, tab, leaf, kind)
            #expect(app.backgroundWork(of: task) == BackgroundWork(), "\(kind)")
        }
        listed()
    }

    /// At the usual sidebar width every count is on the row, also for a sub-chat two levels in (HD-197).
    @Test func backgroundCountsFitTheSidebar() {
        defer { L10n.language = .system }
        for language in [Language.ru, .en] {
            L10n.language = language
            for (depth, subagents, work) in [(0, 0, BackgroundWork(commands: 88, others: 4, scheduled: 12)), (0, 5, BackgroundWork(commands: 8, others: 4, scheduled: 12)),
                                             (Theme.subChatMaxDepth, 5, BackgroundWork(commands: 2, others: 1, scheduled: 3))] {
                let label = BackgroundLabel(line: L10n.backgroundLine(subagents: subagents, work), subagents: subagents, work: work)
                let room = 256 - Theme.chatIndent - Theme.subChatIndent * CGFloat(1 + depth) - Theme.chatTextX - Theme.sessionRowTrailing
                let short = NSHostingView(rootView: label.short.font(Theme.Typography.secondary.font()).fixedSize()).fittingSize.width
                #expect(short > 40 && short <= room, "\(language) \(subagents): \(short) of \(room)")
            }
        }
    }

    /// The line under the chat (HD-190): «работают» while the agent works, «в фоне» once it answered; commands of a running turn are history.
    @Test func backgroundLine() throws {
        defer { L10n.language = .system }
        L10n.language = .ru
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(app.backgroundLine(of: task) == nil)
        background(app, tab, leaf, ["a0", "a1"])
        #expect(app.backgroundLine(of: task) == "2 субагента работают")
        hook(app, tab, leaf, .stop) {
            $0.backgroundTasks = ["a0", "a1"].map { BackgroundTask(id: $0, kind: .subagent) }
                + [BackgroundTask(id: "sh", kind: .command), BackgroundTask(id: "wf", kind: .other)]
            $0.scheduled = 1
        }
        #expect(app.state(of: task) == .done && app.backgroundLine(of: task) == "в фоне: 2 субагента, 1 команда, 1 процесс, 1 по расписанию")
        #expect(app.backgroundLines(of: task) == 1)
        app.toggleSubagents(task.id)
        #expect(app.backgroundLines(of: task) == 3)
        L10n.language = .en
        #expect(app.backgroundLine(of: task) == "running: 2 subagents, 1 command, 1 process, 1 scheduled")
        L10n.language = .ru
        hook(app, tab, leaf, .prompt)
        #expect(app.backgroundLine(of: task) == "2 субагента работают")
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = [BackgroundTask(id: "sh", kind: .command)] }
        #expect(app.subagentRows(of: task).isEmpty && app.backgroundLine(of: task) == "в фоне: 1 команда" && app.backgroundLines(of: task) == 1)
        hook(app, tab, leaf, .prompt)
        #expect(app.backgroundLine(of: task) == nil)
        hook(app, tab, leaf, .stop)
        #expect(app.backgroundLine(of: task) == nil)
    }

    /// «Убрать из списка» ends what the subagent asked; the main agent's own request stays, without a blind «Разрешить»:
    /// the removed subagent may still run with its dialog on screen.
    @Test func removingASubagentSettlesItsRequest() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        background(app, tab, leaf, ["a0", "a1"])
        func ask(_ agent: String?) {
            hook(app, tab, leaf, .permissionRequest) {
                ($0.tool, $0.command, $0.fromAgent, $0.inSubagent) = ("Bash", agent ?? "main", agent, agent == nil ? nil : true)
            }
        }
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = ["a0", "a1"].map { BackgroundTask(id: $0, kind: .subagent) } }
        ask("a0")
        var told: [Attention?] = []
        app.onAttention = { told.append($1) }
        #expect(app.state(ofLeaf: leaf) == .waiting)
        app.hideSubagents(app.subagentRows(of: task).filter { $0.item.agentId == "a1" })
        #expect(app.state(ofLeaf: leaf) == .waiting)  // another's removal answers nothing
        app.hideSubagents(app.subagentRows(of: task))
        #expect(app.state(ofLeaf: leaf) == .done && told.last??.reason == .done && app.backgroundLine(of: task) == nil)
        hook(app, tab, leaf, .prompt)
        ask(nil)
        #expect(app.state(ofLeaf: leaf) == .waiting && !app.statuses.status(leaf).canAllow(app.statuses.status(leaf).attention?.requestKey))
    }

    /// The Mac stays awake for a background subagent, not for a command (a dev server never ends) nor for a removed row.
    @Test func backgroundSubagentsHoldSleepAndCommandsDoNot() throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        background(app, tab, leaf, ["a0"])
        #expect(app.workingLeafCount == 1)
        let command = BackgroundTask(id: "sh", kind: .command)
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = [BackgroundTask(id: "a0", kind: .subagent), command] }
        #expect(app.workingLeafCount == 1 && app.keepAwake.working == 1)
        app.hideSubagents(app.subagentRows(of: task))
        #expect(app.workingLeafCount == 0 && app.keepAwake.working == 0)
        hook(app, tab, leaf, .subagentRun) { $0.agentId = "a0" }
        #expect(app.keepAwake.working == 1)
        hook(app, tab, leaf, .subagentStop) { $0.agentId = "a0" }
        #expect(app.keepAwake.working == 0 && app.quitWork == QuitWork(commands: 1))
    }

    /// A turn ended by a limit or an API error lists nothing, and its subagents may have died of the same without a word: they
    /// must not hold the Mac awake for ever. Heard to go on, they do.
    @Test(arguments: ["rate_limit", "server_error"]) func subagentsOfAFailedTurnDoNotHoldSleep(error: String) throws {
        let (app, task, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        background(app, tab, leaf, ["a0"])
        #expect(app.keepAwake.working == 1)
        hook(app, tab, leaf, .stopFailure) { $0.error = error }
        #expect(app.subagentRows(of: task).count == 1 && app.workingLeafCount == 0 && app.keepAwake.working == 0)
        hook(app, tab, leaf, .prompt)
        #expect(app.keepAwake.working == 1)
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = [BackgroundTask(id: "a0", kind: .subagent)] }
        #expect(app.keepAwake.working == 1)
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = []; $0.scheduled = 1 }
        #expect(app.keepAwake.working == 0)
    }

    @Test func quitNamesWhatStops() throws {
        defer { L10n.language = .system }
        L10n.language = .ru
        let (app, _, tab, leaf) = try makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(quitConfirmation(app.quitWork) == nil)
        background(app, tab, leaf, ["a0", "a1"])
        #expect(quitConfirmation(app.quitWork)?.message == "Работают агенты: 1, субагенты: 2. Выйти?")
        hook(app, tab, leaf, .stop) {
            $0.backgroundTasks = [BackgroundTask(id: "a0", kind: .subagent), BackgroundTask(id: "s1", kind: .command), BackgroundTask(id: "w", kind: .other)]
            $0.scheduled = 1
        }
        #expect(app.quitWork == QuitWork(subagents: 1, commands: 1, others: 1, scheduled: 1) && app.quitWork.count == 4)
        #expect(quitConfirmation(app.quitWork)?.message == "Работают субагенты: 1, фоновые команды: 1, фоновые процессы: 1, запросы по расписанию: 1. Выйти?")
        L10n.language = .en
        #expect(quitConfirmation(app.quitWork)?.message == "Subagents: 1, background commands: 1, background processes: 1, scheduled prompts: 1 still running. Quit?")
        L10n.language = .ru
        hook(app, tab, leaf, .stop) { $0.backgroundTasks = []; $0.scheduled = 1 }
        #expect(quitConfirmation(app.quitWork)?.message == "Работают запросы по расписанию: 1. Выйти?")
    }

    /// Its prompt, then `agents` in the background.
    private func background(_ app: AppState, _ tab: UUID, _ leaf: UUID, _ agents: [String]) {
        hook(app, tab, leaf, .prompt)
        for a in agents {
            hook(app, tab, leaf, .subagentStart) { $0.toolUseId = "t-\(a)"; $0.title = "Job \(a)" }
            hook(app, tab, leaf, .tool) { $0.tool = "Agent"; $0.toolUseId = "t-\(a)"; $0.agentId = a; $0.backgrounded = true }
        }
    }

    @Test func elapsedIsInMinutes() {
        defer { L10n.language = .system }
        L10n.language = .ru
        #expect(L10n.subagentElapsed(30) == "<1 мин")
        #expect(L10n.subagentElapsed(185) == "3 мин")
        #expect(L10n.subagentElapsed(3900) == "1 ч 5 мин")
        #expect(L10n.subagentsCounter(1) == "1 субагент работает")
        #expect(L10n.subagentsCounter(3) == "3 субагента работают")
        #expect(L10n.subagentsCounter(5) == "5 субагентов работают")
    }
}
