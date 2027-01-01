import AgentStatus
import ControlServer
import Exec
import CoreServices
import Foundation
import Observation
import Power
import Testing
@testable import HangarUI
import Usage
import Workspace

@MainActor @Suite struct AgentWiringTests {
    /// One task in /tmp with tabs of the given kinds (one leaf each).
    private func makeApp(_ kinds: [LeafKind], drawer: Bool = false) -> AppState {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/tmp")
        let t = s.addTask(projectId: p, name: "t")
        for kind in kinds { s.addTab(taskId: t, kind: kind) }
        if drawer { s.toggleDrawer(taskId: t) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-agents-\(UUID())")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(),
                        configURL: dir.appendingPathComponent("c.toml"), socketPath: "/tmp/hg-test/hangar.sock")
        app.codexRead = nil  // a codex turn must not look for the real codex
        app.keepAwake = .inert()
        return app
    }

    private func event(_ app: AppState, tab n: Int, _ kind: HookKind, session: String? = nil, type: String? = nil, message: String? = nil,
                       source: String? = nil, pid: Int32? = nil, _ change: (inout EventMessage) -> Void = { _ in }) {
        let tab = app.state.tasks[0].tabs[n]
        var e = EventMessage(tab: tab.id, leaf: tab.root.leaves[0].id, kind: kind, session: session,
                             notificationType: type, message: message, source: source, agentPid: pid)
        change(&e)
        app.handle(.event(e))
    }

    private func leaf(_ app: AppState, _ n: Int) -> Leaf { app.state.tasks[0].tabs[n].root.leaves[0] }

    /// The owner's case (HD-166): a TERMINAL drawer or shell tab that ended with a code kept the chat «ошибка» while its agent worked.
    @Test func deadShellDoesNotFailTheChat() throws {
        let app = makeApp([.claude, .shell], drawer: true)
        let drawer = try #require(app.state.tasks[0].drawer.leaf)
        app.exited(leafId: drawer.id, code: 1)
        app.exited(leafId: leaf(app, 1).id, code: 2)
        #expect(app.state(ofLeaf: drawer.id) == .failed)  // its own dot stays
        #expect(app.displayState(of: app.state.tasks[0].tabs[1]) == .failed)
        event(app, tab: 0, .prompt)
        #expect(app.displayState(of: app.state.tasks[0]) == .working)
        #expect(app.state(of: app.state.tasks[0]) == .working)
        event(app, tab: 0, .stop)
        #expect(app.displayState(of: app.state.tasks[0]) == .done)
        // An agent run by hand in a shell tab still reports its error.
        event(app, tab: 1, .prompt)
        app.handle(.event(EventMessage(tab: app.state.tasks[0].tabs[1].id, leaf: leaf(app, 1).id, kind: .stopFailure, error: "server_error")))
        #expect(app.displayState(of: app.state.tasks[0]) == .failed)
    }

    @Test func eventUpdatesLeafAndTaskState() {
        let app = makeApp([.claude])
        event(app, tab: 0, .prompt)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .working)
        #expect(app.state(of: app.state.tasks[0]) == .working)
        #expect(app.state(of: app.state.tasks[0].tabs[0]) == .working)
        #expect(app.workingLeafCount == 1)
        event(app, tab: 0, .notification, type: "permission_prompt", message: "Needs permission")
        #expect(app.state(of: app.state.tasks[0]) == .waiting)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .waiting)
        #expect(app.statuses.status(leaf(app, 0).id).attention?.text == "Needs permission")
    }

    @Test func leafDoneFiresOnlyOnTransitionToDone() {
        let app = makeApp([.claude])
        var done: [UUID] = []
        app.onLeafDone = { done.append($0) }
        event(app, tab: 0, .prompt)
        #expect(done.isEmpty)
        event(app, tab: 0, .stop)
        #expect(done == [leaf(app, 0).id])
        event(app, tab: 0, .stop)
        #expect(done.count == 1)
    }

    @Test func unknownTabOrLeafIgnored() {
        let app = makeApp([.claude, .claude])
        let before = app.state
        let tab0 = app.state.tasks[0].tabs[0]
        app.handle(.event(EventMessage(tab: UUID(), leaf: UUID(), kind: .prompt, session: "a")))
        app.handle(.event(EventMessage(tab: tab0.id, leaf: UUID(), kind: .prompt, session: "a")))
        app.handle(.event(EventMessage(tab: UUID(), leaf: tab0.root.leaves[0].id, kind: .prompt, session: "a")))
        // Leaf from another tab.
        app.handle(.event(EventMessage(tab: tab0.id, leaf: leaf(app, 1).id, kind: .prompt, session: "a")))
        // Leaf of an archived task.
        app.archive(taskId: app.state.tasks[0].id)
        let archived = app.state
        app.handle(.event(EventMessage(tab: tab0.id, leaf: tab0.root.leaves[0].id, kind: .prompt, session: "a")))
        #expect(app.statuses.leaves.isEmpty)
        #expect(app.state == archived)
        var expected = before
        expected.archiveTask(id: before.tasks[0].id, at: archived.tasks[0].archivedAt ?? Date())  // same archive time
        #expect(archived == expected)
    }

    /// The tab's own agent (its `--settings` hooks carry `--agent-pid`) sets the id restore resumes; the installed hooks'
    /// copies (no pid) never do (HD-119).
    @Test func sessionIdSavedToLeaf() throws {
        let app = makeApp([.claude])
        var changes = 0
        app.didChange = { changes += 1 }
        event(app, tab: 0, .sessionStart, session: "s0")
        #expect(leaf(app, 0).agentSessionId == nil)
        event(app, tab: 0, .sessionStart, session: "s1", pid: 42)
        #expect(leaf(app, 0).agentSessionId == "s1")
        let spec = try launchSpec(for: leaf(app, 0), tabId: app.state.tasks[0].tabs[0].id, config: app.config,
                                  socketPath: app.socketPath, userShell: "/bin/zsh", restoring: true, initialPrompt: nil)
        #expect(spec.command.contains("--resume s1"))
        event(app, tab: 0, .prompt, session: "s1", pid: 42)  // the first one puts the conversation on the chat's list (HD-192)
        let after = changes
        event(app, tab: 0, .prompt, session: "s1", pid: 42)
        #expect(changes == after)
    }

    /// The owner's flow: a chat, `/resume` inside claude into another conversation, quit, relaunch → that conversation.
    /// Also `fork`, `/clear`, and a lost SessionStart (the next prompt of the tab's agent carries the new id).
    @Test func tabAgentSwitchesAreFollowed() throws {
        let app = makeApp([.claude])
        event(app, tab: 0, .sessionStart, session: "own", source: "startup", pid: 7)
        event(app, tab: 0, .sessionStart, session: "picked", source: "resume", pid: 7)
        #expect(leaf(app, 0).agentSessionId == "picked")
        event(app, tab: 0, .sessionStart, session: "forked", source: "fork", pid: 7)
        #expect(leaf(app, 0).agentSessionId == "forked")
        event(app, tab: 0, .prompt, session: "lost-start", pid: 7)
        #expect(leaf(app, 0).agentSessionId == "lost-start")
        let spec = try launchSpec(for: leaf(app, 0), tabId: app.state.tasks[0].tabs[0].id, config: app.config,
                                  socketPath: app.socketPath, userShell: "/bin/zsh", restoring: true, initialPrompt: nil)
        #expect(spec.command.contains("--resume lost-start"))
    }

    /// A nested `claude -p --resume X` (no pid, or another agent's pid) never moves the tab's conversation; the installed
    /// hooks' copies of the tab agent's SessionStart/prompt don't count twice: status comes from them, the id from the pid.
    @Test func nestedResumeNeverMovesTheId() {
        let app = makeApp([.claude])
        let id = leaf(app, 0).id
        event(app, tab: 0, .sessionStart, session: "own", source: "startup", pid: 7)
        event(app, tab: 0, .sessionStart, session: "own", source: "startup")
        event(app, tab: 0, .sessionStart, session: "nested", source: "resume")
        event(app, tab: 0, .sessionStart, session: "teammate", source: "startup", pid: 8)
        event(app, tab: 0, .prompt, session: "nested")
        #expect(leaf(app, 0).agentSessionId == "own")
        #expect(app.statuses.status(id).sessionId == "own" && app.state(ofLeaf: id) == .idle)
        event(app, tab: 0, .prompt, session: "own", pid: 7)
        #expect(app.state(ofLeaf: id) == .idle)  // the pid copy only tracks the conversation
        event(app, tab: 0, .prompt, session: "own")
        #expect(app.state(ofLeaf: id) == .working)
    }

    /// `claude -p` run from the leaf's claude inherits HANGAR_* and reports with its own session id.
    @Test func nestedClaudeEventsIgnored() {
        let app = makeApp([.claude])
        let id = leaf(app, 0).id
        event(app, tab: 0, .sessionStart, session: "main", source: "startup", pid: 7)
        event(app, tab: 0, .prompt, session: "main")
        event(app, tab: 0, .sessionStart, session: "nested", source: "startup")
        event(app, tab: 0, .notification, session: "nested", type: "permission_prompt", message: "nested asks")
        event(app, tab: 0, .stop, session: "nested")
        #expect(app.state(ofLeaf: id) == .working)
        #expect(leaf(app, 0).agentSessionId == "main")
        #expect(app.statuses.status(id).sessionId == "main")
        #expect(app.statuses.status(id).attention == nil)
        event(app, tab: 0, .stop, session: "main")
        #expect(app.state(ofLeaf: id) == .done)
    }

    /// HD-116: a «Чат N» chat takes its name from the first prompt of its own agent, once; a named chat never changes.
    @Test func autoNamedChatNamedByFirstPrompt() {
        let app = makeApp([.claude])
        let task = app.state.tasks[0].id
        app.perform { $0.renameTask(id: task, name: "Чат 1"); $0.tasks[0].autoNamed = true }
        let named = { app.state.tasks[0].name }
        event(app, tab: 0, .sessionStart, session: "s", source: "startup", pid: 7)
        event(app, tab: 0, .prompt, session: "s", message: "fix the login")  // the installed hook's copy: not the tab agent
        event(app, tab: 0, .prompt, session: "s", message: "/resume", pid: 7)  // a slash command names nothing
        app.setTitle("✳ Claude Code", leafId: leaf(app, 0).id)  // nor claude's own title
        event(app, tab: 0, .prompt, session: "s", message: "/resume", pid: 7)
        #expect(named() == "Чат 1" && app.state.tasks[0].autoNamed)
        event(app, tab: 0, .prompt, session: "s", message: "\n# Fix the **login** page redirect loop after the OAuth callback\nmore", pid: 7)
        #expect(named() == "Fix the **login** page redirect loop" && !app.state.tasks[0].autoNamed)
        event(app, tab: 0, .prompt, session: "s", message: "second prompt", pid: 7)
        #expect(named() == "Fix the **login** page redirect loop")
        // A chat the user named, or renamed, is never touched.
        app.perform { $0.tasks[0].autoNamed = true; $0.renameTask(id: task, name: "Mine") }
        event(app, tab: 0, .prompt, session: "s", message: "other", pid: 7)
        #expect(named() == "Mine")
        // Without prompt text, a title the agent set names it.
        app.perform { $0.tasks[0].autoNamed = true }
        app.setTitle("✳ Login redirect fix", leafId: leaf(app, 0).id)
        event(app, tab: 0, .prompt, session: "s", message: "/compact", pid: 7)
        #expect(named() == "Login redirect fix")
    }

    @Test func clearSwitchesSession() {
        let app = makeApp([.claude])
        event(app, tab: 0, .sessionStart, session: "main", source: "startup", pid: 7)
        event(app, tab: 0, .sessionStart, session: "after-clear", source: "clear", pid: 7)
        #expect(leaf(app, 0).agentSessionId == "after-clear")
        event(app, tab: 0, .prompt, session: "after-clear")
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .working)
        // ↩ relaunch: a new process, a new pid; its first id is taken even from a plain startup.
        app.signal(.relaunched, leaf: leaf(app, 0).id)
        event(app, tab: 0, .sessionStart, session: "fresh", source: "startup", pid: 9)
        #expect(leaf(app, 0).agentSessionId == "fresh")
    }

    @Test func codexNotifyNotFilteredBySession() {
        let app = makeApp([.codex])
        event(app, tab: 0, .codexNotify, session: "t1")
        event(app, tab: 0, .codexNotify, session: "t2")
        #expect(leaf(app, 0).agentSessionId == "t2")
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .done)
    }

    @Test func otherAgentSessionIdsIgnoredOnTheBoard() {
        let app = makeApp([.claude, .codex])
        event(app, tab: 0, .sessionStart, session: "main", source: "startup")
        event(app, tab: 0, .prompt, session: "main")
        // `codex` run in the claude tab's shell.
        event(app, tab: 0, .codexNotify, session: "thread")
        event(app, tab: 0, .stop, session: "main")
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .done)
        #expect(app.statuses.status(leaf(app, 0).id).sessionId == "main")
        // claude run in the codex tab.
        event(app, tab: 1, .sessionStart, session: "c1", source: "startup")
        #expect(app.statuses.status(leaf(app, 1).id).sessionId == nil)
        event(app, tab: 1, .codexNotify, session: "t1")
        #expect(app.statuses.status(leaf(app, 1).id).sessionId == "t1")
    }

    /// A repeated identical event (statusline ticks, duplicate hooks) must not invalidate observers.
    @Test func repeatedEventDoesNotWrite() {
        let app = makeApp([.claude])
        let t = Date(timeIntervalSince1970: 1_000_000)
        app.clock = { t }
        let usage = ControlMessage.usage(UsageMessage(agent: "claude", windows: [WireWindow(name: "five_hour", usedPercent: 10, resetsAt: nil)]))
        event(app, tab: 0, .prompt, session: "s1")
        app.handle(usage)
        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking {
            _ = app.statuses
            _ = app.usageClock
        } onChange: { flag.fired = true }
        event(app, tab: 0, .prompt, session: "s1")
        app.signal(.focused, leaf: leaf(app, 0).id)
        app.handle(usage)
        #expect(!flag.fired)
    }

    @Test func hostileSessionIdNotStored() {
        let app = makeApp([.claude])
        for bad in ["-x", "--dangerously-skip-permissions", "x; rm -rf ~"] {
            event(app, tab: 0, .sessionStart, session: bad, pid: 7)
            #expect(leaf(app, 0).agentSessionId == nil, "\(bad)")
        }
        #expect(app.statuses.status(leaf(app, 0).id).sessionId == nil)
    }

    @Test func notificationMessageClearedByNextEvent() {
        let app = makeApp([.claude])
        let id = leaf(app, 0).id
        event(app, tab: 0, .notification, type: "permission_prompt", message: "m1")
        #expect(app.statuses.status(id).attention?.text == "m1")
        event(app, tab: 0, .prompt)
        #expect(app.statuses.status(id).attention == nil)
        event(app, tab: 0, .notification, type: "permission_prompt", message: "m2")
        event(app, tab: 0, .notification, type: "permission_prompt")
        #expect(app.statuses.status(id).attention?.text == nil)
    }

    @Test func sessionIdNotWrittenToShellLeaf() {
        let app = makeApp([.shell, .codex])
        event(app, tab: 0, .prompt, session: "s1")
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .working)
        #expect(leaf(app, 0).agentSessionId == nil)
        // A claude hook in a codex leaf is not its session either; codex-notify is.
        event(app, tab: 1, .sessionStart, session: "c1", pid: 7)
        #expect(leaf(app, 1).agentSessionId == nil)
        event(app, tab: 1, .codexNotify, session: "c2")
        #expect(leaf(app, 1).agentSessionId == "c2")
    }

    @Test func drawerLeafEvent() {
        let app = makeApp([.shell], drawer: true)
        let d = app.state.tasks[0].drawer.leaf!.id
        app.handle(.event(EventMessage(tab: d, leaf: d, kind: .prompt)))
        #expect(app.state(ofLeaf: d) == .working)
        #expect(app.state(of: app.state.tasks[0]) == .working)
    }

    @Test func bellOnShellIgnored() {
        let app = makeApp([.shell, .codex])
        app.signal(.bell, leaf: leaf(app, 0).id)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .idle)
        app.signal(.desktopNotification(), leaf: leaf(app, 0).id)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .idle)
        app.signal(.bell, leaf: leaf(app, 1).id)
        #expect(app.state(ofLeaf: leaf(app, 1).id) == .waiting)
        app.signal(.focused, leaf: leaf(app, 1).id)
        #expect(app.state(ofLeaf: leaf(app, 1).id) == .idle)
    }

    @Test func exitFailedThenRelaunchIdle() {
        let app = makeApp([.claude])
        app.signal(.exited(code: 2), leaf: leaf(app, 0).id)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .failed)
        app.signal(.relaunched, leaf: leaf(app, 0).id)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .idle)
    }

    @Test func archivedTaskStatusesCleared() {
        let app = makeApp([.claude])
        event(app, tab: 0, .prompt)
        #expect(app.statuses.leaves[leaf(app, 0).id] != nil)
        app.archive(taskId: app.state.tasks[0].id)
        #expect(app.statuses.leaves[leaf(app, 0).id] == nil)
        #expect(app.workingLeafCount == 0)
    }

    @Test func usageMessagesUpdateBoard() {
        let app = makeApp([.claude])
        var alerts: [[UsageAlert]] = []
        app.onUsageAlerts = { alerts.append($0) }
        app.handle(.usage(UsageMessage(agent: "claude", windows: [WireWindow(name: "five_hour", usedPercent: 86, resetsAt: nil)])))
        #expect(app.usage.view(.claude, now: Date())?.windows[0].usedPercent == 86)
        #expect(alerts.last?.map(\.level) == [.warn])
        var turns = 0
        app.onCodexTurn = { turns += 1 }
        let before = alerts.count
        event(app, tab: 0, .stopFailure)
        #expect(app.usage.level(.claude, now: Date()) == .full)
        #expect(turns == 0)
        // The hook's limit: the leaf's own banner says it, no threshold alert on top.
        #expect(alerts.count == before)
        #expect(app.statuses.status(leaf(app, 0).id).attention?.reason == .limit)
        // Polling thresholds still alert.
        app.handle(.usage(UsageMessage(agent: "claude", windows: [WireWindow(name: "seven_day", usedPercent: 85, resetsAt: nil)])))
        #expect(alerts.count == before + 1)
    }

    /// The account's limit is reached (HD-196): what a chat knows of itself stays — waiting, failed, working, an unread answer —
    /// and a quiet one stays quiet: the meter below says it once (HD-204).
    @Test func theAccountsLimitHidesNoStateOfTheChatItself() throws {
        let app = makeApp([.claude, .claude, .claude, .claude, .claude, .codex])
        event(app, tab: 0, .permissionRequest)
        event(app, tab: 1, .prompt)
        app.signal(.exited(code: 1), leaf: leaf(app, 2).id)
        event(app, tab: 3, .prompt)
        event(app, tab: 3, .stop)
        app.handle(.usage(UsageMessage(agent: "claude", windows: [WireWindow(name: "five_hour", usedPercent: 100, resetsAt: nil)])))
        #expect(app.usage.level(.claude, now: app.usageClock) == .full)
        func shown(_ n: Int) -> AgentState { app.displayState(of: app.state.tasks[0].tabs[n]) }
        #expect([0, 1, 2, 3, 4, 5].map(shown) == [.waiting, .working, .failed, .done, .idle, .idle])
        #expect(app.displayState(of: app.state.tasks[0]) == .waiting)
        var board = app.statuses
        board.markSeen(leaf(app, 3).id)
        app.statuses = board
        #expect(shown(3) == .done)
    }

    /// Nobody waits because of the account's limit: a tab and «Ждут в других вкладках» name only the chat that stopped on it.
    @Test func theAccountsLimitMarksNoTab() throws {
        let app = makeApp([.claude])
        let tab = app.state.tab(of: app.state.tasks[0])
        app.handle(.usage(UsageMessage(agent: "claude", windows: [WireWindow(name: "five_hour", usedPercent: 100, resetsAt: nil)])))
        #expect(app.displayState(of: app.state.tasks[0]) == .idle)
        #expect(app.tabBadge(tab) == nil && app.attentionGroups().isEmpty)
        event(app, tab: 0, .prompt)
        #expect(app.tabBadge(tab)?.state == .working)
        event(app, tab: 0, .stopFailure)
        #expect(app.tabBadge(tab)?.state == .limit && app.attentionGroups().count == 1)
    }

    /// StopFailure (rate_limit) is «лимит»; a crashed agent stays an error.
    @Test func stopFailureIsTheLimitACrashIsAnError() {
        let app = makeApp([.claude, .claude])
        event(app, tab: 0, .stopFailure)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .limit)
        #expect(app.displayState(ofLeaf: leaf(app, 0).id, kind: .claude) == .limit)
        app.signal(.exited(code: 1), leaf: leaf(app, 1).id)
        #expect(app.state(ofLeaf: leaf(app, 1).id) == .failed)
    }

    /// «Следующий работающий чат» (palette): the project's next chat with a working agent, wrapping; none — stays.
    @Test func nextWorkingChatGoesToTheNextWorkingOne() {
        let app = makeApp([.claude])
        var second = UUID(), third = UUID()
        app.perform { s in
            second = s.addTask(projectId: s.tasks[0].projectId, name: "second")
            s.addTab(taskId: second, kind: .shell)
            third = s.addTask(projectId: s.tasks[0].projectId, name: "third")
            s.addTab(taskId: third, kind: .shell)
            s.select(taskId: second)
        }
        app.selectNextWorking()
        #expect(app.state.selectedTaskId == second)  // nobody works
        event(app, tab: 0, .prompt)
        app.selectNextWorking()
        #expect(app.state.selectedTaskId == app.state.tasks[0].id)
        app.selectNextWorking()
        #expect(app.state.selectedTaskId == app.state.tasks[0].id)  // the only working one: stays
        // Answered, but its subagent works on (HD-206).
        event(app, tab: 0, .subagentStart) { $0.toolUseId = "t"; $0.title = "x" }
        event(app, tab: 0, .subagentRun) { $0.agentId = "a" }
        event(app, tab: 0, .stop) { $0.backgroundTasks = [BackgroundTask(id: "a", kind: .subagent)] }
        app.select(taskId: second)
        app.selectNextWorking()
        #expect(app.state.selectedTaskId == app.state.tasks[0].id)
    }

    /// The limit is over (its reset passed): the leaf that stopped on it is no longer «лимит».
    @Test func passedLimitLeavesTheStoppedLeafIdle() {
        let app = makeApp([.claude])
        let t = Date(timeIntervalSince1970: 1_000_000)
        var now = t
        app.clock = { now }
        _ = app.usage.update(.claude, windows: [UsageWindow(kind: .session, usedPercent: 100, resetsAt: t.addingTimeInterval(60), updatedAt: t)], plan: nil, now: t)
        event(app, tab: 0, .stopFailure)
        #expect(app.displayState(ofLeaf: leaf(app, 0).id, kind: .claude) == .limit)
        #expect(app.sessionStatus(of: app.state.tasks[0]).head == L10n.limitUntil(resetClock(t.addingTimeInterval(60), now: t, calendar: .current)))
        now = t.addingTimeInterval(120)
        app.refreshUsageClock()
        #expect(app.displayState(ofLeaf: leaf(app, 0).id, kind: .claude) == .idle)
    }

    @Test func codexNotifyCallsCodexTurn() {
        let app = makeApp([.codex])
        var turns = 0
        app.onCodexTurn = { turns += 1 }
        event(app, tab: 0, .codexNotify)
        #expect(turns == 1)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .done)
    }

    @Test func limitReachedMarksItsOwnAgentOnly() {
        let app = makeApp([.claude, .codex, .shell])
        event(app, tab: 0, .stopFailure)
        #expect(app.displayState(ofLeaf: leaf(app, 0).id, kind: .claude) == .limit)
        #expect(app.displayState(of: app.state.tasks[0].tabs[0]) == .limit)
        #expect(app.displayState(ofLeaf: leaf(app, 1).id, kind: .codex) == .idle)
        #expect(app.displayState(ofLeaf: leaf(app, 2).id, kind: .shell) == .idle)
        #expect(app.displayState(of: app.state.tasks[0]) == .limit)
    }

    @Test func displayStateCoversDrawerLeaf() {
        let app = makeApp([.shell], drawer: true)
        let d = app.state.tasks[0].drawer.leaf!.id
        app.handle(.event(EventMessage(tab: d, leaf: d, kind: .prompt)))
        #expect(app.displayState(of: app.state.tasks[0]) == .working)
    }

    @Test func limitExpiryRestoresDot() {
        let app = makeApp([.claude])
        let t = Date(timeIntervalSince1970: 1_000_000)
        _ = app.usage.update(.claude, windows: [UsageWindow(kind: .session, usedPercent: 50, resetsAt: t.addingTimeInterval(60), updatedAt: t)], plan: nil, now: t)
        let tab = app.state.tasks[0].tabs[0]
        app.clock = { t }
        event(app, tab: 0, .stopFailure)
        #expect(app.displayState(of: tab) == .limit)
        app.usageClock = t.addingTimeInterval(120)
        #expect(app.displayState(of: tab) == .idle)
    }

    @MainActor @Test func statusLabelsLocalized() {
        L10n.language = .en
        defer { L10n.language = .system }
        #expect(L10n.statusLabel(.waiting) == "waiting for you")
        #expect(L10n.statusLabel(.failed) == "error")
        #expect(L10n.rowWithStatus("fix-auth", .working) == "fix-auth, working")
        L10n.language = .ru
        #expect(L10n.rowWithStatus("fix-auth", .waiting) == "fix-auth, ждёт ответа")
        #expect(Set(AgentState.allCases.map { L10n.statusLabel($0) }).count == AgentState.allCases.count)
    }

    @Test func showsDotRules() {
        let app = makeApp([.shell, .shell, .claude])
        let tabs = app.state.tasks[0].tabs
        #expect(!app.showsDot(tabs[0], state: .idle))
        #expect(app.showsDot(tabs[1], state: .working))
        #expect(app.showsDot(tabs[2], state: .idle))
    }

    /// The only agent tab says nothing its chat's row doesn't; with a second one each tab has its own state (HD-201).
    @Test func theOnlyAgentTabHasNoState() {
        for (kinds, shown) in [([LeafKind.claude, .shell], false), ([.shell, .claude], false), ([.claude, .codex], true)] {
            let app = makeApp(kinds)
            let task = app.state.tasks[0], tab = task.tabs[kinds.firstIndex(of: .claude)!]
            app.handle(.event(EventMessage(tab: tab.id, leaf: tab.root.leaves[0].id, kind: .prompt)))
            #expect(app.displayState(of: tab) == .working && app.tabDot(tab, of: task.id) == (shown ? .working : nil), "\(kinds)")
        }
        // What the chat's row leaves out (HD-166) is only on the tab: a failed command in a shell tab …
        let app = makeApp([.claude, .shell])
        let task = app.state.tasks[0]
        event(app, tab: 0, .prompt)
        app.exited(leafId: leaf(app, 1).id, code: 1)
        #expect(app.displayState(of: task) == .working)
        #expect(app.tabDot(task.tabs[1], of: task.id) == .failed && app.tabDot(task.tabs[0], of: task.id) == nil)
        // … also in a chat without agents …
        let plain = makeApp([.shell])
        plain.exited(leafId: leaf(plain, 0).id, code: 1)
        #expect(plain.tabDot(plain.state.tasks[0].tabs[0], of: plain.state.tasks[0].id) == .failed)
        // … and in a shell pane beside the only agent.
        let split = makeApp([.claude])
        let id = split.state.tasks[0].id, first = split.state.tasks[0].tabs[0].id, agent = leaf(split, 0).id
        var pane = UUID()
        split.perform { pane = $0.split(taskId: id, tabId: first, leafId: agent, axis: .horizontal, kind: .shell) }
        event(split, tab: 0, .prompt)
        #expect(split.tabDot(split.state.tasks[0].tabs[0], of: id) == nil)
        split.exited(leafId: pane, code: 1)
        #expect(split.displayState(of: split.state.tasks[0]) == .working && split.tabDot(split.state.tasks[0].tabs[0], of: id) == .failed)
    }

    @Test func quitConfirmationText() {
        defer { L10n.language = .system }
        #expect(quitConfirmation(QuitWork(agents: 0)) == nil)
        L10n.language = .ru
        #expect(quitConfirmation(QuitWork(agents: 2))?.message == "Работают агенты: 2. Выйти?")
        #expect(quitConfirmation(QuitWork(agents: 2))?.info == "Их процессы будут завершены.")
        #expect(quitConfirmation(QuitWork(agents: 0), programs: ["npm run dev", "vim"])?.message == "Ещё работает: npm run dev, vim. Выйти?")
        #expect(quitConfirmation(QuitWork(agents: 2), programs: ["vim"])?.message == "Работают агенты: 2. Выйти?")
        #expect(quitConfirmation(QuitWork(agents: 2), programs: ["vim"])?.info == "Их процессы будут завершены.\n\nВ терминале остановится: vim")
        L10n.language = .en
        #expect(quitConfirmation(QuitWork(agents: 2))?.message == "Agents: 2 still running. Quit?")
        #expect(quitConfirmation(QuitWork(agents: 2))?.info == "Their processes will be terminated.")
    }

    @Test func quitDecisionOrder() {
        #expect(quitDecision(creating: false, risks: QuitRisks(work: QuitWork(agents: 0)), confirmed: false, asking: false, forced: false) == .terminateNow)
        #expect(quitDecision(creating: false, risks: QuitRisks(work: QuitWork(agents: 3)), confirmed: false, asking: false, forced: false) == .ask(QuitRisks(work: QuitWork(agents: 3))))
        #expect(quitDecision(creating: false, risks: QuitRisks(work: QuitWork(agents: 3)), confirmed: true, asking: false, forced: false) == .terminateNow)
        #expect(quitDecision(creating: true, risks: QuitRisks(work: QuitWork(agents: 3)), confirmed: false, asking: false, forced: false) == .cancelCreating)
        #expect(quitDecision(creating: true, risks: QuitRisks(work: QuitWork(agents: 0)), confirmed: true, asking: false, forced: false) == .cancelCreating)
    }

    /// A second ⌘Q / close while the confirm sheet is up is refused, never a second sheet or a pending reply.
    @Test func quitWhileAskingIsRefused() {
        #expect(quitDecision(creating: false, risks: QuitRisks(work: QuitWork(agents: 3)), confirmed: false, asking: true, forced: false) == .alreadyAsking)
        #expect(quitDecision(creating: true, risks: QuitRisks(work: QuitWork(agents: 3)), confirmed: false, asking: true, forced: false) == .cancelCreating)
        #expect(quitDecision(creating: false, risks: QuitRisks(work: QuitWork(agents: 3)), confirmed: false, asking: true, forced: true) == .terminateNow)
        #expect(quitDecision(creating: false, risks: QuitRisks(work: QuitWork(agents: 0)), confirmed: false, asking: true, forced: false) == .terminateNow)
    }

    /// SIGTERM, and logout/shutdown with nothing to lose, quit at once: no confirm sheet, not even for a worktree being created.
    @Test func forcedQuitNeverAsks() {
        #expect(quitDecision(creating: false, risks: QuitRisks(work: QuitWork(agents: 3)), confirmed: false, asking: false, forced: true) == .terminateNow)
        #expect(quitDecision(creating: true, risks: QuitRisks(work: QuitWork(agents: 3)), confirmed: false, asking: true, forced: true) == .terminateNow)
        #expect(isSystemShutdown(reason: OSType(kAELogOut)))
        #expect(isSystemShutdown(reason: OSType(kAEReallyLogOut)))
        #expect(isSystemShutdown(reason: OSType(kAERestart)))
        #expect(isSystemShutdown(reason: OSType(kAEShowRestartDialog)))
        #expect(isSystemShutdown(reason: OSType(kAEShutDown)))
        #expect(isSystemShutdown(reason: OSType(kAEShowShutdownDialog)))
        #expect(!isSystemShutdown(reason: OSType(kAEQuitAll)))
        #expect(!isSystemShutdown(reason: nil))
    }

    /// The Mac goes down (HD-194): every combination of unsaved text, a copy being made, a move and a question on screen.
    @Test func theMacWaitsForWhatWouldBeLost() {
        let table: [(unsaved: Bool, creating: Bool, moving: Bool, up: Bool, answer: QuitRequestAnswer)] = [
            (false, false, false, false, .force), (false, false, false, true, .force),
            (true, false, false, false, .ask), (true, false, false, true, .keepQuestion),
            (false, true, false, false, .ask), (false, true, false, true, .keepQuestion),
            (true, true, false, false, .ask), (true, true, false, true, .keepQuestion),
            (false, false, true, false, .waitForMove), (false, false, true, true, .keepQuestion),
            (true, false, true, false, .ask), (true, false, true, true, .keepQuestion),
            (false, true, true, false, .ask), (false, true, true, true, .keepQuestion),
            (true, true, true, false, .ask), (true, true, true, true, .keepQuestion),
        ]
        for row in table {
            func answer(_ reason: OSType?) -> QuitRequestAnswer {
                quitRequestAnswer(reason: reason, unsaved: row.unsaved, creating: row.creating, moving: row.moving, questionUp: row.up)
            }
            for reason in [kAELogOut, kAEReallyLogOut, kAERestart, kAEShutDown] { #expect(answer(OSType(reason)) == row.answer, "\(row)") }
            #expect(answer(nil) == .ordinary && answer(OSType(kAEQuitAll)) == .ordinary)
            #expect(row.answer.refusesTheMac == (row.unsaved || row.creating || row.moving))
        }
        #expect(!QuitRequestAnswer.ordinary.refusesTheMac)
    }

    /// Who takes `terminate`: AppKit loses it behind a sheet, and quits at once when asked again during the wait for a move.
    @Test func aQuitBehindASheetIsTakenFromAppKit() {
        #expect(terminateRoute(waitsForMove: false, confirmed: false, sheetOpen: false) == .appKit)
        #expect(terminateRoute(waitsForMove: false, confirmed: false, sheetOpen: true) == .pastSheets)
        #expect(terminateRoute(waitsForMove: false, confirmed: true, sheetOpen: true) == .appKit)
        for confirmed in [false, true] {
            for sheet in [false, true] { #expect(terminateRoute(waitsForMove: true, confirmed: confirmed, sheetOpen: sheet) == .alreadyQuitting) }
        }
    }

    /// Dock badge = leaves needing the user (permission, question, failed), set only when the number changes;
    /// attention once per new request.
    @Test func dockBadgeCountsAttentionLeaves() throws {
        let app = makeApp([.claude, .claude])
        app.perform { s in
            let t = s.addTask(projectId: s.projects[0].id, name: "u")
            s.addTab(taskId: t, kind: .claude)
        }
        var labels: [String] = [], attention = 0
        app.onDockBadge = { labels.append($0) }
        app.requestAttention = { attention += 1 }
        func wait(_ task: Int, _ tab: Int) {
            let t = app.state.tasks[task].tabs[tab]
            app.handle(.event(EventMessage(tab: t.id, leaf: t.root.leaves[0].id, kind: .notification, notificationType: "permission_prompt")))
        }
        event(app, tab: 0, .prompt)
        #expect(labels.isEmpty && attention == 0)
        wait(0, 0)
        #expect(labels == ["1"] && attention == 1)
        wait(0, 1)  // same task: each leaf counts
        #expect(labels == ["1", "2"] && attention == 2)
        wait(1, 0)
        #expect(labels == ["1", "2", "3"] && attention == 3)
        app.archive(taskId: app.state.tasks[1].id)
        #expect(labels == ["1", "2", "3", "2"])
        event(app, tab: 0, .prompt)
        event(app, tab: 1, .prompt)
        #expect(labels == ["1", "2", "3", "2", "1", ""])

        try app.setConfig("dock_badge", flag: false) { $0.dockBadge = false }
        wait(0, 0)
        #expect(labels.last == "" && attention == 3)
        try app.setConfig("dock_badge", flag: true) { $0.dockBadge = true }
        #expect(labels.last == "1")
        #expect(dockBadgeLabel(count: 0, enabled: true) == "")
        #expect(dockBadgeLabel(count: 3, enabled: true) == "3")
        #expect(dockBadgeLabel(count: 3, enabled: false) == "")
    }

    @Test func keepAwakeFollowsStatuses() throws {
        let app = makeApp([.claude])
        final class Log: @unchecked Sendable { var created: [String] = []; var released: [UInt32] = []; var delays: [Duration] = [] }
        let log = Log()
        app.keepAwake = KeepAwake(
            assertions: PowerAssertions(create: { log.created.append($1); return 7 }, rename: { _, _ in true },
                                        release: { log.released.append($0) }),
            schedule: { d, _ in log.delays.append(d); return {} })
        event(app, tab: 0, .prompt)
        #expect(log.created == ["Hangar: 1 agent working"] && app.keepAwake.held)
        // An approved long command still shows «ждёт»: the Mac stays awake, ⌘Q asks (HD-181).
        event(app, tab: 0, .permissionRequest)
        #expect(app.state(ofLeaf: leaf(app, 0).id) == .waiting && app.keepAwake.held && log.delays.isEmpty)
        #expect(app.workingLeafCount == 1 && app.quitWork.count == 1)
        #expect(quitDecision(creating: false, risks: QuitRisks(work: app.quitWork), confirmed: false, asking: false, forced: false) == .ask(QuitRisks(work: QuitWork(agents: 1))))
        event(app, tab: 0, .stop)
        #expect(log.delays == [.seconds(120)] && log.released.isEmpty)
        try app.setConfig("keep_awake", flag: false) { $0.keepAwake = false }
        #expect(log.released == [7] && !app.keepAwake.held)
    }

    /// The agent's hooks keep the `HANGAR_TAB_ID` of its launch: after a merge they still reach its leaf.
    @Test func hookFromFormerTabIsApplied() {
        let app = makeApp([.shell, .claude])
        let tabs = app.state.tasks[0].tabs
        let a = tabs[0], b = tabs[1], leafB = b.root.leaves[0].id
        app.mergeTab(b.id, into: a.id, at: a.root.leaves[0].id, edge: .right)
        #expect(app.location(ofLeaf: leafB)?.tab == a.id)
        app.handle(.event(EventMessage(tab: b.id, leaf: leafB, kind: .prompt)))
        #expect(app.state(ofLeaf: leafB) == .working)
    }

    /// A process started after the merge (a relaunch) carries the tab the leaf is in now: that stays accepted too.
    @Test func hookFromCurrentTabIsAppliedAfterMerge() {
        let app = makeApp([.shell, .claude])
        let tabs = app.state.tasks[0].tabs
        let a = tabs[0], b = tabs[1], leafB = b.root.leaves[0].id
        app.mergeTab(b.id, into: a.id, at: a.root.leaves[0].id, edge: .right)
        app.handle(.event(EventMessage(tab: a.id, leaf: leafB, kind: .prompt)))
        #expect(app.state(ofLeaf: leafB) == .working)
    }

    /// ↩ relaunch: the new process has the leaf's tab of now, so its former tabs are no longer trusted.
    @Test func relaunchForgetsFormerTabs() {
        let app = makeApp([.shell, .claude])
        let tabs = app.state.tasks[0].tabs
        let a = tabs[0], b = tabs[1], leafB = b.root.leaves[0].id
        app.mergeTab(b.id, into: a.id, at: a.root.leaves[0].id, edge: .right)
        app.relaunched(leafId: leafB)
        #expect(app.formerTabs[leafB] == nil)
        app.handle(.event(EventMessage(tab: b.id, leaf: leafB, kind: .prompt)))
        #expect(app.state(ofLeaf: leafB) != .working)
        app.handle(.event(EventMessage(tab: a.id, leaf: leafB, kind: .prompt)))
        #expect(app.state(ofLeaf: leafB) == .working)
    }

    /// Trust boundary: a tab the leaf never ran under is still rejected.
    @Test func hookFromUnrelatedTabIsRejected() {
        let app = makeApp([.shell, .claude, .shell])
        let tabs = app.state.tasks[0].tabs
        let a = tabs[0], b = tabs[1], c = tabs[2], leafB = b.root.leaves[0].id
        app.mergeTab(b.id, into: a.id, at: a.root.leaves[0].id, edge: .right)
        app.handle(.event(EventMessage(tab: c.id, leaf: leafB, kind: .prompt)))
        #expect(app.state(ofLeaf: leafB) != .working)
    }
}
