import Foundation

/// `limit`: the agent stopped on its usage limit (StopFailure rate_limit), not an error.
/// `unknown`: hooks may have been missed (HD-191), so neither the old state nor any other is claimed.
public enum AgentState: String, Sendable, CaseIterable { case working, waiting, done, failed, idle, limit, unknown }

/// Since when the agent goes on unseen, and why (HD-191).
public struct LostSight: Equatable, Sendable {
    /// `noAnswer`: another claude spoke up in the shell and its server did not say whether the leading one is alive (HD-200).
    public enum Reason: Sendable { case connection, relaunch, noAnswer }
    public var reason: Reason
    public var at: Date
}

/// Also the `<kind>` in `hangar event <kind>`.
public enum HookKind: String, Codable, Sendable, CaseIterable {
    case sessionStart = "session-start", prompt, tool, notification, stop
    case stopFailure = "stop-failure", codexNotify = "codex-notify"
    /// PermissionRequest: Claude Code is about to ask for a permission (carries the tool and its command).
    case permissionRequest = "permission-request"
    /// PreToolUse of the Task/Agent tool / SubagentStop.
    case subagentStart = "subagent-start", subagentStop = "subagent-stop"
    /// SubagentStart: the subagent's `agent_id` (its transcript), not its count — that is PreToolUse's.
    case subagentRun = "subagent-run"
    /// PostToolUseFailure, Interrupt, ElicitationResult, SessionEnd (HD-181).
    case toolFailure = "tool-failure", interrupt, elicitationResult = "elicitation-result", sessionEnd = "session-end"
}

public enum AgentSignal: Equatable, Sendable {
    /// `source`: SessionStart's `source` (startup / resume / clear / compact).
    case hook(HookKind, session: String?, notificationType: String?, source: String? = nil, detail: HookDetail = .init())
    case bell
    /// OSC 9/777 from the terminal; `text` is its body.
    case desktopNotification(text: String? = nil)
    case exited(code: Int32)
    case relaunched
    /// The process of the claude run by hand in this shell is gone; the shell lives on. No SessionEnd came (`kill -9`).
    case agentGone
    case focused
    /// «Убрать из списка»: whatever that subagent asked is settled for the user; it may still run.
    case subagentHidden(agentId: String)
    /// The agent may go on where no hook reaches Hangar: its server's connection is lost, or Hangar was restarted.
    case lost(LostSight.Reason)
}

public struct LeafStatus: Equatable, Sendable {
    /// The main agent's own turn; what is shown also depends on `requests`. `waiting` only by a bell without hooks.
    public var turn: AgentState = .idle
    /// Unanswered requests, oldest first; a request that stays too long is better than a lost one (HD-181).
    public internal(set) var requests: [OpenRequest] = []
    /// Out of sight only a request that came since is known to be open.
    public var state: AgentState {
        lost == nil ? lastKnown : requests.contains { !$0.stale } ? .waiting : .unknown
    }
    /// Set until the main agent is heard again; what it covers is the last known.
    public internal(set) var lost: LostSight?
    public var lastKnown: AgentState { requests.isEmpty ? turn : .waiting }
    /// `attention` is a request from before the loss: it may be answered by now.
    public var attentionUncertain: Bool { lost != nil && (requests.last?.stale ?? (turn == .waiting)) }
    /// Nothing changes an agent that stands at its prompt with nothing in the background: its last state stays true.
    var mayChange: Bool {
        lastKnown == .working || lastKnown == .waiting || turn == .limit || !alone || !background.isEmpty
    }
    public var claudeHooks = false
    public var sessionId: String?
    /// The tab's own agent since this launch: the first pid of a hook Hangar passed it (HD-119); nil — none seen yet.
    public var agentPid: Int32?
    /// Subagents (Task/Agent tool) running now; never below 0, reset whenever the turn starts or ends.
    public var activeSubagents = 0
    /// Why the turn itself needs the user (done, failed, limit, a bell's question).
    var turnAttention: Attention?
    /// Why the leaf needs the user now; nil — it doesn't. The newest request: each one gets its own banner.
    public var attention: Attention? { requests.last?.attention ?? turnAttention }
    /// A finished turn nobody has looked at yet (HD-135): set by every done, cleared once the leaf is on screen.
    public var unseen = false
    /// The shell's claude is gone, only its unseen result is left: looked at, the shell has no agent state (HD-200).
    public internal(set) var leftover = false
    /// An unseen result of the last run of Hangar: the tab's agent starting again does not end it, looking at it does (HD-204).
    public internal(set) var recalled = false
    /// The main agent's turn is on: from its prompt or own tool until it ends. An approved long command still shows
    /// «ждёт» (no hook says «approved»), so everything that asks «does it work» reads this, not `state` (HD-181).
    public var inTurn: Bool { lost == nil && turnOn }
    /// The same as last known, also out of sight.
    public var turnOn: Bool { turn == .working }
    /// The running prompt and the earlier ones: a late Interrupt names the prompt it ended.
    var promptId: String?
    var pastPrompts: [String] = []
    /// When the running turn began (UserPromptSubmit); nil — not heard, so no elapsed time is claimed (HD-204).
    public internal(set) var turnStart: Date?
    /// The prompt Esc ended: a tool that still finishes for it does not start the turn again.
    var interrupted: String?
    /// Subagents seen started, and those known to run in the background: Esc ends only the others.
    var startedAgents: Set<String> = []
    var backgroundAgents: Set<String> = []
    /// Subagents not known to have ended: while there are any, a Notification (it names no agent) may be theirs.
    var livingAgents: Set<String> = []
    /// Commands, schedules and other tasks the last list of a Stop named; subagents have their own rows.
    public internal(set) var background = BackgroundWork()
    /// The last turn ended without a list: `background` is history, not to be shown; a command in it may still run.
    public internal(set) var backgroundStale = false
    /// Subagents whose dialog may be on screen without a request here (taken off the list, or out of sight): while one lives.
    var hiddenAsking: Set<String> = []
    /// Out of sight anyone may have opened a dialog (HD-191). Being heard does not end it, nor does a prompt (Claude starts
    /// turns itself, a subagent's dialog open): only a Stop, which closes the main agent's and names the living subagents.
    var unseenDialogs = false
    var alone: Bool { livingAgents.isEmpty && activeSubagents == 0 }
    /// Whose dialog a Notification alone is about: nil — the main agent's, `unknownSubagent` — cannot be told.
    var asker: String? {
        if turnOn { return alone ? nil : unknownSubagent }
        return livingAgents.count == 1 ? livingAgents.first : turn == .done ? unknownSubagent : nil
    }
    /// The claude run by hand in a shell: its session and `CLAUDE_PID`; and another session that already sent a prompt.
    public internal(set) var shellSession: String?
    public internal(set) var shellPid: Int32?
    var shellRival: String?
    /// `shellSession` started where a claude not heard since Hangar's relaunch may still lead: it may be a `claude -p` of that one.
    var maybeNested: LostSight?
    public init() {}

    /// «Разрешить» presses ↩ blindly, so only while this request's dialog is surely the one on screen: it is the leaf's only
    /// open request, nothing hints at another dialog, and its exact command is known.
    public func canAllow(_ requestKey: UUID?) -> Bool {
        guard requests.count == 1, let r = requests.first, r.attention.requestKey == requestKey else { return false }
        return r.source == .permissionRequest && r.sure && r.attention.reason == .permission && r.tool != nil && r.attention.command != nil
    }

    /// What outlives the shell's claude until it is seen.
    public var leavesResult: Bool { unseen || turn == .failed || turn == .limit }

    /// The shell after its claude: `claude -p` run by hand ends right after its answer, so a result stays until it is seen.
    func withoutAgent() -> LeafStatus {
        var s = LeafStatus()
        if leavesResult {
            (s.turn, s.turnAttention, s.unseen, s.leftover) = (turn, turnAttention, true, true)
        }
        return s
    }

    /// A new process: whatever ran behind the old one is gone.
    mutating func forgetBackground() {
        (startedAgents, backgroundAgents, livingAgents, background, backgroundStale) = ([], [], [], BackgroundWork(), false)
        (hiddenAsking, unseenDialogs) = ([], false)
    }

    mutating func notePrompt(_ id: String?) {
        guard let id, id != promptId, !pastPrompts.contains(id) else { return }
        if let promptId { pastPrompts = (pastPrompts + [promptId]).suffix(16) }
        promptId = id
    }

    mutating func open(_ r: OpenRequest) {
        for i in requests.indices { requests[i].sure = false }
        var r = r
        if unseenDialogs || !hiddenAsking.isDisjoint(with: livingAgents) { r.sure = false }
        requests = (requests + [r]).suffix(16)
    }

    /// A finished tool answers its own request only: same owner, same call. Unknown fingerprints match by the tool's name,
    /// if that names exactly one. Nothing matched: the owner moved on some other way (a rejection, an edited command).
    mutating func close(finished d: HookDetail) {
        let owner = d.subagent ? d.owner ?? unknownSubagent : nil
        func mine(_ r: OpenRequest) -> Bool { r.source == .permissionRequest && r.owner == owner }
        // A sandbox's network prompt names no call: it ends with a command of the agent it surely belongs to.
        if d.tool == nil || d.tool == "Bash" { requests.removeAll { $0.source == .prompt && $0.owner == owner } }
        if let f = d.fingerprint, let i = requests.firstIndex(where: { mine($0) && $0.fingerprint == f }) {
            requests.remove(at: i)
            return
        }
        let named = requests.indices.filter {
            mine(requests[$0]) && requests[$0].tool == d.tool && (requests[$0].fingerprint == nil || d.fingerprint == nil)
        }
        if named.count == 1 { requests.remove(at: named[0]); return }
        // Requests without a call of their own: what can end the wait they stand for.
        if let i = requests.firstIndex(where: { r in
            switch r.source {
            case .permissionRequest, .prompt: false
            case .elicitation: d.tool?.hasPrefix("mcp__") != false
            case .question: owner == nil
            }
        }) { requests.remove(at: i); return }
        for i in requests.indices where requests[i].owner == owner { requests[i].sure = false }
    }
}

/// Session ids come from hook stdin (trust boundary): `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`.
/// The first character is alphanumeric so `--resume <id>` can never read the id as a flag.
public func validSessionId(_ s: String?) -> String? {
    func alnum(_ c: UInt8) -> Bool { (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
    guard let s, (1...128).contains(s.utf8.count), let first = s.utf8.first, alnum(first),
          s.utf8.allSatisfy({ alnum($0) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D })
    else { return nil }
    return s
}

/// The agent whose session ids a leaf keeps (claude / codex leaf); nil — no session ids (shell, editor).
public enum SessionAgent: Sendable { case claude, codex }

/// Session ids are kept per leaf agent: a codex hook in a claude leaf (or vice versa) neither sets nor is filtered by it.
func ownsSessionId(_ kind: HookKind, agent: SessionAgent?) -> Bool {
    agent == (kind == .codexNotify ? .codex : .claude)
}

/// The hook ran in the tab's own agent: it carries the pid Hangar's `--settings` hooks pass, and it is the launch's first
/// such pid or that same one (HD-119). Nested agents (`claude -p` from a tool, a teammate) never pass both. A SessionStart
/// marked `--tab-agent` of a switch (/clear, compact, /resume) or of the leaf's own id moves the pid: under
/// `CLAUDE_CODE_SHELL_PREFIX` every hook runs under another wrapper process, and a frozen id would make the installed
/// hooks' events after /clear look nested. Never a `startup` with another id: claude forwards `--settings` to the
/// background sessions it starts, which inherit the tab's HANGAR_* too.
public func fromTabAgent(_ status: LeafStatus, kind: HookKind, session: String?, source: String?, detail: HookDetail) -> Bool {
    guard let agentPid = detail.agentPid else { return false }
    if status.agentPid == nil || status.agentPid == agentPid { return true }
    guard detail.tabAgent, kind == .sessionStart else { return false }
    return ["clear", "compact", "resume"].contains(source) || session != nil && session == status.sessionId
}

/// A server whose `hangar-remote` predates pids (< `firstPidRemoteVersion`) never marks the tab agent's hooks: there the
/// first SessionStart after a launch and the switches set the stored id, as before HD-119 (else the spare id of a moved
/// transcript would never be kept, and every restore would start anew with the note).
public func legacyTakesId(_ status: LeafStatus, kind: HookKind, session: String?, source: String?, agentPid: Int32?) -> Bool {
    agentPid == nil && status.agentPid == nil && kind == .sessionStart && validSessionId(session) != nil
        && (status.sessionId == nil || ["clear", "compact", "resume", "fork"].contains(source))
}

/// The first `hangar-remote` that forwards `--agent-pid`.
public let firstPidRemoteVersion = 6

/// The tab's own agent's `--settings` hooks only track its conversation (/resume, /clear, compact, fork, a lost SessionStart);
/// the status still comes from the installed hooks, so the two never count one event twice.
/// Other events: another session id than the leaf's (`known`: the one it was launched with) is a nested agent's. Without
/// any pid this launch (an older `hangar-remote`) SessionStart of a switch still moves the status, never the stored id.
/// Events without an id, of another agent than the leaf's, and codex-notify are always accepted.
public func acceptsHook(_ status: LeafStatus, kind: HookKind, session: String?, source: String?, detail: HookDetail = .init(),
                        agent: SessionAgent?, known: String? = nil) -> Bool {
    guard kind != .codexNotify, ownsSessionId(kind, agent: agent) else { return true }
    if fromTabAgent(status, kind: kind, session: session, source: source, detail: detail) { return true }
    guard let id = validSessionId(session), let current = status.sessionId ?? known, id != current else { return true }
    return status.agentPid == nil && kind == .sessionStart && ["clear", "compact", "resume", "fork"].contains(source)
}

/// Who a claude hook in a shell belongs to (HD-181): the shell has one leading session, a `claude -p` it runs is not it.
public enum ShellClaim: Equatable, Sendable {
    case own
    /// The leading session is over: this one leads.
    case takeOver
    case foreign
    /// Another process: it leads only if the leader's pid is dead.
    case ask(pid: Int32)
}

/// `claude -p` never ends so.
private func quitByHand(_ source: String?) -> Bool { ["prompt_input_exit", "logout"].contains(source) }

public func shellClaim(_ status: LeafStatus, kind: HookKind, session: String?, source: String?, claudePid: Int32?) -> ShellClaim {
    guard kind != .codexNotify, let id = validSessionId(session) else { return .own }
    // Hangar relaunched, the leader is not known: this is its end only if a person quit it, not that of a `claude -p` it ran.
    guard let leader = status.shellSession else { return kind == .sessionEnd && (status.lost == nil || !quitByHand(source)) ? .foreign : .own }
    if id == leader { return .own }
    if let claudePid, let pid = status.shellPid { return pid == claudePid ? .own : .ask(pid: pid) }
    // claude before 2.1.214 names no pid. A nested `claude -p` starts inside a turn and sends one prompt.
    switch kind {
    case .sessionStart where ["clear", "compact", "resume", "fork"].contains(source): return .own
    case .sessionStart: return status.turnOn ? .foreign : .takeOver
    case .prompt: return status.shellRival == id ? .takeOver : .foreign
    default: return .foreign
    }
}

/// Attention gets `placeholderRequestKey`; `StatusBoard.apply` assigns the real key.
public func fold(_ status: LeafStatus, _ signal: AgentSignal, agent: SessionAgent?, now: Date = Date()) -> LeafStatus {
    var s = status
    func attention(_ reason: AttentionReason, tool: String? = nil, command: String? = nil, text: String? = nil, exitCode: Int32? = nil) -> Attention {
        Attention(reason: reason, tool: tool, command: command, text: text, exitCode: exitCode, since: now, requestKey: placeholderRequestKey)
    }
    switch signal {
    case let .hook(kind, session, type, source, detail):
        guard acceptsHook(status, kind: kind, session: session, source: source, detail: detail, agent: agent) else { return status }
        if kind != .codexNotify, ownsSessionId(kind, agent: agent), fromTabAgent(status, kind: kind, session: session, source: source, detail: detail) {
            s.agentPid = detail.agentPid
            if let id = validSessionId(session) { s.sessionId = id }
            return s
        }
        if agent == nil, kind != .codexNotify {
            switch shellClaim(status, kind: kind, session: session, source: source, claudePid: detail.claudePid) {
            case .own: break
            case .takeOver: s = LeafStatus()
            case .foreign, .ask:
                if kind == .prompt { s.shellRival = session }
                return s
            }
            s.leftover = false
            if let id = validSessionId(session) {
                if s.shellSession == nil {
                    s.maybeNested = kind == .sessionStart && !["clear", "compact", "resume", "fork"].contains(source) ? s.lost : nil
                }
                s.shellSession = id
                if let pid = detail.claudePid { s.shellPid = pid }
            }
        }
        if kind != .codexNotify { s.claudeHooks = true }
        // Only the main agent's own events tell its state; a Notification names no agent. `compact` changes nothing.
        if !detail.subagent, ![.subagentRun, .subagentStop, .notification].contains(kind), kind != .sessionStart || source != "compact" { s.lost = nil }
        // Once the tab's own agent has reported itself, only it moves the id.
        if ownsSessionId(kind, agent: agent), let id = validSessionId(session), status.agentPid == nil { s.sessionId = id }
        let heardAgain = status.lost != nil && s.lost == nil
        foldHook(&s, kind, type: type, source: source, detail: detail, attention: { attention($0, tool: $1, command: $2, text: $3) })
        if kind == .prompt, !detail.subagent {
            s.turnStart = now
        } else if s.turnOn, heardAgain || !status.turnOn, detail.promptId == nil || detail.promptId != status.promptId {
            s.turnStart = nil  // the turn goes on after a gap: its own prompt may have been missed
        }
        if agent == nil, kind == .sessionEnd, !["clear", "resume"].contains(source) {
            let unheard = quitByHand(source) ? nil : s.maybeNested
            s = s.withoutAgent()
            if let unheard { s = LeafStatus(); s.lost = unheard }
        }
    case .bell, .desktopNotification:
        // Without an agent in the leaf a signal is just a sound of some program (HD-200).
        guard agent != nil, !s.claudeHooks else { return status }
        var text: String?
        if case let .desktopNotification(body) = signal { text = body }
        s.turn = .waiting
        s.lost = nil
        s.turnAttention = attention(.question, text: text)
    case .focused:
        if s.turn == .waiting && !s.claudeHooks {
            s.turn = .idle
            s.turnAttention = nil
        }
    case let .exited(code):
        s.requests = []
        s.lost = nil
        s.turnAttention = nil
        if agent != nil, code != 0 {
            // An agent tab ends only by 0 (closed) or ⌘W (no signal): any other end, an unknown code too, is a crash (HD-160).
            s.turn = .failed
            s.turnAttention = attention(.failed, exitCode: code)
        } else {
            // A shell's `npm test` or Ctrl-C keeps just the dot.
            s.turn = code > 0 ? .failed : .idle
        }
        s.activeSubagents = 0
        s.forgetBackground()
        (s.shellSession, s.shellPid, s.shellRival, s.leftover) = (nil, nil, nil, false)
    case .relaunched: s = status.recalled ? status : LeafStatus()
    case .agentGone:
        guard s.shellSession != nil else { return status }
        s = s.withoutAgent()
    case let .subagentHidden(id):
        guard s.requests.contains(where: { $0.owner == id }) else { return status }
        s.requests.removeAll { $0.owner == id }
        for i in s.requests.indices { s.requests[i].sure = false }
        s.hiddenAsking.insert(id)
    case let .lost(reason):
        guard reason == .relaunch || s.mayChange else { return status }
        for i in s.requests.indices { (s.requests[i].stale, s.requests[i].sure) = (true, false) }
        s.backgroundStale = true
        s.unseenDialogs = true
        if s.lost == nil || s.lost?.reason == .noAnswer { s.lost = LostSight(reason: reason, at: now) }
    }
    if ![.done, .failed, .limit].contains(s.turn) { s.recalled = false }
    if s.turn != .done, !s.leftover { s.unseen = false }
    return s
}

/// One accepted hook (HD-181). A request ends by its own tool or its owner's end; the turn only by the main agent's events.
private func foldHook(_ s: inout LeafStatus, _ kind: HookKind, type: String?, source: String?, detail: HookDetail,
                      attention: (AttentionReason, _ tool: String?, _ command: String?, _ text: String?) -> Attention) {
    let sub = detail.subagent
    let owner = sub ? detail.owner ?? unknownSubagent : nil
    func ask(_ source: OpenRequest.Source, _ reason: AttentionReason, owner: String?, notified: Bool = false) {
        let known = source == .permissionRequest
        s.open(OpenRequest(owner: owner, source: source, tool: known ? detail.tool : nil, fingerprint: known ? detail.fingerprint : nil,
                           attention: attention(reason, known ? detail.tool : nil, known ? detail.command : nil, detail.text), notified: notified))
    }
    func works() {
        // A tool that finishes after Esc still belongs to the ended turn; after a Stop, a Stop hook of the user went on.
        guard detail.promptId == nil || detail.promptId != s.interrupted else { return }
        s.notePrompt(detail.promptId)
        s.turn = .working
        s.turnAttention = nil
    }
    func endRows() { s.requests.removeAll { $0.owner.map(detail.endedRows.contains) == true } }
    func ends(_ state: AgentState, _ a: Attention?) {
        // A network prompt of unknown owner has no other sure end.
        s.requests.removeAll { $0.owner == nil || $0.source == .prompt }
        s.activeSubagents = 0
        s.turn = state
        s.turnAttention = a
    }
    switch kind {
    case .sessionStart:
        guard source != "compact" else { return }
        // `/clear` leaves background subagents running: their dialogs may be next on screen, so nothing is allowed blindly.
        var kept = s.requests.filter { r in
            r.owner.map { detail.aliveRows.contains($0) || $0 == unknownSubagent && !detail.aliveRows.isEmpty } == true
        }
        for i in kept.indices { kept[i].sure = false }
        if source == "startup" { s.forgetBackground() }
        if s.recalled, source == "startup" || source == "resume" { ends(s.turn, s.turnAttention) } else { ends(.idle, nil) }
        s.requests = kept
    case .prompt:
        guard !sub else { return }  // a prompt to a subagent
        s.requests.removeAll { $0.owner == nil || $0.source == .prompt }
        endRows()
        s.activeSubagents = 0
        s.interrupted = nil
        works()
    case .tool, .toolFailure:
        if detail.backgrounded, let id = detail.agentId, s.backgroundAgents.count < 200 {
            s.backgroundAgents.insert(id)
            s.startedAgents.remove(id)
            s.livingAgents.insert(id)
        }
        s.close(finished: detail)
        if !sub { works() }
    case .subagentStart:
        // A background subagent works on after its agent's turn ended: the chat shows the agent's own state (HD-149).
        if !sub { works() }
        if s.turnOn { s.activeSubagents = min(s.activeSubagents + 1, 99) }
    case .subagentRun:
        guard let id = detail.agentId, s.livingAgents.count < 200 else { return }
        s.livingAgents.insert(id)
        if !s.backgroundAgents.contains(id) { s.startedAgents.insert(id) }
    case .subagentStop:
        s.activeSubagents = max(s.activeSubagents - 1, 0)
        guard let id = detail.agentId else { return }
        s.startedAgents.remove(id)
        s.livingAgents.remove(id)
        s.requests.removeAll { $0.owner == id }
        if !s.turnOn, s.alone { s.requests.removeAll { $0.source == .prompt } }  // nobody is left to ask
    case .permissionRequest:
        // Both are the agent's question to the user, not a tool to allow.
        ask(.permissionRequest, detail.tool == "AskUserQuestion" || detail.tool == "ExitPlanMode" ? .question : .permission, owner: owner)
    case .notification:
        switch type {
        case "permission_prompt":
            if let i = s.requests.firstIndex(where: { $0.source == .permissionRequest && !$0.notified }) {
                s.requests[i].notified = true
                s.requests[i].stale = false  // its dialog is on screen now
                // It names no dialog: a network prompt of a subagent or of a command left in the background sends the same.
                // «Разрешить» must not answer that one.
                if s.requests[i].owner != nil || !s.alone || s.background.commands > 0 { s.requests[i].sure = false }
            } else if !s.requests.contains(where: { $0.source == .prompt && $0.attention.text == detail.text }) {
                ask(.prompt, .permission, owner: s.asker, notified: true)
            }
        case "elicitation_dialog", "elicitation_url_dialog":
            if !s.requests.contains(where: { $0.source == .elicitation }) { ask(.elicitation, .question, owner: owner) }
        case nil:
            if !s.requests.contains(where: { $0.source == .question && $0.attention.text == detail.text }) { ask(.question, .question, owner: owner) }
        case "agent_needs_input":
            // Outside a turn it is about another session.
            if s.turnOn, !s.requests.contains(where: { $0.source == .question }) { ask(.question, .question, owner: owner) }
        case "idle_prompt":
            // About a minute at its prompt, no background agent running: a turn still on has lost its end (HD-200). A result,
            // a request, a limit and whatever may still run are not its to end; one sent before the next prompt says nothing.
            guard s.requests.isEmpty, s.alone, s.turn != .limit, detail.promptId.map(s.pastPrompts.contains) != true,
                  s.turn != .working || s.background.isEmpty else { return }
            s.lost = nil
            if s.turn == .working { ends(.idle, nil) }
        case "quota_auto_resume_fired":
            if s.turn == .limit { works() }
        default: break
        }
    case .elicitationResult:
        if let i = s.requests.firstIndex(where: { $0.source == .elicitation }) { s.requests.remove(at: i) }
    case .stop, .codexNotify:
        if let going = detail.going {
            s.requests.removeAll { r in
                r.owner.map { $0 == unknownSubagent ? going.isEmpty : !going.contains($0) && !detail.aliveRows.contains($0) } ?? true
            }
            s.livingAgents = detail.aliveRows.union(going)
            if s.unseenDialogs { (s.hiddenAsking, s.unseenDialogs) = (s.hiddenAsking.union(s.livingAgents), false) }
        }
        endRows()
        if let background = detail.background { s.background = background }
        s.backgroundStale = detail.background == nil
        ends(.done, attention(.done, nil, nil, detail.text))
        s.unseen = true
    case .stopFailure:
        // A subagent's API error ends only its own run: the main agent gets it as a tool result and goes on (HD-166).
        if sub { s.requests.removeAll { $0.owner == owner }; return }
        endRows()
        s.backgroundStale = true
        let limit = detail.error == nil || detail.error == "rate_limit"
        ends(limit ? .limit : .failed, attention(limit ? .limit : .failed, nil, nil, limit ? detail.text : detail.text ?? detail.error))
    case .interrupt:
        // It does not hold the input back, so it may come after the next prompt; an id never seen is not a reason to miss Esc.
        if let id = detail.promptId, id != s.promptId, s.pastPrompts.contains(id) { return }
        s.interrupted = detail.promptId ?? s.promptId
        // Esc sends no SubagentStop for the foreground subagents it ends; background ones go on, with those they run.
        let ended = s.startedAgents.subtracting(detail.aliveRows).union(detail.endedRows)
        s.requests.removeAll { r in r.owner.map(ended.contains) ?? true }
        s.activeSubagents = 0
        s.livingAgents.subtract(ended)
        s.startedAgents.subtract(ended)
        if s.turn == .working || s.turn == .waiting {
            s.backgroundStale = true
            ends(.idle, nil)
        }
    case .sessionEnd:
        if !["clear", "resume"].contains(source) { s.requests = []; s.forgetBackground() }
    }
}

/// waiting > limit > failed > working > unknown > done > idle
public func taskState(_ states: [AgentState]) -> AgentState {
    for p in [AgentState.waiting, .limit, .failed, .working, .unknown, .done] where states.contains(p) { return p }
    return .idle
}

public struct Transition: Equatable, Sendable {
    public var leaf: UUID
    public var from: AgentState
    public var to: AgentState

    public init(leaf: UUID, from: AgentState, to: AgentState) {
        self.leaf = leaf
        self.from = from
        self.to = to
    }
}

public struct StatusBoard: Equatable, Sendable {
    public private(set) var leaves: [UUID: LeafStatus] = [:]
    public init() {}

    public func status(_ leaf: UUID) -> LeafStatus { leaves[leaf] ?? LeafStatus() }

    /// What a leaf's status line shows: «работает · 2 агента».
    public func statusSummary(_ leaf: UUID) -> (state: AgentState, subagents: Int) {
        let s = status(leaf)
        return (s.state, s.activeSubagents)
    }

    /// nil — the state did not change (session id / flags may still have).
    /// A repeated request keeps its `since` and `requestKey`; a new one gets a fresh key.
    public mutating func apply(_ signal: AgentSignal, leaf: UUID, agent: SessionAgent?, now: Date = Date()) -> Transition? {
        let old = status(leaf)
        var new = fold(old, signal, agent: agent, now: now)
        if var a = new.turnAttention, a.requestKey == placeholderRequestKey {
            if let o = old.turnAttention, a.sameRequest(o) {
                a.since = o.since
                a.requestKey = o.requestKey
            } else {
                a.requestKey = UUID()
            }
            new.turnAttention = a
        }
        for i in new.requests.indices where new.requests[i].attention.requestKey == placeholderRequestKey {
            new.requests[i].attention.requestKey = UUID()
        }
        if new != old { leaves[leaf] = new }
        return old.state == new.state ? nil : Transition(leaf: leaf, from: old.state, to: new.state)
    }

    /// «Убрать» in the inbox: drops a done record only; the tab keeps its done dot, now seen.
    public mutating func dismissDone(_ leaf: UUID) -> Bool {
        guard leaves[leaf]?.attention?.reason == .done else { return false }
        leaves[leaf]?.turnAttention = nil
        markSeen(leaf)
        return true
    }

    /// The leaf was on screen: its finished turn is seen. False — nothing to mark.
    @discardableResult public mutating func markSeen(_ leaf: UUID) -> Bool {
        guard leaves[leaf]?.unseen == true else { return false }
        if leaves[leaf]?.leftover == true { leaves[leaf] = LeafStatus() } else { leaves[leaf]?.unseen = false }
        return true
    }

    /// At launch: a turn that ended before the last quit, not looked at since. No transition: it was told of then.
    public mutating func recall(_ leaf: UUID, _ state: AgentState, text: String?, at: Date, agent: SessionAgent?) {
        let reason: AttentionReason
        switch state {
        case .done: reason = .done
        case .failed: reason = .failed
        case .limit: reason = .limit
        default: return
        }
        guard leaves[leaf] == nil else { return }
        var s = LeafStatus()
        (s.turn, s.unseen, s.recalled) = (state, state == .done, true)
        if agent == nil { (s.unseen, s.leftover) = (true, true) }  // a claude run by hand: its shell keeps no agent state once seen (HD-200)
        s.turnAttention = Attention(reason: reason, text: text, since: at, requestKey: UUID())
        leaves[leaf] = s
    }

    /// Looked at: from now on it ends as any other result.
    public mutating func forgetRecalled(_ leaf: UUID) {
        if leaves[leaf]?.recalled == true { leaves[leaf]?.recalled = false }
    }

    /// «Отметить непрочитанным»: a done leaf is new again (its inbox record too, while it has one).
    @discardableResult public mutating func markUnseen(_ leaf: UUID) -> Bool {
        guard let s = leaves[leaf], s.state == .done, !s.unseen else { return false }
        leaves[leaf]?.unseen = true
        return true
    }

    /// «Разрешить» / «Ответить» typed the answer: that request is over. A bell's question keeps its dot until the agent moves on.
    public mutating func clearAnswered(_ leaf: UUID, requestKey: UUID) -> Bool {
        guard let s = leaves[leaf], s.attention?.requestKey == requestKey else { return false }
        if s.requests.isEmpty { leaves[leaf]?.turnAttention = nil } else { leaves[leaf]?.requests.removeLast() }
        return true
    }

    /// A key pressed in the terminal may have answered the dialog: «Разрешить» goes, the request stays (a key proves nothing).
    @discardableResult public mutating func typed(_ leaf: UUID) -> Bool {
        guard let s = leaves[leaf], s.requests.contains(where: \.sure) else { return false }
        for i in s.requests.indices { leaves[leaf]?.requests[i].sure = false }
        return true
    }

    /// Another session sent a prompt in a shell whose leader named no pid: its next one takes the shell over.
    public mutating func shellRival(_ leaf: UUID, session: String?) { leaves[leaf]?.shellRival = session }

    /// The shell's leading claude is dead (its pid says so): `session` leads from a clean status.
    public mutating func takeOverShell(_ leaf: UUID, session: String, pid: Int32?) {
        var s = LeafStatus()
        s.shellSession = session
        s.shellPid = pid
        leaves[leaf] = s
    }

    /// Nobody knows whose shell it is: neither the leader's state nor the other session's is claimed, only what that one asks.
    public mutating func doubtShell(_ leaf: UUID, asks: [OpenRequest], now: Date) {
        var s = status(leaf)
        s.requests.removeAll(where: \.rival)
        if s.lost == nil {
            s.lost = LostSight(reason: .noAnswer, at: now)
            for i in s.requests.indices { (s.requests[i].stale, s.requests[i].sure) = (true, false) }
        }
        s.requests += asks.map {
            var r = $0
            (r.rival, r.sure) = (true, false)
            return r
        }
        leaves[leaf] = s
    }

    /// The leader is alive: its state holds again, the other session was nested in it.
    public mutating func trustShell(_ leaf: UUID) {
        var s = status(leaf)
        s.requests.removeAll(where: \.rival)
        if s.lost?.reason == .noAnswer {
            s.lost = nil
            for i in s.requests.indices { s.requests[i].stale = false }
        }
        leaves[leaf] = s
    }

    /// The shell is this agent's from now on, as its own events (`other`) left it: its requests keep their time and key.
    /// None is `sure`: while it was held, input in the terminal may have moved its dialog's selection.
    public mutating func adopt(_ leaf: UUID, from other: StatusBoard) {
        var s = other.status(leaf)
        for i in s.requests.indices { s.requests[i].sure = false }
        leaves[leaf] = s
    }

    public mutating func retain(_ live: Set<UUID>) {
        leaves = leaves.filter { live.contains($0.key) }
    }

    /// Leaves whose turn goes on, also behind an open request: Mac stays awake for an approved long command (and for an unanswered dialog).
    public var working: Set<UUID> { Set(leaves.filter(\.value.inTurn).keys) }
}
