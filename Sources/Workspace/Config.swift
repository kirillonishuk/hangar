import Foundation

/// UI language setting; `system` resolves to ru when the first system language is Russian, else en.
public enum Language: String, Sendable, CaseIterable { case system, ru, en }

/// App colour theme (themes-v1.html): `theme = "dark-plus" | "graphite" | "navy"`.
public enum AppTheme: String, Sendable, CaseIterable { case darkPlus = "dark-plus", graphite, navy }

public struct HangarConfig: Equatable, Sendable {
    public var defaultAgent: LeafKind = .claude
    public var agentCommands: [LeafKind: String] = [.claude: "claude", .codex: "codex"]
    /// Dark+ for new installs and existing configs alike (the user's choice).
    public var theme: AppTheme = .darkPlus
    public var language: Language = .system
    /// Command opening files outside Hangar (e.g. `zed`); nil = off.
    public var externalEditor: String?
    /// macOS notifications when an agent waits or finishes in a leaf that isn't on screen.
    public var notifications = true
    /// Notifications for subscription-limit thresholds (Task 11).
    public var limitNotifications = true
    /// Per-reason banners (limit uses `limitNotifications`).
    public var notifyPermission = true
    public var notifyQuestion = true
    public var notifyDone = true
    public var notifyFailed = true
    /// Sound per attention reason (key = AttentionReason.rawValue; Workspace doesn't import AgentStatus):
    /// "" = silent, "default" = standard, otherwise a /System/Library/Sounds name without extension.
    public var sounds: [String: String] = ["permission": "default", "question": "default", "done": "", "failed": "default", "limit": "default"]
    /// Banners even when Hangar is frontmost and the session is on screen.
    public var notifyWhenActive = true
    /// Allow answering a permission request from the notification.
    public var allowFromNotification = false
    /// Forward the terminal bell from ssh sessions as a notification.
    public var sshTerminalBell = false
    /// Hold a sleep assertion while agents work (spec §5.2).
    public var keepAwake = true
    /// `delete_closed_chats = 7 | 14 | 30` (HD-192); no key: never. On each Mac it only holds once agreed to there.
    public var deleteClosedChats: CleanupPeriod?
    /// Dock badge with the number of leaves needing the user (permission, question, failed), and a Dock bounce on a new request out of focus.
    public var dockBadge = true
    /// The editor theme (HD-084, HD-108, HD-109): the app theme's own (default, also for configs without the key), a built-in
    /// one chosen in v0.7.0, or «Своя» (a built-in `editorCustomBase` plus `editorColors`); rainbow indents and TODO pills.
    public var editorPalette: EditorPalette = .theme
    public var editorCustomBase: EditorPalette = .darkModern
    /// «Своя»'s changed colors only (`#rrggbb` / `#rrggbbaa`, lower case).
    public var editorColors: [EditorColor: String] = [:]
    public var editorOptions = EditorOptions()
    public var editorRainbowIndent = true
    public var editorTodoHighlight = true
    /// Look for a new GitHub release on launch and on activation, at most hourly (HD-086).
    public var checkUpdates = true
    /// Claude Code's status line (HD-105): Hangar's own line everywhere, or the user's original command.
    public var statusline: StatuslineMode = .hangar
    /// The segments of Hangar's line, in the order shown; unknown and repeated names in the file are skipped.
    public var statuslineSegments: [StatuslineSegment] = StatuslineSegment.defaults
    /// Settings' row of chips, the off ones too (`statusline_order`, HD-110): every segment once, missing ones appended.
    public var statuslineOrder: [StatuslineSegment] = StatuslineSegment.allCases
    /// Hangar's integration with Claude Code (HD-111): nil = never decided (the first claude tab asks), false = «Не сейчас» / off.
    public var claudeIntegration: Bool?
    /// «Статусы и уведомления»: Hangar's hooks.
    public var claudeHooks = true
    /// «Лимиты»: `rate_limits` from the status line reach the app.
    public var claudeLimits = true
    /// Hangar's MCP server in Claude's user config, on this Mac; false = removed and never added again.
    public var claudeMCP = true
    public var codexIntegration: Bool?
    /// Codex's `notify`.
    public var codexNotify = true
    public var codexMCP = true
    /// «Скилл Hangar» (`skills/hangar/SKILL.md` in the agent's folder, this Mac): never on until the user turns it on.
    public var claudeSkill = false
    public var codexSkill = false
    /// ssh hosts where the integration was agreed to (or found installed by an older Hangar).
    public var integrationHosts: [String] = []
    /// «Не на этом хосте».
    public var integrationHostsSkipped: [String] = []

    /// The chips as Settings shows them: `statuslineOrder`'s slots, the on ones refilled in `statuslineSegments`' order,
    /// so a hand-edited `statusline_segments` wins and the off chips keep their places.
    public var statuslineChips: [StatuslineSegment] {
        var on = statuslineSegments.makeIterator()
        return statuslineOrder.map { statuslineSegments.contains($0) ? on.next() ?? $0 : $0 }
    }

    public enum EditorPalette: String, Sendable, CaseIterable {
        case theme, darkModern = "dark-modern", darkPlus = "dark-plus", hangar, custom

        /// The editor theme an app theme carries (HD-109). Graphite: Dark+, whose editor colors are the app theme's greys.
        public static func paired(with theme: AppTheme) -> Self {
            switch theme {
            case .darkPlus: .darkModern
            case .graphite: .darkPlus
            case .navy: .hangar
            }
        }

        /// A built-in theme of its own (not «как у темы», not «Своя»).
        public var isBuiltIn: Bool { self != .theme && self != .custom }
    }

    /// The built-in editor theme whose colors the editor shows: the app theme's pair, the one chosen, or «Своя»'s base.
    public var editorBase: EditorPalette {
        switch editorPalette {
        case .theme: .paired(with: theme)
        case .custom: editorCustomBase.isBuiltIn ? editorCustomBase : .paired(with: theme)
        default: editorPalette
        }
    }

    public init() {}

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case syntax(line: Int, reason: String)
        case unknownAgent(line: Int, name: String)
        case unknownKey(line: Int, key: String)

        public var description: String {
            switch self {
            case .syntax(let n, let r): return "line \(n): \(r)"
            case .unknownAgent(let n, let a): return "line \(n): unknown agent \"\(a)\""
            case .unknownKey(let n, let k): return "line \(n): unknown key \"\(k)\""
            }
        }
    }

    // shortcut: минимальный TOML-подмножество, менять, если конфиг вырастет за плоские строки
    public static func parse(_ toml: String) throws -> HangarConfig {
        var config = HangarConfig()
        var section = ""
        for (n, raw) in toml.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]") else { throw ParseError.syntax(line: n + 1, reason: "unterminated section header") }
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { throw ParseError.syntax(line: n + 1, reason: "expected key = \"value\"") }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let rawValue = line[line.index(after: eq)...]
            if section.isEmpty, ["claude_integration", "codex_integration"].contains(key) {
                let flag = try boolValue(rawValue, line: n + 1)
                if key == "claude_integration" { config.claudeIntegration = flag } else { config.codexIntegration = flag }
                continue
            }
            if section.isEmpty, ["integration_hosts", "integration_hosts_skipped"].contains(key) {
                let hosts = try stringArray(rawValue, line: n + 1)
                if key == "integration_hosts" { config.integrationHosts = hosts } else { config.integrationHostsSkipped = hosts }
                continue
            }
            let flags = ["claude_hooks", "claude_limits", "claude_mcp", "codex_notify", "codex_mcp", "claude_skill", "codex_skill", "notifications", "limit_notifications", "keep_awake", "dock_badge", "editor_rainbow_indent", "editor_todo_highlight", "check_updates",
                         "notify_permission", "notify_question", "notify_done", "notify_failed", "notify_when_active", "allow_from_notification", "ssh_terminal_bell"]
            if section.isEmpty, flags.contains(key) {
                let flag = try boolValue(rawValue, line: n + 1)
                switch key {
                case "claude_hooks": config.claudeHooks = flag
                case "claude_limits": config.claudeLimits = flag
                case "claude_mcp": config.claudeMCP = flag
                case "codex_notify": config.codexNotify = flag
                case "codex_mcp": config.codexMCP = flag
                case "claude_skill": config.claudeSkill = flag
                case "codex_skill": config.codexSkill = flag
                case "notifications": config.notifications = flag
                case "limit_notifications": config.limitNotifications = flag
                case "dock_badge": config.dockBadge = flag
                case "editor_rainbow_indent": config.editorRainbowIndent = flag
                case "editor_todo_highlight": config.editorTodoHighlight = flag
                case "check_updates": config.checkUpdates = flag
                case "notify_permission": config.notifyPermission = flag
                case "notify_question": config.notifyQuestion = flag
                case "notify_done": config.notifyDone = flag
                case "notify_failed": config.notifyFailed = flag
                case "notify_when_active": config.notifyWhenActive = flag
                case "allow_from_notification": config.allowFromNotification = flag
                case "ssh_terminal_bell": config.sshTerminalBell = flag
                default: config.keepAwake = flag
                }
                continue
            }
            // Anything else than a known period deletes nothing, and is no reason to lose the rest of the settings.
            if section.isEmpty, key == "delete_closed_chats" {
                let number = rawValue.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
                config.deleteClosedChats = Int(number).flatMap(CleanupPeriod.init)
                continue
            }
            if section.isEmpty, key == "statusline_segments" {
                config.statuslineSegments = StatuslineSegment.list(try stringArray(rawValue, line: n + 1))
                continue
            }
            if section.isEmpty, key == "statusline_order" {
                let order = StatuslineSegment.list(try stringArray(rawValue, line: n + 1))
                config.statuslineOrder = order + StatuslineSegment.allCases.filter { !order.contains($0) }
                continue
            }
            // The terminal background is always the app theme's (HD-109): the old setting is ignored, whatever its value.
            if section.isEmpty, key == "terminal_background" { continue }
            if section.isEmpty, try parseEditorKey(key, rawValue, line: n + 1, into: &config) { continue }
            let value = try stringValue(rawValue, line: n + 1)
            switch (section, key) {
            case ("", "default_agent"):
                guard let kind = LeafKind(rawValue: value), kind == .claude || kind == .codex else {
                    throw ParseError.unknownAgent(line: n + 1, name: value)
                }
                config.defaultAgent = kind
            case ("", "editor"):
                continue  // the Helix-era terminal editor (HD-081): ignored, so old configs still load
            case ("", "theme"):
                guard let theme = AppTheme(rawValue: value) else {
                    throw ParseError.syntax(line: n + 1, reason: #"theme must be "dark-plus", "graphite" or "navy""#)
                }
                config.theme = theme
            case ("", "editor_palette"):
                guard let palette = EditorPalette(rawValue: value) else {
                    throw ParseError.syntax(line: n + 1, reason: #"editor_palette must be "theme", "dark-modern", "dark-plus", "hangar" or "custom""#)
                }
                config.editorPalette = palette
            case ("", "language"):
                guard let lang = Language(rawValue: value) else {
                    throw ParseError.syntax(line: n + 1, reason: #"language must be "system", "ru" or "en""#)
                }
                config.language = lang
            case ("", "statusline"):
                guard let mode = StatuslineMode(rawValue: value) else {
                    throw ParseError.syntax(line: n + 1, reason: #"statusline must be "hangar" or "user""#)
                }
                config.statusline = mode
            case ("", "external_editor"):
                config.externalEditor = value.isEmpty ? nil : value
            case ("", "sound_permission"), ("", "sound_question"), ("", "sound_done"), ("", "sound_failed"), ("", "sound_limit"):
                config.sounds[String(key.dropFirst("sound_".count))] = value  // unknown names kept; the UI treats them as default
            case ("agents", _):
                guard let kind = LeafKind(rawValue: key), kind == .claude || kind == .codex else {
                    throw ParseError.unknownAgent(line: n + 1, name: key)
                }
                config.agentCommands[kind] = value
            default:
                throw ParseError.unknownKey(line: n + 1, key: section.isEmpty ? key : "\(section).\(key)")
            }
        }
        return config
    }

    /// Missing file → (defaults, nil). Unreadable or invalid file → (defaults, "<file>: line N: reason").
    public static func load(from url: URL) -> (config: HangarConfig, warning: String?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (HangarConfig(), nil) }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            return (try parse(text), nil)
        } catch {
            return (HangarConfig(), "\(url.lastPathComponent): \(error)")
        }
    }

    /// Parses a bare `true` / `false` optionally followed by a `#` comment.
    static func boolValue(_ s: Substring, line: Int) throws -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        let word = t.prefix { $0 != " " && $0 != "\t" && $0 != "#" }
        let tail = t.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
        guard word == "true" || word == "false", tail.isEmpty || tail.hasPrefix("#") else {
            throw ParseError.syntax(line: line, reason: "value must be true or false")
        }
        return word == "true"
    }

    /// Parses a one-line `["a", "b"]` of strings optionally followed by a `#` comment.
    private static func stringArray(_ s: Substring, line: Int) throws -> [String] {
        var rest = Substring(s.trimmingCharacters(in: .whitespaces))
        guard rest.hasPrefix("[") else { throw ParseError.syntax(line: line, reason: "value must be an array of strings") }
        rest = rest.dropFirst()
        var out: [String] = []
        while true {
            rest = rest.drop { $0 == " " || $0 == "\t" }
            if rest.hasPrefix("]") {
                let tail = rest.dropFirst().trimmingCharacters(in: .whitespaces)
                guard tail.isEmpty || tail.hasPrefix("#") else { throw ParseError.syntax(line: line, reason: "unexpected text after array") }
                return out
            }
            guard rest.hasPrefix("\""), let end = rest.dropFirst().firstIndex(where: { $0 == "\"" || $0 == "\\" }), rest[end] == "\"" else {
                throw ParseError.syntax(line: line, reason: "array items must be plain quoted strings")
            }
            out.append(String(rest[rest.index(after: rest.startIndex)..<end]))
            rest = rest[rest.index(after: end)...].drop { $0 == " " || $0 == "\t" }
            if rest.hasPrefix(",") { rest = rest.dropFirst() } else if !rest.hasPrefix("]") {
                throw ParseError.syntax(line: line, reason: "expected , or ] in array")
            }
        }
    }

    /// Parses `"..."` (with `\"` and `\\` escapes) optionally followed by a `#` comment.
    static func stringValue(_ s: Substring, line: Int) throws -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("\"") else { throw ParseError.syntax(line: line, reason: "value must be a quoted string") }
        var out = ""
        var escaped = false
        var rest = t.dropFirst()
        while let c = rest.first {
            rest = rest.dropFirst()
            if escaped { out.append(c); escaped = false }
            else if c == "\\" { escaped = true }
            else if c == "\"" {
                let tail = rest.trimmingCharacters(in: .whitespaces)
                guard tail.isEmpty || tail.hasPrefix("#") else { throw ParseError.syntax(line: line, reason: "unexpected text after string") }
                return out
            } else { out.append(c) }
        }
        throw ParseError.syntax(line: line, reason: "unterminated string")
    }
}
