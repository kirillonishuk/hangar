import Foundation
import Testing
@testable import Workspace

@Suite struct ConfigTests {
    @Test func defaultsWhenEmpty() throws {
        let c = try HangarConfig.parse("")
        #expect(c == HangarConfig())
        #expect(c.defaultAgent == .claude)
        #expect(c.agentCommands == [.claude: "claude", .codex: "codex"])
    }

    @Test func parsesSubset() throws {
        let c = try HangarConfig.parse("""
        # comment
        default_agent = "codex"

        editor = "nvim"   # trailing comment
        [agents]
        claude = "claude --model opus"
        """)
        #expect(c.defaultAgent == .codex)
        #expect(c.agentCommands[.claude] == "claude --model opus")
        #expect(c.agentCommands[.codex] == "codex")
    }

    /// HD-105, HD-110: the status line choice and its segments in the file's order; unknown and repeated names are skipped.
    @Test func statuslineKeys() throws {
        #expect(HangarConfig().statusline == .hangar && HangarConfig().statuslineSegments == StatuslineSegment.defaults)
        let c = try HangarConfig.parse("""
        statusline = "user"
        statusline_segments = ["week", "5h", "future", "week", "branch"]  # comment
        """)
        #expect(c.statusline == .user)
        #expect(c.statuslineSegments == [.week, .fiveHour, .branch])
        #expect(try HangarConfig.parse("statusline_segments = []").statuslineSegments.isEmpty)
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse(#"statusline = "mine""#) }
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse(#"statusline_segments = "model""#) }
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse(#"statusline_segments = ["model" "week"]"#) }
        // The writer's array literal reads back.
        let text = HangarConfig.updating("", key: "statusline_segments", literal: #"["model", "context"]"#)
        #expect(try HangarConfig.parse(text).statuslineSegments == [.model, .context])
    }

    /// HD-110: `statusline_order` keeps every chip's place (off ones too): unknown and repeated names skipped, missing
    /// ones appended in the default order; the on ones fill their slots in `statusline_segments`' order.
    @Test func statuslineOrder() throws {
        #expect(HangarConfig().statuslineOrder == StatuslineSegment.allCases)
        #expect(HangarConfig().statuslineChips == StatuslineSegment.allCases)
        let c = try HangarConfig.parse(#"statusline_order = ["branch", "nope", "week", "branch", "model"]"#)
        #expect(c.statuslineOrder == [.branch, .week, .model, .context, .fiveHour, .effort])
        // The default on segments refill their slots (week, model, context, 5h) in their own order.
        #expect(c.statuslineChips == [.branch, .model, .context, .fiveHour, .week, .effort])
        // A hand-edited segments order wins over the stored slots of the on chips.
        let edited = try HangarConfig.parse("""
        statusline_segments = ["week", "model"]
        statusline_order = ["model", "context", "effort", "week", "5h", "branch"]
        """)
        #expect(edited.statuslineChips == [.week, .context, .effort, .model, .fiveHour, .branch])
        // Only segments, no order (a config from before HD-110): the on ones take the first default slots of their set.
        let old = try HangarConfig.parse(#"statusline_segments = ["week", "5h"]"#)
        #expect(old.statuslineChips == [.model, .context, .week, .fiveHour, .branch, .effort])
    }

    /// HD-110: Settings writes the chips' order and the on ones together; both read back.
    @Test func statuslineWrite() throws {
        let chips: [StatuslineSegment] = [.week, .branch, .model, .context, .fiveHour, .effort]
        let text = HangarConfig.settingStatusline("statusline = \"hangar\"\n", chips: chips, on: [.model, .week, .effort])
        let c = try HangarConfig.parse(text)
        #expect(c.statuslineSegments == [.week, .model, .effort])
        #expect(c.statuslineOrder == chips && c.statuslineChips == chips)
        #expect(text.contains(#"statusline_segments = ["week", "model", "effort"]"#) && text.hasPrefix("statusline = \"hangar\""))
    }

    @Test func statuslineMoves() {
        let all = StatuslineSegment.allCases  // model, context, 5h, week, branch, effort
        #expect(statuslineMove(all, .week, to: 0) == [.week, .model, .context, .fiveHour, .branch, .effort])
        #expect(statuslineMove(all, .model, to: 6) == [.context, .fiveHour, .week, .branch, .effort, .model])
        #expect(statuslineMove(all, .model, to: 2) == [.context, .model, .fiveHour, .week, .branch, .effort])
        #expect(statuslineMove(all, .context, to: 1) == all && statuslineMove(all, .context, to: 2) == all)
        #expect(statuslineMove(all, .effort, to: 99) == all)
    }

    /// The Helix-era `editor` key (HD-081) is ignored, so an old config still loads.
    @Test func legacyEditorKeyIgnored() throws {
        #expect(try HangarConfig.parse(#"editor = "hx""#) == HangarConfig())
    }

    @Test func rejectsUnknownAgent() {
        #expect(throws: (any Error).self) { try HangarConfig.parse(#"default_agent = "gpt""#) }
    }

    @Test func missingFileNoWarning() {
        let r = HangarConfig.load(from: URL(fileURLWithPath: "/nonexistent/hangar/config.toml"))
        #expect(r.config == HangarConfig())
        #expect(r.warning == nil)
    }

    @Test func invalidFileYieldsWarning() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hangar-\(UUID()).toml")
        try "editor = hx\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let r = HangarConfig.load(from: url)
        #expect(r.config == HangarConfig())
        #expect(r.warning?.contains("line 1") == true)
        #expect(r.warning?.contains(url.lastPathComponent) == true)
    }

    @Test func parseErrorsCarryLines() {
        #expect(throws: HangarConfig.ParseError.syntax(line: 2, reason: "unterminated string")) {
            try HangarConfig.parse("editor = \"hx\"\neditor = \"nv")
        }
        #expect(throws: (any Error).self) { try HangarConfig.parse("[agents]\nfoo = \"x\"") }
        #expect("\(HangarConfig.ParseError.syntax(line: 3, reason: "x"))".isEmpty == false)
        #expect(HangarConfig.ParseError.syntax(line: 3, reason: "x").description.contains("line 3"))
    }

    /// The terminal background is always the app theme's (HD-109): the old «Фон терминала» key loads silently.
    @Test func oldTerminalBackgroundIsIgnored() throws {
        for value in [#""ghostty""#, #""hangar""#, #""theme""#, #""blue""#, "ghostty", "true"] {
            #expect(try HangarConfig.parse("terminal_background = \(value)\ntheme = \"navy\"") == {
                var c = HangarConfig()
                c.theme = .navy
                return c
            }(), "\(value)")
        }
        // Only at the root: under a section it is still an unknown key.
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse("[agents]\nterminal_background = \"ghostty\"") }
    }

    /// App theme (themes-v1.html): Dark+ by default, for new and existing configs alike.
    @Test func themeFromConfig() throws {
        #expect(try HangarConfig.parse("").theme == .darkPlus)
        #expect(try HangarConfig.parse("language = \"en\"\nterminal_background = \"hangar\"").theme == .darkPlus)
        #expect(try HangarConfig.parse(#"theme = "dark-plus""#).theme == .darkPlus)
        #expect(try HangarConfig.parse(#"theme = "graphite""#).theme == .graphite)
        #expect(try HangarConfig.parse(#"theme = "navy""#).theme == .navy)
        #expect(AppTheme.allCases.map(\.rawValue) == ["dark-plus", "graphite", "navy"])
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse(#"theme = "dark-modern""#) }
    }

    @Test func languageFromConfig() throws {
        #expect(try HangarConfig.parse(#"language = "en""#).language == .en)
        #expect(try HangarConfig.parse(#"language = "ru""#).language == .ru)
        #expect(try HangarConfig.parse(#"language = "system""#).language == .system)
        #expect(try HangarConfig.parse("").language == .system)
        #expect(throws: HangarConfig.ParseError.syntax(line: 2, reason: #"language must be "system", "ru" or "en""#)) {
            try HangarConfig.parse("# c\nlanguage = \"de\"")
        }
    }

    @Test func externalEditorFromConfig() throws {
        #expect(try HangarConfig.parse("").externalEditor == nil)
        #expect(try HangarConfig.parse(#"external_editor = "zed""#).externalEditor == "zed")
        #expect(try HangarConfig.parse(#"external_editor = """#).externalEditor == nil)
    }

    @Test func configWriterChangesOnlyOneKey() throws {
        let text = """
        # Hangar config
        default_agent = "codex"   # mine
        language = "ru"  # ui language
        editor = "nvim"

        [agents]
        claude = "claude --model opus"

        """
        let changed = HangarConfig.updating(text, key: "language", value: "en")
        var expected = text.components(separatedBy: "\n")
        expected[2] = #"language = "en"  # ui language"#
        #expect(changed == expected.joined(separator: "\n"))
        #expect(try HangarConfig.parse(changed).language == .en)

        // Missing key: appended to the end of the root section, before the first [section].
        let added = HangarConfig.updating(text, key: "terminal_background", value: "theme")
        var lines = text.components(separatedBy: "\n")
        lines.insert(#"terminal_background = "theme""#, at: 4)
        #expect(added == lines.joined(separator: "\n"))

        // Values are escaped; a key under [agents] with the same name is not the root key.
        let tricky = "[agents]\nclaude = \"x\"\n"
        #expect(HangarConfig.updating(tricky, key: "editor", value: #"a"b"#) == "editor = \"a\\\"b\"\n[agents]\nclaude = \"x\"\n")
        #expect(HangarConfig.updating("", key: "language", value: "en") == "language = \"en\"\n")
        #expect(HangarConfig.updating("editor = \"hx\"", key: "language", value: "en") == "editor = \"hx\"\nlanguage = \"en\"")
    }

    @Test func configSaveCreatesOrEditsFile() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hangar-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.toml")
        try HangarConfig.save(key: "language", value: "en", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "language = \"en\"\n")
        try "# keep\neditor = \"hx\"\n".write(to: url, atomically: true, encoding: .utf8)
        try HangarConfig.save(key: "editor", value: "nvim", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "# keep\neditor = \"nvim\"\n")
    }

    @Test func crlfPreserved() {
        let text = "# c\r\neditor = \"hx\"\r\n\r\n[agents]\r\nclaude = \"x\"\r\n"
        #expect(HangarConfig.updating(text, key: "editor", value: "nvim")
            == "# c\r\neditor = \"nvim\"\r\n\r\n[agents]\r\nclaude = \"x\"\r\n")
        #expect(HangarConfig.updating(text, key: "language", value: "en")
            == "# c\r\neditor = \"hx\"\r\nlanguage = \"en\"\r\n\r\n[agents]\r\nclaude = \"x\"\r\n")
        // Last line without a terminator gets the file's ending before the appended key.
        #expect(HangarConfig.updating("# c\r\neditor = \"hx\"", key: "language", value: "en")
            == "# c\r\neditor = \"hx\"\r\nlanguage = \"en\"")
    }

    @Test func hashInsideQuotesKept() {
        #expect(HangarConfig.updating(#"editor = "a#b"  # mine"#, key: "editor", value: "nvim") == #"editor = "nvim"  # mine"#)
        #expect(HangarConfig.updating(#"editor = "a#b""#, key: "editor", value: "nvim") == #"editor = "nvim""#)
        #expect(HangarConfig.updating("editor = 'a#b'  # mine", key: "editor", value: "nvim") == #"editor = "nvim"  # mine"#)
    }

    @Test func commentKeptForUnquotedValue() {
        #expect(HangarConfig.updating("editor = hx   # mine", key: "editor", value: "nvim") == #"editor = "nvim"   # mine"#)
        #expect(HangarConfig.updating("editor = hx", key: "editor", value: "nvim") == #"editor = "nvim""#)
    }

    @Test func permissionsPreserved() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hangar-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("config.toml")
        try "editor = \"hx\"\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try HangarConfig.save(key: "language", value: "en", to: url)
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        #expect(try String(contentsOf: url, encoding: .utf8) == "editor = \"hx\"\nlanguage = \"en\"\n")
    }

    @Test func notificationBools() throws {
        #expect(try HangarConfig.parse("notifications = false").notifications == false)
        #expect(try HangarConfig.parse("limit_notifications = false").limitNotifications == false)
        let d = try HangarConfig.parse("")
        #expect(d.notifications && d.limitNotifications)
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse(#"notifications = "no""#) }
        #expect(HangarConfig.updating("", key: "notifications", literal: "false") == "notifications = false\n")
        #expect(HangarConfig.updating("notifications = true  # mine", key: "notifications", literal: "false")
            == "notifications = false  # mine")
    }

    @Test func deleteClosedChats() throws {
        #expect(try HangarConfig.parse("").deleteClosedChats == nil)
        #expect(try HangarConfig.parse("delete_closed_chats = 14  # days").deleteClosedChats == .twoWeeks)
        // Not a period: nothing is deleted, the rest of the file holds.
        for bad in ["1", "0", "-7", "\"week\"", "7.5", ""] {
            let c = try HangarConfig.parse("delete_closed_chats = \(bad)\nkeep_awake = false")
            #expect(c.deleteClosedChats == nil && !c.keepAwake, "\(bad)")
        }
    }

    @Test func keepAwakeFlag() throws {
        #expect(try HangarConfig.parse("").keepAwake)
        #expect(try HangarConfig.parse("keep_awake = false").keepAwake == false)
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse(#"keep_awake = "no""#) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-keep-\(UUID()).toml")
        defer { try? FileManager.default.removeItem(at: url) }
        try "language = \"en\"\nnotifications = false\n".write(to: url, atomically: true, encoding: .utf8)
        try HangarConfig.save(key: "keep_awake", literal: "false", to: url)
        let c = try HangarConfig.parse(String(contentsOf: url, encoding: .utf8))
        #expect(!c.keepAwake && c.language == .en && !c.notifications)
    }

    @Test func dockBadgeFlag() throws {
        #expect(try HangarConfig.parse("").dockBadge)
        #expect(try HangarConfig.parse("dock_badge = false").dockBadge == false)
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse(#"dock_badge = "no""#) }
    }

    @Test func checkUpdatesFlag() throws {
        #expect(try HangarConfig.parse("").checkUpdates)
        #expect(try HangarConfig.parse("check_updates = false").checkUpdates == false)
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse(#"check_updates = "no""#) }
    }

    /// Settings → Appearance: the editor theme (the app theme's own by default, HD-109) and the rainbow indents / TODO highlights.
    @Test func editorAppearanceKeys() throws {
        let d = HangarConfig()
        #expect(d.editorPalette == .theme && d.editorRainbowIndent && d.editorTodoHighlight)
        let c = try HangarConfig.parse("editor_palette = \"hangar\"\neditor_rainbow_indent = false\neditor_todo_highlight = false")
        #expect(c.editorPalette == .hangar && !c.editorRainbowIndent && !c.editorTodoHighlight)
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse("editor_palette = \"monokai\"") }
        #expect(throws: HangarConfig.ParseError.self) { try HangarConfig.parse("editor_rainbow_indent = \"yes\"") }
    }

    @Test func defaultsMatchSpec() {
        let c = HangarConfig()
        #expect(c.notifyPermission && c.notifyQuestion && c.notifyDone && c.notifyFailed)
        #expect(c.sounds == ["permission": "default", "question": "default", "done": "", "failed": "default", "limit": "default"])
        #expect(c.notifyWhenActive)
        #expect(c.allowFromNotification == false)
    }

    /// The plain ssh terminal's bell setting is gone (HD-200): a config that still has the line, whatever its value, loads whole,
    /// and saving another setting leaves the line alone.
    @Test(arguments: ["true", "false", "\"on\""]) func theRetiredSshBellIsIgnored(value: String) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-cfg-\(UUID()).toml")
        defer { try? FileManager.default.removeItem(at: url) }
        let line = "ssh_terminal_bell = \(value)"
        try "notify_done = false\n\(line)\ntheme = \"navy\"\n".write(to: url, atomically: true, encoding: .utf8)
        var expected = HangarConfig()
        (expected.notifyDone, expected.theme) = (false, .navy)
        let (config, warning) = HangarConfig.load(from: url)
        #expect(config == expected && warning == nil)
        try HangarConfig.save(key: "dock_badge", literal: "false", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8).contains(line))
        #expect(HangarConfig.load(from: url).warning == nil)
    }

    @Test func newConfigKeysParse() throws {
        let c = try HangarConfig.parse("""
        notify_permission = false
        notify_question = false
        notify_done = false
        notify_failed = false
        notify_when_active = false
        allow_from_notification = true
        sound_permission = "Glass"
        sound_question = ""
        sound_done = "default"
        sound_failed = "whatever"
        sound_limit = ""
        """)
        #expect(!c.notifyPermission && !c.notifyQuestion && !c.notifyDone && !c.notifyFailed)
        #expect(!c.notifyWhenActive && c.allowFromNotification)
        #expect(c.sounds == ["permission": "Glass", "question": "", "done": "default", "failed": "whatever", "limit": ""])
        let d = try HangarConfig.parse("sound_done = \"\"")
        #expect(d.sounds["done"] == "")
    }

    /// The writer's output for the settings page's toggles parses back: a bare false and an empty sound.
    @Test func writerRoundTripsNotifyAndSound() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-cfg-\(UUID()).toml")
        defer { try? FileManager.default.removeItem(at: url) }
        try HangarConfig.save(key: "notify_done", literal: "false", to: url)
        try HangarConfig.save(key: "sound_done", value: "", to: url)
        let c = try HangarConfig.parse(String(contentsOf: url, encoding: .utf8))
        #expect(!c.notifyDone)
        #expect(c.sounds["done"] == "")
        #expect(c.sounds["permission"] == "default")
    }

    /// Integration keys (HD-111): absent = undecided, functions on by default; hosts as plain lists; written lists parse back.
    @Test func integrationKeys() throws {
        let d = try HangarConfig.parse("")
        #expect(d.claudeIntegration == nil && d.codexIntegration == nil)
        #expect(d.claudeHooks && d.claudeLimits && d.claudeMCP && d.codexNotify && d.codexMCP)
        #expect(!d.claudeSkill && !d.codexSkill)  // never installed unless turned on
        #expect(d.integrationHosts.isEmpty && d.integrationHostsSkipped.isEmpty)
        let c = try HangarConfig.parse("""
        claude_integration = true
        claude_hooks = false
        claude_limits = false
        claude_mcp = false
        codex_integration = false
        codex_notify = false
        codex_mcp = false
        claude_skill = true
        integration_hosts = ["devbox", "gpu-box"]
        integration_hosts_skipped = ["lab-01"]
        """)
        #expect(c.claudeIntegration == true && c.codexIntegration == false)
        #expect(!c.claudeHooks && !c.claudeLimits && !c.claudeMCP && !c.codexNotify && !c.codexMCP)
        #expect(c.claudeSkill && !c.codexSkill)
        #expect(c.integrationHosts == ["devbox", "gpu-box"] && c.integrationHostsSkipped == ["lab-01"])
        let text = HangarConfig.updating("", key: "integration_hosts", literal: HangarConfig.listLiteral(["a", "b.c"]))
        #expect(try HangarConfig.parse(text).integrationHosts == ["a", "b.c"])
    }
}
