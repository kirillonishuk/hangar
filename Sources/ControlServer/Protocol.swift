import Foundation
import AgentStatus

public struct EventMessage: Codable, Equatable, Sendable {
    public var tab: UUID
    public var leaf: UUID
    public var kind: HookKind
    public var session: String?
    public var notificationType: String?
    public var message: String?
    /// SessionStart's `source`: startup / resume / clear / compact.
    public var source: String?
    /// `tool_name` of a PermissionRequest or a finished tool (<= 64 characters).
    public var tool: String?
    /// The Bash `tool_input.command` of a PermissionRequest (<= 500 characters).
    public var command: String?
    /// StopFailure's `error` type, e.g. `rate_limit` (<= 64 characters).
    public var error: String?
    /// `--agent-pid`: set only by the hooks Hangar passes to a tab's own agent (HD-119).
    public var agentPid: Int32?
    /// `--tab-agent`: one of Hangar's own `--settings` hooks (HD-119).
    public var tabAgent: Bool?
    /// Stop's running `background_tasks` (0...99); nil — the payload had no such list.
    public var background: Int?
    /// Stop's going `background_tasks` (<= 99), the full list (HD-149, HD-181); nil — none, or more than fit.
    public var backgroundTasks: [BackgroundTask]?
    /// How many `session_crons` Stop lists (0...99).
    public var scheduled: Int?
    /// Subagents (spec agent-subagents §3): the Agent tool call's `tool_use_id` (PreToolUse / PostToolUse of Agent|Task).
    public var toolUseId: String?
    /// SubagentStart / SubagentStop `agent_id`, or the Agent tool result's `agentId`.
    public var agentId: String?
    /// `subagent_type` / `agent_type` (<= 64 characters).
    public var agentType: String?
    /// The Agent tool's `description`, one line (<= 200 characters).
    public var title: String?
    /// The Agent tool returned `async_launched`: a background subagent.
    public var backgrounded: Bool?
    /// The hook fired inside a subagent (its payload has `agent_id`): its tools don't move the chat's state (HD-149).
    public var inSubagent: Bool?
    /// That subagent's `agent_id`: whose request it is (HD-181).
    public var fromAgent: String?
    public var promptId: String?
    /// `toolFingerprint` of the call: ties a finished tool to its PermissionRequest.
    public var fingerprint: String?
    /// The finished tool in short (HD-204), made where the hook is read: its full input never travels.
    public var step: AgentStep?
    /// `CLAUDE_PID` of the hook's claude. Its own field: `agentPid` marks Hangar's own `--settings` hooks (HD-119).
    public var claudePid: Int32?
    /// The payload's `cwd`: where the agent works now (an agent may enter another worktree, HD-134).
    public var cwd: String?

    public init(tab: UUID, leaf: UUID, kind: HookKind, session: String? = nil, notificationType: String? = nil, message: String? = nil,
                source: String? = nil, tool: String? = nil, command: String? = nil, error: String? = nil, agentPid: Int32? = nil,
                tabAgent: Bool? = nil, background: Int? = nil, cwd: String? = nil) {
        self.tab = tab
        self.leaf = leaf
        self.kind = kind
        self.session = session
        self.notificationType = notificationType
        self.message = message
        self.source = source
        self.tool = tool
        self.command = command
        self.error = error
        self.agentPid = agentPid
        self.tabAgent = tabAgent
        self.background = background
        self.cwd = cwd
    }
}

public struct WireWindow: Codable, Equatable, Sendable {
    public var name: String
    public var usedPercent: Double?
    /// epoch seconds
    public var resetsAt: Double?

    public init(name: String, usedPercent: Double?, resetsAt: Double?) {
        self.name = name
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }
}

public struct UsageMessage: Codable, Equatable, Sendable {
    /// "claude" | "codex"
    public var agent: String
    public var windows: [WireWindow]

    public init(agent: String, windows: [WireWindow]) {
        self.agent = agent
        self.windows = windows
    }
}

public enum ProtocolError: String, Error, Sendable {
    case badJSON = "bad-json", badVersion = "bad-version", unknownType = "unknown-type", badField = "bad-field", tooLarge = "too-large"
    case badRequest = "bad-request"
}

/// One JSON object per line: `{"v":1,"type":"event"|"usage",…}\n`.
public enum ControlMessage: Equatable, Sendable {
    case event(EventMessage)
    case usage(UsageMessage)
    case request(ControlRequest)

    public func encoded() -> Data {
        let encoder = JSONEncoder()
        var data: Data
        switch self {
        case let .event(m): data = (try? encoder.encode(Envelope(type: "event", body: m))) ?? Data()
        case let .usage(m): data = (try? encoder.encode(Envelope(type: "usage", body: m))) ?? Data()
        case let .request(r):
            let params = String(decoding: r.call.successValue?.paramsJSON() ?? Data("{}".utf8), as: UTF8.self)
            let method = r.call.successValue?.method.rawValue ?? ""
            data = Data(#"{"v":1,"id":\#(r.id),"method":"\#(method)","params":\#(params)}"#.utf8)
        }
        data.append(0x0A)
        return data
    }

    /// Trust boundary: the line comes from any local process of this user.
    public static func decode(_ line: Data) -> Result<ControlMessage, ProtocolError> {
        guard line.count <= ControlServer.maxLine else { return .failure(.tooLarge) }
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return .failure(.badJSON) }
        guard object["v"].flatMap(ControlCall.wireInt) == 1 else { return .failure(.badVersion) }
        if let method = object["method"] {
            guard let id = object["id"].flatMap(ControlCall.wireInt), (0...9_007_199_254_740_992).contains(id),
                  let method = method as? String else { return .failure(.badRequest) }
            var params: [String: Any] = [:]
            if let raw = object["params"] {
                guard let p = raw as? [String: Any] else { return .failure(.badRequest) }
                params = p
            }
            return .success(.request(ControlRequest(id: id, call: ControlCall.decode(method: method, params: params))))
        }
        let decoder = JSONDecoder()
        switch object["type"] as? String {
        case "event":
            guard var m = try? decoder.decode(EventMessage.self, from: line) else { return .failure(.badField) }
            if let t = m.notificationType, t.count > 64 { return .failure(.badField) }
            if let t = m.source, t.count > 64 { return .failure(.badField) }
            m.session = validSessionId(m.session)
            if let pid = m.agentPid, pid <= 0 { m.agentPid = nil }
            if let b = m.background, !(0...99).contains(b) { m.background = nil }
            m.backgroundTasks = m.backgroundTasks.flatMap(validBackgroundTasks)
            if let n = m.scheduled, !(0...99).contains(n) { m.scheduled = nil }
            m.message = m.message.map { String($0.prefix(maxEventMessage(m.kind))) }
            // Details, not routing: an oversized one is dropped, the event itself still counts.
            if let t = m.tool, t.count > 64 { m.tool = nil }
            if let t = m.error, t.count > 64 { m.error = nil }
            m.command = m.command.map { String($0.prefix(500)) }
            m.toolUseId = subagentId(m.toolUseId)
            m.agentId = subagentId(m.agentId)
            m.fromAgent = subagentId(m.fromAgent)
            m.promptId = validSessionId(m.promptId)
            m.fingerprint = validFingerprint(m.fingerprint)
            m.step = m.step?.validated
            if let pid = m.claudePid, pid <= 0 { m.claudePid = nil }
            m.agentType = subagentType(m.agentType)
            m.title = subagentTitle(m.title)
            return .success(.event(m))
        case "usage":
            guard var m = try? decoder.decode(UsageMessage.self, from: line),
                  m.agent == "claude" || m.agent == "codex", m.windows.count <= 8 else { return .failure(.badField) }
            for i in m.windows.indices {
                let name = m.windows[i].name
                guard (1...64).contains(name.utf8.count),
                      name.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F })
                else { return .failure(.badField) }
                if let p = m.windows[i].usedPercent {
                    guard p.isFinite else { return .failure(.badField) }
                    m.windows[i].usedPercent = min(max(p, 0), 100)
                }
                if let r = m.windows[i].resetsAt {
                    guard r > 0 && r < 8_589_934_592 else { return .failure(.badField) }
                    // A far-future reset (bad clock, hostile writer) would keep the window "full" for good.
                    m.windows[i].resetsAt = min(r, Date().timeIntervalSince1970 + 30 * 86_400)
                }
            }
            return .success(.usage(m))
        default:
            return .failure(.unknownType)
        }
    }
}

/// The ssh host socket (`ControlServer(remote: true)`): one header line + exactly `len` raw payload bytes per connection.
/// `{"v":1,"type":"hook","tab":…,"leaf":…,"kind":…,"session":…?,"agentPid":…?,"claudePid":…?,"len":N}` | `{"v":1,"type":"statusline","len":N}`.
/// Trust boundary: any process of that account on the server can write here; only status updates come out.
public enum RemoteMessage {
    static let maxHeader = 4096
    static let maxPayload = 262_144

    enum Header: Equatable {
        case message(length: Int)
        /// A request line: answered with `unknown-method`, never run.
        case request(id: Int?)
        case invalid(ProtocolError)
    }

    static func header(_ line: Data) -> Header {
        guard line.count <= maxHeader else { return .invalid(.tooLarge) }
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return .invalid(.badJSON) }
        if object["method"] != nil { return .request(id: object["id"].flatMap(ControlCall.wireInt)) }
        guard object["v"].flatMap(ControlCall.wireInt) == 1 else { return .invalid(.badVersion) }
        guard ["hook", "statusline"].contains(object["type"] as? String) else { return .invalid(.unknownType) }
        guard let len = object["len"].flatMap(ControlCall.wireInt), len >= 0 else { return .invalid(.badField) }
        return len > maxPayload ? .invalid(.tooLarge) : .message(length: len)
    }

    static func isStatusline(_ header: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: header) as? [String: Any])?["type"] as? String == "statusline"
    }

    public static func decode(header: Data, payload: Data) -> Result<ControlMessage, ProtocolError> {
        switch Self.header(header) {
        case .request: return .failure(.badRequest)
        case let .invalid(e): return .failure(e)
        case .message: break
        }
        let object = (try? JSONSerialization.jsonObject(with: header) as? [String: Any]) ?? [:]
        let message: ControlMessage
        if object["type"] as? String == "hook" {
            guard let tab = (object["tab"] as? String).flatMap(UUID.init(uuidString:)),
                  let leaf = (object["leaf"] as? String).flatMap(UUID.init(uuidString:)),
                  let kind = object["kind"] as? String else { return .failure(.badField) }
            let session = validSessionId(object["session"] as? String)
            let pid = object["agentPid"].flatMap(ControlCall.wireInt)
            let args = (session.map { ["--session", $0] } ?? []) + (pid.map { ["--agent-pid", String($0)] } ?? [])
                + (object["tabAgent"] as? Bool == true ? ["--tab-agent"] : [])
            guard var m = eventMessage(kind: kind, tab: tab, leaf: leaf, args: args, payload: payload)
            else { return .failure(.badField) }
            m.message = m.message.map { String($0.prefix(maxEventMessage(m.kind))) }
            m.claudePid = object["claudePid"].flatMap(ControlCall.wireInt).flatMap { agentPid(String($0)) }
            message = .event(m)
        } else {
            let windows = statuslineWindows(payload)
            guard !windows.isEmpty else { return .failure(.badField) }
            message = .usage(UsageMessage(agent: "claude", windows: windows))
        }
        // Same field limits as the main socket: re-read through its decoder.
        return ControlMessage.decode(message.encoded().dropLast())
    }
}

/// Writes `v` and `type` into the same JSON object as the body's own keys.
private struct Envelope<Body: Encodable>: Encodable {
    var type: String
    var body: Body

    enum Keys: String, CodingKey { case v, type }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(1, forKey: .v)
        try c.encode(type, forKey: .type)
        try body.encode(to: encoder)
    }
}

public enum ControlErrorCode: String, Codable, Sendable {
    case badRequest = "bad-request", unknownMethod = "unknown-method", badParams = "bad-params", notFound = "not-found", ambiguous
    case confirmRequired = "confirm-required", notStarted = "not-started", exited, failed, busy, tooLarge = "too-large"
    case notRunning = "not-running", timeout
}

public struct ControlError: Error, Equatable, Codable, Sendable {
    public var code: ControlErrorCode
    public var message: String

    public init(code: ControlErrorCode, message: String) {
        self.code = code
        self.message = message
    }
}

/// `{"v":1,"id":N,"method":"…","params":{…}}`; a bad method or params keeps the id so the error can be answered.
public struct ControlRequest: Equatable, Sendable {
    public var id: Int
    public var call: Result<ControlCall, ControlError>

    public init(id: Int, call: Result<ControlCall, ControlError>) {
        self.id = id
        self.call = call
    }
}

extension Result {
    var successValue: Success? { if case let .success(v) = self { v } else { nil } }
}

/// `{"id":N,"result":{…}}` or `{"id":N,"error":{"code","message"}}`, one line + `\n`.
public struct ControlResponse: Sendable {
    public var id: Int?
    public var body: Result<Data, ControlError>

    public init(id: Int?, body: Result<Data, ControlError>) {
        self.id = id
        self.body = body
    }

    public static func ok<T: Encodable>(_ id: Int, _ value: T) -> ControlResponse {
        ControlResponse(id: id, body: .success((try? wireEncoder.encode(value)) ?? Data("{}".utf8)))
    }

    public func encoded() -> Data {
        var out = Data(#"{"id":"#.utf8)
        out.append(Data((id.map(String.init) ?? "null").utf8))
        switch body {
        case let .success(result):
            out.append(Data(#","result":"#.utf8))
            out.append(result)
        case let .failure(error):
            out.append(Data(#","error":"#.utf8))
            out.append((try? Self.wireEncoder.encode(error)) ?? Data("{}".utf8))
        }
        out.append(Data("}\n".utf8))
        return out
    }

    private static var wireEncoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
}

// MARK: results

public struct ProjectInfo: Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var path: String
    /// Remote: its host is not given up on (its disk is not stat'ed from the Mac); local: the folder exists.
    public var exists: Bool
    /// ssh host of a remote project; nil (absent in JSON) for a local one.
    public var host: String?

    public init(id: UUID, name: String, path: String, exists: Bool, host: String? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.exists = exists
        self.host = host
    }
}

public struct LeafInfo: Codable, Equatable, Sendable {
    public var id: UUID
    public var kind: TabKind
    public var status: String

    public init(id: UUID, kind: TabKind, status: String) {
        self.id = id
        self.kind = kind
        self.status = status
    }
}

/// `kind` and `status` are those of the focused leaf.
public struct TabInfo: Codable, Equatable, Sendable {
    public var id: UUID
    public var kind: TabKind
    public var title: String
    public var status: String
    public var leaves: [LeafInfo]

    public init(id: UUID, kind: TabKind, title: String, status: String, leaves: [LeafInfo]) {
        self.id = id
        self.kind = kind
        self.title = title
        self.status = status
        self.leaves = leaves
    }
}

public struct TaskInfo: Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var project: UUID
    public var projectName: String
    public var status: String
    /// "main-folder" | "worktree"
    public var mode: String
    public var path: String
    public var branch: String?
    public var base: String?
    public var tabs: [TabInfo]
    /// The TERMINAL drawer's shell once it was first shown; its id is a `tab` ref (decision HD-045).
    public var drawer: LeafInfo?
    /// `tasks.list` with `git: true` only (absent otherwise, or when git failed): changes against the base
    /// (merge-base, working tree included; HEAD without a base), as in the inspector's Changes.
    public var changes: ChangesInfo?
    /// Uncommitted changes or untracked files.
    public var dirty: Bool?
    /// Commits of HEAD not in the base / of the base not in HEAD; nil without a base.
    public var ahead: Int?
    public var behind: Int?
    /// The session that spawned this one (`sessions_spawn`); nil for a top-level session.
    public var parent: UUID?
    /// Its agent's progress note (`sessions_note`); nil when none.
    public var note: String?

    public init(id: UUID, name: String, project: UUID, projectName: String, status: String, mode: String, path: String,
                branch: String?, base: String?, tabs: [TabInfo], drawer: LeafInfo? = nil) {
        self.id = id
        self.name = name
        self.project = project
        self.projectName = projectName
        self.status = status
        self.mode = mode
        self.path = path
        self.branch = branch
        self.base = base
        self.tabs = tabs
        self.drawer = drawer
    }
}

public struct ChangesInfo: Codable, Equatable, Sendable {
    /// Lines; binary files count 0.
    public var added: Int
    public var removed: Int
    public var files: Int

    public init(added: Int, removed: Int, files: Int) {
        self.added = added
        self.removed = removed
        self.files = files
    }
}

public struct ProjectsResult: Codable, Equatable, Sendable {
    public var projects: [ProjectInfo]
    public init(projects: [ProjectInfo]) { self.projects = projects }
}

public struct ProjectAddResult: Codable, Equatable, Sendable {
    public var project: ProjectInfo
    public var added: Bool
    /// Remote only: what the server lacks (nothing is installed from CLI/MCP); nil (absent in JSON) for a local project.
    public var warnings: [String]?
    public init(project: ProjectInfo, added: Bool, warnings: [String]? = nil) {
        self.project = project
        self.added = added
        self.warnings = warnings
    }
}

public struct TasksResult: Codable, Equatable, Sendable {
    public var tasks: [TaskInfo]
    public init(tasks: [TaskInfo]) { self.tasks = tasks }
}

public struct TaskResult: Codable, Equatable, Sendable {
    public var task: TaskInfo
    /// E.g. the agent may first ask to trust the folder (Hangar never answers that for the user).
    public var note: String?
    public init(task: TaskInfo, note: String? = nil) {
        self.task = task
        self.note = note
    }
}

public struct TabResult: Codable, Equatable, Sendable {
    public var task: UUID
    public var tab: TabInfo
    public init(task: UUID, tab: TabInfo) {
        self.task = task
        self.tab = tab
    }
}

public struct SendResult: Codable, Equatable, Sendable {
    public var tab: UUID
    public var leaf: UUID
    /// sent, queued (the agent was already working), started / not-started-yet (`wait`).
    public var status: String
    public var hint: String?
    public init(tab: UUID, leaf: UUID, status: String = "sent", hint: String? = nil) {
        self.tab = tab
        self.leaf = leaf
        self.status = status
        self.hint = hint
    }
}

public struct ScreenResult: Codable, Equatable, Sendable {
    public var tab: UUID
    public var leaf: UUID
    public var text: String
    public var lines: Int
    public var truncated: Bool
    public init(tab: UUID, leaf: UUID, text: String, lines: Int, truncated: Bool) {
        self.tab = tab
        self.leaf = leaf
        self.text = text
        self.lines = lines
        self.truncated = truncated
    }
}

public struct ArchiveResult: Codable, Equatable, Sendable {
    public var task: UUID
    public var archived: Bool
    /// The worktree folder was removed (its branch is kept unless Hangar made and named it and nothing was done on it).
    public var worktreeRemoved: Bool
    public init(task: UUID, archived: Bool, worktreeRemoved: Bool = false) {
        self.task = task
        self.archived = archived
        self.worktreeRemoved = worktreeRemoved
    }
}

public struct SpawnResult: Codable, Equatable, Sendable {
    public var task: TaskInfo
    /// `hangar://task/<id>`.
    public var link: String
    public var note: String?
    public init(task: TaskInfo, link: String, note: String? = nil) {
        self.task = task
        self.link = link
        self.note = note
    }
}

/// One sub-session in `sessions_wait`: `status` is a `SubSessionStatus` raw value.
public struct SubSessionInfo: Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var status: String
    public var link: String
    public var agent: TabKind?
    /// The agent's last message, else the last lines of its screen; at most `maxMessage` characters (keeps the caller's context small).
    public var message: String?
    /// The message was cut: the whole output is `tabs_read` of `tab`.
    public var truncated: Bool?
    /// The sub-session's agent tab, for `tabs_read`.
    public var tab: UUID?
    /// Its own progress note (`sessions_note`): where a still-running one is.
    public var note: String?
    public static let maxMessage = 1500
    public init(id: UUID, name: String, status: String, link: String, agent: TabKind?, message: String?, truncated: Bool? = nil, tab: UUID? = nil) {
        self.truncated = truncated
        self.tab = tab
        self.id = id
        self.name = name
        self.status = status
        self.link = link
        self.agent = agent
        self.message = message
    }
}

public struct WaitResult: Codable, Equatable, Sendable {
    public var sessions: [SubSessionInfo]
    public init(sessions: [SubSessionInfo]) { self.sessions = sessions }
}

/// One project action of a session (`actions.list`, HD-133).
public struct ActionInfo: Codable, Equatable, Sendable {
    public var name: String
    public var command: String
    /// Where it runs, relative to the session's folder; nil — the folder itself.
    public var folder: String?
    /// "settings" (this Mac's project settings) | "repo" (`.hangar/actions.json` in the session's folder).
    public var source: String
    public var restart: Bool
    /// A repo action's command was confirmed by the user (settings actions: always true).
    public var approved: Bool
    /// The tab running it now; nil when it is not running.
    public var runningTab: UUID?

    public init(name: String, command: String, folder: String? = nil, source: String, restart: Bool, approved: Bool, runningTab: UUID?) {
        self.name = name
        self.command = command
        self.folder = folder
        self.source = source
        self.restart = restart
        self.approved = approved
        self.runningTab = runningTab
    }
}

public struct ActionsResult: Codable, Equatable, Sendable {
    public var task: UUID
    public var actions: [ActionInfo]
    /// What is wrong with `.hangar/actions.json` (its good entries are still listed); nil — fine or absent.
    public var error: String?
    public init(task: UUID, actions: [ActionInfo], error: String?) {
        self.task = task
        self.actions = actions
        self.error = error
    }
}

public struct ActionRunResult: Codable, Equatable, Sendable {
    public var task: UUID
    public var tab: TabInfo
    /// The action's running copy was stopped and started again in its tab.
    public var restarted: Bool
    public init(task: UUID, tab: TabInfo, restarted: Bool) {
        self.task = task
        self.tab = tab
        self.restarted = restarted
    }
}

public struct NoteResult: Codable, Equatable, Sendable {
    public var task: UUID
    /// nil: cleared.
    public var note: String?
    public init(task: UUID, note: String?) {
        self.task = task
        self.note = note
    }
}

/// `tabs_wait`: `status` is an `AgentState` raw value, `exited`, `closed` or `still-running`.
public struct TabWaitResult: Codable, Equatable, Sendable {
    public var tab: UUID
    public var leaf: UUID
    public var status: String
    /// The agent's last message of the turn (capped like `SubSessionInfo.message`); nil while working or unknown.
    public var message: String?
    public var truncated: Bool?
    public init(tab: UUID, leaf: UUID, status: String, message: String? = nil, truncated: Bool? = nil) {
        self.tab = tab
        self.leaf = leaf
        self.status = status
        self.message = message
        self.truncated = truncated
    }
}

/// A turn's final answer (Stop, codex notify) is a sub-session's result (HD-128): longer than other hook texts.
public func maxEventMessage(_ kind: HookKind) -> Int {
    [.stop, .codexNotify, .subagentStart, .subagentStop].contains(kind) ? 2000 : 500
}

/// Stop's going `background_tasks` (a background subagent's id is its agent id). nil — no list, or more than fit:
/// then nothing can be told ended from it.
public func goingBackgroundTasks(_ raw: Any?) -> [BackgroundTask]? {
    guard let list = raw as? [Any] else { return nil }
    return validBackgroundTasks(list.filter(backgroundTaskGoing).compactMap { item in
        guard let o = item as? [String: Any], let id = subagentId(o["id"] as? String) else { return nil }
        return BackgroundTask(id: id, kind: BackgroundTask.kind(o["type"] as? String), title: o["description"] as? String, type: o["agent_type"] as? String)
    })
}

/// Both sides of the socket: <= 99 entries with sound ids; words only for as many subagents as have rows, short enough
/// that the whole line stays under `ControlServer.maxLine`.
func validBackgroundTasks(_ tasks: [BackgroundTask]) -> [BackgroundTask]? {
    guard tasks.count <= 99, tasks.allSatisfy({ subagentId($0.id) != nil }) else { return nil }
    var named = 0
    return tasks.map { t in
        var t = t
        if t.kind == .subagent { named += 1 }
        let words = t.kind == .subagent && named <= SubagentList.cap
        t.title = words ? subagentTitle(t.title).flatMap { $0.utf8.count > 800 ? nil : $0 } : nil
        t.type = words ? subagentType(t.type).flatMap { $0.utf8.count > 256 ? nil : $0 } : nil
        return t
    }
}

/// A `tool_use_id` / `agent_id` from a hook (trust boundary): `[A-Za-z0-9_-]{1,128}`, else none — it names a transcript file.
public func subagentId(_ s: String?) -> String? {
    guard let s, (1...128).contains(s.utf8.count),
          s.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 == 0x2D })
    else { return nil }
    return s
}

/// An agent type (`Explore`, `my-plugin:reviewer`): <= 64 characters without control characters, else none.
public func subagentType(_ s: String?) -> String? {
    guard let s, !s.isEmpty, s.count <= 64, !s.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
    return s
}

/// The tool's `description` as a row title: its first line, trimmed, <= 200 characters, control characters dropped.
public func subagentTitle(_ s: String?) -> String? {
    guard let line = s?.split(whereSeparator: \.isNewline).first else { return nil }
    let clean = String(String.UnicodeScalarView(line.unicodeScalars.filter { $0.properties.generalCategory != .control }))
        .trimmingCharacters(in: .whitespaces)
    return clean.isEmpty ? nil : String(clean.prefix(200))
}
