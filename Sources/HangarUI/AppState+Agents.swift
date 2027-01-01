import AgentStatus
import ControlServer
import CoreServices
import Foundation
import Usage
import Workspace

/// Agent statuses, session ids and limits: control-socket messages and terminal fallbacks land here.
extension AppState {
    /// Leaves of unarchived tasks (tabs + TERMINAL panel).
    var liveLeafIds: Set<UUID> {
        Set(state.tasks.filter { !$0.archived }.flatMap { t in t.tabs.flatMap(\.root.leaves).map(\.id) + [t.drawer.leaf?.id].compactMap { $0 } })
    }

    /// Trust boundary: ids come from any local process, so the leaf must belong to `tab` of a live task.
    public func handle(_ message: ControlMessage) {
        switch message {
        case let .event(e):
            guard let leaf = liveLeaf(e.leaf, tab: e.tab) else { return }
            var status = statuses.status(leaf.id)
            var detail = hookDetail(e)
            guard acceptsHook(status, kind: e.kind, session: e.session, source: e.source, detail: detail,
                              agent: sessionAgent(leaf.kind), known: leaf.agentSessionId),
                  leadsShell(e, leaf: leaf, status: status) else { return }
            status = statuses.status(leaf.id)  // a dead leader's status is gone by now
            if leaf.kind != .codex { (detail.aliveRows, detail.endedRows) = subagentFates(leaf: leaf.id, e, before: status) }
            apply(.hook(e.kind, session: e.session, notificationType: e.notificationType, source: e.source, detail: detail), leaf: leaf)
            let after = statuses.status(leaf.id)
            let asked = after.requests.count > status.requests.count
            let interrupted = e.kind == .interrupt && status.inTurn && !after.inTurn
            // What a caller waiting for this agent reads: the command it wants to run, not the last answer.
            let message = e.message ?? (e.kind == .permissionRequest ? e.tool.map { t in e.command.map { "\(t): \($0)" } ?? t } : nil)
            // The stored id (what restore resumes) moves only with the tab's own agent (HD-119); codex reports only its own turns.
            let agent: LeafKind = e.kind == .codexNotify ? .codex : .claude
            let legacyHost = remoteLeafHost(leaf.id).map { (remote.hosts[$0]?.report?.remoteVersion ?? 0) < firstPidRemoteVersion } ?? false
            let own = e.kind == .codexNotify || fromTabAgent(status, kind: e.kind, session: e.session, source: e.source, detail: detail)
                || legacyHost && legacyTakesId(status, kind: e.kind, session: e.session, source: e.source, agentPid: e.agentPid)
            // Under `CLAUDE_CODE_SHELL_PREFIX` the tab's own prompt has a pid of its own: its mark and a known id tell it (HD-192).
            let marked = e.kind == .prompt && e.tabAgent == true && [leaf.agentSessionId, conversationStarts[leaf.id]?.id].contains(e.session)
            if leaf.kind == agent, own || marked, let id = validSessionId(e.session) {
                if own, leaf.agentSessionId != id { perform { $0.setAgentSessionId(leafId: leaf.id, id) } }
                noteConversation(id, before: leaf, kind: e.kind, source: e.source)
            }
            // Where the tab's agent works now (HD-134): its own hooks, or the installed ones of its conversation (Stop).
            // A subagent's hooks carry the same conversation id, but it may work in its own copy (HD-173).
            if let cwd = e.cwd, leaf.kind == agent, e.inSubagent != true, e.kind != .subagentRun, e.kind != .subagentStop,
               own || validSessionId(e.session).map({ $0 == (statuses.status(leaf.id).sessionId ?? leaf.agentSessionId) }) == true {
                noteAgentCwd(leaf: leaf.id, cwd)
            }
            if e.kind == .prompt, leaf.kind == .claude, own { nameAutoNamedChat(of: leaf, prompt: e.message) }
            if own, leaf.kind == agent, e.kind == .prompt || e.kind == .codexNotify, !freshChats.isEmpty,
               let task = location(ofLeaf: leaf.id)?.task { freshChats[task] = nil }
            // A chat without a project moves up on its agent's own turn, never on a click.
            if own, leaf.kind == agent, e.kind == .prompt || e.kind == .codexNotify, let task = location(ofLeaf: leaf.id)?.task,
               isFreeChatTask(task) {
                perform { $0.touchFreeChat(taskId: task) }
            }
            noteWork(leaf: leaf.id, e, after: after, interrupted: interrupted)
            subSessionHook(leaf: leaf.id, kind: e.kind, background: e.background, message: message, interrupted: interrupted)
            if leaf.kind != .codex { subagentHook(leaf: leaf.id, e, before: status, interrupted: interrupted) }
            if e.kind != .stopFailure || e.inSubagent != true {
                noteAgentTurn(leaf: leaf.id, kind: e.kind, message: message, asked: asked, interrupted: interrupted)
            }
            if e.kind == .sessionEnd { leaderEnded(leaf.id) }
            switch e.kind {
            case .stopFailure where e.error == nil || e.error == "rate_limit":
                tickUsageClock()
                // The leaf's own «упёрся в лимит» banner tells this: no second, threshold banner for the same event.
                _ = usage.markLimitReached(.claude, now: usageClock)
            case .codexNotify: onCodexTurn?()
            default: break
            }
        case .request:
            break // served by the request router (stage 5), never reaches the hook handler
        case let .usage(u):
            // shortcut: codex limits come from its app-server (Task 11), not the socket
            // «Лимиты» off (HD-111): the status line still runs, its `rate_limits` are not taken.
            guard u.agent == UsageAgent.claude.rawValue, config.claudeLimits else { return }
            tickUsageClock()
            alert(usage.update(.claude, windows: claudeWindows(u.windows, now: usageClock), plan: nil, now: usageClock))
        }
    }

    func hookDetail(_ e: EventMessage) -> HookDetail {
        HookDetail(tool: e.tool, command: e.command, text: e.message, error: e.error, agentPid: e.agentPid,
                   tabAgent: e.tabAgent == true, subagent: e.inSubagent == true, owner: e.fromAgent,
                   agentId: e.agentId, backgrounded: e.backgrounded == true, promptId: e.promptId,
                   fingerprint: e.fingerprint, going: e.backgroundTasks?.filter { $0.kind != .command }.map(\.id),
                   claudePid: e.claudePid, background: e.backgroundTasks.map { BackgroundWork($0, scheduled: e.scheduled ?? 0) })
    }

    /// A «Чат N» chat (HD-116) is named once by its agent's first prompt: the prompt's first visible line, else (a slash
    /// command, only an image) the agent's terminal title if it set one («Claude Code» is claude's own, no name). The branch
    /// keeps its name.
    private func nameAutoNamedChat(of leaf: Leaf, prompt: String?) {
        guard let task = state.tasks.first(where: { t in t.autoNamed && (t.tabs.contains { $0.root.leaf(id: leaf.id) != nil } || t.drawer.leaf?.id == leaf.id) })
        else { return }
        let text = prompt.flatMap { $0.trimmingCharacters(in: .whitespaces).hasPrefix("/") ? nil : messageChatName($0) }
        let title = leafTitles[leaf.id].flatMap { t in
            t == defaultTitle(leaf.kind) || t.caseInsensitiveCompare("Claude Code") == .orderedSame ? nil : messageChatName(t)
        }
        guard let name = text ?? title else { return }
        perform { $0.renameTask(id: task.id, name: name) }
    }

    /// Terminal-side signals; bell/OSC notifications mean "waiting" only for agent leaves (`fold`).
    func signal(_ signal: AgentSignal, leaf leafId: UUID) {
        guard let leaf = liveLeaf(leafId, tab: nil) else { return }
        // What another session said waited for an answer about the process that is gone now.
        if [.relaunched, .agentGone].contains(signal) { heldHooks[leaf.id] = nil }
        if case .exited = signal { heldHooks[leaf.id] = nil }
        apply(signal, leaf: leaf)
        if [.lost(.connection), .relaunched, .agentGone].contains(signal) || !statuses.status(leaf.id).inTurn { clearStep(leaf.id) }
        wakeTabWaiters(leaf.id)  // an exit may leave the status as it was
        subSessionSignal(leaf: leaf.id)
        switch signal {
        case .exited, .agentGone: updateSubagents(leaf.id, .exited)
        case .relaunched:
            updateSubagents(leaf.id, .reset)
            // The new process starts in the tab's folder; a server's agent may live on in tmux where it was.
            if remoteLeafHost(leaf.id) == nil { agentCwds[leaf.id] = nil }
        case .lost: if statuses.status(leaf.id).lost != nil { updateSubagents(leaf.id, .lost) }
        default: break
        }
    }

    func state(ofLeaf id: UUID) -> AgentState { statuses.status(id).state }

    func state(of tab: Tab) -> AgentState { taskState(tab.root.leaves.map { state(ofLeaf: $0.id) }) }

    func state(of task: HangarTask) -> AgentState {
        if copyFailed(task) { return .failed }
        let leaves = task.tabs.flatMap(\.root.leaves) + [task.drawer.leaf].compactMap { $0 }
        return taskState(leaves.map { chatState(state(ofLeaf: $0.id), leaf: $0) })
    }

    /// What a leaf adds to its chat's state (HD-166): a shell, action or TERMINAL drawer that ended with a code keeps its own
    /// dot, but the chat says «ошибка» only for an agent's error (HD-103) or a failed setup tab (HD-127).
    func chatState(_ state: AgentState, leaf: Leaf) -> AgentState {
        guard state == .failed, leaf.kind != .claude, leaf.kind != .codex, !setupLeaves.contains(leaf.id),
              statuses.status(leaf.id).attention?.reason != .failed else { return state }
        return .idle
    }

    /// The account's limit of the leaf's agent is reached (at `usageClock`).
    private func atLimit(_ kind: LeafKind) -> Bool {
        let agent: UsageAgent? = kind == .claude ? .claude : kind == .codex ? .codex : nil
        return agent.map { usage.level($0, now: usageClock) == .full } ?? false
    }

    /// Like `state`, but a leaf that stopped on a limit which has since reset is idle again.
    private func ownState(ofLeaf id: UUID, kind: LeafKind) -> AgentState {
        let st = state(ofLeaf: id)
        return st == .limit && !atLimit(kind) ? .idle : st
    }

    /// What the chat knows of itself, whatever the account's limit: tabs, «Все, кто ждёт» and folded parents call for it.
    func ownState(of task: HangarTask) -> AgentState {
        if copyFailed(task) { return .failed }
        return taskState(allLeaves(of: task).map { chatState(ownState(ofLeaf: $0.id, kind: $0.kind), leaf: $0) })
    }

    /// What a leaf shows. The account's limit is no state of a chat: the meter at the sidebar's bottom has it (HD-204).
    func displayState(ofLeaf id: UUID, kind: LeafKind) -> AgentState { ownState(ofLeaf: id, kind: kind) }

    /// When the reached limits of these leaves' agents reset (the latest), as «20:20» / «пн 20:20»; nil — unknown.
    func limitClock(of leaves: [Leaf]) -> String? {
        let now = usageClock
        let agents = Set(leaves.compactMap { $0.kind == .claude ? UsageAgent.claude : $0.kind == .codex ? .codex : nil })
        let resets = agents.filter { usage.level($0, now: now) == .full }.compactMap { a -> Date? in
            guard let u = usage.view(a, now: now) else { return nil }
            return u.limitResetsAt ?? u.windows.filter { $0.usedPercent >= UsageThreshold.full }.compactMap(\.resetsAt).max()
        }
        return resets.filter { $0 > now }.max().map { resetClock($0, now: now, calendar: .current) }
    }

    /// The state as a tooltip: «лимит · до 20:20» for a reached limit, else the state word.
    func statusText(_ state: AgentState, leaves: [Leaf]) -> String {
        if state == .unknown { return unknownText(leaves) }
        guard state == .limit, let clock = limitClock(of: leaves) else { return L10n.statusLabel(state) }
        return L10n.limitUntil(clock)
    }

    enum Unheard { case noConnection, deaf }

    /// Why a server's agent cannot be heard now; nil — it can (or runs on this Mac).
    func unheard(_ leaf: Leaf) -> Unheard? {
        guard let host = remoteLeafHost(leaf.id).map({ remote.hosts[$0] ?? HostInfo() }) else { return nil }
        return host.state != .connected ? .noConnection : host.canHear ? nil : .deaf
    }

    /// «неизвестно: нет связи», below «Последнее: ждал разрешения, 14:02» (after a relaunch nothing earlier is known).
    func unknownText(_ leaves: [Leaf]) -> String {
        guard let leaf = leaves.first(where: { state(ofLeaf: $0.id) == .unknown }) else { return L10n.statusLabel(.unknown) }
        let s = statuses.status(leaf.id)
        if s.lost?.reason == .noAnswer { return L10n.unknownNoAnswer }
        let why = unheard(leaf).map { $0 == .noConnection ? L10n.unknownNoConnection : L10n.unknownDeaf }
        guard let lost = s.lost, lost.reason == .connection else { return why ?? L10n.unknownRelaunched }
        return (why ?? L10n.unknownWasLost) + "\n"
            + L10n.unknownLast(s.lastKnown, permission: s.attention?.reason == .permission, at: resetClock(lost.at, now: clock(), calendar: .current))
    }

    func displayState(of tab: Tab) -> AgentState { taskState(tab.root.leaves.map { ownState(ofLeaf: $0.id, kind: $0.kind) }) }

    func displayState(of task: HangarTask) -> AgentState { ownState(of: task) }

    /// The state the sidebar and the project tabs show (HD-206): an answered agent whose subagents still run works. Everything
    /// that asks whether the agent itself is done — notifications, inbox, Dock, `sessions_list`, archive — keeps `ownState`.
    func shownState(of task: HangarTask) -> AgentState {
        if copyFailed(task) { return .failed }
        return taskState(allLeaves(of: task).map { leaf in
            let own = chatState(ownState(ofLeaf: leaf.id, kind: leaf.kind), leaf: leaf)
            return [.done, .idle].contains(own) && subagentsWork(behind: leaf.id) ? .working : own
        })
    }

    private func allLeaves(of task: HangarTask) -> [Leaf] { task.tabs.flatMap(\.root.leaves) + [task.drawer.leaf].compactMap { $0 } }

    /// Agent tabs always show a dot; other tabs only when something is going on.
    func showsDot(_ tab: Tab, state: AgentState) -> Bool {
        state != .idle || tab.root.leaves.contains { $0.kind == .claude || $0.kind == .codex }
    }

    /// The state on a tab of the chat's strip. The only agent tab has none while the chat's row says the same (HD-201); a failed
    /// command or shell, which the row leaves out (HD-166), always shows here.
    func tabDot(_ tab: Tab, of taskId: UUID) -> AgentState? {
        func hasAgent(_ t: Tab) -> Bool { t.root.leaves.contains { $0.kind == .claude || $0.kind == .codex } }
        let state = displayState(of: tab)
        guard showsDot(tab, state: state), let task = self.state.tasks.first(where: { $0.id == taskId }) else { return nil }
        let onlyAgent = hasAgent(tab) && !task.tabs.contains { $0.id != tab.id && hasAgent($0) }
        return onlyAgent && state == displayState(of: task) ? nil : state
    }

    /// Agents that keep the Mac awake: in a turn, or answered with listed subagents still running (HD-190). Background commands
    /// and schedules do not: a dev server never ends. Nor do subagents of a turn that a limit or an error ended: they may have
    /// died of the same, and nothing would tell.
    var workingLeafCount: Int {
        statuses.working.union(subagents.keys.filter { subagentsWork(behind: $0) }).count
    }

    private func apply(_ signal: AgentSignal, leaf: Leaf) {
        var board = statuses
        let t = board.apply(signal, leaf: leaf.id, agent: sessionAgent(leaf.kind), now: clock())
        rememberAgent(signal, leaf: leaf, unknown: board.status(leaf.id).lost != nil)
        seenOnArrival(&board, leaf: leaf.id)
        guard commit(board, leaf: leaf.id) else { return }
        if let t {
            if t.to == .done {
                onLeafDone?(t.leaf)
                refreshHead(ofLeaf: t.leaf)
            }
        }
    }

    /// Everyone who follows the leaf's status learns of the new one. False — nothing changed.
    @discardableResult func commit(_ board: StatusBoard, leaf: UUID) -> Bool {
        // Writing `statuses` notifies observers even when nothing changed.
        guard board != statuses else { return false }
        let old = statuses.status(leaf)
        statuses = board
        watchShellAgent(leaf)
        // Held events are told as one change (`handOver`).
        if replayingLeaf != leaf { attentionChanged(leaf, from: old.attention, to: board.status(leaf).attention) }
        wakeTabWaiters(leaf)
        if board.status(leaf).inTurn, !old.inTurn {
            for (token, w) in workingWaiters where w.leaf == leaf { finishWaiter(token, started: true) }
        }
        return true
    }

    /// `tabs send --wait`: true once the leaf's turn is on, false after `sendWaitTimeout` (no polling: `apply` wakes it).
    func waitForWorking(_ leaf: UUID) async -> Bool {
        if statuses.status(leaf).inTurn { return true }
        let token = UUID(), timeout = sendWaitTimeout
        return await withCheckedContinuation { c in
            workingWaiters[token] = (leaf, c)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.finishWaiter(token, started: false)
            }
        }
    }

    /// Main actor: whichever comes first (the status or the timeout) resumes it once.
    private func finishWaiter(_ token: UUID, started: Bool) {
        workingWaiters.removeValue(forKey: token)?.done.resume(returning: started)
    }

    func sessionAgent(_ kind: LeafKind) -> SessionAgent? {
        kind == .claude ? .claude : kind == .codex ? .codex : nil
    }

    // MARK: Limits

    /// Agents with data, in order; Codex only while codex is installed.
    var limitRows: [(agent: UsageAgent, usage: AgentUsage)] {
        UsageAgent.allCases.compactMap { agent in
            if agent == .codex, codexRead == nil { return nil }
            return usage.view(agent, now: usageClock).map { (agent, $0) }
        }
    }

    /// Stale windows (reset passed) drop to 0 and «обновлено …» moves on, computed now rather than by a timer.
    func refreshUsageClock() { tickUsageClock() }

    /// Writes only on change: every write re-renders the observers.
    private func tickUsageClock() {
        let now = clock()
        if usageClock != now { usageClock = now }
    }

    /// ⌘⇧L / click. Nothing to show → beep. Opening refreshes codex; the returned task is that refresh (tests await it).
    @discardableResult func toggleLimitsPopover() -> Task<Void, Never>? {
        if limitsPopoverShown { setLimitsPopoverShown(false); return nil }
        refreshUsageClock()
        if codexRead == nil, codexNotFound {
            codexNotFound = false
            codexRead = lazyCodexRead()
        }
        guard !limitRows.isEmpty else { beep(); return nil }
        limitsPopoverShown = true
        return Task { await refreshCodexUsage(afterTurn: false) }
    }

    /// Popover binding: a transient close (outside click) is remembered for `limitsClicked`.
    func setLimitsPopoverShown(_ shown: Bool) {
        if limitsPopoverShown, !shown { limitsPopoverClosedAt = uptime() }
        limitsPopoverShown = shown
    }

    /// Click on the block or rail tile. NSPopover closes on mouse-down and the button fires on mouse-up:
    /// that same click must not reopen it.
    func limitsClicked() {
        if !limitsPopoverShown, let closed = limitsPopoverClosedAt, uptime() - closed < 0.3 { return }
        toggleLimitsPopover()
    }

    /// After a turn at most once a minute; never two reads at once. A failed read keeps the old data.
    func refreshCodexUsage(afterTurn: Bool) async {
        guard let read = codexRead, codexGate.begin(afterTurn: afterTurn, now: clock()) else { return }
        defer { codexGate.end(now: clock()) }
        codexRefresh = .running
        do {
            let u = try await read()
            codexRefresh = .idle
            tickUsageClock()
            alert(usage.update(.codex, windows: u.windows, plan: u.plan, now: usageClock))
        } catch {
            codexRefresh = .failed
            uiLog.error("codex limits read failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// The first call looks codex up; not found → `codexRead` is nil (no Codex row) until the next popover open.
    func lazyCodexRead() -> () async throws -> AgentUsage {
        { [weak self] in
            guard let self else { throw CancellationError() }
            guard let exe = await findCodex() else {
                codexRead = nil
                codexNotFound = true
                throw CodexReadError(reason: "codex not found")
            }
            let reader = CodexUsageReader(executable: exe)
            let read: () async throws -> AgentUsage = { [weak self] in try await reader.read(now: self?.clock() ?? Date()) }
            codexRead = read
            return try await read()
        }
    }

    private func alert(_ alerts: [UsageAlert]) {
        if !alerts.isEmpty { onUsageAlerts?(alerts) }
    }

    /// The leaf of an unarchived task; with `tab`, it must be in that tab or one it was launched under before a
    /// merge / move / detach (`formerTabs`) — a panel leaf is its own tab.
    func liveLeaf(_ id: UUID, tab: UUID?) -> Leaf? {
        for task in state.tasks where !task.archived {
            if let leaf = task.drawer.leaf, leaf.id == id { return tab == nil || tab == id ? leaf : nil }
            for t in task.tabs {
                guard let leaf = t.root.leaf(id: id) else { continue }
                guard let tab else { return leaf }
                return tab == t.id || formerTabs[id]?.contains(tab) == true ? leaf : nil
            }
        }
        return nil
    }
}

/// Alert texts for quitting while agents, their background work (HD-190) or programs in terminals (HD-194) run; nil when nothing does.
@MainActor func quitConfirmation(_ work: QuitWork, programs: [String] = []) -> (message: String, info: String)? {
    if work.count > 0 { return (L10n.quitWork(work), L10n.agentsWorkingInfo + (programs.isEmpty ? "" : "\n\n" + programsLine(programs))) }
    if programs.contains(unknownProgram) { return (L10n.programUnknown, L10n.programUnknownInfo) }
    return programs.isEmpty ? nil : programsQuestion(programs, title: L10n.programsQuit, info: L10n.programsQuitInfo)
}

/// What quitting stops, by kind (HD-190).
struct QuitWork: Equatable, Sendable {
    var agents = 0, subagents = 0, commands = 0, others = 0, scheduled = 0
    var count: Int { agents + subagents + commands + others + scheduled }
}

public enum QuitDecision: Equatable, Sendable {
    case terminateNow, ask(QuitRisks), cancelCreating, alreadyAsking
}

/// Logout / restart / shutdown quit reasons (`kAEQuitReason` of the quit Apple event).
public func isSystemShutdown(reason: OSType?) -> Bool {
    guard let reason else { return false }
    return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown]
        .contains { OSType($0) == reason }
}

public enum QuitRequestAnswer: Equatable, Sendable {
    /// A person's quit: the usual way.
    case ordinary
    /// The Mac goes down and nothing would be lost: quit without a question, whatever runs.
    case force
    /// The Mac is told no: the question comes up, the one that is up stays, or the quit comes after the move.
    case ask, keepQuestion, waitForMove

    public var refusesTheMac: Bool { self == .ask || self == .keepQuestion || self == .waitForMove }
}

/// The answer to a quit event by its reason (HD-194). A Mac must be able to restart while agents work, but not at the price of
/// `unsaved` text, a copy half made or a move cut short.
func quitRequestAnswer(reason: OSType?, unsaved: Bool, creating: Bool, moving: Bool, questionUp: Bool) -> QuitRequestAnswer {
    guard isSystemShutdown(reason: reason) else { return .ordinary }
    guard unsaved || creating || moving else { return .force }
    if questionUp { return .keepQuestion }
    return unsaved || creating ? .ask : .waitForMove
}

/// Who takes `NSApp.terminate`.
enum TerminateRoute: Equatable { case appKit, pastSheets, alreadyQuitting }

/// With a sheet open AppKit drops the quit without a word; during the wait for a move one more makes it quit at once.
func terminateRoute(waitsForMove: Bool, confirmed: Bool, sheetOpen: Bool) -> TerminateRoute {
    if waitsForMove { return .alreadyQuitting }
    return sheetOpen && !confirmed ? .pastSheets : .appKit
}

/// A forced quit (SIGTERM, or `QuitRequestAnswer.force`) never asks (state is saved anyway); otherwise a worktree being
/// created wins (quitting would leave it half-made); then working agents, unless already confirmed.
/// `asking`: the confirm sheet is already up, so a repeated ⌘Q/close is refused (no second sheet, no pending reply).
public func quitDecision(creating: Bool, risks: QuitRisks, confirmed: Bool, asking: Bool, forced: Bool) -> QuitDecision {
    if forced { return .terminateNow }
    if creating { return .cancelCreating }
    guard risks.count > 0, !confirmed else { return .terminateNow }
    return asking ? .alreadyAsking : .ask(risks)
}

/// After `quitDecision` agreed to quit: conversations on their way to the Trash (HD-192) are waited for. While a deletion
/// only checks there is nothing to lose. Cut short, it loses nothing either, but leaves files to be brought back by hand.
public func quitWaitsForMove(moving: Bool, forced: Bool, waited: TimeInterval) -> Bool {
    moving && !forced && waited < 10
}
