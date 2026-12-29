import Foundation
import Exec

public enum IntegrationState: Equatable, Sendable {
    case notInstalled, installed
    case outdated  // Hangar entries point at another CLI path, or only some are present
    case installedStatuslineByUser  // hooks are current; a statusLine we cannot wrap (not an object / no string command) stays the user's
}

public struct ClaudeHook: Sendable {
    public var event: String
    public var matcher: String?
    public var kind: String
    /// The first claude that knows the event: an older one shows a settings warning at every start (HD-181).
    public var since: String?
    /// Seconds.
    public var timeout = 5

    init(_ event: String, _ matcher: String?, _ kind: String, since: String? = nil, timeout: Int = 5) {
        (self.event, self.matcher, self.kind, self.since, self.timeout) = (event, matcher, kind, since, timeout)
    }

    /// nil — the version (or the hook's need of one) is unknown.
    func known(to version: String?) -> Bool? {
        guard let since else { return true }
        return version.map { $0.compare(since, options: .numeric) != .orderedAscending }
    }
}

/// `2.1.358 (Claude Code)` → `2.1.358`; nil when there is no such version in the output.
public func claudeVersion(_ output: String) -> String? {
    output.firstMatch(of: /\b\d{1,4}\.\d{1,5}\.\d{1,6}\b/).map { String($0.output) }
}

/// Hook kinds are `HookKind.rawValue` literals: Integration must not depend on AgentStatus.
public let claudeHooks: [ClaudeHook] = [
    ClaudeHook("SessionStart", nil, "session-start"),
    ClaudeHook("UserPromptSubmit", nil, "prompt"),
    ClaudeHook("PreToolUse", "Task|Agent", "subagent-start"),
    ClaudeHook("PostToolUse", "*", "tool"),
    ClaudeHook("Notification", nil, "notification"),
    ClaudeHook("Stop", nil, "stop"),
    ClaudeHook("SubagentStop", nil, "subagent-stop"),
    ClaudeHook("StopFailure", nil, "stop-failure"),
    ClaudeHook("PermissionRequest", nil, "permission-request"),
    ClaudeHook("SubagentStart", nil, "subagent-run"),
    ClaudeHook("PostToolUseFailure", "*", "tool-failure", since: "2.1.119"),
    ClaudeHook("ElicitationResult", nil, "elicitation-result", since: "2.1.76"),
    // Late, it is ignored anyway: the next prompt is already on.
    ClaudeHook("Interrupt", nil, "interrupt", since: "2.1.335", timeout: 2),
    // Claude's exit waits for it: within its own default budget of 1.5 s.
    ClaudeHook("SessionEnd", nil, "session-end", since: "1.0.85", timeout: 1),
]

/// POSIX-sh word splitting for the subset settings files use: '…', "…", backslash. Unclosed quote → nil.
public func shellWords(_ s: String) -> [String]? {
    var words: [String] = []
    var cur = "", inWord = false
    var it = s.makeIterator()
    while let c = it.next() {
        switch c {
        case " ", "\t", "\n":
            if inWord { words.append(cur); cur = ""; inWord = false }
        case "'":
            inWord = true
            while true {
                guard let d = it.next() else { return nil }
                if d == "'" { break }
                cur.append(d)
            }
        case "\"":
            inWord = true
            while true {
                guard let d = it.next() else { return nil }
                if d == "\"" { break }
                if d == "\\" {
                    guard let e = it.next() else { return nil }
                    if "\"\\$`".contains(e) { cur.append(e) } else if e != "\n" { cur.append(d); cur.append(e) }
                } else {
                    cur.append(d)
                }
            }
        case "\\":
            guard let e = it.next() else { return nil }
            inWord = true
            if e != "\n" { cur.append(e) }
        default:
            inWord = true
            cur.append(c)
        }
    }
    if inWord { words.append(cur) }
    return words
}

public func isHangarCommand(_ command: String) -> Bool {
    guard let w = shellWords(command), w.count >= 2 else { return false }
    let exe = w[0].split(separator: "/").last.map(String.init) ?? ""
    return (exe == "hangar" || exe == "hangar-remote") && (w[1] == "event" || w[1] == "statusline")
}

private func hookCommand(_ cli: String, _ kind: String) -> String { "\(shellQuote(cli)) event \(kind)" }

func statuslineCommand(_ cli: String, then: String?) -> String {
    "\(shellQuote(cli)) statusline" + (then.map { " --then \(shellQuote($0))" } ?? "")
}

/// `--then` argument of a Hangar statusline command, if any.
func thenArgument(_ command: String) -> String? {
    guard let w = shellWords(command), let i = w.firstIndex(of: "--then"), i + 1 < w.count else { return nil }
    return w[i + 1]
}

extension Array where Element == JSONMember {
    subscript(key: String) -> JSONValue? {
        get { first { $0.key == key }?.value }
        set {
            if let i = firstIndex(where: { $0.key == key }) {
                if let newValue { self[i].value = newValue } else { remove(at: i) }
            } else if let newValue {
                append(JSONMember(key: key, value: newValue))
            }
        }
    }
}

func rootObject(_ text: String?) throws(IntegrationError) -> [JSONMember] {
    guard let text, !text.allSatisfy(\.isWhitespace) else { return [] }
    guard case .object(let m) = try parseJSON(text) else { throw .notAnObject }
    return m
}

private func command(of handler: JSONValue) -> String? {
    guard case .object(let m) = handler, case .string(let c)? = m["command"] else { return nil }
    return c
}

/// Drops Hangar handlers everywhere; a group/event/`hooks` emptied by that removal goes too (pre-existing empty ones stay).
/// Install keeps an emptied `hooks` key so it does not move to the end of the file on every reinstall.
private func removeHangarHooks(_ root: inout [JSONMember], keepHooksKey: Bool = false) {
    guard case .object(var events)? = root["hooks"] else { return }
    var touchedHooks = false
    for (ei, event) in events.enumerated().reversed() {
        guard case .array(var groups) = event.value else { continue }
        var touchedEvent = false
        for (gi, group) in groups.enumerated().reversed() {
            guard case .object(var g) = group, case .array(let handlers)? = g["hooks"] else { continue }
            let kept = handlers.filter { command(of: $0).map(isHangarCommand) != true }
            guard kept.count != handlers.count else { continue }
            touchedEvent = true
            if kept.isEmpty { groups.remove(at: gi) } else { g["hooks"] = .array(kept); groups[gi] = .object(g) }
        }
        // shortcut: an event/group array that was already empty before we touched anything is kept; only emptying by our removal deletes it.
        guard touchedEvent else { continue }
        touchedHooks = true
        if groups.isEmpty { events.remove(at: ei) } else { events[ei].value = .array(groups) }
    }
    guard touchedHooks else { return }
    root["hooks"] = events.isEmpty && !keepHooksKey ? nil : .object(events)
}

private func hookGroup(_ h: ClaudeHook, cli: String) -> JSONValue {
    var group: [JSONMember] = []
    if let m = h.matcher { group["matcher"] = .string(m) }
    group["hooks"] = .array([.object([
        JSONMember(key: "type", value: .string("command")),
        JSONMember(key: "command", value: .string(hookCommand(cli, h.kind))),
        JSONMember(key: "timeout", value: .number(String(h.timeout))),
    ])])
    return .object(group)
}

/// Without a `version` only the hooks every claude knows.
public func claudeInstall(_ text: String?, cli: String, version: String? = nil) throws(IntegrationError) -> String {
    var root = try rootObject(text)
    removeHangarHooks(&root, keepHooksKey: true)

    var events: [JSONMember] = []
    if let hooks = root["hooks"] {
        guard case .object(let e) = hooks else { throw .notAnObject }
        events = e
    }
    for h in claudeHooks where h.known(to: version) == true {
        var groups: [JSONValue] = []
        if let existing = events[h.event] {
            guard case .array(let a) = existing else { throw .notAnObject }
            groups = a
        }
        groups.append(hookGroup(h, cli: cli))
        events[h.event] = .array(groups)
    }
    root["hooks"] = .object(events)

    switch root["statusLine"] {
    case nil:
        root["statusLine"] = .object([
            JSONMember(key: "type", value: .string("command")),
            JSONMember(key: "command", value: .string(statuslineCommand(cli, then: nil))),
        ])
    case .object(var sl)?:
        // shortcut: a statusLine without a string `command` is left alone; Hangar then gets no usage from it.
        if case .string(let c)? = sl["command"] {
            sl["command"] = .string(isHangarCommand(c) ? statuslineCommand(cli, then: thenArgument(c)) : statuslineCommand(cli, then: c))
            root["statusLine"] = .object(sl)
        }
    default: break
    }
    return printJSON(.object(root))
}

/// Entries an older Hangar installed: only these exact ones are removed as obsolete by `claudeApply`.
let claudeHooksRetired: [ClaudeHook] = [
    ClaudeHook("StopFailure", "rate_limit", "stop-failure"),
]

/// The one install the app's own updater and the DMG point at: it wins over any other copy.
public let canonicalHelper = "/Applications/Hangar.app/Contents/Helpers/hangar"

/// Which CLI paths in a user's file are this Hangar's own (HD-111): the current helper, or another `Hangar.app` helper
/// that no longer exists (the app moved or was re-installed elsewhere: its entries move here). A helper of another
/// copy that still exists stays that copy's, unless this one is `/Applications/Hangar.app` (the one preferred copy):
/// so two copies never pull the entries back and forth at every launch.
public func localOwnership(cli: String, exists: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) })
    -> @Sendable (String) -> Bool {
    { path in
        if path == cli { return true }
        guard path.hasSuffix("/Contents/Helpers/hangar") else { return false }
        return cli == canonicalHelper || !exists(path)
    }
}

/// On a server the hooks call `~/.hangar/bin/hangar-remote`; any `hangar-remote` path is Hangar's.
public func remoteOwnership(cli: String) -> @Sendable (String) -> Bool {
    { $0 == cli || $0.hasSuffix("/hangar-remote") }
}

/// The CLI word of a command Hangar writes: `<cli> event <kind>` exactly, or `<cli> statusline …`; nil for the user's.
private func hangarCLI(of c: String) -> String? {
    guard isHangarCommand(c), let w = shellWords(c) else { return nil }
    if w[1] == "event" { return w.count == 3 ? w[0] : nil }
    return w[0]
}

/// The state Hangar's entries in Claude's user settings should be in (HD-111): `hooks` and `statusline` say which are
/// wanted, everything else is left alone. Hangar owns a handler only if its command is exactly `<cli> event <kind>`
/// with a CLI `ours` accepts (an older path is moved to `cli`); compound commands, user-changed matchers and the user's
/// handlers stay (HD-096). Missing hooks are appended to their events; the obsolete ones (`claudeHooksRetired`) go; an
/// unwanted function's entries are removed (the wrapped status line is restored). An entry of another Hangar copy
/// (a CLI `ours` refuses) leaves the whole file alone (`.otherCopy`). nil = nothing to write.
/// `version`: the claude that reads the file (HD-181). A hook it doesn't know is not added and an own one goes; with the
/// version unknown such hooks are neither added nor removed.
public func claudeApply(_ text: String?, cli: String, version: String? = nil, hooks: Bool, statusline: Bool,
                        ours: (String) -> Bool) throws(IntegrationError) -> String? {
    try claudeApply(text, cli: cli, version: version, hooks: hooks, statusline: statusline, ours: ours, broken: { _ in })
}

// `broken` is a test seam: no real input makes the edit touch a foreign key, so a test breaks it to reach the guard.
func claudeApply(_ text: String?, cli: String, version: String? = nil, hooks: Bool, statusline: Bool, ours: (String) -> Bool,
                 broken: (inout [JSONMember]) -> Void) throws(IntegrationError) -> String? {
    let original = try rootObject(text)
    var root = original
    var events: [JSONMember] = []
    switch root["hooks"] {
    case nil: break
    case .object(let e)?: events = e
    default: throw .notAnObject
    }
    func eachCommand(_ body: (String) -> Void) {
        for event in events {
            guard case .array(let groups) = event.value else { continue }
            for case .object(let g) in groups {
                guard case .array(let handlers)? = g["hooks"] else { continue }
                for h in handlers { if let c = command(of: h) { body(c) } }
            }
        }
        if case .object(let sl)? = root["statusLine"], case .string(let c)? = sl["command"] { body(c) }
    }
    var foreign = false
    eachCommand { c in if let x = hangarCLI(of: c), !ours(x) { foreign = true } }
    if foreign { throw .otherCopy }

    func matcher(_ g: [JSONMember]) -> String { if case .string(let m)? = g["matcher"] { m } else { "" } }
    let current = Set(claudeHooks.filter { $0.known(to: version) != false }.map { "\($0.event)|\($0.matcher ?? "")|\($0.kind)" })
    let retired = Set((claudeHooksRetired + claudeHooks).map { "\($0.event)|\($0.matcher ?? "")|\($0.kind)" }).subtracting(current)
    var emptied: Set<String> = []
    for ei in events.indices {
        guard case .array(var groups) = events[ei].value else { continue }
        var touched = false
        for gi in groups.indices.reversed() {
            guard case .object(var g) = groups[gi], case .array(let handlers)? = g["hooks"] else { continue }
            var kept: [JSONValue] = []
            for h in handlers {
                guard let c = command(of: h), let x = hangarCLI(of: c), let w = shellWords(c), w[1] == "event" else { kept.append(h); continue }
                if !hooks || retired.contains("\(events[ei].key)|\(matcher(g))|\(w[2])") { continue }
                guard x != cli, case .object(var m) = h else { kept.append(h); continue }
                m["command"] = .string(hookCommand(cli, w[2]))  // a moved app: the same entry, the current path
                kept.append(.object(m))
            }
            guard kept != handlers else { continue }
            touched = true
            if kept.isEmpty { groups.remove(at: gi) } else { g["hooks"] = .array(kept); groups[gi] = .object(g) }
        }
        guard touched else { continue }
        events[ei].value = .array(groups)
        if groups.isEmpty { emptied.insert(events[ei].key) }
    }

    func present(_ h: ClaudeHook) -> Bool {
        guard case .array(let groups)? = events[h.event] else { return false }
        for case .object(let g) in groups {
            guard case .array(let handlers)? = g["hooks"] else { continue }
            for x in handlers {
                if let c = command(of: x), let w = shellWords(c), w.count >= 3, w[0] == cli, w[1] == "event", w[2] == h.kind { return true }
            }
        }
        return false
    }
    if hooks {
        for h in claudeHooks where h.known(to: version) == true && !present(h) {
            var groups: [JSONValue] = []
            if let existing = events[h.event] {
                guard case .array(let a) = existing else { throw .notAnObject }
                groups = a
            }
            groups.append(hookGroup(h, cli: cli))
            events[h.event] = .array(groups)
            emptied.remove(h.event)
        }
    }
    events.removeAll { emptied.contains($0.key) }
    if root["hooks"] != nil || !events.isEmpty {
        // Hooks emptied by Hangar's removal take the key with them; a key that was already empty stays.
        root["hooks"] = events.isEmpty && !emptied.isEmpty ? nil : .object(events)
    }

    switch root["statusLine"] {
    case nil:
        if statusline {
            root["statusLine"] = .object([
                JSONMember(key: "type", value: .string("command")),
                JSONMember(key: "command", value: .string(statuslineCommand(cli, then: nil))),
            ])
        }
    case .object(var sl)?:
        // shortcut: a statusLine without a string `command` is left alone; Hangar then gets no usage from it.
        guard case .string(let c)? = sl["command"] else { break }
        if hangarCLI(of: c) == nil {
            guard statusline else { break }
            sl["command"] = .string(statuslineCommand(cli, then: c))
        } else if statusline {
            sl["command"] = .string(statuslineCommand(cli, then: thenArgument(c)))
        } else if let then = thenArgument(c) {
            sl["command"] = .string(then)
        } else {
            root["statusLine"] = nil
            break
        }
        root["statusLine"] = .object(sl)
    default: break
    }
    broken(&root)
    guard root != original else { return nil }
    return try printKeepingForeign(original, root) { userStatusline($0, ours: ours) }
}

/// The user's part of a status line command in their settings: the `--then` of Hangar's wrapper (nil = all Hangar's).
func userStatusline(_ command: String) -> String? { isHangarCommand(command) ? thenArgument(command) : command }

/// The user's part as the copy `ours` accepts sees it (HD-170): its own wrappers are peeled down to the first command
/// that is not (another Hangar copy's included), so the part is the same before and after any one unwrap.
func userStatusline(_ command: String, ours: (String) -> Bool) -> String? {
    var c = command
    while let cli = hangarCLI(of: c), ours(cli) {
        guard let then = thenArgument(c) else { return nil }
        c = then
    }
    return c
}

/// A hook handler Hangar owns: exactly `<hangar> event <kind>` (HD-096; a compound command stays the user's).
private func isHangarHandler(_ handler: JSONValue) -> Bool {
    guard let c = command(of: handler), let w = shellWords(c) else { return false }
    return hangarCLI(of: c) != nil && w[1] == "event"
}

/// Everything in a settings file Hangar does not own (HD-170): all top-level keys but `hooks`/`statusLine`, the hook
/// handlers that are not Hangar's, and the status line with Hangar's wrapper peeled off (`userStatusline`).
/// shortcut: empty hook groups, events and `hooks` count as absent (Claude runs nothing for them either).
func foreignSettings(_ root: [JSONMember], userStatusline: (String) -> String?) -> [JSONMember] {
    var out = root
    if case .object(let events)? = root["hooks"] {
        var kept: [JSONMember] = []
        for event in events {
            guard case .array(let groups) = event.value else { kept.append(event); continue }
            let left: [JSONValue] = groups.compactMap { group in
                guard case .object(var g) = group, case .array(let handlers)? = g["hooks"] else { return group }
                let theirs = handlers.filter { !isHangarHandler($0) }
                guard !theirs.isEmpty else { return nil }
                g["hooks"] = .array(theirs)
                return .object(g)
            }
            if !left.isEmpty { kept.append(JSONMember(key: event.key, value: .array(left))) }
        }
        out["hooks"] = kept.isEmpty ? nil : .object(kept)
    }
    if case .object(var sl)? = root["statusLine"], case .string(let c)? = sl["command"] {
        if let user = userStatusline(c) {
            sl["command"] = .string(user)
            out["statusLine"] = .object(sl)
        } else {
            out["statusLine"] = nil
        }
    }
    return out
}

/// The check before every write of a Claude settings file (HD-170): what Hangar does not own must stay exactly as it
/// was, or the write is refused (`.foreignChanged`) and the file is left alone. Returns the text to write.
func printKeepingForeign(_ before: [JSONMember], _ after: [JSONMember],
                         userStatusline: (String) -> String?) throws(IntegrationError) -> String {
    let text = printJSON(.object(after))
    // The bytes that will be written, read back: the guard covers the printer too, not only the edited tree.
    guard case .object(let written)? = try? parseJSON(text),
          foreignSettings(before, userStatusline: userStatusline) == foreignSettings(written, userStatusline: userStatusline)
    else { throw .foreignChanged }
    return text
}

/// `claudeApply` on a file: backup next to it, atomic write that refuses if the file changed meanwhile.
/// nil = nothing written. Throws (file untouched) on an unreadable or unparsable file or a failed write.
public func claudeApplyFile(_ url: URL, cli: String, version: String? = nil, hooks: Bool, statusline: Bool, ours: (String) -> Bool, now: Date) throws -> FileWrite? {
    try applyUserFile(url, now: now) { try claudeApply($0, cli: cli, version: version, hooks: hooks, statusline: statusline, ours: ours) }
}

public func claudeUninstall(_ text: String) throws(IntegrationError) -> String {
    guard case .object(var root) = try parseJSON(text) else { throw .notAnObject }
    removeHangarHooks(&root)
    if case .object(var sl)? = root["statusLine"], case .string(let c)? = sl["command"], isHangarCommand(c) {
        if let then = thenArgument(c) {
            sl["command"] = .string(then)
            root["statusLine"] = .object(sl)
        } else {
            root["statusLine"] = nil
        }
    }
    return printJSON(.object(root))
}

/// With an unknown `version` a hook that needs one may be there or not.
public func claudeState(_ text: String?, cli: String, version: String? = nil) -> IntegrationState {
    guard let root = try? rootObject(text) else { return .notInstalled }
    var found: [String] = []  // "event|matcher|command" of every Hangar handler
    if case .object(let events)? = root["hooks"] {
        for event in events {
            guard case .array(let groups) = event.value else { continue }
            for case .object(let g) in groups {
                guard case .array(let handlers)? = g["hooks"] else { continue }
                let matcher: String? = if case .string(let m)? = g["matcher"] { m } else { nil }
                for h in handlers {
                    if let c = command(of: h), isHangarCommand(c) { found.append("\(event.key)|\(matcher ?? "")|\(c)") }
                }
            }
        }
    }
    var statusOurs = false, statusCurrent = false
    if case .object(let sl)? = root["statusLine"], case .string(let c)? = sl["command"], isHangarCommand(c) {
        statusOurs = true
        statusCurrent = shellWords(c)?.first == cli
    }
    if found.isEmpty && !statusOurs { return .notInstalled }
    let expected = claudeHooks.compactMap { h -> String? in
        let entry = "\(h.event)|\(h.matcher ?? "")|\(hookCommand(cli, h.kind))"
        return h.known(to: version) ?? found.contains(entry) ? entry : nil
    }
    guard found.sorted() == expected.sorted() else { return .outdated }
    if statusCurrent { return .installed }
    // shortcut: install leaves such a statusLine alone, so reporting .outdated would never clear.
    switch root["statusLine"] {
    case nil: return .outdated
    case .object(let sl)?:
        if case .string? = sl["command"] { return .outdated }  // a plain user command: install would wrap it
        return .installedStatuslineByUser
    default: return .installedStatuslineByUser
    }
}
