import Foundation

/// Why a leaf needs the user; case order is urgency (permission first).
public enum AttentionReason: String, CaseIterable, Sendable {
    case permission, question, failed, limit, done

    var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// What a hook brought besides its kind (fields already bounded at the trust boundary).
public struct HookDetail: Equatable, Sendable {
    public var tool, command, text, error: String?
    /// The pid of the agent that ran the hook; only the hooks Hangar passes to a tab's own agent (`--settings`) carry it (HD-119).
    public var agentPid: Int32?
    /// `--tab-agent`: the hook is one of those Hangar passes (its pid may be a `CLAUDE_CODE_SHELL_PREFIX` wrapper's).
    public var tabAgent: Bool
    /// The hook fired inside a subagent (its payload carries `agent_id`), not in the tab's main agent.
    public var subagent: Bool
    /// That subagent's `agent_id`.
    public var owner: String?
    /// SubagentStart / SubagentStop: the subagent itself; the Agent tool's result: the one it launched.
    public var agentId: String?
    /// The Agent tool returned `async_launched`: `agentId` runs in the background.
    public var backgrounded: Bool
    public var promptId: String?
    /// Digest of the tool call's input (`toolFingerprint`); nil — unknown, or a tool whose input changes with the answer.
    public var fingerprint: String?
    /// Stop's going `background_tasks` that may ask something (all but commands), by id; nil — no list.
    public var going: [String]?
    /// Stop's other background work.
    public var background: BackgroundWork?
    /// By `agent_id`: the subagents whose rows (`SubagentList`) outlive this event, and those it ends. Their requests do as they do.
    public var aliveRows: Set<String> = []
    public var endedRows: Set<String> = []
    /// `CLAUDE_PID` of the agent that ran the hook: who leads a shell. Not `agentPid`, which only Hangar's own hooks carry.
    public var claudePid: Int32?

    public init(tool: String? = nil, command: String? = nil, text: String? = nil, error: String? = nil, agentPid: Int32? = nil,
                tabAgent: Bool = false, subagent: Bool = false, owner: String? = nil, agentId: String? = nil, backgrounded: Bool = false,
                promptId: String? = nil, fingerprint: String? = nil, going: [String]? = nil, claudePid: Int32? = nil,
                background: BackgroundWork? = nil) {
        self.tool = tool
        self.command = command
        self.text = text
        self.error = error
        self.agentPid = agentPid
        self.tabAgent = tabAgent
        self.subagent = subagent || owner != nil
        self.owner = owner
        self.agentId = agentId
        self.backgrounded = backgrounded
        self.promptId = promptId
        self.fingerprint = fingerprint
        self.going = going
        self.claudePid = claudePid
        self.background = background
    }
}

public struct Attention: Equatable, Sendable {
    public var reason: AttentionReason
    public var tool, command, text: String?
    /// `failed` by the agent's process ending (HD-160): its exit code, -1 — unknown; nil — a failed turn, the process lives.
    public var exitCode: Int32?
    public var since: Date
    /// Identifies this exact request: notification buttons act only while it is unchanged.
    public var requestKey: UUID

    public init(reason: AttentionReason, tool: String? = nil, command: String? = nil, text: String? = nil, exitCode: Int32? = nil,
                since: Date, requestKey: UUID) {
        self.reason = reason
        self.tool = tool
        self.command = command
        self.text = text
        self.exitCode = exitCode
        self.since = since
        self.requestKey = requestKey
    }

    public func sameRequest(_ o: Attention) -> Bool {
        reason == o.reason && tool == o.tool && command == o.command && text == o.text && exitCode == o.exitCode
    }
}

/// `fold` stamps this; `StatusBoard.apply` replaces it with the old key (same request) or a fresh one.
let placeholderRequestKey = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

/// Something the agent asked and nobody has answered yet, as far as the hooks tell (HD-181).
public struct OpenRequest: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case permissionRequest
        /// Known only by its `permission_prompt` Notification (a sandbox's network prompt has no PermissionRequest).
        case prompt
        case elicitation
        /// Any other question of a Notification.
        case question
    }

    /// The asking subagent's id; nil — the main agent.
    public var owner: String?
    public var source: Source
    public var tool: String?
    public var fingerprint: String?
    public var attention: Attention
    /// Its `permission_prompt` came: that is sent once per dialog, so another one is another dialog's.
    var notified = false
    /// Nothing came since that could mean another dialog is on screen: only then may «Разрешить» press ↩.
    public internal(set) var sure = true
    /// Asked before the agent went out of sight (HD-191): maybe answered since.
    public internal(set) var stale = false
    /// Asked by a session that may or may not lead this shell (`StatusBoard.doubtShell`).
    var rival = false
}

/// A subagent's hook without a usable `agent_id`.
let unknownSubagent = "?"

public struct AttentionItem: Equatable, Sendable, Identifiable {
    public var leafId, taskId, projectId: UUID
    /// nil — local.
    public var host: String?
    public var agent: String
    public var attention: Attention
    /// The agent is out of sight since (HD-191): the request may be answered by now.
    public var uncertain: Bool
    public var id: UUID { leafId }

    public init(leafId: UUID, taskId: UUID, projectId: UUID, host: String?, agent: String, attention: Attention, uncertain: Bool = false) {
        self.leafId = leafId
        self.taskId = taskId
        self.projectId = projectId
        self.host = host
        self.agent = agent
        self.attention = attention
        self.uncertain = uncertain
    }
}

/// Most urgent reason first, older first within a reason.
public func sortedAttention(_ items: [AttentionItem]) -> [AttentionItem] {
    items.sorted {
        let (a, b) = ($0.attention, $1.attention)
        if a.reason != b.reason { return a.reason.rank < b.reason.rank }
        if a.since != b.since { return a.since < b.since }
        return $0.leafId.uuidString < $1.leafId.uuidString
    }
}

/// Inbox: everything but done in urgency order; then the 10 newest done, newest first.
public func inboxSections(_ items: [AttentionItem]) -> (urgent: [AttentionItem], recentDone: [AttentionItem]) {
    let sorted = sortedAttention(items)
    return (sorted.filter { $0.attention.reason != .done },
            Array(sorted.filter { $0.attention.reason == .done }.reversed().prefix(10)))
}

/// The Dock / bell number: only what blocks the agent or went wrong.
public func attentionCount(_ items: [AttentionItem]) -> Int {
    items.filter { [.permission, .question, .failed].contains($0.attention.reason) }.count
}

/// ⌥⌘A: the leaf after `current`, wrapping; the first one if `current` is not in the list.
public func nextAttention(_ ordered: [UUID], after current: UUID?) -> UUID? {
    guard let current, let i = ordered.firstIndex(of: current) else { return ordered.first }
    return ordered[(i + 1) % ordered.count]
}

public struct BannerContext: Equatable, Sendable {
    public var enabled, reasonEnabled, projectUrgentOnly, projectOff, sessionMuted, leafVisible, appActive, notifyWhenActive: Bool

    public init(enabled: Bool = true, reasonEnabled: Bool = true, projectUrgentOnly: Bool = false, projectOff: Bool = false,
                sessionMuted: Bool = false, leafVisible: Bool = false, appActive: Bool = false, notifyWhenActive: Bool = true) {
        self.enabled = enabled
        self.reasonEnabled = reasonEnabled
        self.projectUrgentOnly = projectUrgentOnly
        self.projectOff = projectOff
        self.sessionMuted = sessionMuted
        self.leafVisible = leafVisible
        self.appActive = appActive
        self.notifyWhenActive = notifyWhenActive
    }
}

public func shouldBanner(_ reason: AttentionReason, _ c: BannerContext) -> Bool {
    guard c.enabled, c.reasonEnabled, !c.leafVisible, !c.sessionMuted, !c.projectOff,
          !c.appActive || c.notifyWhenActive else { return false }
    return !c.projectUrgentOnly || reason == .permission || reason == .question
}
