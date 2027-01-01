import Foundation

/// One Claude subagent (Agent/Task tool) of a tab's agent, as its hooks tell it (spec agent-subagents §3).
public struct Subagent: Equatable, Sendable, Identifiable {
    public enum State: String, Sendable { case running, done, failed }

    /// The Agent tool call's `tool_use_id`; a row is born from its PreToolUse.
    public var id: String
    /// SubagentStart's / the tool result's `agent_id`; nil until one of them links it.
    public var agentId: String?
    public var type: String
    /// The tool's `description` («Implement Task 2.2»).
    public var title: String
    /// The orchestrator's `prompt` (bounded at the trust boundary).
    public var prompt: String?
    /// SubagentStop's `last_assistant_message`.
    public var result: String?
    public var state: State = .running
    /// The tool returned `async_launched` (or Stop lists it): it outlives the turn that started it.
    public var background = false
    /// The subagent that launched it, by its `agent_id`; nil — the main agent.
    public var parent: String?
    /// It sent SubagentStop while its own subagents run: it waits for them and goes on (another SubagentStart).
    public var waiting = false
    /// «Убрать из списка»: not shown and holds nothing until it starts again. The subagent itself runs on.
    public var hidden = false
    /// Its agent went out of sight (HD-191): not shown until a Stop lists it or it starts again.
    public var unchecked = false
    /// Its own API error or limit ended it (StopFailure with its id); heard from again, it goes on.
    public var errored = false
    /// The conversation it was launched in, once another one took over (`/clear`): its transcript stays in that folder.
    public var session: String?
    public var started: Date
    /// False — found in Stop's list, its start was missed: `started` only orders the rows.
    public var startKnown = true
    public var ended: Date?

    public init(id: String, agentId: String? = nil, type: String, title: String, prompt: String? = nil, started: Date) {
        self.id = id
        self.agentId = agentId
        self.type = type
        self.title = title
        self.prompt = prompt
        self.started = started
    }
}

/// What a hook says about subagents; mapped from the hook kinds in `HangarUI` (AppState+Subagents).
public enum SubagentEvent: Equatable, Sendable {
    /// PreToolUse of the Agent/Task tool.
    case launch(toolUseId: String, type: String?, title: String?, prompt: String?, parent: String? = nil)
    /// PostToolUseFailure of the Agent/Task tool: nothing runs.
    case launchFailed(toolUseId: String)
    /// SubagentStart.
    case started(agentId: String, type: String?)
    /// PostToolUse of the Agent/Task tool: `background` — `async_launched` (it keeps running).
    case returned(toolUseId: String, agentId: String?, background: Bool)
    /// SubagentStop.
    case stopped(agentId: String, result: String?)
    /// UserPromptSubmit (also Claude's own turns): finished rows of earlier turns go; a foreground one still running was
    /// interrupted (Esc sends no Stop).
    case turnStart
    /// Stop / StopFailure: a foreground subagent still running there never returned (interrupted). `tasks` — Stop's going
    /// `background_tasks`, the full list: a running subagent not among them ended without SubagentStop, one without a row
    /// gets it (its start was missed); nil — no list.
    case turnEnd(tasks: [BackgroundTask]?)
    /// Interrupt (Esc): the foreground subagents end with the turn.
    case turnInterrupted
    /// StopFailure from inside it: SubagentStop may never come.
    case errored(agentId: String)
    /// Any other hook from inside it: one that `errored` was retried.
    case heard(agentId: String)
    /// Its transcript ends with «[Request interrupted by user]» (read only while its view is on screen).
    case interrupted(agentId: String)
    /// The agent exited: whatever ran is gone.
    case exited
    /// Another conversation in the same process (`/clear`, `/resume`): background subagents run on until a Stop tells otherwise.
    case cleared(session: String?)
    /// «Убрать из списка» (row id).
    case hidden(id: String)
    /// Hooks may have been missed (HD-191).
    case lost
    /// A new process (SessionStart startup, relaunch): nothing carries over.
    case reset
}

/// The subagents of one agent leaf for its current run. Event-driven only: no clock of its own, `now` comes with the event.
public struct SubagentList: Equatable, Sendable {
    /// Rows kept at most; the oldest finished go first.
    public static let cap = 30
    static let pendingCap = 16
    /// Claude's own default type when the tool call names none.
    static let defaultType = "general-purpose"

    public private(set) var items: [Subagent] = []
    /// SubagentStop of an id no row has yet (a foreground agent stops before its tool returns; internal agents never match).
    private var pending: [String: Stop] = [:]
    private var pendingOrder: [String] = []
    private var lastTurnEnd: Date?

    private struct Stop: Equatable, Sendable { var result: String?; var at: Date }

    public init() {}

    /// The rows to show: running and not taken off the list.
    public var shown: [Subagent] { items.filter { $0.state == .running && !$0.hidden && !$0.unchecked } }

    /// Linked subagents that run, shown or not.
    public var runningAgents: Set<String> { Set(items.filter { $0.state == .running }.compactMap(\.agentId)) }

    /// Applies one event; false — nothing changed (callers skip the redraw).
    @discardableResult
    public mutating func apply(_ event: SubagentEvent, now: Date) -> Bool {
        let before = self
        switch event {
        case let .launch(toolUseId, type, title, prompt, parent):
            guard !items.contains(where: { $0.id == toolUseId }) else { break }
            let t = type.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultType
            var item = Subagent(id: toolUseId, type: t, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? t, prompt: prompt, started: now)
            item.parent = parent
            items.append(item)
            trim()
        case let .launchFailed(toolUseId):
            guard let i = items.firstIndex(where: { $0.id == toolUseId }) else { break }
            finish(i, .failed, now: now)
        case let .started(agentId, type):
            if let i = items.firstIndex(where: { $0.agentId == agentId }) {
                // A resumed subagent runs again.
                if items[i].state != .running { items[i].state = .running; items[i].ended = nil }
                items[i].waiting = false
                items[i].hidden = false
                items[i].unchecked = false
                items[i].errored = false
                break
            }
            // shortcut: parallel launches of one type are paired in arrival order; the tool's result corrects a wrong guess.
            let free = items.indices.filter { items[$0].state == .running && items[$0].agentId == nil }
            guard let i = free.first(where: { items[$0].type == type }) ?? free.first else { break }
            items[i].agentId = agentId
            settlePending(i)
        case let .returned(toolUseId, agentId, background):
            guard let i = items.firstIndex(where: { $0.id == toolUseId }) else { break }
            if let agentId, items[i].agentId != agentId {
                if let j = items.firstIndex(where: { $0.agentId == agentId }) { items[j].agentId = items[i].agentId }
                items[i].agentId = agentId
            }
            if background {
                items[i].background = true
                settlePending(i)
            } else {
                settlePending(i)
                finish(i, .done, now: now)
            }
        case let .stopped(agentId, result):
            if let i = items.firstIndex(where: { $0.agentId == agentId }) {
                if let result { items[i].result = result }
                if items[i].errored { break }
                // Its stop raced a Stop that no longer listed it: it finished, not interrupted.
                if items[i].state == .failed { items[i].state = .done }
                if items.contains(where: { $0.state == .running && $0.parent == agentId }) { items[i].waiting = true; break }
                finish(i, .done, now: now)
            } else {
                if pending[agentId] == nil { pendingOrder.append(agentId) }
                pending[agentId] = Stop(result: result, at: now)
                while pendingOrder.count > Self.pendingCap { pending[pendingOrder.removeFirst()] = nil }
            }
        case .turnStart:
            // shortcut: input typed while claude works runs after its turn (HD-062), so a foreground subagent can't outlive a
            // prompt; change if Claude Code starts firing UserPromptSubmit mid-turn.
            endForeground(now: now)
            // Rows that finished after the last turn ended (a background agent waking Claude) stay for this one.
            items.removeAll { $0.state != .running && ($0.ended ?? now) <= (lastTurnEnd ?? .distantPast) }
        case let .turnEnd(tasks):
            if let tasks { reconcile(tasks.filter { $0.kind == .subagent }, now: now) } else { endForeground(now: now) }
            lastTurnEnd = now
            pending = [:]
            pendingOrder = []
        case .turnInterrupted:
            endForeground(now: now)
            lastTurnEnd = now
        case let .errored(agentId):
            guard let i = items.firstIndex(where: { $0.agentId == agentId && $0.state == .running }) else { break }
            finish(i, .failed, now: now)
            items[i].errored = true
        case let .heard(agentId):
            guard let i = items.firstIndex(where: { $0.agentId == agentId && $0.errored }) else { break }
            goOn(i)
        case let .interrupted(agentId):
            guard let i = items.firstIndex(where: { $0.agentId == agentId }) else { break }
            finish(i, .failed, now: now)
        case .exited:
            for i in items.indices {
                finish(i, .failed, now: now)
                items[i].errored = false
            }
            lastTurnEnd = now
        case let .cleared(session):
            endForeground(now: now)
            items.removeAll { $0.state != .running }
            for i in items.indices where items[i].session == nil { items[i].session = session }
            (pending, pendingOrder, lastTurnEnd) = ([:], [], nil)
        case let .hidden(id):
            guard let i = items.firstIndex(where: { $0.id == id }) else { break }
            items[i].hidden = true
        case .lost:
            for i in items.indices where items[i].state == .running { items[i].unchecked = true }
        case .reset:
            self = SubagentList()
        }
        return self != before
    }

    /// The turn is over: what runs in the foreground of it ended too; a background one goes on, with the foreground ones it runs.
    private mutating func endForeground(now: Date) {
        endAll(but: Set(items.indices.filter { items[$0].background }), now: now)
    }

    /// Ends the running rows except `alive` and the foreground subagents of those.
    private mutating func endAll(but alive: Set<Int>, now: Date) {
        var alive = alive.filter { items[$0].state == .running }
        while true {
            let agents = Set(alive.compactMap { items[$0].agentId })
            let more = items.indices.filter { i in
                !alive.contains(i) && items[i].state == .running && !items[i].background && items[i].parent.map(agents.contains) == true
            }
            if more.isEmpty { break }
            alive.formUnion(more)
        }
        for i in items.indices where !alive.contains(i) { finish(i, .failed, now: now) }
    }

    /// Makes the rows what Stop's full list says.
    private mutating func reconcile(_ tasks: [BackgroundTask], now: Date) {
        for t in tasks where !items.contains(where: { $0.agentId == t.id }) {
            // Its SubagentStart and the tool's result were lost.
            guard let i = items.firstIndex(where: { $0.state == .running && $0.agentId == nil && $0.title == t.title }) else { continue }
            items[i].agentId = t.id
        }
        let going = Set(tasks.map(\.id))
        for i in items.indices where items[i].errored && items[i].agentId.map(going.contains) == true { goOn(i) }
        var alive = Set(items.indices.filter { i in items[i].state == .running && items[i].agentId.map(going.contains) == true })
        for i in alive { items[i].background = true }
        // One that waits for its own subagents is not in the list.
        while true {
            let parents = Set(alive.compactMap { items[$0].parent })
            let more = items.indices.filter { i in
                !alive.contains(i) && items[i].state == .running && items[i].waiting && items[i].agentId.map(parents.contains) == true
            }
            if more.isEmpty { break }
            alive.formUnion(more)
        }
        endAll(but: alive, now: now)
        for i in items.indices { items[i].unchecked = false }
        for t in tasks where pending[t.id] == nil && !items.contains(where: { $0.agentId == t.id }) {
            let type = t.type ?? Self.defaultType
            var item = Subagent(id: t.id, agentId: t.id, type: type, title: t.title ?? type, started: now)
            (item.background, item.startKnown) = (true, false)
            // More than fit: a new row must not push out one that runs.
            guard items.filter({ $0.state == .running }).count < Self.cap else { break }
            items.append(item)
        }
        trim()
    }

    private mutating func finish(_ i: Int, _ state: Subagent.State, now: Date) {
        guard items[i].state == .running else { return }
        items[i].state = state
        items[i].ended = now
        items[i].waiting = false
    }

    private mutating func goOn(_ i: Int) {
        items[i].state = .running
        items[i].ended = nil
        items[i].errored = false
    }

    /// A stop that came before the row knew its agent id.
    private mutating func settlePending(_ i: Int) {
        guard let id = items[i].agentId, let stop = pending.removeValue(forKey: id) else { return }
        pendingOrder.removeAll { $0 == id }
        if let result = stop.result { items[i].result = result }
        finish(i, .done, now: stop.at)
    }

    private mutating func trim() {
        while items.count > Self.cap {
            items.remove(at: items.firstIndex { $0.state != .running } ?? 0)
        }
    }
}
