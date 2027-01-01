import AgentStatus
import ControlServer
import Exec
import Foundation
import Workspace

/// What a chat's row says of its agent's work (HD-204): the last finished action while it works, how the turn ended after it.
extension AppState {
    /// An accepted hook's part in it. `status` / `after`: around the event.
    func noteWork(leaf: UUID, _ e: EventMessage, after: LeafStatus, interrupted: Bool) {
        // A tab's own `--settings` hooks repeat the installed ones (HD-119); a subagent's are not the chat's.
        guard e.inSubagent != true, e.agentPid == nil || e.kind == .codexNotify else { return }
        switch e.kind {
        case .tool, .toolFailure:
            guard after.inTurn, let step = e.step else { return }
            noteStep(leaf, step)
        case .prompt:
            clearStep(leaf)
            noteActivity(leaf, ChatActivity(at: clock()))
        case .stop, .codexNotify:
            clearStep(leaf)
            noteActivity(leaf, ChatActivity(at: clock(), end: .done, text: e.message.flatMap(endingLine)))
        case .stopFailure:
            clearStep(leaf)
            let limit = e.error == nil || e.error == "rate_limit"
            noteActivity(leaf, ChatActivity(at: clock(), end: limit ? .limit : .failed, text: e.message.flatMap(endingLine), error: e.error))
        case .interrupt where interrupted:
            clearStep(leaf)
            noteActivity(leaf, ChatActivity(at: clock(), end: .interrupted))
        case .sessionStart where e.source != "compact", .sessionEnd: clearStep(leaf)
        default: break
        }
    }

    /// Chats from before HD-204 have no `activity`: once, the date of their conversation on this Mac, so their rows are not empty.
    func recallActivity() {
        let dir = claudeConfigDir
        var found: [UUID: Date] = [:]
        for task in state.tasks where !task.archived && task.activity == nil {
            found[task.id] = chatLeaves(of: task).compactMap { leaf in
                remoteLeafHost(leaf.id) == nil ? validSessionId(leaf.agentSessionId).flatMap { transcriptDate(id: $0, cwd: leaf.cwd, configDir: dir) } : nil
            }.max()
        }
        guard !found.isEmpty else { return }
        perform { s in for (id, at) in found { s.setActivity(taskId: id, ChatActivity(at: at)) } }
    }

    private func noteStep(_ leaf: UUID, _ step: AgentStep) {
        switch stepQueue.note(leaf, step, now: clock()) {
        case .nothing: break
        case .publish: showSteps()
        case .wait(let delay):
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self else { return }
                stepQueue.waited(now: clock())
                showSteps()
            }
        }
    }

    func clearStep(_ leaf: UUID) {
        if stepQueue.clear(leaf) { showSteps() }
    }

    /// Writes only on change: every write redraws the rows.
    func showSteps() {
        if steps != stepQueue.steps { steps = stepQueue.steps }
    }

    private func noteActivity(_ leaf: UUID, _ activity: ChatActivity) {
        guard let task = state.tasks.first(where: { t in
            !t.archived && (t.tabs.contains { $0.root.leaf(id: leaf) != nil } || t.drawer.leaf?.id == leaf)
        }) else { return }
        var activity = activity
        let looksAtIt = shownLeaves.contains(leaf) && screenShown?() == true
        // Another agent of the chat that ended unseen stays new.
        let others = Set(chatLeaves(of: task).map(\.id)).subtracting([leaf])
        activity.unseen = task.activity?.unseen.filter { others.contains($0.leaf) } ?? []
        if let end = activity.end, end != .interrupted, !looksAtIt {
            activity.unseen.append(.init(leaf: leaf, at: activity.at, end: end, text: activity.text ?? (end == .limit ? nil : activity.error)))  // as the live board (`stopFailure`)
        }
        perform { $0.setActivity(taskId: task.id, activity) }
    }

    /// At launch, before anything is heard: what ended unseen is new again — row, inbox and Dock count; no notification (HD-204).
    func recallResults() {
        for ended in state.tasks.filter({ !$0.archived }).flatMap({ $0.activity?.unseen ?? [] }) {
            guard let leaf = liveLeaf(ended.leaf, tab: nil) else { continue }
            let state: AgentState = switch ended.end { case .done: .done; case .failed: .failed; case .limit: .limit; case .interrupted: .idle }
            // 0.27.0 saved a limit's code as its text.
            let text = ended.end == .limit && ended.text == "rate_limit" ? nil : ended.text
            statuses.recall(ended.leaf, state, text: text, at: ended.at, agent: sessionAgent(leaf.kind))
        }
    }

    /// Looked at (or «Убрать» in the inbox): old news for the next launch too.
    func activitySeen(_ leaves: Set<UUID>) {
        for id in leaves where statuses.leaves[id]?.recalled == true { statuses.forgetRecalled(id) }
        for task in state.tasks {
            guard let unseen = task.activity?.unseen, unseen.contains(where: { leaves.contains($0.leaf) }) else { continue }
            perform { $0.setActivityUnseen(taskId: task.id, unseen.filter { !leaves.contains($0.leaf) }) }
        }
    }
}

/// An answer's first visible line, without markdown's emphasis: the row has plain text.
func endingLine(_ message: String) -> String? {
    guard let line = firstVisibleLine(message) else { return nil }
    let plain = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
    return plain.isEmpty ? nil : String(plain.prefix(ChatActivity.maxText))
}
