import AgentStatus
import ControlServer
import Foundation
import Workspace

/// Another claude in a server's shell: all of it is kept while nobody knows whether the leader is alive.
struct HeldAgent {
    static let limit = 32
    var pid: Int32
    /// The newest ones, for what follows a status (subagent rows, the last message).
    var events: [EventMessage] = []
    /// What all its events add up to: a question stays open here however many come after it.
    var status = StatusBoard()

    func ended(_ leaf: UUID) -> Bool { status.status(leaf).shellSession == nil }
}

/// One rule (HD-200): nothing of the others is dropped until the server says the leader lives, or the leader itself speaks.
struct HeldHooks {
    static let agentLimit = 8
    let id = UUID()
    /// The leader the server is asked about.
    var pid: Int32
    var agents: [HeldAgent] = []
    var asking = false
    /// The server gave no answer: whose shell it is stays open.
    var unsure = false

    func holds(_ pid: Int32?) -> Bool { agents.contains { $0.pid == pid } }
}

/// The leading claude of a shell on this Mac, watched until its process exits.
struct ShellAgentWatch {
    var pid: Int32
    var session: String
    var cancel: () -> Void
}

/// The kernel tells of the exit, no polling. It watches the process, not the number: another one that gets the pid later is
/// not it. Already gone: told at once.
@MainActor func watchProcessExit(_ pid: Int32, _ exited: @escaping @MainActor () -> Void) -> () -> Void {
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    source.setEventHandler {
        source.cancel()
        MainActor.assumeIsolated { exited() }
    }
    source.resume()
    return { source.cancel() }
}

/// A claude run by hand in a shell (HD-181): the shell's status follows one leading session. Another session leads only once
/// the leader ended (`SessionEnd`) or its process is dead; a `claude -p` the leader runs is ignored.
extension AppState {
    /// `kill -9` sends no SessionEnd (HD-200): the shell's leader on this Mac is watched while it leads. A server's pid is not ours.
    func watchShellAgent(_ leaf: UUID) {
        let s = statuses.status(leaf)
        guard let pid = s.shellPid, let session = s.shellSession, remoteLeafHost(leaf) == nil, hostShellHost(ofLeaf: leaf) == nil else {
            shellAgentWatches.removeValue(forKey: leaf)?.cancel()
            return
        }
        if let w = shellAgentWatches[leaf], w.pid == pid, w.session == session { return }
        shellAgentWatches[leaf]?.cancel()
        shellAgentWatches[leaf] = ShellAgentWatch(pid: pid, session: session, cancel: watchExit(pid) { [weak self] in
            // The number may lead again as another process: only the one watched ends its own session.
            guard let self, let w = shellAgentWatches[leaf], w.pid == pid, w.session == session else { return }
            shellAgentWatches[leaf] = nil
            signal(.agentGone, leaf: leaf)
        })
    }

    /// Whether this event counts now. A dead leader on this Mac hands the shell over at once; a server is asked first.
    func leadsShell(_ e: EventMessage, leaf: Leaf, status: LeafStatus) -> Bool {
        guard leaf.kind != .claude, leaf.kind != .codex, e.kind != .codexNotify else { return true }
        let claim = shellClaim(status, kind: e.kind, session: e.session, source: e.source, claudePid: e.claudePid)
        if claim == .takeOver { updateSubagents(leaf.id, .reset) }
        // Its end is not a sign of life: `leaderEnded`.
        if claim == .own, validSessionId(e.session) != nil, !endsAgent(e) { leaderLives(leaf.id) }
        if claim == .foreign {
            // Not this shell's turn for `tabs_wait` and the rest either; only its prompt is remembered.
            if e.kind == .prompt { statuses.shellRival(leaf.id, session: e.session) }
            return false
        }
        guard case let .ask(pid) = claim, let session = validSessionId(e.session), let other = e.claudePid else { return true }
        guard remoteLeafHost(leaf.id) ?? hostShellHost(ofLeaf: leaf.id) != nil else {
            if processAlive(pid) { return false }
            takeOver(leaf.id, session: session, pid: other)
            return true
        }
        // A nested session's other hooks don't ask again: only its start, its prompts and a question do.
        guard heldHooks[leaf.id]?.holds(other) == true || [.sessionStart, .prompt, .permissionRequest].contains(e.kind) else { return false }
        hold(e, of: other, leader: pid, leaf: leaf.id)
        return false
    }

    private func endsAgent(_ e: EventMessage) -> Bool { e.kind == .sessionEnd && !["clear", "resume"].contains(e.source) }

    /// The dead leader's status and rows go; `session` leads from a clean one.
    private func takeOver(_ leaf: UUID, session: String, pid: Int32) {
        var board = statuses
        board.takeOverShell(leaf, session: session, pid: pid)
        commit(board, leaf: leaf)
        updateSubagents(leaf, .reset)
    }

    /// Keeps an event of a claude that may lead the shell and asks its server, unless that is being asked.
    private func hold(_ e: EventMessage, of pid: Int32, leader: Int32, leaf: UUID) {
        var held = heldHooks[leaf] ?? HeldHooks(pid: leader)
        if !held.holds(pid) {
            if held.agents.count == HeldHooks.agentLimit {
                // shortcut: with a question open in all eight the ninth is not heard, change if a shell ever has that many.
                guard let quiet = held.agents.firstIndex(where: { $0.ended(leaf) })
                    ?? held.agents.firstIndex(where: { $0.status.status(leaf).requests.isEmpty }) else { return }
                held.agents.remove(at: quiet)
            }
            held.agents.append(HeldAgent(pid: pid))
        }
        guard let i = held.agents.firstIndex(where: { $0.pid == pid }) else { return }
        held.agents[i].events = (held.agents[i].events + [e]).suffix(HeldAgent.limit)
        _ = held.agents[i].status.apply(.hook(e.kind, session: e.session, notificationType: e.notificationType, source: e.source, detail: hookDetail(e)),
                                        leaf: leaf, agent: nil, now: clock())
        ask(held, leaf: leaf)
    }

    private func showDoubt(_ held: HeldHooks, leaf: UUID) {
        var board = statuses
        let asks = held.agents.flatMap { $0.status.status(leaf).requests }.sorted { $0.attention.since < $1.attention.since }
        board.doubtShell(leaf, asks: asks, now: clock())
        commit(board, leaf: leaf)
    }

    /// The leader spoke, or its server says it lives: the others are nested in it.
    private func leaderLives(_ leaf: UUID) {
        guard heldHooks.removeValue(forKey: leaf) != nil else { return }
        var board = statuses
        board.trustShell(leaf)
        commit(board, leaf: leaf)
    }

    /// The leader's SessionEnd was applied: whoever was held is next, without asking.
    func leaderEnded(_ leaf: UUID) {
        if statuses.status(leaf).shellSession == nil, let held = heldHooks[leaf] { handOver(held, leaf: leaf) }
    }

    /// The leader is gone: the shell goes to the held ones in the order they came, past those that ended too. The rest wait for
    /// an answer about the new leader.
    private func handOver(_ held: HeldHooks, leaf: UUID) {
        heldHooks[leaf] = nil
        let before = statuses.status(leaf).attention
        replayingLeaf = leaf
        var rest = held.agents
        // The leader's own unseen result is not replaced by that of a `claude -p` that came and went.
        if statuses.status(leaf).leavesResult {
            rest.removeAll { $0.ended(leaf) }
            if rest.isEmpty { signal(.agentGone, leaf: leaf) }
        }
        repeat {
            guard !rest.isEmpty else { break }
            let next = rest.removeFirst()
            guard let session = next.events.lazy.compactMap({ validSessionId($0.session) }).last else { continue }
            takeOver(leaf, session: session, pid: next.pid)
            for event in next.events { handle(.event(event)) }
            var board = statuses
            board.adopt(leaf, from: next.status)
            seenOnArrival(&board, leaf: leaf)
            commit(board, leaf: leaf)
        } while statuses.status(leaf).shellSession == nil
        if !rest.isEmpty, let pid = statuses.status(leaf).shellPid {
            ask(HeldHooks(pid: pid, agents: rest, unsure: held.unsure), leaf: leaf)
        }
        replayingLeaf = nil
        attentionChanged(leaf, from: before, to: statuses.status(leaf).attention)
    }

    /// Keeps `held` and asks the server about the leader, one question at a time.
    private func ask(_ held: HeldHooks, leaf: UUID) {
        guard let host = remoteLeafHost(leaf) ?? hostShellHost(ofLeaf: leaf) else { return }
        heldHooks[leaf] = held
        if held.unsure { showDoubt(held, leaf: leaf) }
        guard !held.asking else { return }
        heldHooks[leaf]?.asking = true
        let (runner, wait, pid) = (remote.runner(host), heldHooksWait, held.pid)
        Task { [weak self] in
            let alive = await answer(within: wait) { () -> Bool? in
                let r = try? await runner.run(["/bin/sh", "-c", #"if kill -0 "$1" 2>/dev/null; then echo alive; else echo dead; fi"#, "sh", String(pid)], "")
                return switch r?.stdout.split(whereSeparator: \.isWhitespace).last { case "alive": true; case "dead": false; default: nil }
            }
            guard let self, var now = heldHooks[leaf], now.id == held.id else { return }
            switch alive {
            case true?: leaderLives(leaf)
            case false?: handOver(now, leaf: leaf)
            case nil:
                // The next event asks again.
                (now.asking, now.unsure) = (false, true)
                heldHooks[leaf] = now
                showDoubt(now, leaf: leaf)
            }
        }
    }
}
