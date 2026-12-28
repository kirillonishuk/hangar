import Foundation

/// A tab of the window (HD-184): «Чаты» — chats without a project, «Серверы» — servers' plain terminals, then the projects in
/// their order. Saved as a word or the project's id.
public enum WindowTab: Hashable, Codable, Sendable {
    case chats, servers
    case project(UUID)

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = value == "servers" ? .servers : UUID(uuidString: value).map(WindowTab.project) ?? .chats
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .chats: try c.encode("chats")
        case .servers: try c.encode("servers")
        case .project(let id): try c.encode(id.uuidString)
        }
    }
}

/// The rule kept here: the selected chat belongs to the selected tab, or no chat is selected.
extension WorkspaceState {
    /// Shows an open chat: its tab comes to the front (back, if it was closed) and remembers it. An unknown or archived chat
    /// changes nothing. nil — no chat, the tab stays.
    public mutating func select(taskId: UUID?) {
        guard let taskId else { selectedTaskId = nil; return }
        guard let task = tasks.first(where: { $0.id == taskId && !$0.archived }) else { return }
        selectedTaskId = taskId
        selectedTab = tab(of: task)
        switch selectedTab {
        case .chats: lastChatId = taskId
        case .servers: lastServerId = taskId
        case .project(let id):
            guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
            projects[i].tabHidden = false
            projects[i].lastTaskId = taskId
        }
    }

    /// The project whose tab is in front.
    public var selectedProjectId: UUID? { if case .project(let id) = selectedTab { id } else { nil } }

    /// A click on a tab: its last chat if that is still open there, else none. No other chat is picked, since showing a chat
    /// can start its agent.
    public mutating func select(tab: WindowTab) {
        var last: UUID?
        switch tab {
        case .chats: last = lastChatId
        case .servers: last = lastServerId
        case .project(let id):
            guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
            projects[i].tabHidden = false
            last = projects[i].lastTaskId
        }
        selectedTab = tab
        selectedTaskId = nil
        if let task = tasks.first(where: { $0.id == last }), self.tab(of: task) == tab { select(taskId: last) }
    }

    public mutating func selectProject(_ id: UUID) { select(tab: .project(id)) }

    /// «×» of a tab: only the tab goes. The selected one hands over to its right neighbour, else the left, else «Чаты».
    public mutating func hideTab(_ id: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[i].tabHidden = true
        guard selectedProjectId == id else { return }
        let next = projects[(i + 1)...].first { !$0.tabHidden } ?? projects[..<i].last { !$0.tabHidden }
        select(tab: next.map { .project($0.id) } ?? .chats)
    }

    /// Back in its place, not selected.
    public mutating func showTab(_ id: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[i].tabHidden = false
    }

    public func tab(of task: HangarTask) -> WindowTab {
        if projects.contains(where: { $0.id == task.projectId }) { return .project(task.projectId) }
        return hostShells.contains { $0.id == task.projectId } ? .servers : .chats
    }

    /// After loading: a file from before the tabs, or one edited by hand, gets the rule too. The selected chat becomes the last
    /// one of its tab, so leaving the tab and coming back finds it.
    mutating func settleSelection() {
        let chat = selectedTaskId
        selectedTaskId = nil
        if let id = selectedProjectId {
            if projects.contains(where: { $0.id == id }) { showTab(id) } else { selectedTab = .chats }
        }
        select(taskId: chat)
    }
}
