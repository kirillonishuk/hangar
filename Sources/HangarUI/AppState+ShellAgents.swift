import AgentStatus
import ControlServer
import Foundation
import Workspace

struct HeldHooks {
    static let limit = 32
    let id = UUID()
    var session: String?
    /// The leader the server is asked about.
    var pid: Int32
    var events: [EventMessage] = []
    /// What that session's events add up to on their own.
    var status = StatusBoard()
    var asking = false
    /// The server gave no answer: whose shell it is stays open until it does or the leader is heard (HD-200).
    var unsure = false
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
        if heldHooks[leaf.id]?.session == e.session, heldHooks[leaf.id] != nil {
            hold(e, leaf: leaf.id)
            return false
        }
        let claim = shellClaim(status, kind: e.kind, session: e.session, source: e.source, claudePid: e.claudePid)
        if claim == .takeOver { updateSubagents(leaf.id, .reset) }
        if claim == .own, validSessionId(e.session) != nil, heldHooks[leaf.id]?.unsure == true {
            heldHooks[leaf.id] = nil  // the leader speaks, so it is alive
            var board = statuses
            board.trustShell(leaf.id)
            commit(board, leaf: leaf.id)
        }
        if claim == .foreign {
            // Not this shell's turn for `tabs_wait` and the rest either; only its prompt is remembered.
            if e.kind == .prompt { statuses.shellRival(leaf.id, session: e.session) }
            return false
        }
        guard case let .ask(pid) = claim, let session = validSessionId(e.session) else { return true }
        guard remoteLeafHost(leaf.id) ?? hostShellHost(ofLeaf: leaf.id) != nil else {
            if processAlive(pid) { return false }
            takeOver(leaf.id, session: session, pid: e.claudePid)
            return true
        }
        // A nested session's other hooks don't ask again: only its start and prompts do.
        let held = heldHooks[leaf.id]
        guard held?.asking != true, e.kind == .sessionStart || e.kind == .prompt else { return false }
        heldHooks[leaf.id] = HeldHooks(session: e.session, pid: pid, unsure: held?.unsure == true)
        hold(e, leaf: leaf.id)
        return false
    }

    /// The dead leader's status and rows go; `session` leads from a clean one.
    private func takeOver(_ leaf: UUID, session: String, pid: Int32?) {
        var board = statuses
        board.takeOverShell(leaf, session: session, pid: pid)
        commit(board, leaf: leaf)
        updateSubagents(leaf, .reset)
    }

    /// Keeps an event of a session that may lead the shell and asks its server, unless that is being asked.
    private func hold(_ e: EventMessage, leaf: UUID) {
        guard var held = heldHooks[leaf] else { return }
        // The newest events decide the status, so the oldest give way.
        held.events = (held.events + [e]).suffix(HeldHooks.limit)
        _ = held.status.apply(.hook(e.kind, session: e.session, notificationType: e.notificationType, source: e.source, detail: hookDetail(e)),
                              leaf: leaf, agent: nil, now: clock())
        let ask = !held.asking
        held.asking = true
        heldHooks[leaf] = held
        if held.unsure { showDoubt(leaf) }
        if ask { askLeader(held, leaf: leaf) }
    }

    private func showDoubt(_ leaf: UUID) {
        guard let held = heldHooks[leaf] else { return }
        var board = statuses
        board.doubtShell(leaf, asks: held.status.status(leaf).requests, now: clock())
        commit(board, leaf: leaf)
    }

    private func askLeader(_ asked: HeldHooks, leaf: UUID) {
        guard let host = remoteLeafHost(leaf) ?? hostShellHost(ofLeaf: leaf) else { return }
        let (runner, wait, pid) = (remote.runner(host), heldHooksWait, asked.pid)
        Task { [weak self] in
            let alive = await answer(within: wait) { () -> Bool? in
                let r = try? await runner.run(["/bin/sh", "-c", #"if kill -0 "$1" 2>/dev/null; then echo alive; else echo dead; fi"#, "sh", String(pid)], "")
                return switch r?.stdout.split(whereSeparator: \.isWhitespace).last { case "alive": true; case "dead": false; default: nil }
            }
            guard let self, let held = heldHooks[leaf], held.id == asked.id else { return }
            switch alive {
            case nil:
                // Nothing is thrown away: that session's next event asks again.
                heldHooks[leaf]?.asking = false
                heldHooks[leaf]?.unsure = true
                showDoubt(leaf)
            case true?:
                // The leader keeps the shell; this session's next prompt asks again.
                heldHooks[leaf] = nil
                var board = statuses
                board.trustShell(leaf)
                commit(board, leaf: leaf)
            case false?:
                heldHooks[leaf] = nil
                let before = statuses.status(leaf).attention
                replayingLeaf = leaf
                if statuses.status(leaf).shellPid == pid, let session = validSessionId(held.session) {
                    takeOver(leaf, session: session, pid: held.events.last?.claudePid)
                }
                for event in held.events { handle(.event(event)) }
                statuses.keepKeys(leaf, of: held.status.status(leaf).requests)
                replayingLeaf = nil
                attentionChanged(leaf, from: before, to: statuses.status(leaf).attention)
            }
        }
    }
}
