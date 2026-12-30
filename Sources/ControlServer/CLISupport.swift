import Foundation
import AgentStatus

/// Pure parts of the `hangar` CLI (the binary itself is Sources/hangar/main.swift).

public let maxStdin = 1_048_576

private func uuid(_ env: [String: String], _ key: String) -> UUID? {
    env[key].flatMap { UUID(uuidString: $0) }
}

/// nil — not inside a Hangar tab, unknown kind, or (Codex) not an `agent-turn-complete` payload.
/// Everything read here comes from hook stdin or argv: any local process may have written it.
public func eventMessage(kind: String, args: [String], env: [String: String], stdin: Data?) -> EventMessage? {
    guard let tab = uuid(env, "HANGAR_TAB_ID"), let leaf = uuid(env, "HANGAR_LEAF_ID") else { return nil }
    var m = eventMessage(kind: kind, tab: tab, leaf: leaf, args: args, payload: stdin)
    m?.claudePid = env["CLAUDE_PID"].flatMap(agentPid)
    return m
}

/// Shared by `hangar event` and the ssh host socket (RemoteMessage), so both read a payload the same way.
public func eventMessage(kind: String, tab: UUID, leaf: UUID, args: [String], payload stdin: Data?) -> EventMessage? {
    guard let kind = HookKind(rawValue: kind) else { return nil }
    let payload = args.last(where: { $0.hasPrefix("{") }).map { Data($0.utf8) } ?? stdin
    let read = HookPayload(payload), object = read.object
    var m = EventMessage(tab: tab, leaf: leaf, kind: kind)
    if kind == .codexNotify {
        // verify: проверить, когда codex будет установлен
        guard object["type"] as? String == "agent-turn-complete" else { return nil }
        m.session = validSessionId(object["thread-id"] as? String)
        m.message = (object["last-assistant-message"] as? String).map { String($0.prefix(maxEventMessage(kind))) }
    } else {
        // A cut payload that no longer says whether a subagent sent it must not count as the main agent's (HD-181).
        if !read.ownerKnown, [.tool, .toolFailure, .permissionRequest, .subagentStart, .subagentRun, .subagentStop].contains(kind) { return nil }
        m.session = validSessionId(object["session_id"] as? String)
        m.promptId = validSessionId(object["prompt_id"] as? String)
        m.notificationType = object["notification_type"] as? String
        m.source = (kind == .sessionEnd ? object["reason"] : object["source"]) as? String
        // Bounded here, before encoding: a long answer or command must not push the line past ControlServer.maxLine.
        // UserPromptSubmit's `prompt`: an auto-named chat takes its name from it (HD-116).
        let text = kind == .prompt ? object["prompt"] : object["message"] ?? object["last_assistant_message"]
        m.message = (text as? String).map { String($0.prefix(maxEventMessage(kind))) }
        if [.permissionRequest, .tool, .toolFailure].contains(kind) {
            let tool = object["tool_name"] as? String
            m.tool = tool.flatMap { $0.count > 64 ? nil : $0 }
            m.fingerprint = toolFingerprint(tool: tool, input: object["tool_input"])
            if kind != .permissionRequest { m.step = finishedStep(tool: tool, input: object["tool_input"], failed: kind == .toolFailure) }
        }
        if kind == .permissionRequest {
            let input = object["tool_input"] as? [String: Any]
            m.command = (input?["command"] as? String).map { String($0.prefix(500)) }
            // What the banner says when there is no command: the question, the file or the address.
            let question = ((input?["questions"] as? [Any])?.first as? [String: Any])?["question"]
            m.message = ((question ?? input?["file_path"] ?? input?["url"]) as? String).map { String($0.prefix(500)) }
        }
        if kind == .stop {
            m.background = runningBackgroundTasks(object["background_tasks"])
            m.backgroundTasks = goingBackgroundTasks(object["background_tasks"])
            m.scheduled = (object["session_crons"] as? [Any]).map { min($0.count, 99) }
        }
        subagentFields(&m, object)
        // SubagentStart / SubagentStop name the subagent itself; on every other event `agent_id` means it fired inside one.
        if kind != .subagentRun, kind != .subagentStop, let id = subagentId(object["agent_id"] as? String) {
            m.inSubagent = true
            m.fromAgent = id
        }
        if kind == .stopFailure { m.error = (object["error"] as? String).flatMap { $0.count > 64 ? nil : $0 } }
    }
    m.cwd = hookCwd(object["cwd"])
    let own = args[..<(args.firstIndex(of: "--then") ?? args.endIndex)]
    if let i = own.firstIndex(of: "--session"), i + 1 < own.endIndex {
        m.session = validSessionId(own[i + 1])
    }
    if let i = own.firstIndex(of: "--agent-pid"), i + 1 < own.endIndex { m.agentPid = agentPid(own[i + 1]) }
    if own.contains("--tab-agent") { m.tabAgent = true }
    return m
}

/// Subagent rows (spec agent-subagents §3). Only the Agent/Task tool's PreToolUse / PostToolUse and SubagentStart / Stop
/// carry them; every other tool's PostToolUse has none of these fields (no extra work in the app).
func subagentFields(_ m: inout EventMessage, _ object: [String: Any]) {
    let input = object["tool_input"] as? [String: Any]
    switch m.kind {
    case .subagentStart:
        m.toolUseId = subagentId(object["tool_use_id"] as? String)
        m.agentType = subagentType(input?["subagent_type"] as? String)
        m.title = subagentTitle(input?["description"] as? String)
        m.message = (input?["prompt"] as? String).map { String($0.prefix(maxEventMessage(m.kind))) }
    case .tool:
        guard let tool = object["tool_name"] as? String, tool == "Agent" || tool == "Task" else { return }
        let response = object["tool_response"] as? [String: Any]
        m.toolUseId = subagentId(object["tool_use_id"] as? String)
        m.agentId = subagentId(response?["agentId"] as? String)
        m.backgrounded = response?["status"] as? String == "async_launched"
    case .toolFailure:
        guard let tool = object["tool_name"] as? String, tool == "Agent" || tool == "Task" else { return }
        m.toolUseId = subagentId(object["tool_use_id"] as? String)
    case .subagentRun, .subagentStop:
        m.agentId = subagentId(object["agent_id"] as? String)
        m.agentType = subagentType(object["agent_type"] as? String)
    default: break
    }
}

/// A payload's `cwd` (Claude hooks, Codex `notify`): an absolute path, at most 4096 bytes, no control characters; else none.
func hookCwd(_ value: Any?) -> String? {
    guard let s = value as? String, s.hasPrefix("/"), s.utf8.count <= 4096, !s.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }
    return s
}

/// `--agent-pid` (the hook shell's `$PPID`): digits only, a positive Int32; anything else is no pid.
func agentPid(_ s: String) -> Int32? {
    guard (1...10).contains(s.utf8.count), s.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let n = Int32(s), n > 0 else { return nil }
    return n
}

/// The user's original `notify` argv: everything between `--then` and the trailing JSON payload.
public func chainedArgv(_ args: [String]) -> [String]? {
    guard let i = args.firstIndex(of: "--then") else { return nil }
    var rest = Array(args[(i + 1)...])
    if rest.last?.hasPrefix("{") == true { rest.removeLast() }
    return rest.isEmpty ? nil : rest
}

/// One window per `rate_limits` key (sorted, so the order is stable) that carries `used_percentage` or `resets_at`.
/// Names/values the server would reject are dropped here, so one odd key cannot discard the rest.
public func statuslineWindows(_ stdin: Data) -> [WireWindow] {
    guard let root = try? JSONSerialization.jsonObject(with: stdin) as? [String: Any],
          let limits = root["rate_limits"] as? [String: Any] else { return [] }
    var windows: [WireWindow] = []
    for name in limits.keys.sorted() {
        guard let w = limits[name] as? [String: Any],
              (1...64).contains(name.utf8.count),
              name.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F })
        else { continue }
        let used = (w["used_percentage"] as? NSNumber)?.doubleValue
        var resets = (w["resets_at"] as? NSNumber)?.doubleValue
        if let r = resets, !(r > 0 && r < 8_589_934_592) { resets = nil }
        if used == nil && resets == nil { continue }
        windows.append(WireWindow(name: name, usedPercent: used, resetsAt: resets))
    }
    return Array(windows.prefix(8))
}
