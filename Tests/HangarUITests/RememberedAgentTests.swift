import AgentStatus
import ControlServer
import Exec
import Foundation
import Testing
@testable import HangarUI
import TestSupport
import Workspace

/// Hangar relaunched: the agents it knew to run in a server's tmux are «неизвестно» until heard, connected or not (HD-202).
@MainActor @Suite struct RememberedAgentTests {
    typealias Harness = RemoteHostsTests.Harness

    /// A failure shows in seconds, not in `waitUntil`'s minute.
    private func soon(_ cond: () -> Bool) async -> Bool { await waitUntil(polls: 500, cond) }

    /// A fake tmux: `list-sessions` prints `<root>/sessions`, or hangs while `<root>/hang-list` is there.
    private func tmux(_ h: Harness) async throws {
        h.app.autoUpgradeRemote = false
        let tmux = h.bin + "/tmux"
        try writeScript("#!/bin/sh\nb=${0%/*}\n[ \"$3\" = list-sessions ] && [ -f \"${b%/*}/hang-list\" ] && { echo $$ > \"${b%/*}/tool.pid\"; exec sleep 300; }\n[ \"$3\" = list-sessions ] && cat \"${b%/*}/sessions\" || echo 'tmux 3.4'\n", to: tmux)
        try await RemoteHostsTests.run(tmux, ["-V"])
    }

    private func sessions(_ h: Harness, _ lines: [String]) throws {
        try lines.joined(separator: "\n").write(toFile: h.root + "/sessions", atomically: true, encoding: .utf8)
    }

    /// The next run of Hangar: what state.json held, the same fake server.
    private func relaunch(_ h: Harness) throws -> AppState {
        let saved = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(h.app.savedState))
        h.remote.stopAll()
        let dir = URL(fileURLWithPath: h.root + "/2")
        let app = AppState(state: saved, store: StateStore(directory: dir), config: HangarConfig(),
                           configURL: dir.appendingPathComponent("c.toml"), socketPath: h.root + "/2.sock")
        app.codexRead = nil
        app.keepAwake = .inert()
        app.watchExit = { _, _ in {} }
        app.autoUpgradeRemote = false
        app.remote = app.makeRemoteHosts(paths: SSHPaths(stateDir: h.root + "/2"), sshPath: h.ssh, schedule: { _, _ in {} }, isActive: { true })
        app.remote.connectTimeout = 600
        app.remote.checkTimeout = 600
        app.remote.forwardTimeout = 600
        app.survivorsTimeout = 600
        return app
    }

    private func connect(_ app: AppState) async -> Bool {
        var started = false
        app.onHostConnected = { _ in started = true }
        guard await app.remote.connect("dev") == .connected else { return false }
        return await soon { started }
    }

    private func told(_ app: AppState, _ l: UUID) -> String { app.unknownText([app.leaf(id: l)].compactMap { $0 }) }

    private func send(_ app: AppState, _ l: (tab: UUID, leaf: UUID), _ kind: HookKind, session: String = "s", source: String? = nil) {
        var m = EventMessage(tab: l.tab, leaf: l.leaf, kind: kind, session: session)
        m.source = source
        app.handleRemote(host: "dev", .event(m))
    }

    private func shell(_ h: Harness) throws -> (tab: UUID, leaf: UUID) {
        let task = try #require(h.app.task(ofAgentLeaf: h.leaf("dev").leaf))
        var tab = UUID()
        h.app.perform { tab = $0.addTab(taskId: task.id, kind: .shell) }
        let leaf = try #require(h.app.state.tasks.first { $0.id == task.id }?.tabs.first { $0.id == tab }).root.leaves[0].id
        return (tab, leaf)
    }

    @Test func aKnownAgentIsUnknownUntilHeard() async throws {
        defer { L10n.language = .system }
        let h = try await Harness(); defer { h.cleanup() }
        try await tmux(h)
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev"), local = h.leaf("local"), other = h.leaf("other"), plain = try shell(h)
        send(h.app, dev, .prompt)
        h.app.handle(.event(EventMessage(tab: local.tab, leaf: local.leaf, kind: .prompt, session: "l")))
        try sessions(h, [dev, plain].map { remoteSessionName($0.leaf) })
        let app = try relaunch(h); defer { app.remote.stopAll() }
        L10n.language = .ru
        // Not connected yet, then unreachable.
        #expect(app.state(ofLeaf: dev.leaf) == .unknown && told(app, dev.leaf) == "неизвестно: нет связи")
        for l in [local, other, plain] { #expect(app.state(ofLeaf: l.leaf) == .idle) }
        try h.flag("fail", "refused")
        _ = await app.remote.connect("dev")
        #expect(app.state(ofLeaf: dev.leaf) == .unknown && told(app, dev.leaf) == "неизвестно: нет связи")
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        #expect(await connect(app))
        #expect(app.state(ofLeaf: dev.leaf) == .unknown && told(app, dev.leaf) == "неизвестно: Hangar перезапущен")
        for l in [local, other, plain] { #expect(app.state(ofLeaf: l.leaf) == .idle) }
        send(app, dev, .tool)
        #expect(app.state(ofLeaf: dev.leaf) == .working)
    }

    @Test func aHangingListLeavesItUnknown() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try await tmux(h)
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev")
        send(h.app, dev, .stop)
        let app = try relaunch(h); defer { app.remote.stopAll() }
        try "".write(toFile: h.root + "/hang-list", atomically: true, encoding: .utf8)
        app.survivorsTimeout = 0.5
        #expect(await connect(app))
        #expect(app.state(ofLeaf: dev.leaf) == .unknown)
    }

    /// Its tmux session is gone, or tmux itself: nothing runs there, now and after the next launch.
    @Test(arguments: [true, false]) func aGoneSessionHasNoStatus(list: Bool) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try await tmux(h)
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev")
        send(h.app, dev, .prompt)
        try sessions(h, ["hangar-other"])
        let app = try relaunch(h); defer { app.remote.stopAll() }
        #expect(app.state(ofLeaf: dev.leaf) == .unknown)
        if !list { try FileManager.default.removeItem(atPath: h.bin + "/tmux") }
        #expect(await connect(app))
        #expect(app.state(ofLeaf: dev.leaf) == .idle)
        #expect(try !saved(app).contains("agentRuns"))
    }

    /// A claude run by hand in a server's shell: the shell alone has no status, and it may have ended while Hangar was closed.
    @Test(arguments: ["zsh", "-bash", "claude"]) func aShellIsUnknownOnlyWithItsAgent(command: String) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try await tmux(h)
        #expect(await h.remote.connect("dev") == .connected)
        let plain = try shell(h)
        send(h.app, plain, .prompt)
        try sessions(h, [remoteSessionName(plain.leaf) + " " + command])
        let app = try relaunch(h); defer { app.remote.stopAll() }
        #expect(app.state(ofLeaf: plain.leaf) == .unknown)
        #expect(await connect(app))
        #expect(app.state(ofLeaf: plain.leaf) == (command == "claude" ? .unknown : .idle))
        guard command == "claude" else { return }
        // A `claude -p` of the agent there, heard from its start or only at its end, does not end it.
        let own = try saved(app).contains("agentRuns")
        send(app, plain, .sessionEnd, session: "child", source: "other")
        #expect(own && app.state(ofLeaf: plain.leaf) == .unknown)
        send(app, plain, .sessionStart, session: "child2", source: "startup")
        for kind in [HookKind.prompt, .stop] { send(app, plain, kind, session: "child2") }
        send(app, plain, .sessionEnd, session: "child2", source: "other")
        #expect(app.state(ofLeaf: plain.leaf) == .unknown)
        #expect(try saved(app).contains("agentRuns"))
        send(app, plain, .sessionEnd, source: "prompt_input_exit")
        #expect(app.state(ofLeaf: plain.leaf) == .idle)
        #expect(try !saved(app).contains("agentRuns"))
    }

    @Test func aServerThatTellsNothingSaysSo() async throws {
        defer { L10n.language = .system }
        let h = try await Harness(); defer { h.cleanup() }
        try await tmux(h)
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev")
        send(h.app, dev, .prompt)
        try sessions(h, [remoteSessionName(dev.leaf)])
        let app = try relaunch(h); defer { app.remote.stopAll() }
        try h.flag("noforward")
        #expect(await connect(app))
        L10n.language = .ru
        #expect(app.state(ofLeaf: dev.leaf) == .unknown && told(app, dev.leaf) == "неизвестно: сервер не передаёт статусы")
    }

    /// Only a live agent is remembered: not one that ended, not one without tmux (it dies with the connection), not an archived one.
    @Test func whatEndedIsForgotten() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        let dev = h.leaf("dev")
        send(h.app, dev, .prompt)
        #expect(try !saved(h.app).contains("agentRuns"))  // no tmux there
        try await tmux(h)
        await h.remote.recheck("dev")
        send(h.app, dev, .stop)
        #expect(try saved(h.app).contains("agentRuns"))
        h.app.signal(.exited(code: 0), leaf: dev.leaf)
        #expect(try !saved(h.app).contains("agentRuns"))
        send(h.app, dev, .sessionStart, source: "resume")
        #expect(try saved(h.app).contains("agentRuns"))
        // Given up on: it lives on in tmux.
        h.app.remote.onUnreachable?("dev")
        #expect(try saved(h.app).contains("agentRuns"))
        h.app.archive(taskId: try #require(h.app.task(ofAgentLeaf: dev.leaf)).id)
        #expect(try !saved(h.app).contains("agentRuns"))
    }

    private func saved(_ app: AppState) throws -> String {
        String(decoding: try JSONEncoder().encode(app.savedState), as: UTF8.self)
    }

    // MARK: Hooks

    /// Hooks that could not be put on the server are one warning at the server, no status in its rows.
    @Test func missingHooksAreTheServersWarning() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try h.app.setConfig("claude_integration", flag: true) { $0.claudeIntegration = true }
        try h.app.setConfig("claude_hooks", flag: true) { $0.claudeHooks = true }
        h.app.setHostDecision("dev", connect: true)
        for (tool, says) in [("claude", "2.1.300 (Claude Code)"), ("tmux", "tmux 3.4")] {
            try writeScript("#!/bin/sh\necho '\(says)'\n", to: h.bin + "/" + tool)
        }
        let settings = h.home + "/.claude/settings.json"
        try FileManager.default.createDirectory(atPath: h.home + "/.claude", withIntermediateDirectories: true)
        try "{ not json".write(toFile: settings, atomically: true, encoding: .utf8)
        #expect(await h.remote.connect("dev") == .connected)
        #expect(await soon { if case .failed = h.app.integrations.marks[.claude]?["dev"] { true } else { false } })
        #expect(await soon { remoteAddWarnings(h.remote.hosts["dev"]!).contains { $0.contains("hooks") } })
        await h.remote.recheck("dev")  // the script is there by now: nothing else is wrong
        #expect(h.remote.hosts["dev"]?.needsAttention == true)
        #expect(h.app.state(ofLeaf: h.leaf("dev").leaf) == .idle)
        // Mended there: the check puts the hooks in and the warning goes.
        try "{}".write(toFile: settings, atomically: true, encoding: .utf8)
        await h.app.applyHost("dev")
        #expect(h.remote.hosts["dev"]?.needsAttention == false)
        // Hooks turned off are the user's choice, no warning.
        try "{ not json".write(toFile: settings, atomically: true, encoding: .utf8)
        await h.app.applyHost("dev")
        #expect(h.remote.hosts["dev"]?.needsAttention == true)
        try h.app.setConfig("claude_hooks", flag: false) { $0.claudeHooks = false }
        await h.app.applyHost("dev")
        #expect(h.remote.hosts["dev"]?.needsAttention == false)
    }
}
