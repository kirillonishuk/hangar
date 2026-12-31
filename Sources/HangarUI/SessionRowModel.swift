import AgentStatus
import Foundation
import Workspace

/// Russian plural category (en uses one/other: its few and many strings are the same).
enum PluralForm: Equatable { case one, few, many }

func pluralForm(_ n: Int) -> PluralForm {
    let n10 = abs(n) % 10, n100 = abs(n) % 100
    if n10 == 1 && n100 != 11 { return .one }
    if (2...4).contains(n10) && !(12...14).contains(n100) { return .few }
    return .many
}

/// A chat row's tooltip: «ждёт · 1 агент», «работает · 2 субагента», «нет агентов · 1 вкладка».
/// `head` is coloured by `tone` (waiting / failed), the rest is `text2`.
@MainActor struct SessionStatus: Equatable {
    enum Tone: Equatable { case normal, waiting, failed }

    var head: String
    var tail: String
    var tone: Tone

    init(head: String, tail: String, tone: Tone) {
        self.head = head
        self.tail = tail
        self.tone = tone
    }

    /// Running subagents replace the agent count; without agent tabs the tab count is shown.
    /// `limitUntil`: the reset time of a reached limit («лимит · до 20:20»), when known.
    init(state: AgentState, agents: Int, subagents: Int, tabs: Int, limitUntil: String? = nil) {
        guard agents > 0 else {
            self.init(head: L10n.noAgents, tail: L10n.tabCount(tabs), tone: .normal)
            return
        }
        let tone: Tone = state == .waiting || state == .limit ? .waiting : state == .failed ? .failed : .normal
        let head = state == .limit ? limitUntil.map(L10n.limitUntil) ?? L10n.statusLabel(.limit) : L10n.rowStatus(state)
        self.init(head: head, tail: subagents > 0 ? L10n.subagentCount(subagents) : L10n.agentCount(agents), tone: tone)
    }

    var text: String { tail.isEmpty ? head : "\(head) · \(tail)" }
}

/// After this many minutes a waiting row's word carries the time: «ждёт 12 м» (HD-135).
let rowWaitingMinutes = 5

/// A waiting row's end word: «ждёт» for the first minutes, then «ждёт 12 м», «ждёт 2 ч». Computed when the row is
/// drawn (a per-minute redraw while it waits), never by a ticking clock of its own.
@MainActor func rowWaitingWord(since: Date?, now: Date) -> String {
    guard let since else { return L10n.rowStatus(.waiting) }
    let minutes = Int(now.timeIntervalSince(since) / 60)
    if minutes < rowWaitingMinutes { return L10n.rowStatus(.waiting) }
    return minutes < 60 ? L10n.rowWaitingMin(minutes) : L10n.rowWaitingHour(minutes / 60)
}

/// A project tab's status: the most urgent state among its chats.
struct ProjectBadge: Equatable {
    var state: AgentState
    /// Only for done: every finished chat was looked at.
    var seen = false
    /// Only for an unseen done: the same chat's subagents still run.
    var works = false
}

/// waiting > limit > error > done unseen > working > unknown > done seen; nil when no chat is in any of them.
func projectBadge(_ chats: [(state: AgentState, seen: Bool)]) -> ProjectBadge? {
    for state in [AgentState.waiting, .limit, .failed] where chats.contains(where: { $0.state == state }) { return ProjectBadge(state: state) }
    if chats.contains(where: { $0.state == .done && !$0.seen }) { return ProjectBadge(state: .done) }
    if chats.contains(where: { $0.state == .working }) { return ProjectBadge(state: .working) }
    if chats.contains(where: { $0.state == .unknown }) { return ProjectBadge(state: .unknown) }
    return chats.contains { $0.state == .done } ? ProjectBadge(state: .done, seen: true) : nil
}

/// Nothing goes on in the chat until the user does something.
func needsAction(_ state: AgentState) -> Bool { [.waiting, .failed, .limit].contains(state) }

extension AppState {
    /// The row's status line from the task's agent leaves (tabs and the TERMINAL drawer). Waiting: how long, who and
    /// what it asks — «ждёт 4 мин · codex · Would you like to run…» (HD-135).
    func sessionStatus(of task: HangarTask, now: Date = Date()) -> SessionStatus {
        let leaves = task.tabs.flatMap(\.root.leaves) + [task.drawer.leaf].compactMap { $0 }
        let agents = leaves.filter { $0.kind == .claude || $0.kind == .codex }
        let subagents = agents.reduce(0) { $0 + statusSummary(ofLeaf: $1.id).subagents }
        let state = displayState(of: task)
        if state == .waiting, let wait = longestWait(of: task) {
            let body = notice(for: wait, app: self).body
            return SessionStatus(head: L10n.waitingFor(waitingTime(since: wait.attention.since, now: now)),
                                 tail: body.isEmpty ? wait.agent : "\(wait.agent) · \(body)", tone: .waiting)
        }
        if state == .unknown { return SessionStatus(head: unknownText(leaves), tail: "", tone: .normal) }
        if state == .failed, let code = attentionItems.first(where: { $0.taskId == task.id && $0.attention.exitCode != nil })?.attention.exitCode {
            return SessionStatus(head: L10n.rowStatus(.failed), tail: L10n.agentExited(code), tone: .failed)  // a crash (HD-160)
        }
        return SessionStatus(state: state, agents: agents.count, subagents: subagents, tabs: task.tabs.count,
                             limitUntil: state == .limit ? limitClock(of: agents) : nil)
    }

    /// The task's request that has waited longest (a permission or a question); nil — none.
    func longestWait(of task: HangarTask) -> AttentionItem? {
        attentionItems.filter { $0.taskId == task.id && !$0.uncertain && [.permission, .question].contains($0.attention.reason) }
            .min { $0.attention.since < $1.attention.since }
    }

    /// Since when the chat calls: its longest wait; nobody waits — its oldest failure or limit.
    func callingSince(_ task: HangarTask) -> Date? {
        longestWait(of: task)?.attention.since
            ?? attentionItems.filter { $0.taskId == task.id && !$0.uncertain && $0.attention.reason != .done }.map(\.attention.since).min()
    }

    /// VoiceOver: «currency-rounding, ждёт ответа 4 мин» / «…, готово, не просмотрено».
    func rowAccessibility(_ name: String, task: HangarTask, state: AgentState, now: Date) -> String {
        if state == .waiting, let wait = longestWait(of: task) {
            return L10n.rowWithStatusText(name, "\(L10n.statusLabel(.waiting)) \(waitingTime(since: wait.attention.since, now: now))")
        }
        return L10n.rowWithStatusText(name, L10n.statusLabel(state, seen: doneSeen(task)))
    }

    /// The rail has no words: a folded parent's tile carries what its sub-chats need, unless it needs something itself.
    func railState(of task: HangarTask) -> AgentState {
        taskState([shownState(of: task), foldedSubChats(of: task)?.state].compactMap { $0 })
    }
}
