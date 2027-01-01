import AgentStatus
import Foundation
import Workspace

/// A chat row in words (HD-204): the second line — what the agent waits for, did last or answered — and the time at the end of
/// the first. The state stands here once; the icon repeats it only as a shape.
@MainActor struct ChatLine: Equatable {
    enum Tone: Equatable { case normal, waiting, failed }

    /// «3 субагента», «В фоне: 1 команда», «2 подчата»: before the text while nothing needs the user.
    var prefix: [String] = []
    /// Coloured by `tone`: «Ждёт разрешения».
    var lead = ""
    var text = ""
    /// «1 субагент в фоне»: after the text, never cut off by it.
    var suffix = ""
    var tone = Tone.normal
    /// Nothing new: a seen answer, a quiet chat, an unknown state.
    var dim = false
    /// The row's end: how long it waits or works, or when it ended; nil — nothing known, nothing claimed.
    var slot: String?

    /// The text after the prefix and the lead's colon.
    var rest: String { lead.isEmpty || text.isEmpty ? text : ": " + text }
    var plain: String { (prefix + [lead + rest, suffix].filter { !$0.isEmpty }).joined(separator: " · ") }

    /// `ownWords`: Hangar's («Изменил a.ts»), which go on in lower case after a prefix; an answer stays as written.
    mutating func put(_ words: String, ownWords: Bool) {
        text = ownWords && !prefix.isEmpty ? words.prefix(1).lowercased() + words.dropFirst() : words
    }
}

extension AppState {
    /// The row's words. `nests`: the row stands in its own list, so its folded sub-chats and unfolded subagents are its own.
    func chatLine(of task: HangarTask, nests: Bool = true, now: Date) -> ChatLine {
        let state = task.archived ? AgentState.idle : shownState(of: task)
        let folded = nests ? foldedSubChats(of: task) : nil
        if let folded, let calls = folded.state, ChatRow.subChatSpeaks(calls, own: state) {
            return ChatLine(lead: folded.text.prefix(1).uppercased() + folded.text.dropFirst(), tone: calls == .failed ? .failed : .waiting)
        }
        var line = ChatLine()
        let behind = state == .working && workingLeaf(of: task) == nil ? workBehind(task) : nil
        let unfolded = nests && !shownSubagents(of: task).isEmpty
        if !needsAction(state) {
            if behind == nil || unfolded, let background = backgroundPrefix(of: task, unfolded: unfolded) { line.prefix.append(background) }
            if let folded { line.prefix.append(folded.text) }
        }
        if !task.archived, let phase = copyPhase(of: task) {
            if case .failed = phase { (line.lead, line.tone) = (L10n.copyNotMade, .failed) } else { line.put(L10n.copyBeingMade, ownWords: true) }
            return line
        }
        let leaves = chatLeaves(of: task)
        switch state {
        case .waiting:
            line.tone = .waiting
            let wait = longestWait(of: task)?.attention
            line.lead = wait?.reason == .permission ? L10n.rowAsksPermission : L10n.rowAsks
            line.text = wait.map(askedFor) ?? ""
            line.slot = wait.map { rowElapsed(since: $0.since, now: now) }
        case .working where behind != nil:
            // The agent answered, its subagents go on: what they do; while they stand below by name, the answer.
            guard let behind else { break }
            if unfolded { answer(&line, task) } else {
                line.put(behind.lead.title, ownWords: false)
                line.suffix = L10n.subagentsBehind(behind.count)
            }
            line.slot = behind.lead.startKnown ? rowElapsed(since: behind.lead.started, now: now) : nil
        case .working:
            let leaf = workingLeaf(of: task)
            if let step = leaf.flatMap({ steps[$0.id] }) { line.put(L10n.step(step), ownWords: true) }
            else if let note = task.note { line.put(note, ownWords: false) }
            else { line.put(L10n.rowWorking, ownWords: true) }
            line.slot = leaf.flatMap { statuses.status($0.id).turnStart }.map { rowElapsed(since: $0, now: now) }
        case .failed:
            line.tone = .failed
            line.lead = L10n.rowFailed
            let failure = attentionItems.filter { $0.taskId == task.id && $0.attention.reason == .failed }.min { $0.attention.since < $1.attention.since }?.attention
            if let failure {
                // The agent's code only while the record is about the same failure; its text says more than an unknown code.
                line.text = failure.exitCode.map(L10n.agentExited) ?? failureText(error: task.activity?.end == .failed ? task.activity?.error : nil, text: failure.text)
                line.slot = rowClock(failure.since, now: now)
            } else if leaves.contains(where: { setupLeaves.contains($0.id) }) {
                line.text = L10n.rowSetupFailed
            }
        case .limit:
            line.tone = .waiting
            line.lead = limitClock(of: leaves).map(L10n.rowLimitUntil) ?? L10n.rowLimit
        case .unknown:
            line.dim = true
            if let leaf = leaves.first(where: { self.state(ofLeaf: $0.id) == .unknown }) {
                let s = statuses.status(leaf.id)
                line.text = L10n.rowUnknown(s, unheard(leaf))
                line.slot = s.lost.map { rowClock($0.at, now: now) }
            }
        case .done:
            line.dim = doneSeen(task)
            line.slot = answer(&line, task).map { rowClock($0, now: now) }
        case .idle:
            line.dim = true
            quiet(&line, task, now: now)
        }
        return line
    }

    /// The first line of what the agent answered, and when.
    @discardableResult private func answer(_ line: inout ChatLine, _ task: HangarTask) -> Date? {
        // A restart forgets the board, so the saved end speaks first; another agent's later event may have replaced it.
        if let ended = task.activity, ended.end == .done {
            line.put(ended.text ?? L10n.rowDone, ownWords: ended.text == nil)
            return ended.at
        }
        let done = chatLeaves(of: task).compactMap { l in statuses.status(l.id).attention.flatMap { $0.reason == .done ? $0 : nil } }.max { $0.since < $1.since }
        let text = done?.text.flatMap(endingLine)
        line.put(text ?? L10n.rowDone, ownWords: text == nil)
        return done?.since
    }

    /// Nothing goes on: how the last turn ended, else when it was. Nothing known — no words: the same «готов» in every row tells nothing.
    private func quiet(_ line: inout ChatLine, _ task: HangarTask, now: Date) {
        guard let last = task.activity else {
            if let used = state.freeChat(ofTask: task.id)?.lastUsedAt { line.put(rowClock(used, now: now), ownWords: true) }
            else if let note = task.note { line.put(note, ownWords: false) }
            return
        }
        guard let end = last.end else { line.put(rowClock(last.at, now: now), ownWords: true); return }
        switch end {
        case .done: line.put(last.text ?? L10n.rowDone, ownWords: last.text == nil)
        case .failed: line.put(L10n.rowFailed + ": " + failureText(error: last.error, text: last.text), ownWords: true)
        case .limit: line.put(L10n.rowLimitWas, ownWords: true)
        case .interrupted: line.put(L10n.rowInterrupted, ownWords: true)
        }
        line.slot = rowClock(last.at, now: now)
    }

    /// The words go stale by themselves: a tick a minute, only for a row that says how long (HD-204).
    func rowTicks(_ task: HangarTask) -> Bool {
        guard !task.archived else { return false }
        return switch shownState(of: task) {
        case .waiting: longestWait(of: task) != nil
        case .working: workingLeaf(of: task).map { statuses.status($0.id).turnStart != nil } ?? workBehind(task)?.lead.startKnown ?? false
        default: false
        }
    }

    func chatLeaves(of task: HangarTask) -> [Leaf] { task.tabs.flatMap(\.root.leaves) + [task.drawer.leaf].compactMap { $0 } }

    /// Whose work the row tells: the first working agent, in the tabs' order.
    private func workingLeaf(of task: HangarTask) -> Leaf? { chatLeaves(of: task).first { state(ofLeaf: $0.id) == .working } }

    /// «3 субагента» while the agent works, «В фоне: 2 субагента, 1 команда» once it answered (HD-190).
    private func backgroundPrefix(of task: HangarTask, unfolded: Bool) -> String? {
        let subagents = unfolded ? 0 : subagentRows(of: task).count, work = backgroundWork(of: task)
        guard subagents > 0 || !work.isEmpty else { return nil }
        if work.isEmpty, chatLeaves(of: task).contains(where: { statuses.status($0.id).inTurn }) { return L10n.subagentCount(subagents) }
        let line = L10n.backgroundLine(subagents: subagents, work)
        return line.prefix(1).uppercased() + line.dropFirst()
    }
}

/// What a request is about, on one line: the command, the file's name, the question; else the tool.
@MainActor private func askedFor(_ a: Attention) -> String {
    if let command = a.command { return noticeBody(command) }
    guard let text = a.text, !text.isEmpty else { return a.reason == .permission ? a.tool ?? "" : "" }
    if a.reason == .permission, text.hasPrefix("/"), let file = text.split(separator: "/").last { return noticeBody(String(file)) }
    return endingLine(text) ?? noticeBody(text)
}

/// StopFailure's `error` in words; one Hangar does not know — what the agent says itself. An error without a text has its code there.
@MainActor private func failureText(error: String?, text: String?) -> String {
    error.flatMap(L10n.agentError) ?? text.flatMap { L10n.agentErrorText($0) ?? endingLine($0) } ?? L10n.rowErrorUnknown
}

/// «<1 мин», «12 мин», «3 ч»: one figure, the row's end is narrow.
@MainActor func rowElapsed(since: Date, now: Date) -> String {
    let seconds = max(now.timeIntervalSince(since), 0)
    return seconds < 3600 ? L10n.subagentElapsed(seconds) : L10n.freeTimeHours(Int(seconds / 3600))
}

/// «14:02» today, then «вчера», «пн», «12 дек.».
@MainActor func rowClock(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return resetClock(date, now: now, calendar: calendar) }
    // Just before midnight is «вчера»: «15 мин» would read as time at work.
    if case .yesterday = historyDay(date, now: now, calendar: calendar) { return L10n.sessionsYesterday }
    return freeChatTime(date, now: now, calendar: calendar)
}
