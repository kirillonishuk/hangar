import Foundation

/// When a chat's agent was last at work and how its turn ended (HD-204): what the row says after a restart too. Written when a
/// turn starts and ends, never per tool. Older versions skip the key.
public struct ChatActivity: Codable, Equatable, Sendable {
    public enum End: String, Codable, Sendable { case done, failed, limit, interrupted }
    public static let maxText = 200

    public var at: Date
    /// nil: a turn began, its end was not heard.
    public var end: End?
    /// The answer's first line, or what the agent says of its error.
    public var text: String?
    /// StopFailure's `error`.
    public var error: String?
    /// The pane whose end was not looked at yet: the next launch shows it as new.
    /// shortcut: one per chat, the last; two agents that ended unseen in one chat are told apart when anybody needs it.
    public var unseen: UUID?

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(at: try c.decode(Date.self, forKey: .at), end: try c.decodeIfPresent(End.self, forKey: .end),
                  text: try c.decodeIfPresent(String.self, forKey: .text), error: try c.decodeIfPresent(String.self, forKey: .error))
        unseen = try? c.decodeIfPresent(UUID.self, forKey: .unseen)
    }

    public init(at: Date, end: End? = nil, text: String? = nil, error: String? = nil) {
        self.at = at
        self.end = end
        self.text = text.map { String($0.prefix(Self.maxText)) }
        self.error = error
    }
}

extension WorkspaceState {
    public mutating func setActivity(taskId: UUID, _ activity: ChatActivity) {
        guard let i = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[i].activity = activity
    }

    public mutating func setActivityUnseen(taskId: UUID, _ leaf: UUID?) {
        guard let i = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[i].activity?.unseen = leaf
    }

    /// The chat's subagents are unfolded under its row.
    public mutating func setSubagentsShown(taskId: UUID, _ shown: Bool) {
        guard let i = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[i].subagentsShown = shown
    }
}
