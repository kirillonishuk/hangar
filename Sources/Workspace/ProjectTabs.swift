import Foundation

/// Projects as window tabs, in the order of `projects`; nil is «Общее»: chats without a project and servers.
/// The rule kept here: the selected chat belongs to the selected tab, or no chat is selected.
extension WorkspaceState {
    /// Shows an open chat: its tab comes to the front (back, if it was closed) and remembers it. An unknown or archived chat
    /// changes nothing. nil — no chat, the tab stays.
    public mutating func select(taskId: UUID?) {
        guard let taskId else { selectedTaskId = nil; return }
        guard let task = tasks.first(where: { $0.id == taskId && !$0.archived }) else { return }
        selectedTaskId = taskId
        if let i = projects.firstIndex(where: { $0.id == task.projectId }) {
            selectedProjectId = task.projectId
            projects[i].tabHidden = false
            projects[i].lastTaskId = taskId
        } else {
            selectedProjectId = nil
            lastCommonTaskId = taskId
        }
    }

    /// A click on a tab: its last chat if that is still open there, else none. No other chat is picked, since showing a chat
    /// can start its agent.
    public mutating func selectProject(_ id: UUID?) {
        if let id {
            guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
            projects[i].tabHidden = false
        }
        selectedProjectId = id
        selectedTaskId = nil
        let last = id == nil ? lastCommonTaskId : projects.first { $0.id == id }?.lastTaskId
        if let task = tasks.first(where: { $0.id == last }), tab(of: task) == id { select(taskId: last) }
    }

    /// «×» of a tab: only the tab goes. The selected one hands over to its right neighbour, else the left, else «Общее».
    public mutating func hideTab(_ id: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[i].tabHidden = true
        guard selectedProjectId == id else { return }
        let next = projects[(i + 1)...].first { !$0.tabHidden } ?? projects[..<i].last { !$0.tabHidden }
        selectProject(next?.id)
    }

    /// Back in its place, not selected.
    public mutating func showTab(_ id: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[i].tabHidden = false
    }

    private func tab(of task: HangarTask) -> UUID? { projects.contains { $0.id == task.projectId } ? task.projectId : nil }

    /// After loading: a file from before the tabs, or one edited by hand, gets the rule too. The selected chat becomes the last
    /// one of its tab, so leaving the tab and coming back finds it.
    mutating func settleSelection() {
        let chat = selectedTaskId, tab = selectedProjectId
        selectedTaskId = nil
        selectedProjectId = projects.contains { $0.id == tab } ? tab : nil
        if let id = selectedProjectId { showTab(id) }
        select(taskId: chat)
    }
}
