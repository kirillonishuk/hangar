import AgentStatus
import Foundation
import Workspace

public struct LaunchSpec: Equatable, Sendable {
    public var command: String
    public var cwd: String
    public var env: [String: String]
}

public enum LaunchError: Error, Equatable {
    case missingCwd(String)
    /// A remote project's host has no live master yet; the leaf waits for `onConnected`.
    case notConnected(host: String)
    /// An agent tab waits for the answer to «Подключить Hangar к …?» (HD-111): its hooks must be in place before it starts.
    case awaitingConsent
    /// The leaf waits for work before it starts (a relinked chat's conversation copy, HD-122); started again when done.
    case preparing
    /// A project action's tab that was not asked to run (restored, or stopped for good, HD-133): ↩ runs it.
    case actionNotStarted
    /// The folder the tab's conversation should be in could not be read (HD-192): ↩ tries again, then starts a new one.
    case conversationsUnreadable(String)
    /// Claude could not resume it, and Hangar doesn't know where Claude's folder is; ↩ looks again, then starts a new one.
    case conversationNotResumed
    /// The conversation is on its way to the Trash with another chat, or back; ↩ tries again.
    case conversationMoving
}

/// Command a terminal tab is started with. Ghostty runs it via /usr/bin/login (exit code always 0),
/// so the command is wrapped to emit OSC 133 C/D with the real exit code (decisions HD-026, HD-027).
/// `-l -i` is needed so PATH matches the user's terminal (~/.local/bin is set in ~/.zshrc).
/// `hookCLI`: this app's `hangar`, for the hooks every claude tab gets on its command line (HD-119); nil — none.
/// `open`: Hangar's own `open` for the tab's PATH (HD-176).
public func launchSpec(for leaf: Leaf, tabId: UUID, config: HangarConfig, socketPath: String,
                       userShell: String, restoring: Bool, initialPrompt: String?, port: Int? = nil,
                       hookCLI: String? = nil, open: OpenShim? = nil) throws -> LaunchSpec {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: leaf.cwd, isDirectory: &isDir), isDir.boolValue else {
        throw LaunchError.missingCwd(leaf.cwd)
    }
    let isZsh = (userShell as NSString).lastPathComponent == "zsh"
    let userShellQuoted = (isZsh ? ghosttyZshIntegration + (open?.zshPrefix ?? "") : "") + shellQuote(userShell)
    let shell = shellQuote(posixShell(userShell))
    let inner = agentCommand(for: leaf, agent: { config.agentCommands[$0] ?? $0.rawValue },
                             shell: userShellQuoted, restoring: restoring, initialPrompt: initialPrompt,
                             hookCLI: hookCLI.map(shellQuote))
    // An empty OSC 7 drops Ghostty's idea of the folder: it would itself resolve a clicked relative path against the tab's
    // start folder, while the agent may have moved on (HD-173). A shell keeps it: its own OSC 7 follows `cd`.
    let forgetPwd = leaf.kind == .claude || leaf.kind == .codex ? #"printf "\e]7;\a"; "# : ""
    let script = (open == nil ? "" : OpenShim.exportPath) + forgetPwd + inner + #"; c=$?; printf "\e]133;C\a\e]133;D;%d\a" $c; exit $c"# + leafMark(leaf.id)
    var env = ["HANGAR_TAB_ID": tabId.uuidString, "HANGAR_LEAF_ID": leaf.id.uuidString, "HANGAR_SOCKET": socketPath]
    env["HANGAR_OPEN_DIR"] = open?.bin
    env["HANGAR_PORT"] = port.map(String.init)  // the task's port (HD-060)
    return LaunchSpec(command: "\(shell) -l -i -c \(shellQuote(script))", cwd: leaf.cwd, env: env)
}

/// The account's login shell (what Ghostty.app and login(1) use); `$SHELL` is only the launching process's (HD-071).
/// A shell that is not there (a Homebrew fish/bash since uninstalled, an Intel prefix after migration) is skipped,
/// else every tab would fail to start.
public func resolveUserShell(passwd: String?, env: String?,
                             isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String {
    if let passwd, !passwd.isEmpty, isExecutable(passwd) { return passwd }
    if let env, !env.isEmpty, isExecutable(env) { return env }
    return "/bin/zsh"
}

/// zsh prefix for the tab's interactive shell: Ghostty injects its integration (ZDOTDIR) only into the outer `-c` zsh,
/// whose .zshenv then restores ZDOTDIR; `_ghostty_state` there means it was injected (not `shell-integration = none`).
public let ghosttyZshIntegration = #"(( ${+_ghostty_state} )) && { [[ -n ${ZDOTDIR+x} ]] && export GHOSTTY_ZSH_ZDOTDIR="$ZDOTDIR"; export ZDOTDIR="$GHOSTTY_RESOURCES_DIR/shell-integration/zsh"; }; "#

/// Shell for `-l -i -c` wrappers.
// shortcut: non-POSIX shells get the zsh wrapper; agents then see zsh's PATH, change if a fish user hits it
public func posixShell(_ userShell: String) -> String {
    let posix: Set<String> = ["zsh", "bash", "sh"]
    return posix.contains((userShell as NSString).lastPathComponent) ? userShell : "/bin/zsh"
}

/// What the tab runs inside its shell, for local and remote launches alike; `agent` names the CLI per kind
/// (locally `[agents]` from the config, on a server the bare name).
/// A conversation is only ever resumed by its own id, never by recency (`--continue` / `resume --last` took the folder's
/// latest chat, another tab's or terminal's, HD-119). A new claude conversation starts under the leaf's id (`--session-id`,
/// given by the caller); a conversation never written (nothing was said: no transcript) starts under that same id instead.
/// `hookCLI`: a shell word for `hangar` / `hangar-remote`; claude then gets Hangar's own hooks via `--settings`.
public func agentCommand(for leaf: Leaf, agent: (LeafKind) -> String, shell: String,
                         restoring: Bool, initialPrompt: String?, hookCLI: String? = nil,
                         transcriptCheck: (loginShell: String, note: String)? = nil) -> String {
    // state.json is editable: an id that is not valid never reaches argv.
    let id = validSessionId(leaf.agentSessionId)
    switch leaf.kind {
    case .shell:
        // A new worktree's setup script (HD-058) is the tab's whole run: its code ends the tab (0 closes it, HD-127). Its own
        // shell, so an `exit` in it still reaches the exit-code wrapper; `-i` keeps the user's functions and aliases.
        guard let script = initialPrompt, !script.isEmpty else { return "\(shell) -l -i" }
        return "\(shell) -i -c \(shellQuote(script))"
    case .editor, .choose, .browser:
        // The editor is Monaco (HD-081), a page is a web view (HD-176) and a chooser runs nothing; none launches a terminal, a shell if one ever does.
        return "\(shell) -l -i"
    case .claude:
        let claude = agent(.claude) + (hookCLI.map { " --settings " + shellQuote(tabAgentSettings(hookCLI: $0)) } ?? "")
        let uuid = id.flatMap { UUID(uuidString: $0) == nil ? nil : $0 }
        if restoring, let id {
            // On this Mac the caller has already chosen by the transcript (`transcriptChoice`). On a server the choice is
            // made there, before the start, so a resumed chat that ends with an error is never followed by another start;
            // `sh -c` keeps it POSIX under fish, claude itself runs in the login shell (aliases, functions).
            guard let uuid, let check = transcriptCheck else { return "\(claude) --resume \(shellQuote(id))" }
            let spare = UUID().uuidString.lowercased()
            return "sh -c \(shellQuote(resumeOrStartScript)) sh \(uuid) \(spare) \(shellQuote(check.note)) \(check.loginShell) \(shellQuote(claude))"
        }
        return withPrompt(claude + (uuid.map { " --session-id \($0)" } ?? ""), initialPrompt)
    case .codex:
        if restoring, let id { return "\(agent(.codex)) resume \(shellQuote(id))" }
        return withPrompt(agent(.codex), initialPrompt)
    }
}

/// `--settings` JSON with the hooks Hangar's control of a tab relies on (HD-119): the conversation id, from the tab's own agent
/// only (`$PPID` of the hook's shell is that claude; a nested `claude -p` never gets these). They only track the conversation:
/// the installed hooks (if any) still drive the status. A missing CLI (app moved, no `hangar-remote`) is a silent no-op.
/// `--tab-agent` marks them: with `CLAUDE_CODE_SHELL_PREFIX` each hook's `$PPID` is another wrapper process.
public func tabAgentSettings(hookCLI: String) -> String {
    func hook(_ kind: HookKind) -> [String: Any] {
        ["hooks": [["type": "command", "command": "h=\(hookCLI); [ -x \"$h\" ] && \"$h\" event \(kind.rawValue) --tab-agent --agent-pid \"$PPID\"; exit 0"]]]
    }
    let root: [String: Any] = ["hooks": ["SessionStart": [hook(.sessionStart)], "UserPromptSubmit": [hook(.prompt)]]]
    let data = (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

/// Where a claude conversation stands on this Mac (HD-119): `resume` — its transcript was recorded in `cwd`; `start` — none
/// (nothing was said, or claude deleted it), start it under its id; `foreign` — recorded in another folder, so claude would
/// never find it from here; `unreadable` — not found, but this folder could not be read. `own`: claude would resume it from
/// there (`projects` itself or the cwd's folder); another one could only make it `foreign`.
public enum TranscriptChoice: Equatable, Sendable { case resume, start, foreign, unreadable(String, own: Bool) }

/// The transcript is `<configDir>/projects/*/<id>.jsonl` — first the folder claude names after `cwd` (a copy made for a
/// moved worktree, HD-122, wins over the original elsewhere), then any; its folder is the first `cwd` among its first lines
/// (JSON, so escaped paths compare right). No `cwd` in them → this folder.
public func transcriptChoice(id: String, cwd: String, configDir: URL) -> TranscriptChoice {
    let projects = configDir.appendingPathComponent("projects")
    let own = [cwd, URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path].compactMap(claudeProjectFolder)
    var unreadable: [URL] = []
    func there(_ path: String, in folder: URL) -> Bool {
        var st = stat()
        if stat(path, &st) == 0 { return true }
        if errno != ENOENT, errno != ENOTDIR { unreadable.append(folder) }
        return false
    }
    var names: [String] = []
    if there(projects.path, in: projects) {
        do { names = try FileManager.default.contentsOfDirectory(atPath: projects.path) } catch { unreadable.append(projects) }
    }
    guard let file = (own + names).lazy.map({ projects.appendingPathComponent($0).appendingPathComponent(id + ".jsonl") })
        .first(where: { there($0.path, in: $0.deletingLastPathComponent()) }) else {
        // A long path's folder name is not known: then any may be its own.
        let mine = unreadable.first { $0 == projects || own.isEmpty || own.contains($0.lastPathComponent) }
        return (mine ?? unreadable.first).map { .unreadable($0.path, own: mine != nil) } ?? .start
    }
    guard let handle = try? FileHandle(forReadingFrom: file) else { return .resume }
    defer { try? handle.close() }
    func real(_ p: String) -> String { URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path }
    guard let recorded = firstRecordedCwd((try? handle.read(upToCount: 1_048_576)) ?? Data()) else { return .resume }
    return recorded == cwd || real(recorded) == real(cwd) ? .resume : .foreign
}

/// `$1` id, `$2` a spare id, `$3` note, `$4` login shell (empty → /bin/sh), `$5` the claude command. The id's transcript (this
/// folder's project folder first, then any: ids are unique) recorded in this folder → `--resume`; none (nothing was said) → a new conversation under that id;
/// recorded elsewhere (claude would not find it from here, every time) → the note and a new conversation under the spare id,
/// which the tab's own SessionStart hook then stores.
let resumeOrStartScript = ##"""
id=$1 spare=$2 note=$3 sh=${4:-/bin/sh} c=$5
p=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects
enc() { printf '%s' "$1" | sed 's/[^a-zA-Z0-9]/-/g'; }
for f in "$p/$(enc "$PWD")/$id.jsonl" "$p/$(enc "$(pwd -P)")/$id.jsonl" "$p"/*/"$id".jsonl; do
  [ -e "$f" ] || continue
  if command -v python3 >/dev/null 2>&1 && ! python3 -I -c '
import json, os, sys
try:
    here = {os.getcwd(), os.path.realpath(os.getcwd()), os.environ.get("PWD")}
    with open(sys.argv[1], "rb") as f:
        for n, line in enumerate(f):
            if n >= 200: break
            try: cwd = json.loads(line).get("cwd")
            except Exception: continue
            if isinstance(cwd, str): sys.exit(0 if cwd in here or os.path.realpath(cwd) in here else 1)
except SystemExit: raise
except Exception: pass
' "$f"; then
    [ -z "$note" ] || printf '%s\n' "$note"
    exec "$sh" -l -i -c "$c --session-id $spare"
  fi
  exec "$sh" -l -i -c "$c --resume $id"
done
exec "$sh" -l -i -c "$c --session-id $id"
"""##

/// The hooks' CLI on a server (`hangar-remote`, installed by the server check).
public let remoteHookCLI = #""$HOME/.hangar/bin/hangar-remote""#

private func withPrompt(_ cmd: String, _ prompt: String?) -> String {
    guard let prompt, !prompt.isEmpty else { return cmd }
    // A leading space keeps agent CLIs from parsing a prompt like "--help" as a flag.
    return "\(cmd) \(shellQuote(prompt.hasPrefix("-") ? " " + prompt : prompt))"
}

/// What a launch passes to `launchSpec`; computed anew for every launch, never reused (decision HD-041).
public struct LaunchMode: Equatable, Sendable {
    public var restoring: Bool
    public var initialPrompt: String?
    /// A restored agent tab had no conversation id (saved before HD-119): it starts anew and says so.
    public var unlinked: Bool
    /// The tab's conversation is not on disk any more: a new one was begun, and the tab says so (HD-192).
    public var lost: LostConversation?
    /// How the run ended: something was typed into it, or it lasted. Then claude did run, whether or not its hooks told of it.
    public var used = false
    public init(restoring: Bool, initialPrompt: String?, unlinked: Bool = false) {
        self.restoring = restoring
        self.initialPrompt = initialPrompt
        self.unlinked = unlinked
    }
}

/// `spoken`: something was said in it; `unknown`: a chat from before HD-192, where maybe nothing was.
public enum LostConversation: Equatable, Sendable {
    case spoken, unknown
    /// Not found, and this folder can't be read.
    case unreadable(String)
    /// Claude itself did not find it.
    case notResumed
}

public enum LaunchContext: Equatable, Sendable {
    /// New task or tab; the prompt goes only into this first launch.
    case created(prompt: String?)
    /// From state.json at startup, an unarchived task or an opened conversation: resumes by the leaf's id.
    case restored
    /// ↩ after `conversationsUnreadable`: resumes if the folder can be read by now, else a new conversation starts.
    case retryOrNew
    /// ↩ or wake retry; `exitCode` nil = the surface never started (nothing ran).
    case relaunch(previous: LaunchMode, exitCode: Int32?)
    /// A remote tab whose session outlived its client (connection lost, detach): the session is attached again;
    /// if it is gone, agents resume instead of starting over.
    case reattach(previous: LaunchMode)
}

/// Relaunch never re-sends the prompt; a failed codex resume starts fresh (else "No conversation found" loops),
/// any other exit (and every claude exit) resumes the conversation.
public func launchMode(for leaf: Leaf, _ context: LaunchContext) -> LaunchMode {
    switch context {
    case .created(let prompt): return LaunchMode(restoring: false, initialPrompt: prompt)
    case .restored, .retryOrNew: return LaunchMode(restoring: true, initialPrompt: nil)
    case .relaunch(let previous, nil): return previous
    case .reattach(let previous):
        return LaunchMode(restoring: leaf.kind == .claude || leaf.kind == .codex || previous.restoring, initialPrompt: nil)
    case .relaunch(let previous, let code?):
        // A claude resume never fails for a missing chat (the command starts it instead): any exit resumes the same id.
        let resumeFailed = leaf.kind == .codex && previous.restoring && code != 0
        return LaunchMode(restoring: !resumeFailed, initialPrompt: nil)
    }
}

/// Markers of an enclosing Claude Code / Codex session (app started from an agent's terminal): tabs inheriting them
/// would make agents think they run nested or sandboxed. Config locations (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`) stay.
public func inheritedAgentEnvToScrub(_ env: [String: String]) -> [String] {
    env.keys.filter { $0 == "CLAUDECODE" || $0.hasPrefix("CLAUDE_CODE_") || $0.hasPrefix("CODEX_SANDBOX") }
}
