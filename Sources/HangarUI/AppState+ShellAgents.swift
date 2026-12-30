import AgentStatus
import ControlServer
import Foundation
import Workspace

struct HeldHooks {
    static let limit = 32
    var session: String?
    var events: [EventMessage]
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
        if let held = heldHooks[leaf.id], held.session == e.session {
            // The newest events decide the status, so the oldest give way.
            heldHooks[leaf.id]?.events = (held.events + [e]).suffix(HeldHooks.limit)
            return false
        }
        let claim = shellClaim(status, kind: e.kind, session: e.session, source: e.source, claudePid: e.claudePid)
        if claim == .takeOver { updateSubagents(leaf.id, .reset) }
        if claim == .foreign {
            // Not this shell's turn for `tabs_wait` and the rest either; only its prompt is remembered.
            if e.kind == .prompt { statuses.shellRival(leaf.id, session: e.session) }
            return false
        }
        guard case let .ask(pid) = claim, let session = validSessionId(e.session) else { return true }
        guard let host = remoteLeafHost(leaf.id) ?? hostShellHost(ofLeaf: leaf.id) else {
            if processAlive(pid) { return false }
            statuses.takeOverShell(leaf.id, session: session, pid: e.claudePid)
            updateSubagents(leaf.id, .reset)
            return true
        }
        // A nested session's other hooks don't ask again: only its start and prompts do.
        guard heldHooks[leaf.id] == nil, e.kind == .sessionStart || e.kind == .prompt else { return false }
        heldHooks[leaf.id] = HeldHooks(session: e.session, events: [e])
        let (runner, wait) = (remote.runner(host), heldHooksWait)
        Task { [weak self] in
            let alive = await answer(within: wait) { () -> Bool? in
                let r = try? await runner.run(["/bin/sh", "-c", #"if kill -0 "$1" 2>/dev/null; then echo alive; else echo dead; fi"#, "sh", String(pid)], "")
                return switch r?.stdout.split(whereSeparator: \.isWhitespace).last { case "alive": true; case "dead": false; default: nil }
            }
            guard let self, let held = heldHooks.removeValue(forKey: leaf.id) else { return }
            // Alive, or no answer: the leader keeps the shell; this session's next prompt asks again.
            guard alive == false else { return }
            if statuses.status(leaf.id).shellPid == pid {
                statuses.takeOverShell(leaf.id, session: session, pid: e.claudePid)
                updateSubagents(leaf.id, .reset)
            }
            for event in held.events { handle(.event(event)) }
        }
        return false
    }
}
