import Foundation

/// `hangar projects|sessions|tabs …` (decision HD-045, HD-073): argv → one `ControlCall`; output text is English.
public enum CLIParse: Equatable, Sendable {
    case call(ControlCall, json: Bool)
    case usage(String)
    case confirmRequired(String)
}

public let cliUsage = """
usage:
  hangar projects list [--json]
  hangar projects add <path> [--host H] [--json]   (with --host: a path on the server, quote ~ so the local shell keeps it)
  hangar sessions list [--project P] [--git] [--json]   (--git: +added −removed lines and files vs the base, dirty, ↑ahead ↓behind)
  hangar sessions create --project P --name N [--worktree [--base B] [--branch NAME]] [--prompt TEXT] [--json]
    (--worktree: a separate copy named worktree-N, on a new branch of that name; --branch: another new branch, or an existing one as it is)
  hangar sessions archive --session S --yes [--force] [--json]   (a worktree is removed after 2 minutes, its branch stays unless Hangar made and named it and nothing was done on it; --force: even if files are lost, or an agent or a program in a terminal stops, but never unsaved text or a locked worktree)
  hangar sessions spawn --name N --prompt TEXT [--agent claude|codex] [--worktree [--base B] [--branch NAME]] [--parent S] [--json]
    (a sub-session of the calling chat, from HANGAR_LEAF_ID, or of --parent, shown under it in the sidebar; works in the
    parent's folder, --worktree: in a new worktree; nothing reaches the parent, the user is notified when it finishes)
  hangar sessions wait [S…] [--timeout SECONDS] [--parent S] [--json]   (until sub-sessions are done / need input / failed;
    default: all open sub-sessions of the calling chat; prints still-running on timeout, default \(ControlMethod.waitDefaultSeconds) s)
  hangar sessions note [TEXT…] [--session S] [--json]   (a short progress note on the calling chat, from HANGAR_LEAF_ID,
    or on S; one line, up to \(ControlMethod.maxNoteChars) characters; "" clears it)
  hangar sessions restore --session S [--json]   (an archived session; re-creates its worktree from its branch, and an unused branch that was removed from its recorded commit)
  hangar tabs open --session S --kind claude|codex|editor|shell [--prompt TEXT] [--json]
  hangar tabs send --tab T [TEXT…] [--key K]… [--enter] [--wait] [--json]   (keys: \(SendKey.allCases.map(\.rawValue).joined(separator: ", ")))
  hangar tabs read --tab T [--lines N] [--json]
  hangar tabs wait --tab T [--for idle|waiting|any] [--next] [--timeout SECONDS] [--json]   (until the tab's agent ends its
    turn or asks for input; --next: only the next turn end, after tabs send; prints still-running on timeout, default \(ControlMethod.waitDefaultSeconds) s)
  hangar actions list [--session S] [--json]   (the session's project actions; default: the calling chat)
  hangar actions run --name N [--session S] [--json]   (runs it in its own tab; a running copy is restarted unless the action opens a new tab)
  hangar ssh <host> [--json]   (opens a plain ssh shell tab in the app: no project, no tmux)
  hangar link session|tab|project|host|sessions <ref> [--json]   (prints a hangar:// link; opening it only shows, nothing runs;
    host: an SSH HOSTS name; sessions: the «Sessions» view of project <ref>)
  (S: a session id, a unique id prefix or a name; T: a tab id, a leaf id or a session's drawer leaf id from `sessions list`, or a unique prefix)
  (--json keeps the keys "tasks" and "task" for compatibility; `tasks …` and `--task` still work as aliases)
  hangar doctor [--json]   (read-only health report; exit 1 when a check fails)
  hangar mcp [--read-only]   (MCP server over stdio; --read-only: only projects_list, sessions_list, tabs_read, doctor, sessions_wait,
    actions_list, tabs_wait)
  hangar event <kind> [--session ID]
  hangar statusline [--then <command>]
"""

private struct Grammar {
    var values: Set<String> = []
    var flags: Set<String> = []
    /// Value flags that may repeat; only `tabs send --key`, collected into `keys`.
    var repeated: Set<String> = []
    var positionals: ClosedRange<Int> = 0...0
}

private func grammar(_ command: String) -> Grammar? {
    switch command {
    case "projects list": Grammar()
    case "projects add": Grammar(values: ["--host"], positionals: 1...1)
    case "sessions list": Grammar(values: ["--project"], flags: ["--git"])
    case "sessions restore": Grammar(values: ["--session"])
    case "sessions create": Grammar(values: ["--project", "--name", "--base", "--branch", "--prompt"], flags: ["--worktree"])
    case "sessions archive": Grammar(values: ["--session"], flags: ["--yes", "--force"])
    case "sessions spawn": Grammar(values: ["--name", "--prompt", "--agent", "--base", "--branch", "--parent"], flags: ["--worktree"])
    case "sessions wait": Grammar(values: ["--timeout", "--parent"], positionals: 0...16)
    case "sessions note": Grammar(values: ["--session"], positionals: 0...Int.max)
    case "tabs open": Grammar(values: ["--session", "--kind", "--prompt"])
    case "tabs send": Grammar(values: ["--tab"], flags: ["--enter", "--wait"], repeated: ["--key"], positionals: 0...Int.max)
    case "tabs read": Grammar(values: ["--tab", "--lines"])
    case "tabs wait": Grammar(values: ["--tab", "--for", "--timeout"], flags: ["--next"])
    case "ssh": Grammar(positionals: 1...1)
    case "actions list": Grammar(values: ["--session"])
    case "actions run": Grammar(values: ["--session", "--name"])
    case "link session", "link tab", "link project", "link host", "link sessions": Grammar(positionals: 1...1)
    default: nil
    }
}

/// Silent aliases from before the rename to sessions (HD-073), so existing scripts keep working.
private func canonicalCommand(_ args: [String]) -> [String] {
    var a = args
    if a.first == "tasks" { a[0] = "sessions" }
    if a.first == "link", a.count > 1, a[1] == "task" { a[1] = "session" }
    return a
}

private func canonicalFlag(_ flag: String) -> String { flag == "--task" ? "--session" : flag }

/// `ssh` is the one single-word command; the rest are `<noun> <verb>`.
private func commandWords(_ args: [String]) -> Int { args.first == "ssh" ? 1 : 2 }

/// `callerLeaf`: `HANGAR_LEAF_ID` of the terminal the CLI runs in, the default parent of `sessions spawn|wait` and the
/// default session of `sessions note`.
public func parseCLI(_ args: [String], cwd: String, callerLeaf: String? = nil) -> CLIParse {
    let args = canonicalCommand(args)
    let n = commandWords(args)
    let command = args.prefix(n).joined(separator: " ")
    guard args.count >= n, let g = grammar(command) else {
        return .usage("unknown command \"\(command)\"")
    }
    var values: [String: String] = [:], flags: Set<String> = [], keys: [SendKey] = [], words: [String] = []
    var json = false, rest = args.dropFirst(n)[...], flagsEnded = false
    while let a = rest.popFirst() {
        if flagsEnded || !a.hasPrefix("--") { words.append(a); continue }
        if a == "--" { flagsEnded = true; continue }
        if a == "--json" { json = true; continue }
        let a = canonicalFlag(a)
        if g.flags.contains(a) { flags.insert(a); continue }
        let isKey = g.repeated.contains(a)
        guard isKey || g.values.contains(a) else { return .usage("unknown flag \"\(a)\"") }
        guard let v = rest.popFirst() else { return .usage("\(a) needs a value") }
        if isKey {
            guard let k = SendKey(rawValue: v) else { return .usage("unknown key \"\(v)\"") }
            keys.append(k)
            continue
        }
        guard values[a] == nil else { return .usage("\(a) given twice") }
        values[a] = v
    }
    guard g.positionals.contains(words.count) else {
        return .usage(words.isEmpty ? "missing argument" : "unexpected argument \"\(words.last!)\"")
    }
    func required(_ name: String) -> String? { values["--" + name] }
    let missing = { (name: String) in CLIParse.usage("missing --\(name)") }
    let call: ControlCall
    switch command {
    case "projects list":
        call = .projectsList
    case "projects add":
        guard !words[0].isEmpty else { return .usage("path must not be empty") }
        // A server path is resolved on the server (`~` = its home), never against this Mac's cwd.
        if let host = values["--host"] { return .call(.projectsAdd(path: words[0], host: host), json: json) }
        let path = words[0].hasPrefix("/") ? words[0] : cwd + "/" + words[0]
        call = .projectsAdd(path: URL(fileURLWithPath: path).standardized.path)
    case "sessions list":
        call = .tasksList(project: values["--project"], git: flags.contains("--git"))
    case "sessions restore":
        guard let task = required("session") else { return missing("session") }
        call = .tasksRestore(task: task)
    case "sessions create":
        guard let project = required("project") else { return missing("project") }
        guard let name = required("name") else { return missing("name") }
        let worktree = flags.contains("--worktree")
        if values["--base"] != nil, !worktree { return .usage("--base requires --worktree") }
        if values["--branch"] != nil, !worktree { return .usage("--branch requires --worktree") }
        call = .tasksCreate(project: project, name: name, worktree: worktree, base: values["--base"], branch: values["--branch"], prompt: values["--prompt"])
    case "sessions spawn":
        guard let name = required("name") else { return missing("name") }
        guard let prompt = required("prompt") else { return missing("prompt") }
        var agent: TabKind?
        if let raw = values["--agent"] {
            guard raw == "claude" || raw == "codex" else { return .usage("--agent must be claude or codex") }
            agent = TabKind(rawValue: raw)
        }
        let worktree = flags.contains("--worktree")
        if values["--base"] != nil, !worktree { return .usage("--base requires --worktree") }
        if values["--branch"] != nil, !worktree { return .usage("--branch requires --worktree") }
        guard let parent = values["--parent"] ?? callerLeaf else { return .usage("not inside a Hangar chat: pass --parent") }
        call = .tasksSpawn(parent: parent, name: name, prompt: prompt, agent: agent, worktree: worktree, base: values["--base"], branch: values["--branch"])
    case "sessions wait":
        var timeout = ControlMethod.waitDefaultSeconds
        if let raw = values["--timeout"] {
            guard let n = Int(raw), (1...ControlMethod.waitMaxSeconds).contains(n) else {
                return .usage("--timeout must be an integer in 1...\(ControlMethod.waitMaxSeconds)")
            }
            timeout = n
        }
        let parent = values["--parent"] ?? callerLeaf
        guard !words.isEmpty || parent != nil else { return .usage("not inside a Hangar chat: pass sub-sessions or --parent") }
        call = .tasksWait(sessions: words, parent: parent, timeout: timeout)
    case "sessions note":
        guard !words.isEmpty else { return .usage("missing note (\"\" clears it)") }
        guard let task = values["--session"] ?? callerLeaf else { return .usage("not inside a Hangar chat: pass --session") }
        let note = words.joined(separator: " ")
        guard note.utf8.count <= 1024 else { return .usage("note is too long (max 1024 bytes)") }
        call = .tasksNote(task: task, note: ControlCall.noteText(note))
    case "tabs wait":
        guard let tab = required("tab") else { return missing("tab") }
        var waitFor = TabWaitFor.any
        if let raw = values["--for"] {
            guard let f = TabWaitFor(rawValue: raw) else { return .usage("--for must be one of: idle, waiting, any") }
            waitFor = f
        }
        var timeout = ControlMethod.waitDefaultSeconds
        if let raw = values["--timeout"] {
            guard let n = Int(raw), (1...ControlMethod.waitMaxSeconds).contains(n) else {
                return .usage("--timeout must be an integer in 1...\(ControlMethod.waitMaxSeconds)")
            }
            timeout = n
        }
        call = .tabsWait(tab: tab, for: waitFor, next: flags.contains("--next"), timeout: timeout)
    case "sessions archive":
        guard let task = required("session") else { return missing("session") }
        guard flags.contains("--yes") else { return .confirmRequired("refusing to archive without --yes") }
        call = .tasksArchive(task: task, force: flags.contains("--force"), caller: callerLeaf)
    case "tabs open":
        guard let task = required("session") else { return missing("session") }
        guard let raw = required("kind") else { return missing("kind") }
        guard let kind = TabKind(rawValue: raw) else { return .usage("--kind must be one of: \(TabKind.allCases.map(\.rawValue).joined(separator: ", "))") }
        call = .tabsOpen(task: task, kind: kind, prompt: values["--prompt"])
    case "ssh":
        call = .sshOpen(host: words[0])
    case "actions list":
        guard let task = values["--session"] ?? callerLeaf else { return .usage("not inside a Hangar chat: pass --session") }
        call = .actionsList(task: task)
    case "actions run":
        guard let name = required("name") else { return missing("name") }
        guard let task = values["--session"] ?? callerLeaf else { return .usage("not inside a Hangar chat: pass --session") }
        call = .actionsRun(task: task, name: name)
    case "tabs send":
        guard let tab = required("tab") else { return missing("tab") }
        if flags.contains("--enter") { keys.append(.enter) }
        let text = words.isEmpty ? nil : words.joined(separator: " ")
        guard text != nil || !keys.isEmpty else { return .usage("nothing to send: pass text, --key or --enter") }
        call = .tabsSend(tab: tab, text: text, keys: keys, wait: flags.contains("--wait"))
    case "link session", "link tab", "link project", "link host", "link sessions":
        call = .linksCreate(kind: args[1] == "session" ? .task : LinkKind(rawValue: args[1])!, ref: words[0])
    default:  // tabs read
        guard let tab = required("tab") else { return missing("tab") }
        var lines = ControlCall.defaultLines
        if let raw = values["--lines"] {
            guard let n = Int(raw), (1...5000).contains(n) else { return .usage("--lines must be an integer in 1...5000") }
            lines = n
        }
        call = .tabsRead(tab: tab, lines: lines)
    }
    return .call(call, json: json)
}

/// A worktree create runs `git fetch`/`worktree add`, which can take minutes on a big repo; a remote add connects
/// (ConnectTimeout 10 s) and checks the server (up to 30 s) first.
public func requestTimeout(_ call: ControlCall) -> Double {
    switch call {
    case .tasksCreate: 300
    case .projectsAdd(_, .some): 60
    // git status and `worktree remove` of a big folder (node_modules), possibly over ssh.
    case .tasksArchive: 120
    // Login shell plus `--version` of each agent, ssh hosts' state.
    case .doctor: 30
    case .tabsSend(_, _, _, true): Double(ControlMethod.sendWaitSeconds + 10)
    // `worktree add` of the kept branch (checkout of a big tree), possibly over ssh.
    case .tasksRestore: 120
    // A few git runs per session, possibly over ssh.
    case .tasksList(_, true): 60
    case .tasksSpawn: 300
    case let .tasksWait(_, _, timeout), let .tabsWait(_, _, _, timeout): Double(timeout + 15)
    // A remote session's repository file is read over ssh; a restart waits up to 3 s for the old run to stop.
    case .actionsList, .actionsRun: 30
    default: 10
    }
}

private func id(_ u: UUID) -> String { u.uuidString.lowercased() }
private func id8(_ u: UUID) -> String { String(id(u).prefix(8)) }

/// Human-readable result; falls back to the raw JSON if it does not decode.
public func formatHuman(_ call: ControlCall, result: Data) -> String {
    let d = JSONDecoder()
    let text: String?
    switch call {
    case .projectsList:
        text = (try? d.decode(ProjectsResult.self, from: result)).map { r in
            r.projects.map { "\(id8($0.id))  \($0.name)  \($0.host.map { $0 + ":" } ?? "")\($0.path)" }.joined(separator: "\n")
        }
    case .projectsAdd:
        text = (try? d.decode(ProjectAddResult.self, from: result)).map { r in
            "\(id(r.project.id))  \(r.project.host.map { $0 + ":" } ?? "")\(r.project.path)" + (r.added ? "" : "  (already added)")
                + (r.warnings ?? []).map { "\nwarning: " + $0 }.joined()
        }
    case .tasksList:
        text = (try? d.decode(TasksResult.self, from: result)).map { r in
            r.tasks.flatMap { t -> [String] in
                var head = "\(id8(t.id))  \(t.status)  \(t.projectName)/\(t.name)" + (t.branch.map { "  ⎇ \($0)" } ?? "")
                if let c = t.changes { head += "  +\(c.added) −\(c.removed) in \(c.files) file" + (c.files == 1 ? "" : "s") }
                if t.dirty == true { head += "  dirty" }
                if let a = t.ahead, let b = t.behind { head += "  ↑\(a) ↓\(b)" }
                if let n = t.note { head += "  · \(n)" }
                var lines = [head]
                lines += t.tabs.map { "    \(id8($0.id))  \($0.kind.rawValue)  \($0.status)  \($0.title)" }
                if let d = t.drawer { lines.append("    \(id8(d.id))  drawer  \(d.status)  TERMINAL") }
                return lines
            }.joined(separator: "\n")
        }
    case .tasksCreate:
        text = (try? d.decode(TaskResult.self, from: result)).map { r in
            "session \(id(r.task.id))" + (r.task.tabs.first.map { " tab \(id($0.id))" } ?? "") + (r.note.map { "\nnote: " + $0 } ?? "")
        }
    case .tabsOpen:
        text = (try? d.decode(TabResult.self, from: result)).map { "tab \(id($0.tab.id))" }
    case .tabsSend:
        // A plain `sent` prints nothing, as before `status` existed.
        text = (try? d.decode(SendResult.self, from: result)).map { r in
            r.status == "sent" && r.hint == nil ? "" : r.status + (r.hint.map { ": " + $0 } ?? "")
        }
    case .tabsRead:
        text = (try? d.decode(ScreenResult.self, from: result))?.text
    case .doctor:
        text = (try? d.decode(DoctorReport.self, from: result)).map(formatDoctor)
    case .tasksRestore:
        text = (try? d.decode(TaskResult.self, from: result)).map { "restored \(id($0.task.id))" }
    case .sshOpen:
        text = (try? d.decode(TabResult.self, from: result)).map { "tab \(id($0.tab.id))" }
    case .tasksArchive:
        text = (try? d.decode(ArchiveResult.self, from: result)).map { "archived \(id($0.task))" + ($0.worktreeRemoved ? "; its worktree is removed in 2 minutes (restore before that keeps every file), branch kept unless unused" : "") }
    case .linksCreate:
        text = (try? d.decode(LinkResult.self, from: result))?.url
    case .tasksSpawn:
        text = (try? d.decode(SpawnResult.self, from: result)).map { r in
            "session \(id(r.task.id))" + (r.task.tabs.first.map { " tab \(id($0.id))" } ?? "") + "\n" + r.link + (r.note.map { "\nnote: " + $0 } ?? "")
        }
    case .actionsList:
        text = (try? d.decode(ActionsResult.self, from: result)).map { r in
            let rows = r.actions.map { a in
                "\(a.name)  \(a.command)" + (a.folder.map { "  (in \($0))" } ?? "") + (a.source == "repo" ? "  (repo" + (a.approved ? ")" : ", not approved yet)") : "")
                    + (a.runningTab.map { "  running in tab \(id8($0))" } ?? "")
            }
            return (rows.isEmpty ? ["no actions"] : rows).joined(separator: "\n") + (r.error.map { "\nwarning: " + $0 } ?? "")
        }
    case .actionsRun:
        text = (try? d.decode(ActionRunResult.self, from: result)).map { "\($0.restarted ? "restarted" : "started") in tab \(id($0.tab.id))" }
    case .tasksWait:
        text = (try? d.decode(WaitResult.self, from: result)).map { r in
            r.sessions.map { s in
                "\(id8(s.id))  \(s.status)  \(s.name)  \(s.link)" + (s.note.map { "  · " + $0 } ?? "") + (s.message.map { "\n    " + $0.replacingOccurrences(of: "\n", with: "\n    ") } ?? "")
            }.joined(separator: "\n")
        }
    case .tasksNote:
        text = (try? d.decode(NoteResult.self, from: result)).map { $0.note == nil ? "note cleared" : "note set" }
    case .pagesOpen: text = ""
    case .tabsWait:
        text = (try? d.decode(TabWaitResult.self, from: result)).map { r in
            r.status + (r.message.map { "\n    " + $0.replacingOccurrences(of: "\n", with: "\n    ") } ?? "")
        }
    }
    return text ?? String(decoding: result, as: UTF8.self)
}

/// `{"error":{"code","message"}}` for `--json` failures.
public func errorJSON(_ e: ControlError) -> Data {
    struct Wrapper: Encodable { var error: ControlError }
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? enc.encode(Wrapper(error: e))) ?? Data(#"{"error":{"code":"failed","message":"encoding failed"}}"#.utf8)
}

/// Whether a failed parse should still answer in JSON: `--json` as a flag, not as the value of `--session` etc.
public func jsonRequested(_ args: [String]) -> Bool {
    let args = canonicalCommand(args)
    let n = commandWords(args)
    let command = args.prefix(n).joined(separator: " ")
    guard args.count >= n, let g = grammar(command) else { return args.prefix(while: { $0 != "--" }).contains("--json") }
    var rest = args.dropFirst(n)[...]
    while let a = rest.popFirst(), a != "--" {
        if a == "--json" { return true }
        if g.values.contains(canonicalFlag(a)) || g.repeated.contains(a) { _ = rest.popFirst() }
    }
    return false
}
