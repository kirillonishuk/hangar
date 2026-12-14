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
}
