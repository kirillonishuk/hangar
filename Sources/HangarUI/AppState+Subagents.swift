import AgentStatus
import ControlServer
import Foundation
import History
import Workspace

/// Claude subagents of a chat's agent tabs (spec agent-subagents): rows from hooks, the transcript only while its panel is on screen.
extension AppState {
    /// An accepted claude hook (a tab's, or of one run by hand in a shell); any other leaves the lists (and the sidebar) alone.
    /// `before`: the status it found; `interrupted`: it ended the turn (Esc).
    func subagentHook(leaf: UUID, _ e: EventMessage, before: LeafStatus, interrupted: Bool) {
        if e.kind != .stopFailure, let id = e.fromAgent, subagents[leaf]?.items.contains(where: { $0.errored && $0.agentId == id }) == true {
            updateSubagents(leaf, .heard(agentId: id))
        }
        if let event = subagentEvent(e, before: before, interrupted: interrupted) { updateSubagents(leaf, event) }
        // Its transcript may be written after SubagentStart: the shown subagent's own next event looks again.
        if let panel = subagentPanel, panel.leaf == leaf, panel.url == nil, let id = panel.item?.agentId, e.fromAgent == id || e.agentId == id {
            panel.itemChanged(own: true)
        }
    }

    /// Its transcript says it was interrupted: no SubagentStop will come, so its request ends here too.
    func subagentInterrupted(leaf: UUID, agentId: String) {
        updateSubagents(leaf, .interrupted(agentId: agentId))
        signal(.hook(.subagentStop, session: nil, notificationType: nil, detail: HookDetail(agentId: agentId)), leaf: leaf)
    }

    /// Which subagents an end or a start of the turn, or `/clear`, leaves running and which it ends: their requests follow the rows (HD-181).
    func subagentFates(leaf: UUID, _ e: EventMessage, before: LeafStatus) -> (alive: Set<String>, ended: Set<String>) {
        guard [.prompt, .stop, .stopFailure, .interrupt, .sessionStart].contains(e.kind), var list = subagents[leaf],
              let event = subagentEvent(e, before: before, interrupted: true) else { return ([], []) }
        let was = list.runningAgents
        list.apply(event, now: clock())
        return (list.runningAgents, was.subtracting(list.runningAgents))
    }

    private func subagentEvent(_ e: EventMessage, before: LeafStatus, interrupted: Bool) -> SubagentEvent? {
        switch e.kind {
        case .subagentStart:
            guard let id = e.toolUseId else { return nil }
            return .launch(toolUseId: id, type: e.agentType, title: e.title, prompt: e.message, parent: e.fromAgent)
        case .subagentRun:
            guard let id = e.agentId else { return nil }
            return .started(agentId: id, type: e.agentType)
        case .subagentStop:
            guard let id = e.agentId else { return nil }
            return .stopped(agentId: id, result: e.message)
        case .tool:
            guard let id = e.toolUseId else { return nil }
            return .returned(toolUseId: id, agentId: e.agentId, background: e.backgrounded == true)
        case .toolFailure:
            guard let id = e.toolUseId else { return nil }
            return .launchFailed(toolUseId: id)
        // The tab's own hook (HD-119) tells of the same prompt first: the rows wait for the installed one, as the status does.
        case .prompt where e.inSubagent != true && e.agentPid == nil: return .turnStart
        case .stop: return .turnEnd(tasks: e.backgroundTasks)
        // A subagent's error ends no turn (HD-166), only its own row: the event names it (HD-206).
        case .stopFailure: return e.inSubagent == true ? e.fromAgent.map { .errored(agentId: $0) } : .turnEnd(tasks: nil)
        case .interrupt where interrupted: return .turnInterrupted
        case .sessionStart:
            // compact keeps the conversation and its subagents.
            guard e.source != "compact" else { return nil }
            return e.source == nil || e.source == "startup" ? .reset : .cleared(session: before.sessionId ?? before.shellSession)
        case .sessionEnd where !["clear", "resume"].contains(e.source): return .exited
        default: return nil
        }
    }

    func updateSubagents(_ leaf: UUID, _ event: SubagentEvent) {
        var list = subagents[leaf] ?? SubagentList()
        // Writing the dictionary redraws its readers: only on a real change.
        guard list.apply(event, now: clock()), subagents[leaf] != nil || !list.items.isEmpty else { return }
        subagents[leaf] = list.items.isEmpty ? nil : list
        // The shown subagent got its agent id or finished: look for its transcript again. Gone from the list — the view stays.
        guard let panel = subagentPanel, panel.leaf == leaf else { return }
        panel.remember()
        panel.itemChanged()
    }

    /// The chat whose tabs or bottom terminal hold this leaf.
    func task(ofAgentLeaf leaf: UUID) -> HangarTask? {
        state.tasks.first { t in !t.archived && (t.tabs.contains { $0.root.leaf(id: leaf) != nil } || t.drawer.leaf?.id == leaf) }
    }

    /// A click on a subagent row: the inspector shows it (its chat gets selected, the inspector shown); another row switches it.
    func openSubagentPanel(leaf: UUID, id: String) {
        guard subagent(leaf: leaf, id: id) != nil, let task = task(ofAgentLeaf: leaf) else { return }
        if subagentPanel?.leaf != leaf || subagentPanel?.id != id {
            closeSubagentPanel()
            subagentPanel = SubagentViewerModel(app: self, leaf: leaf, id: id)
        }
        subagentPanelJustOpened = true
        if selectedTask?.id != task.id || sessionsViewVisible { select(taskId: task.id) }
        revealInspector()
    }

    func closeSubagentPanel() {
        guard let panel = subagentPanel else { return }
        panel.stop()
        subagentPanel = nil
        subagentPanelJustOpened = false
    }

    /// After any change of the selection, the inspector flag or the window (`InspectorWatch.update`): the transcript is watched
    /// only while the panel is on screen; another chat selected (or its tab gone) closes it.
    func syncSubagentPanel(windowVisible: Bool) {
        guard let panel = subagentPanel else { return }
        guard panel.item != nil, let selected = selectedTask, task(ofAgentLeaf: panel.leaf)?.id == selected.id else {
            closeSubagentPanel()
            return
        }
        panel.setVisible(windowVisible && inspectorShown && !sessionsViewVisible)
    }

    /// The chat's running subagents (all its agent tabs, the bottom terminal too), oldest first: a finished one leaves the
    /// sidebar at once (HD-149); the list keeps it for its open view.
    func subagentRows(of task: HangarTask) -> [(leaf: UUID, item: Subagent)] {
        agentLeaves(of: task).flatMap { leaf in (subagents[leaf.id]?.shown ?? []).map { (leaf.id, $0) } }
            .sorted { $0.item.started < $1.item.started }
    }

    /// «Убрать из списка» / «Убрать все»: for a row no hook will ever end. The subagent itself is not stopped; what it asked is settled.
    func hideSubagents(_ rows: [(leaf: UUID, item: Subagent)]) {
        for row in rows {
            updateSubagents(row.leaf, .hidden(id: row.item.id))
            if let agentId = row.item.agentId { signal(.subagentHidden(agentId: agentId), leaf: row.leaf) }
        }
    }

    /// What runs on behind the leaf's answer besides its subagents. Nothing while the next turn goes on (the list is the last
    /// one's, and what it named may be over) or when the last turn told nothing: no number rather than an old one.
    func backgroundWork(ofLeaf id: UUID) -> BackgroundWork {
        let s = statuses.status(id)
        return s.turnOn || s.backgroundStale ? BackgroundWork() : s.background
    }

    func backgroundWork(of task: HangarTask) -> BackgroundWork {
        agentLeaves(of: task).map { backgroundWork(ofLeaf: $0.id) }.reduce(BackgroundWork(), +)
    }

    /// The chat's background work for its tooltip (HD-190): «2 субагента работают» while an agent of it works, else «в фоне: 2 субагента, 1 команда».
    func backgroundLine(of task: HangarTask) -> String? {
        let subagents = subagentRows(of: task).count, work = backgroundWork(of: task)
        guard subagents > 0 || !work.isEmpty else { return nil }
        if work.isEmpty, agentLeaves(of: task).contains(where: { statuses.status($0.id).inTurn }) { return L10n.subagentsCounter(subagents) }
        return L10n.backgroundLine(subagents: subagents, work)
    }

    /// The rows under the chat: its running subagents while it is unfolded (remembered per chat, HD-204).
    func shownSubagents(of task: HangarTask) -> [(leaf: UUID, item: Subagent)] { task.subagentsShown ? subagentRows(of: task) : [] }

    /// This subagent waits for the user.
    func subagentAsks(leaf: UUID, _ s: Subagent) -> Bool {
        guard let id = s.agentId else { return false }
        return statuses.status(leaf).requests.contains { $0.owner == id && !$0.stale }
    }

    /// Subagents that work on behind the leaf's answer. Not those of a turn that a limit or an error ended: they may have died
    /// of the same, and nothing would tell (HD-190). A dead one goes with the next Stop's list, the next process or «Убрать».
    func subagentsWork(behind leaf: UUID) -> Bool {
        subagents[leaf].map { !$0.shown.isEmpty } == true && ![.limit, .failed].contains(statuses.status(leaf).turn)
    }

    /// Whose task the row of an answered chat names, and how many run: the one at work longest, so the words stay as others come
    /// and go; one that only waits for its own subagents gives way.
    func workBehind(_ task: HangarTask) -> (lead: Subagent, count: Int)? {
        let rows = agentLeaves(of: task).filter { subagentsWork(behind: $0.id) }.flatMap { subagents[$0.id]?.shown ?? [] }
        return (rows.filter { !$0.waiting }.min { $0.started < $1.started } ?? rows.min { $0.started < $1.started }).map { ($0, rows.count) }
    }

    /// The chat's card in the expanded sidebar with the gap below it: folded, its height is always the same.
    func blockHeight(of task: HangarTask) -> CGFloat {
        let n = shownSubagents(of: task).count
        return Theme.Height.cardRow + Theme.chatGap + (n > 0 ? Theme.Height.rowList * CGFloat(n) + Theme.subagentRowsBottom : 0)
    }

    private func agentLeaves(of task: HangarTask) -> [Leaf] { task.tabs.flatMap(\.root.leaves) + [task.drawer.leaf].compactMap { $0 } }

    func subagent(leaf: UUID, id: String) -> Subagent? { subagents[leaf]?.items.first { $0.id == id } }

    func toggleSubagents(_ taskId: UUID) {
        guard let task = state.tasks.first(where: { $0.id == taskId }) else { return }
        perform { $0.setSubagentsShown(taskId: taskId, !task.subagentsShown) }
    }

    /// The subagent's transcript on this Mac; nil — a remote chat, no session id or agent id yet, or no file (yet).
    func subagentTranscriptURL(leaf leafId: UUID, agentId: String) -> URL? {
        let leaves = state.tasks.lazy.flatMap { t in t.tabs.flatMap(\.root.leaves) + [t.drawer.leaf].compactMap { $0 } }
        guard remoteLeafHost(leafId) == nil, let leaf = leaves.first(where: { $0.id == leafId }),
              let session = validSessionId(subagents[leafId]?.items.first { $0.agentId == agentId }?.session ?? statuses.status(leafId).sessionId
                                            ?? statuses.status(leafId).shellSession ?? leaf.agentSessionId) else { return nil }
        return subagentTranscript(configDir: claudeConfigDir, cwd: leaf.cwd, session: session, agentId: agentId)
    }
}
