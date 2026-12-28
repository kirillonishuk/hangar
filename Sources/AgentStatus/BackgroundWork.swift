import Foundation

/// One going entry of Stop's `background_tasks` (HD-181), checked at the trust boundary.
public struct BackgroundTask: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case subagent, command, other }

    /// A subagent's is its `agent_id`.
    public var id: String
    public var kind: Kind
    /// A subagent's `description` and `agent_type`, for a row whose start was missed.
    public var title, type: String?

    public init(id: String, kind: Kind, title: String? = nil, type: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.type = type
    }

    /// `type` of the payload. A new one is neither of the known.
    public static func kind(_ type: String?) -> Kind {
        switch type {
        case "subagent", "teammate": .subagent
        case "shell", "monitor": .command
        default: .other
        }
    }
}

/// What the last Stop left running besides subagents (those have their rows): it holds until the next Stop.
public struct BackgroundWork: Equatable, Sendable {
    public var commands = 0, others = 0
    /// `session_crons`: prompts Claude will send itself later.
    public var scheduled = 0

    public init(commands: Int = 0, others: Int = 0, scheduled: Int = 0) {
        self.commands = commands
        self.others = others
        self.scheduled = scheduled
    }

    public init(_ tasks: [BackgroundTask], scheduled: Int) {
        self.init(commands: tasks.filter { $0.kind == .command }.count, others: tasks.filter { $0.kind == .other }.count, scheduled: scheduled)
    }

    public var isEmpty: Bool { self == BackgroundWork() }

    public static func + (a: Self, b: Self) -> Self {
        Self(commands: a.commands + b.commands, others: a.others + b.others, scheduled: a.scheduled + b.scheduled)
    }
}
