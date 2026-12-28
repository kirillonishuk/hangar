import Foundation

/// A closed chat just taken out of the state, with all it takes to put it back as it was (HD-192). In memory only.
public struct DeletedChat: Sendable {
    let task: HangarTask
    let index: Int
    let freeChat: FreeChat?
    /// Its waiting folder removals that went with it.
    public let removals: [PendingRemoval]
    /// Those that stayed, for the other chats of the folder.
    let sharedRemovals: Set<UUID>
    /// The deletion added its copy to the project's `formerFolders`.
    let leftFolder: Bool
}

extension WorkspaceState {
    /// Deletes the closed chat; nil, nothing changed — no such chat, or it is open.
    public mutating func takeOutChat(_ id: UUID) -> DeletedChat? {
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.archived }) else { return nil }
        let task = tasks[index], chat = freeChat(ofTask: id)
        let project = projects.first { $0.id == task.projectId }
        let removals = pendingRemovals.filter { $0.taskIds.contains(id) }
        if chat != nil { removeFreeChat(taskId: id) } else { deleteTask(id: id) }
        let staying = Set(pendingRemovals.map(\.id))
        return DeletedChat(task: task, index: index, freeChat: chat, removals: removals.filter { !staying.contains($0.id) },
                           sharedRemovals: Set(removals.map(\.id)).intersection(staying),
                           leftFolder: projects.first { $0.id == task.projectId }?.formerFolders != project?.formerFolders)
    }

    /// False: its project was removed meanwhile, there is nowhere to put it.
    @discardableResult
    public mutating func putBackChat(_ chat: DeletedChat) -> Bool {
        guard !tasks.contains(where: { $0.id == chat.task.id }) else { return true }
        if let free = chat.freeChat {
            if !freeChats.contains(where: { $0.id == free.id }) { freeChats.append(free) }
        } else {
            guard let i = projects.firstIndex(where: { $0.id == chat.task.projectId }) else { return false }
            if chat.leftFolder, case .worktree(let path, _, _) = chat.task.mode {
                projects[i].formerFolders?.removeAll { $0 == path }
                if projects[i].formerFolders?.isEmpty == true { projects[i].formerFolders = nil }
            }
        }
        tasks.insert(chat.task, at: min(chat.index, tasks.count))
        for removal in chat.removals where !pendingRemovals.contains(where: { $0.id == removal.id }) { pendingRemovals.append(removal) }
        for i in pendingRemovals.indices where chat.sharedRemovals.contains(pendingRemovals[i].id) && !pendingRemovals[i].taskIds.contains(chat.task.id) {
            pendingRemovals[i].taskIds.append(chat.task.id)
        }
        return true
    }

    /// Another chat, open or closed, that has the conversation on its list or in a tab.
    public func conversationHolder(_ agent: ChatConversation.Agent, _ id: String, besides task: UUID) -> HangarTask? {
        tasks.first { t in
            t.id != task && (t.conversations + t.tabConversations).contains { $0.agent == agent && $0.id.lowercased() == id.lowercased() }
        }
    }
}
