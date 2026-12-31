import AgentStatus
import ControlServer
import Exec
import Foundation
import Git
import Power
import Workspace

/// ssh hosts: their socket messages pass only for their own leaves; a host given up leaves its leaves idle.
extension AppState {
    func makeRemoteHosts(paths: SSHPaths, sshPath: String,
                         schedule: @escaping (Duration, @escaping @MainActor () -> Void) -> (() -> Void) = KeepAwake.taskSchedule,
                         isActive: @escaping () -> Bool) -> RemoteHosts {
        let hosts = RemoteHosts(paths: paths, sshPath: sshPath, schedule: schedule, isActive: isActive,
                                hasWorking: { [weak self] in self?.hasWorking(host: $0) ?? false },
                                onMessage: { [weak self] in self?.handleRemote(host: $0, $1) })
        hosts.onConnected = { [weak self] host in
            guard let self else { return }
            flushKills(host)
            inspectorHostConnected(host)
            refreshHeads(host: host)
            Task { await self.sweepTombstones(host: host) }
            // An older `hangar-remote` is replaced before the host's tabs start: their hooks need its pids (HD-119).
            guard autoUpgradeRemote, remote.hosts[host]?.report?.remoteOutdated(current: hangarRemoteVersion) == true else {
                Task {
                    await self.findSurvivors(host: host)  // before the tabs start: a session made now is no survivor
                    self.onHostConnected?(host)
                    await self.integrateHost(host)
                }
                return
            }
            Task {
                await self.findSurvivors(host: host)
                await self.upgradeRemoteScript(host)
                self.onHostConnected?(host)
                await self.integrateHost(host)
            }
        }
        hosts.statusline = statuslineRenderer(configURL: configURL)
        hosts.usage = usageSnapshot
        hosts.onChange = { [weak self] host in self?.onHostChange?(host) }
        hosts.onUnreachable = { [weak self] host in
            guard let self else { return }
            for id in liveLeafIds where remoteLeafHost(id) == host {
                // Without hooks nothing would ever end «неизвестно»; what is unknown already is no idle for all that.
                let unknown = statuses.status(id).lost != nil || leaf(id: id).map { $0.agentRuns || self.hooksTell($0, host: host) } == true
                signal(unknown ? .lost(.connection) : .relaunched, leaf: id)
            }
        }
        hosts.onLost = { [weak self] host in
            guard let self else { return }
            for id in liveLeafIds where remoteLeafHost(id) == host && leaf(id: id).map({ $0.agentRuns || self.hooksTell($0, host: host) }) == true {
                signal(.lost(.connection), leaf: id)
            }
        }
        return hosts
    }

    /// The agent of a server's leaf reports to Hangar (HD-191): its hooks can reach it, and they did or are installed there.
    private func hooksTell(_ leaf: Leaf, host: String) -> Bool {
        guard remote.hosts[host]?.hears == true else { return false }
        if leaf.kind != .codex, statuses.status(leaf.id).claudeHooks { return true }
        guard let agent = leaf.kind.integrationAgent, hostDecision(host) == true, integrationOn(agent) == true,
              agent == .claude ? config.claudeHooks : config.codexNotify else { return false }
        switch integrations.marks[agent]?[host] {
        case .failed?, .noAgent?: return false
        default: return true
        }
    }

    /// What the next launch starts from (HD-202): an agent heard of in a server's tmux runs on after quit. Without tmux it ends
    /// with the connection. `unknown`: after the signal the leaf still is; an end was not its agent's.
    func rememberAgent(_ signal: AgentSignal, leaf: Leaf, unknown: Bool) {
        let runs: Bool
        switch signal {
        case let .hook(kind, _, _, source, _): runs = kind != .sessionEnd || unknown || ["clear", "resume"].contains(source)
        case .exited, .agentGone, .relaunched: runs = false
        default: return
        }
        guard runs != leaf.agentRuns, !runs || remoteLeafHost(leaf.id).map({ remote.hosts[$0]?.report?.tmux == true }) == true else { return }
        setAgentRunsQuietly(leaf.id, runs)
    }

    /// At launch: a server's agent known to run is «неизвестно» from the start, whether its server answers or not.
    func recallAgents() {
        for id in liveRemoteLeaves().keys where leaf(id: id)?.agentRuns == true {
            _ = statuses.apply(.lost(.relaunch), leaf: id, agent: nil)
        }
    }

    /// After a relaunch of Hangar: agents that lived on in the server's tmux are «неизвестно» until heard. Restored tabs not
    /// heard of in this run only, one command per connect while there are any. A known one whose session is gone has no status.
    func findSurvivors(host: String) async {
        func recalled(_ id: UUID) -> Bool { statuses.status(id).lost?.reason == .relaunch && leaf(id: id)?.agentRuns == true }
        func unheard() -> [UUID] {
            liveLeafIds.filter { id in
                restoredLeaves.contains(id) && remoteLeafHost(id) == host
                    && (recalled(id) || statuses.leaves[id] == nil && leaf(id: id).map { hooksTell($0, host: host) } == true)
            }
        }
        guard let report = remote.hosts[host]?.report, !unheard().isEmpty else { return }
        guard report.tmux else {
            for id in unheard() where recalled(id) { signal(.relaunched, leaf: id) }
            return
        }
        let runner = remote.runner(host)
        // The tabs wait for it. Unread, `handleRemote` finds the survivors by their hooks.
        guard let r = await withTimeout(survivorsTimeout, { try? await runner.run(listSessionsArgs, "") }), let live = liveSessions(r) else { return }
        for id in unheard() {
            let command = live[remoteSessionName(id)]
            // A claude run by hand may have quit meanwhile, its shell lives on.
            if let command, leaf(id: id)?.kind.integrationAgent != nil || !isShell(command) {
                signal(.lost(.relaunch), leaf: id)
            } else if recalled(id) {
                signal(.relaunched, leaf: id)
            }
        }
    }

    /// Where the project's commands run: this Mac, or its host (failing fast while not connected).
    func runner(for project: Project) -> Runner { project.host.map(remote.runner) ?? .local }

    /// git of the project (or of `repo`, one of its worktrees) on the project's machine.
    func git(for project: Project, repo: String? = nil) -> Git { Git(repo: repo ?? project.path, runner: runner(for: project)) }

    /// Remote: the host was not given up on (the server's disk is never stat'ed from here); local: the folder exists.
    func isAvailable(_ project: Project) -> Bool {
        guard let host = project.host else { return folderExists(project.path) }
        if case .unreachable = remote.hosts[host]?.state { return false }
        return true
    }

    /// The task's or project's folder can be used: as `isAvailable`, a local task by its own folder.
    func isAvailable(_ target: ActionTarget) -> Bool {
        guard let path = path(of: target), let project = project(of: target) else { return false }
        return project.host == nil ? folderExists(path) : isAvailable(project)
    }

    func project(of target: ActionTarget) -> Project? {
        switch target {
        case .project(let id): project(id)
        case .task(let id), .tab(let id, _), .leaf(let id, _, _): state.tasks.first { $0.id == id }.flatMap { project($0.projectId) }
        }
    }

    /// The inspector of the visible remote task showed «not connected»: its host is back, load again (no FSEvents there).
    /// Hidden (and no diff tab shown, as `InspectorWatch`): nothing runs; showing it loads.
    private func inspectorHostConnected(_ host: String) {
        guard inspectorShown || activeDiff != nil, let task = selectedTask, project(task.projectId)?.host == host else { return }
        if inspector.offline { inspector.refresh(.all) }
        if gitPanel.offline { gitPanel.refresh() }  // runs only while the Git tab is visible
    }

    /// Trust boundary: any process of that account on the server can write the forwarded socket, so an event
    /// must name a leaf of this host's own projects. Its tab is not checked: tmux keeps the `HANGAR_TAB_ID` the agent was
    /// started with, also after the pane moved and Hangar was relaunched (HD-200), and it is as known there as the leaf's id.
    func handleRemote(host: String, _ m: ControlMessage) {
        switch m {
        case var .event(e):
            guard remoteLeafHost(e.leaf) == host else { return }
            e.tab = location(ofLeaf: e.leaf)?.tab ?? e.leaf  // a bottom terminal is its own tab
            // The first word of a restored tab is not a start: its agent lived on in tmux, and a dialog may be open (HD-191).
            if restoredLeaves.contains(e.leaf), statuses.leaves[e.leaf] == nil,
               e.kind != .sessionStart || ["compact", "clear"].contains(e.source) { signal(.lost(.relaunch), leaf: e.leaf) }
            handle(.event(e))
        case .usage: handle(m)
        case .request: break
        }
    }

    /// Host of the remote project whose unarchived task holds the leaf; nil for local or unknown leaves.
    func remoteLeafHost(_ leafId: UUID) -> String? {
        for task in state.tasks where !task.archived {
            guard task.drawer.leaf?.id == leafId || task.tabs.contains(where: { $0.root.leaf(id: leafId) != nil }) else { continue }
            return project(task.projectId)?.host
        }
        return nil
    }

    /// Live leaves of remote projects → host; empty (and cheap) without remote projects.
    func liveRemoteLeaves() -> [UUID: String] {
        guard state.projects.contains(where: { $0.host != nil }) else { return [:] }
        var result: [UUID: String] = [:]
        for task in state.tasks where !task.archived {
            guard let host = project(task.projectId)?.host else { continue }
            for leaf in task.tabs.flatMap(\.root.leaves) + [task.drawer.leaf].compactMap({ $0 }) { result[leaf.id] = host }
        }
        return result
    }

    /// Closed, archived or deleted remote leaves: their tmux sessions go (quitting never comes here). While the host is
    /// not connected they wait in `pendingKills` for `onConnected`. A host in `removing` (its last project went) is
    /// removed after its kills; an offline one at once.
    /// Returns the running kills (archive awaits them before checking the worktree).
    @discardableResult func killSessions(of leaves: [UUID: String], removing: Set<String> = []) -> [Task<Void, Never>] {
        var kills: [Task<Void, Never>] = []
        var byHost: [String: [UUID]] = [:]
        for (id, host) in leaves { byHost[host, default: []].append(id) }
        for host in Set(byHost.keys).union(removing) {
            let ids = byHost[host] ?? [], remove = removing.contains(host)
            guard remote.hosts[host]?.state == .connected else {
                if remove {
                    pendingKills[host] = nil
                    remote.remove(host)
                } else {
                    pendingKills[host, default: []].formUnion(ids)
                }
                continue
            }
            let queued = remove ? pendingKills.removeValue(forKey: host) ?? [] : []
            let runner = remote.runner(host)
            kills.append(Task {
                var failed: [UUID] = []
                // Thrown (the host dropped meanwhile) or 255 (ssh itself failed): tmux never got it, so it waits again.
                for id in ids + queued {
                    let r = try? await runner.run(killSessionArgs(id), "")
                    if r == nil || r?.status == 255 { failed.append(id) }
                }
                if !failed.isEmpty { pendingKills[host, default: []].formUnion(failed) }
                if remove, !state.projects.contains(where: { $0.host == host }) { remote.remove(host) }
            })
        }
        return kills
    }

    private func flushKills(_ host: String) {
        guard let ids = pendingKills.removeValue(forKey: host) else { return }
        killSessions(of: Dictionary(uniqueKeysWithValues: ids.map { ($0, host) }))
    }

    /// «Переподключиться» (sidebar, task menu, a leaf's bar): a fresh attempt.
    func reconnect(host: String) {
        Task { await remote.connect(host) }
    }

    /// A waiting leaf's bar when nothing is retrying right now (given up, disconnected, retry paused without a timer):
    /// it offers «Переподключиться». nil while the host is connecting.
    func hostReconnectText(_ host: String) -> String? {
        guard let info = remote.hosts[host] else { return nil }
        switch info.state {
        case .unreachable, .disconnected: return L10n.hostGaveUp(host)
        case .reconnecting where info.retryPaused: return L10n.hostPausedBar(host)
        default: return nil
        }
    }

    /// The selected chat is a server's and there is no connection: each of its panes has a bar at the bottom that says so.
    var selectedServerAway: Bool {
        selectedTask.flatMap { project($0.projectId)?.host }.map { remote.hosts[$0]?.state != .connected } ?? false
    }

    /// A new leaf view learns its host and how to reconnect it from its bar.
    func wireHost(_ view: LeafView) {
        guard let host = remoteLeafHost(view.leafId) else { return }
        view.host = host
        view.reconnectText = { [weak self] in self?.hostReconnectText(host) }
        view.onReconnect = { [weak self] in self?.reconnect(host: host) }
    }

    /// Hosts of remote projects, in project order (the `SSH HOSTS` section).
    var sshHosts: [String] {
        var seen = Set<String>()
        return state.projects.compactMap(\.host).filter { seen.insert($0).inserted }
    }

    /// Hosts named in the user's ssh config and the files it includes; none if it can't be read.
    func configHosts() -> [String] {
        sshConfigHosts(path: sshConfigPath)
    }

    /// A host the remote-project sheet connected and no project uses goes again.
    func releaseUnusedHost(_ host: String) {
        if !state.projects.contains(where: { $0.host == host }) { remote.remove(host) }
    }

    @discardableResult func addRemoteProject(host: String, path: String, select: Bool = false) -> UUID {
        var id = UUID()
        if select { projectChoice += 1 }
        perform { s in
            id = s.addRemoteProject(name: (path as NSString).lastPathComponent, host: host, path: path)
            if select { s.selectProject(id) } else { s.showTab(id) }
        }
        Task { await syncProjectStatuslines(host: host) }
        return id
    }

    /// What ⌘Q asks about: agents in a turn (also behind an open request, HD-181), listed subagents, what the last answers left
    /// in the background. Not on a server with tmux: there all of it runs on after quit.
    var quitWork: QuitWork {
        var w = QuitWork()
        for id in Set(statuses.leaves.keys).union(subagents.keys) {
            if let host = remoteLeafHost(id), remote.hosts[host]?.report?.tmux == true { continue }
            let background = backgroundWork(ofLeaf: id)
            w.agents += statuses.status(id).inTurn ? 1 : 0
            w.subagents += subagents[id]?.shown.count ?? 0
            w.commands += background.commands
            w.others += background.others
            w.scheduled += background.scheduled
        }
        return w
    }

    /// As last known, out of sight too: such a host is reconnected in the background.
    func hasWorking(host: String) -> Bool {
        statuses.leaves.contains { $0.value.turnOn && remoteLeafHost($0.key) == host }
            || subagents.contains { $0.value.items.contains { $0.state == .running && !$0.hidden } && remoteLeafHost($0.key) == host }
    }
}
