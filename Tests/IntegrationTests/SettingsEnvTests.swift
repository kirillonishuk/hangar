import Foundation
import Testing
@testable import Integration

/// Hangar's writes to Claude's settings keep the user's `env` (a proxy) and every key it does not own.
private let withEnv = #"""
{
  "env": {
    "HTTPS_PROXY": "http://p:1",
    "OTHER": "x"
  },
  "model": "opus",
  "permissions": {
    "allow": [
      "Bash(ls:*)"
    ]
  }
}

"""#

private func env(_ text: String) throws -> JSONValue? {
    guard case .object(let root) = try parseJSON(text) else { return nil }
    return root["env"]
}

@Suite struct SettingsEnvTests {
    let expectedEnv = JSONValue.object([
        JSONMember(key: "HTTPS_PROXY", value: .string("http://p:1")),
        JSONMember(key: "OTHER", value: .string("x")),
    ])

    @Test func userSettingsKeepEnvOnApplyAndRemove() throws {
        let ours = localOwnership(cli: "/A/hangar", exists: { _ in true })
        let on = try #require(try claudeApply(withEnv, cli: "/A/hangar", hooks: true, statusline: true, ours: ours))
        #expect(try env(on) == expectedEnv)
        #expect(on.contains("\"model\": \"opus\"") && on.contains("Bash(ls:*)") && on.contains("/A/hangar event stop"))
        let off = try #require(try claudeApply(on, cli: "/A/hangar", hooks: false, statusline: false, ours: ours))
        #expect(off == withEnv)
        #expect(try env(claudeUninstall(on)) == expectedEnv)
        #expect(try env(claudeInstall(withEnv, cli: "/A/hangar")) == expectedEnv)
    }

    @Test func userSettingsFileKeepsEnv() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("env-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try withEnv.write(to: url, atomically: true, encoding: .utf8)
        let ours = localOwnership(cli: "/A/hangar", exists: { _ in true })
        _ = try claudeApplyFile(url, cli: "/A/hangar", hooks: true, statusline: true, ours: ours, now: Date())
        #expect(try env(String(contentsOf: url, encoding: .utf8)) == expectedEnv)
        _ = try claudeApplyFile(url, cli: "/A/hangar", hooks: false, statusline: false, ours: ours, now: Date())
        #expect(try String(contentsOf: url, encoding: .utf8) == withEnv)
    }

    @Test func projectLocalSettingsKeepEnv() throws {
        let shared = #"{"statusLine": {"type": "command", "command": "sl.sh"}}"#
        guard case .write(let on)? = try projectStatuslineApply(shared: shared, local: withEnv, cli: "/A/hangar") else {
            Issue.record("no write"); return
        }
        #expect(try env(on) == expectedEnv)
        guard case .write(let off)? = try projectStatuslineRevert(local: on) else { Issue.record("no revert"); return }
        #expect(off == withEnv)
    }

    // HD-170: the check before every write — what Hangar does not own stays exactly as it was.
    private let mixed = #"""
    {
      "env": {
        "HTTPS_PROXY": "http://p:1"
      },
      "hooks": {
        "Stop": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "notify-send done"
              },
              {
                "type": "command",
                "command": "'/A/hangar' event stop && say hi"
              }
            ]
          }
        ]
      },
      "statusLine": {
        "type": "command",
        "command": "~/sl.sh",
        "padding": 1
      }
    }

    """#

    @Test func guardPassesOnApplyAndUndo() throws {
        let ours = localOwnership(cli: "/A/hangar", exists: { _ in true })
        let before = try rootObject(mixed)
        let on = try #require(try claudeApply(mixed, cli: "/A/hangar", hooks: true, statusline: true, ours: ours))
        _ = try printKeepingForeign(before, rootObject(on)) { userStatusline($0, ours: ours) }
        #expect(on.contains("--then '~/sl.sh'") && on.contains("notify-send done"))
        let off = try #require(try claudeApply(on, cli: "/A/hangar", hooks: false, statusline: false, ours: ours))
        #expect(off == mixed)
    }

    @Test func guardRefusesForeignChanges() throws {
        let ours = localOwnership(cli: "/A/hangar", exists: { _ in true })
        let before = try rootObject(mixed)
        let on = try rootObject(try #require(try claudeApply(mixed, cli: "/A/hangar", hooks: true, statusline: true, ours: ours)))
        func refused(_ change: (inout [JSONMember]) -> Void) {
            var after = on
            change(&after)
            #expect(throws: IntegrationError.foreignChanged) { try printKeepingForeign(before, after) { userStatusline($0, ours: ours) } }
        }
        refused { $0["env"] = nil }
        refused { $0["model"] = .string("opus") }
        refused { root in  // the user's `notify-send` handler goes, Hangar's stay
            guard case .object(var events)? = root["hooks"], case .array(var groups)? = events["Stop"],
                  case .object(var g) = groups[0], case .array(var handlers)? = g["hooks"] else { return }
            handlers.removeFirst()
            g["hooks"] = .array(handlers); groups[0] = .object(g); events["Stop"] = .array(groups); root["hooks"] = .object(events)
        }
        refused { root in  // the compound command is the user's (HD-096)
            guard case .object(var events)? = root["hooks"], case .array(var groups)? = events["Stop"],
                  case .object(var g) = groups[0], case .array(var handlers)? = g["hooks"] else { return }
            handlers.remove(at: 1)
            g["hooks"] = .array(handlers); groups[0] = .object(g); events["Stop"] = .array(groups); root["hooks"] = .object(events)
        }
        refused { $0["statusLine"] = nil }  // the wrapped user line would be lost
        refused { root in
            guard case .object(var sl)? = root["statusLine"] else { return }
            sl["padding"] = nil
            root["statusLine"] = .object(sl)
        }
    }

    @Test func refusedChangeLeavesTheFileUntouched() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("guard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try mixed.write(to: url, atomically: true, encoding: .utf8)
        #expect(throws: IntegrationError.foreignChanged) {
            _ = try applyUserFile(url, now: Date()) { text in  // a broken writer: Hangar's change plus a dropped `env`
                let before = try rootObject(text)
                var after = before
                after["hooks"] = nil
                after["env"] = nil
                return try printKeepingForeign(before, after) { userStatusline($0, ours: { $0 == "/A/hangar" }) }
            }
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == mixed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["settings.json"])  // no backup either
    }

    // A release copy at /A wrapped a dev copy's line at /B: /B's command is the user's part, kept both ways.
    @Test func anotherCopysWrappedLineSurvivesApplyAndUndo() throws {
        let ours: (String) -> Bool = { $0 == "/A/hangar" || $0 == "/A2/hangar" }  // /A2: the same app, moved
        let settings = #"{"statusLine": {"type": "command", "command": "'/A/hangar' statusline --then '/B/hangar statusline'"}}"#
        let on = try #require(try claudeApply(settings, cli: "/A2/hangar", hooks: true, statusline: true, ours: ours))
        #expect(on.contains(#""command": "/A2/hangar statusline --then '/B/hangar statusline'""#) && on.contains("event stop"))
        let off = try #require(try claudeApply(settings, cli: "/A/hangar", hooks: false, statusline: false, ours: ours))
        #expect(off.contains(#""command": "/B/hangar statusline""#))

        let toml = "notify = [\"/A/hangar\", \"event\", \"codex-notify\", \"--then\", \"/B/hangar\", \"event\", \"codex-notify\"]\n"
        #expect(try codexApply(toml, cli: "/A2/hangar", notify: true, ours: ours)
            == toml.replacingOccurrences(of: "\"/A/hangar\"", with: "\"/A2/hangar\""))
        #expect(try codexApply(toml, cli: "/A/hangar", notify: false, ours: ours)
            == "notify = [\"/B/hangar\", \"event\", \"codex-notify\"]\n")
    }

    // /A wrapped /B's wrapper; /B's app is gone, so /B counts as ours too: turning /A off still writes /B's line.
    @Test func nestedWrapperOfAGoneCopyUnwraps() throws {
        let ours: (String) -> Bool = { $0 == "/A/hangar" || $0 == "/B/hangar" }
        let settings = #"{"statusLine": {"type": "command", "command": "/A/hangar statusline --then '/B/hangar statusline --then user'"}}"#
        let off = try #require(try claudeApply(settings, cli: "/A/hangar", hooks: false, statusline: false, ours: ours))
        #expect(off.contains(#""command": "/B/hangar statusline --then user""#))
        let toml = "notify = [\"/A/hangar\", \"event\", \"codex-notify\", \"--then\", \"/B/hangar\", \"event\", \"codex-notify\", \"--then\", \"say\"]\n"
        #expect(try codexApply(toml, cli: "/A/hangar", notify: false, ours: ours)
            == "notify = [\"/B/hangar\", \"event\", \"codex-notify\", \"--then\", \"say\"]\n")
    }

    @Test func projectWrappedLineOfAnotherCopySurvives() throws {
        let local = #"{"statusLine": {"type": "command", "command": "'/A/hangar' statusline --project-wrapped --then '/B/hangar statusline'"}}"#
        guard case .write(let moved)? = try projectStatuslineApply(shared: nil, local: local, cli: "/A2/hangar") else {
            Issue.record("no write"); return
        }
        #expect(moved.contains(#"/A2/hangar statusline --project-wrapped --then '/B/hangar statusline'"#))
        guard case .write(let off)? = try projectStatuslineRevert(local: local) else { Issue.record("no revert"); return }
        #expect(off.contains(#""command": "/B/hangar statusline""#))
        #expect(try projectStatuslineApply(shared: nil, local: #"{"statusLine": {"command": "/B/hangar statusline"}}"#,
                                           cli: "/A/hangar") == nil)  // another copy's bare line is left alone
    }

    // The real apply functions must call the guard: these fail if the call goes from `claudeApply` / `codexApply`.
    @Test func applyCallsTheGuard() throws {
        let ours = localOwnership(cli: "/A/hangar", exists: { _ in true })
        let settings = #"{"env": {"HTTPS_PROXY": "http://p:1"}}"#
        #expect(throws: IntegrationError.foreignChanged) {
            try claudeApply(settings, cli: "/A/hangar", hooks: true, statusline: false, ours: ours) { $0["env"] = nil }  // a broken edit
        }
        let toml = "notify = [\"say\"]\n\n[profiles.x]\nmodel = \"o4\"\n"
        #expect(throws: IntegrationError.foreignChanged) {
            try codexApply(toml, cli: "/A/hangar", notify: true, ours: ours) { text, cli throws(IntegrationError) in
                try codexInstall(text, cli: cli).replacingOccurrences(of: "model = \"o4\"", with: "")  // a broken edit
            }
        }
    }

    @Test func codexGuardKeepsOtherKeys() throws {
        let toml = "model = \"o3\"\nnotify = [\"say\", \"hi\"] # mine\n\n[profiles.x]\nmodel = \"o4\"\n"
        let ours = localOwnership(cli: "/A/hangar", exists: { _ in true })
        let on = try #require(try codexApply(toml, cli: "/A/hangar", notify: true, ours: ours))
        #expect(try foreignCodex(toml, ours: ours) == foreignCodex(on, ours: ours))
        #expect(try codexApply(on, cli: "/A/hangar", notify: false, ours: ours) == toml)
        #expect(try foreignCodex(toml, ours: ours) != foreignCodex(on.replacingOccurrences(of: "\"o4\"", with: "\"o5\""), ours: ours))
        #expect(try foreignCodex(toml, ours: ours) != foreignCodex(on.replacingOccurrences(of: "\"hi\"", with: "\"bye\""), ours: ours))
        #expect(try foreignCodex(toml, ours: ours) != foreignCodex(on.replacingOccurrences(of: " # mine", with: ""), ours: ours))
    }
}
