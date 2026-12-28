import Foundation

/// A conversation the user talked in from a chat (HD-192): noted at the chat's own first prompt in it. Closing its tab,
/// `/clear` or losing the copy never takes it off the list; one only looked at through `/resume` never gets on it.
public struct ChatConversation: Codable, Equatable, Sendable {
    public enum Agent: String, Codable, Sendable { case claude, codex }
    /// `here`: begun in this chat; `resumed`: begun elsewhere and continued here.
    public enum Origin: String, Codable, Sendable { case here, resumed }

    public var agent: Agent
    public var id: String
    /// nil: not known (a chat from before HD-192, codex, a relaunch between `/clear` and the first prompt). Never treated as `here`.
    public var origin: Origin?

    public init(agent: Agent, id: String, origin: Origin?) {
        self.agent = agent
        self.id = id
        self.origin = origin
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(agent: try c.decode(Agent.self, forKey: .agent), id: try c.decode(String.self, forKey: .id),
                  origin: try? c.decodeIfPresent(Origin.self, forKey: .origin))
    }
}

extension HangarTask {
    /// Every pane: the tabs' and the TERMINAL panel's.
    var allLeaves: [Leaf] { tabs.flatMap(\.root.leaves) + [drawer.leaf].compactMap { $0 } }

    /// What its tabs hold now: all that is known of a chat saved before HD-192.
    public var tabConversations: [ChatConversation] {
        var out: [ChatConversation] = []
        for leaf in allLeaves {
            guard let agent: ChatConversation.Agent = leaf.kind == .claude ? .claude : leaf.kind == .codex ? .codex : nil,
                  let id = leaf.agentSessionId, !out.contains(where: { $0.agent == agent && $0.id == id }) else { continue }
            out.append(ChatConversation(agent: agent, id: id, origin: nil))
        }
        return out
    }

    public func conversation(_ agent: ChatConversation.Agent, _ id: String) -> ChatConversation? {
        conversations.first { $0.agent == agent && $0.id == id }
    }
}

extension WorkspaceState {
    /// An origin once noted never changes: continuing its own conversation leaves it `here`.
    public mutating func recordConversation(taskId: UUID, _ conversation: ChatConversation) {
        guard let i = tasks.firstIndex(where: { $0.id == taskId }),
              tasks[i].conversation(conversation.agent, conversation.id) == nil else { return }
        tasks[i].conversations.append(conversation)
    }

    /// History finds a copy's conversations by its path: a deleted chat leaves it to its project (HD-192).
    /// shortcut: kept for good, one path per deleted chat with a copy; drop those whose conversations are gone if the list ever slows History.
    mutating func rememberFolder(of task: HangarTask) {
        guard case .worktree(let path, _, _) = task.mode, let i = projects.firstIndex(where: { $0.id == task.projectId }),
              projects[i].formerFolders?.contains(path) != true else { return }
        projects[i].formerFolders = (projects[i].formerFolders ?? []) + [path]
    }
}
