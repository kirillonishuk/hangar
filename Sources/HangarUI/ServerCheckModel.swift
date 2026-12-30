import ControlServer
import Exec
import Foundation
import Integration
import Observation

/// Follows `$f`'s symlinks (at most 32), as the write does: the backup goes next to the real file.
let remoteResolveLinks = #"""
i=0
while [ -L "$f" ] && [ $i -lt 32 ]; do
  l=$(readlink "$f")
  case $l in /*) f=$l ;; *) f=${f%/*}/$l ;; esac
  i=$((i + 1))
done
"""#

/// The backup of `$f` → `$b`: next to it, or in the folder `$bd` when set (then only the newest `keptBackups` stay).
let remoteBackup = #"""
if [ -n "$bd" ]; then mkdir -p "$bd"; chmod 700 "$bd"; printf '%s' "$f" > "$bd/source"; p="$bd/${f##*/}"; else p=$f; fi
b="$p.hangar-backup-$ts"; k=2
while [ -e "$b" ]; do b="$p.hangar-backup-$ts-$k"; k=$((k + 1)); done
cp -p "$f" "$b"
if [ -n "$bd" ]; then
  set -- "$p".hangar-backup-*
  k=$#
  for x; do [ "$k" -gt \#(keptBackups) ] || break; rm -f "$x"; k=$((k - 1)); done
fi
"""#

/// Writes an integration file on the server from stdin = `<expected bytes><new bytes>`: `$1` path, `$2` length of the
/// expected bytes (`-` = the file must not exist), `$3` timestamp, `$4` backup folder (empty: next to the file).
/// Symlinks are followed (the link stays a link). Exit 3 = the file is not what the plan was made from, 4 = read-only.
/// The old file is copied (`cp -p`) before anything is replaced; the new one goes to a temp file with the old mode and
/// is renamed over it. Prints the backup path. `dd bs=1`: `head -c` may read past its count from a pipe, eating the new bytes.
let remoteFileWriteScript = "set -e\nf=$1; n=$2; ts=$3; bd=${4:-}\n" + remoteResolveLinks + "\n" + #"""
d=${f%/*}
mkdir -p "$d"
[ ! -e "$f" ] || [ -w "$f" ] || exit 4
tmp=$(mktemp "$d/.hangar-XXXXXX")
trap 'rm -f "$tmp" "$tmp.old"' EXIT
if [ "$n" = - ]; then
  [ ! -e "$f" ] || exit 3
  cat > "$tmp"
  [ ! -e "$f" ] || exit 3
else
  dd bs=1 count="$n" of="$tmp.old" 2>/dev/null
  [ -f "$f" ] && cmp -s "$tmp.old" "$f" || exit 3
"""# + "\n" + remoteBackup + "\n" + #"""
  cp -p "$f" "$tmp"
  cat > "$tmp"
  cmp -s "$tmp.old" "$f" || exit 3
  printf '%s\n' "$b"
fi
mv -f "$tmp" "$f"
"""#

/// Removes a file on the server that is still exactly stdin: `$1` path, `$2` its length, `$3` timestamp, `$4` backup
/// folder. Exit 3 = changed, 4 = read-only. Prints the backup path.
let remoteFileRemoveScript = "set -e\nf=$1; n=$2; ts=$3; bd=$4\n" + remoteResolveLinks + "\n" + #"""
[ -w "$f" ] || exit 4
tmp=$(mktemp "${f%/*}/.hangar-XXXXXX")
trap 'rm -f "$tmp"' EXIT
dd bs=1 count="$n" of="$tmp" 2>/dev/null
[ -f "$f" ] && cmp -s "$tmp" "$f" || exit 3
"""# + "\n" + remoteBackup + "\n" + #"""
rm -f "$f"
printf '%s\n' "$b"
"""#

/// «Сервер <host>»: the report of the last check and the install plan (run only after «Установить»); the agents'
/// integrations on the server, once agreed to (HD-111): `applyAgent`. Local ~/.claude / ~/.codex are never touched here.
@MainActor @Observable final class ServerCheckModel {
    enum Phase: Equatable { case checking, ready, installing, failed(String) }

    let host: String
    private(set) var report: ServerReport?
    private(set) var plan: (steps: [InstallStep], manual: [RemoteTool]) = ([], [])
    /// Ticked optional tools (codex): only they join the plan; the shown plan is what «Установить» runs.
    var optional: Set<RemoteTool> = [] {
        didSet { if let report, phase != .installing { plan = installPlan(report, remoteVersion: hangarRemoteVersion, optional: optional) } }
    }
    /// The optional tools the server lacks: the sheet's unticked checkboxes.
    var missingOptional: [RemoteTool] { RemoteTool.optionalInstalls.filter { report?.tools[$0] == nil && report != nil } }
    private(set) var phase: Phase = .checking
    /// The steps the user confirmed with «Установить»; the terminal runs exactly these.
    private(set) var confirmedSteps: [InstallStep] = []
    /// Bumped per install: the sheet makes a fresh terminal for each run.
    private(set) var installRun = 0
    /// The terminal of the last confirmed install (kept after it exits, so its output stays readable).
    private(set) var installSpec: LaunchSpec?

    @ObservationIgnored private let remote: RemoteHosts
    @ObservationIgnored private let run: (InstallStep, Data?) async -> RunResult
    @ObservationIgnored var now: () -> Date = Date.init

    init(host: String, remote: RemoteHosts, run: @escaping (InstallStep, Data?) async -> RunResult) {
        self.host = host
        self.remote = remote
        self.run = run
    }

    /// Non-terminal steps and file writes: `sshWrite` over the host's master, `data` on stdin.
    static func sshRun(remote: RemoteHosts, host: String) -> (InstallStep, Data?) async -> RunResult {
        { [weak remote] step, data in
            await remote?.write(host, script: step.command, args: [], input: data ?? Data())
                ?? RunResult(status: -1, stdout: "", stderr: RemoteHostError.notConnected(host).description)
        }
    }

    /// `~/.hangar/bin/hangar-remote` on the server: what its hooks call.
    var cli: String? { report.map { $0.home + "/.hangar/bin/hangar-remote" } }

    /// «Проверить сервер»: the check again over the live master, then the integration files.
    func refresh() async {
        phase = .checking
        // Not connected (e.g. no tab of this host shown yet): connecting runs the check itself.
        if remote.hosts[host]?.state == .connected { await remote.recheck(host) } else { await remote.connect(host) }
        await show()
    }

    /// The report of the last check (right after connecting there is no need to check again).
    func show() async {
        guard let info = remote.hosts[host], info.state == .connected, let r = info.report else {
            phase = .failed(hostFailure(host, remote.hosts[host]).text)
            return
        }
        report = r
        plan = installPlan(r, remoteVersion: hangarRemoteVersion, optional: optional)
        phase = .ready
    }

    /// The install terminal's command: `terminalScript(confirmed or current steps)` through `ssh -t`.
    func terminalSpec() -> LaunchSpec? {
        guard let target = remote.target(host) else { return nil }
        let steps = phase == .installing ? confirmedSteps : plan.steps
        return installTerminalSpec(target: target, steps: steps)
    }

    /// Why no agent statuses arrive from the server; empty — they do.
    var statusProblems: [String] {
        guard let info = remote.hosts[host], let r = info.report else { return [] }
        return (r.socketClient == nil ? [L10n.noStatusClient] : [])
            + (info.socket == .late ? [L10n.forwardLate] : info.socket == .refused ? [L10n.forwardFailed] : [])
            + (info.hooksMissing ? [L10n.serverHooksMissing] : [])
    }

    /// «Установить»: the shown steps are confirmed. With nothing for a terminal the writes run at once.
    func startInstall() {
        guard phase == .ready, !plan.steps.isEmpty else { return }
        confirmedSteps = plan.steps
        installRun += 1
        phase = .installing
        guard confirmedSteps.contains(where: \.inTerminal) else {
            installSpec = nil
            Task { await installFinished(code: 0) }
            return
        }
        installSpec = terminalSpec()
    }

    /// The terminal exited: on success the confirmed `hangar-remote` goes over stdin; then the check again.
    func installFinished(code: Int32) async {
        guard phase == .installing else { return }
        guard code == 0 else {
            phase = .failed(L10n.installFailed(code))
            return
        }
        for step in confirmedSteps where !step.inTerminal {
            let r = await run(step, Data(hangarRemoteScript.utf8))
            guard r.status == 0 else {
                phase = .failed(lastLine(r.stderr) ?? L10n.exitStatus(r.status))
                return
            }
        }
        await refresh()
    }

    // MARK: Integrations

    private func integrationPath(_ agent: MCPAgent) -> String? {
        report.map { agent == .claude ? $0.claudeDir + "/settings.json" : $0.codexHome + "/config.toml" }
    }

    /// An older Hangar's entries are in the server's Claude settings or Codex config (HD-111: such a host joins silently).
    /// An unreadable file counts as none: the host's sheet then asks.
    func hasHangarIntegration() async -> Bool {
        if report == nil { report = remote.hosts[host]?.report }
        for agent in [MCPAgent.claude, .codex] {
            guard let path = integrationPath(agent), let text = try? await read(path) else { continue }
            if agent == .claude ? claudeState(text, cli: "") != .notInstalled : codexState(text, cli: "") != .notInstalled { return true }
        }
        return false
    }

    /// `hangar-remote` (what the hooks call) when the server has none: the install's own upload step, nothing else.
    /// False when the server still has none afterwards (the upload failed): then nothing may point at it.
    func ensureRemoteScript() async -> Bool {
        if report == nil { report = remote.hosts[host]?.report }
        guard let r = report else { return false }
        guard r.remoteVersion == nil else { return true }
        guard let step = installPlan(r, remoteVersion: hangarRemoteVersion, optional: []).steps.first(where: { !$0.inTerminal }) else { return false }
        let w = await run(step, Data(hangarRemoteScript.utf8))
        guard w.status == 0 else {
            uiLog.error("hangar-remote install on \(self.host, privacy: .public) failed: \(w.status) \(lastLine(w.stderr) ?? "", privacy: .public)")
            return false
        }
        uiLog.info("hangar-remote installed on \(self.host, privacy: .public)")
        await remote.recheck(host)
        report = remote.hosts[host]?.report ?? report
        return report?.remoteVersion != nil
    }

    /// The new text of the agent's file on the server for these functions; nil = nothing to change.
    private func updated(_ agent: MCPAgent, _ original: String?, hooks: Bool, statusline: Bool) async throws -> String? {
        guard let cli else { return nil }
        let version = agent == .claude && hooks ? await serverClaudeVersion() : nil
        return switch agent {
        case .claude: try claudeApply(original, cli: cli, version: version, hooks: hooks, statusline: statusline, ours: remoteOwnership(cli: cli))
        case .codex: try codexApply(original, cli: cli, notify: hooks, ours: remoteOwnership(cli: cli))
        }
    }

    /// How long the server's claude may take to name its version; tests raise it.
    @ObservationIgnored var versionTimeout: Duration = .seconds(10)

    /// The server's claude as it is now (it updates itself; the report may be hours old). nil also while the script there
    /// is older than this Hangar's: it would drop the new hooks (HD-181).
    private func serverClaudeVersion() async -> String? {
        guard let r = report, let tool = r.tools[.claude], !r.remoteOutdated(current: hangarRemoteVersion) else { return nil }
        let runner = remote.runner(host)
        return await answer(within: versionTimeout) {
            let out = try? await runner.run([tool.path, "--version"], "")
            return out?.status == 0 ? out.flatMap { claudeVersion($0.stdout) } : nil
        }
    }

    /// The agent's file on the server brought to these functions (HD-096, HD-111): the same `cat` read and checked write as
    /// every server file (backup next to it, refused if it changed). No agent there → `.noAgent`, nothing written.
    func applyAgent(_ agent: MCPAgent, hooks: Bool, statusline: Bool) async -> MachineMark {
        if report == nil { report = remote.hosts[host]?.report }
        guard let r = report, cli != nil, let path = integrationPath(agent) else { return .failed(L10n.hostDisconnected) }
        guard r.tools[agent == .claude ? .claude : .codex] != nil else { return .noAgent }
        do {
            let original = try await read(path)
            guard let text = try await updated(agent, original, hooks: hooks, statusline: statusline) else { return .done(changed: nil, backup: nil) }
            let w = await write(path, original: original, updated: text)
            guard w.status == 0 else {
                uiLog.error("\(agent.rawValue, privacy: .public) integration on \(self.host, privacy: .public) failed: \(w.status)")
                return .failed(remoteWriteError(w))
            }
            let backup = lastLine(w.stdout)
            uiLog.info("\(agent.rawValue, privacy: .public) integration on \(self.host, privacy: .public), backup \(backup ?? "-", privacy: .public)")
            return .done(changed: now(), backup: backup.map { host + ":" + $0 })
        } catch {
            uiLog.error("\(agent.rawValue, privacy: .public) integration on \(self.host, privacy: .public): \(String(describing: error), privacy: .public)")
            return .failed((error as? RemoteFileError)?.message ?? IntegrationModel.describe(error))
        }
    }

    /// «Что изменится» of the host's sheet: the diff `applyAgent` would write.
    func preview(_ agent: MCPAgent, hooks: Bool, statusline: Bool) async -> PlannedChange? {
        if report == nil { report = remote.hosts[host]?.report }
        guard let r = report, r.tools[agent == .claude ? .claude : .codex] != nil, let path = integrationPath(agent) else { return nil }
        do {
            let original = try await read(path)
            guard let text = try await updated(agent, original, hooks: hooks, statusline: statusline) else { return nil }
            return PlannedChange(path: host + ":" + path, diff: collapsed(lineDiff(original ?? "", text)))
        } catch {
            return nil
        }
    }

    /// `cat` on the server; a missing file is nil (not an error). `test -e`, not cat's (localized) message, says so.
    private func read(_ path: String) async throws -> String? {
        let r = try await remote.runner(host).run(["/bin/sh", "-c", #"[ -e "$1" ] || exit 66; exec cat -- "$1""#, "sh", path], "")
        if r.status == 0 { return r.stdout }
        if r.status == 66 { return nil }
        throw RemoteFileError(message: lastLine(r.stderr) ?? L10n.exitStatus(r.status))
    }

    private struct RemoteFileError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    private var timestamp: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: now())
    }

    /// `remoteFileWriteScript`: backup next to the file (or in `backupDir`), refuses (exit 3) if it is not `original` any more.
    private func write(_ path: String, original: String?, updated: String, backupDir: String? = nil) async -> RunResult {
        let old = original.map { Data($0.utf8) }
        let args = [path, old.map { String($0.count) } ?? "-", timestamp, backupDir ?? ""]
        return await remote.write(host, script: remoteFileWriteScript, args: args, input: (old ?? Data()) + Data(updated.utf8))
    }

    /// `remoteFileRemoveScript`: the file goes only if it is still `original`.
    private func remove(_ path: String, original: String, backupDir: String) async -> RunResult {
        let old = Data(original.utf8)
        return await remote.write(host, script: remoteFileRemoveScript, args: [path, String(old.count), timestamp, backupDir], input: old)
    }

    private func remoteWriteError(_ r: RunResult) -> String {
        switch r.status {
        case 3: L10n.fileChanged
        case 4: L10n.fileReadOnly
        default: L10n.integrationWriteFailed(lastLine(r.stderr) ?? L10n.exitStatus(r.status))
        }
    }

    /// On connect (R7, HD-096): an installed but older `hangar-remote` is Hangar's own file and is replaced by this one through
    /// the same checked write (backup, `cmp`, mode kept). Never installed, current or newer → untouched; then the check again.
    func autoUpgradeRemoteScript() async -> Bool {
        guard let r = remote.hosts[host]?.report, let v = r.remoteVersion, v < hangarRemoteVersion else { return false }
        let path = r.home + "/.hangar/bin/hangar-remote"
        do {
            guard let original = try await read(path) else { return false }
            let w = await write(path, original: original, updated: hangarRemoteScript)
            guard w.status == 0 else {
                uiLog.error("hangar-remote upgrade on \(self.host, privacy: .public) failed: \(w.status) \(lastLine(w.stderr) ?? "", privacy: .public)")
                return false
            }
            uiLog.info("hangar-remote upgraded on \(self.host, privacy: .public), backup \(lastLine(w.stdout) ?? "", privacy: .public)")
            await remote.recheck(host)
            report = remote.hosts[host]?.report ?? report
            return true
        } catch {
            uiLog.error("hangar-remote upgrade on \(self.host, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Hangar's line in the host's projects (HD-105) through the same reads and checked writes as «Применить»; backups in
    /// the server's `~/.hangar/backups`, never in the repo. The CLI is the one the server's Claude settings use for their
    /// status line (none → only Hangar's overrides are taken back). `hangar` is asked per folder: the choice may change meanwhile.
    func syncProjectStatuslines(_ dirs: [StatuslineDir], hangar: @escaping () -> Bool) async -> [StatuslineNote] {
        if report == nil { report = remote.hosts[host]?.report }
        guard let path = integrationPath(.claude), let home = report?.home else { return [] }
        let backups = home + "/.hangar/backups"
        let cli = (try? await read(path)).flatMap(hangarStatuslineCLI)
        var notes: [StatuslineNote] = []
        for dir in dirs {
            let note = await syncStatuslineDir(
                dir, host: host, cli: cli, hangar: hangar,
                read: { try await self.read($0) },
                change: { path, original, change in
                    let r: RunResult
                    switch change {
                    case .write(let text): r = await self.write(path, original: original, updated: text, backupDir: backupFolder(root: backups, for: path))
                    case .remove: r = await self.remove(path, original: original ?? "", backupDir: backupFolder(root: backups, for: path))
                    }
                    guard r.status == 0 else { throw RemoteFileError(message: self.remoteWriteError(r)) }
                    uiLog.info("statusline override \(self.host, privacy: .public):\(path, privacy: .public), backup \(lastLine(r.stdout) ?? "-", privacy: .public)")
                },
                ignored: { dir in
                    guard let r = try? await self.remote.runner(self.host).run(["git", "-C", dir, "check-ignore", "-q", ".claude/settings.local.json"], dir),
                          r.status == 0 || r.status == 1 else { return nil }
                    return r.status == 0
                })
            if let note { notes.append(note) }
        }
        return notes
    }
}

/// Last non-empty line (server output can carry rc-file noise before the real message).
func lastLine(_ text: String) -> String? {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }.map { String($0.prefix(300)) }
}

/// Why a host is not connected, for a sheet or a tooltip; `mono`: ssh's own text.
@MainActor func hostFailure(_ host: String, _ info: HostInfo?) -> (text: String, mono: Bool) {
    guard let info else { return (L10n.hostDisconnected, false) }
    if info.authFailed { return (L10n.sshAuthFailed(host), false) }
    if info.loginTimedOut { return (L10n.sshLoginTimedOut, false) }
    if let shell = info.unsupportedShell { return (L10n.unsupportedShell(shell), false) }
    if case let .unreachable(message) = info.state { return (message, true) }
    return (hostStatusLabel(info), false)
}

/// The host row's state in the sidebar. A paused retry (no timer) reads as plain «offline», not as work going on.
@MainActor func hostStatusLabel(_ info: HostInfo?) -> String {
    switch info?.state ?? .disconnected {
    case .connected: L10n.hostConnected
    case .connecting: L10n.hostConnecting
    case .reconnecting: info?.retryPaused == true ? L10n.hostPaused : L10n.hostReconnecting
    case .unreachable: L10n.hostUnreachable
    case .disconnected: L10n.hostDisconnected
    }
}
