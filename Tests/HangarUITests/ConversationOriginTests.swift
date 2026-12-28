import AgentStatus
import ControlServer
import Exec
import Foundation
import TestSupport
import Testing
@testable import HangarUI
import Workspace

/// Which conversations a chat owns and where they began (HD-192).
@MainActor @Suite struct ConversationOriginTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-origin-\(UUID())")

    private func makeApp(_ leaf: Leaf? = nil, kind: LeafKind = .claude) -> AppState {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/tmp")
        let t = s.addTask(projectId: p, name: "t")
        if let leaf { s.addResumeTab(taskId: t, kind: leaf.kind, cwd: leaf.cwd, sessionId: leaf.agentSessionId!) } else { s.addTab(taskId: t, kind: kind) }
        return app(s)
    }

    private func app(_ s: WorkspaceState) -> AppState {
        let app = AppState(state: s, store: StateStore(directory: root.appendingPathComponent("state")), config: HangarConfig(),
                           configURL: root.appendingPathComponent("c.toml"), socketPath: "/tmp/hg-test/hangar.sock")
        app.codexRead = nil
        app.keepAwake = .inert()
        app.claudeSettingsURL = root.appendingPathComponent("claude/settings.json")
        app.findAgentDirs = nil
        return app
    }

    private func leaf(_ app: AppState) -> Leaf { app.state.tasks[0].tabs[0].root.leaves[0] }

    private func hook(_ app: AppState, _ kind: HookKind, _ session: String, source: String? = nil, pid: Int32 = 7, tabAgent: Bool = true) {
        app.handle(.event(EventMessage(tab: app.state.tasks[0].tabs[0].id, leaf: leaf(app).id, kind: kind, session: session,
                                       source: source, agentPid: pid, tabAgent: tabAgent)))
    }

    private func launch(_ app: AppState, _ context: LaunchContext) throws -> LaunchMode {
        try app.spec(for: leaf(app), tabId: app.state.tasks[0].tabs[0].id, context: context).1
    }

    private func list(_ app: AppState) -> [String] {
        app.state.tasks[0].conversations.map { $0.id + ":" + ($0.origin?.rawValue ?? "?") }
    }

    private func write(_ id: String, cwd: String = "/tmp") throws {
        let folder = root.appendingPathComponent("claude/projects/-tmp")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "{\"cwd\":\"\(cwd)\"}".write(to: folder.appendingPathComponent(id + ".jsonl"), atomically: true, encoding: .utf8)
    }

    private func uuid() -> String { UUID().uuidString.lowercased() }

    @Test func newTabIsBornHereOnItsFirstPrompt() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        _ = try launch(app, .created(prompt: nil))
        let id = try #require(leaf(app).agentSessionId)
        hook(app, .sessionStart, id, source: "startup")
        #expect(list(app).isEmpty)
        hook(app, .prompt, id)
        hook(app, .prompt, id)
        #expect(list(app) == [id + ":here"])
    }

    @Test func clearAndForkAreBornHere() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        hook(app, .sessionStart, "a", source: "resume")
        hook(app, .sessionStart, "b", source: "clear")
        #expect(list(app).isEmpty)
        hook(app, .prompt, "b")
        hook(app, .sessionStart, "c", source: "fork", pid: 7)
        hook(app, .prompt, "c")
        #expect(list(app) == ["b:here", "c:here"])
    }

    /// Looked at through `/resume` and left: not the chat's. Said something there: it is, as begun elsewhere.
    @Test func resumeCountsOnlyWithAPrompt() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        _ = try launch(app, .created(prompt: nil))
        let own = try #require(leaf(app).agentSessionId)
        hook(app, .sessionStart, own, source: "startup")
        hook(app, .prompt, own)
        hook(app, .sessionStart, "peeked", source: "resume")
        hook(app, .sessionStart, "foreign", source: "resume")
        hook(app, .prompt, "foreign")
        hook(app, .sessionStart, own, source: "resume")
        hook(app, .prompt, own)
        #expect(list(app) == [own + ":here", "foreign:resumed"])
    }

    /// `compact` goes on with the same conversation: it keeps where that one began, also under a new id.
    @Test func compactKeepsTheOrigin() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for (source, origin) in [("resume", "resumed"), ("clear", "here"), ("startup", "?")] {
            // Before any prompt: only what the next prompt will write.
            let quiet = makeApp()
            hook(quiet, .sessionStart, "a", source: source)
            hook(quiet, .sessionStart, "a", source: "compact")
            hook(quiet, .sessionStart, "b", source: "compact")
            #expect(list(quiet).isEmpty)
            hook(quiet, .prompt, "b")
            #expect(list(quiet) == ["b:" + origin], "\(source)")
            // After one: the new id belongs to the chat at once.
            let spoken = makeApp()
            hook(spoken, .sessionStart, "a", source: source)
            hook(spoken, .prompt, "a")
            hook(spoken, .sessionStart, "b", source: "compact")
            #expect(list(spoken) == ["a:" + origin, "b:" + origin], "\(source)")
        }
    }

    /// History's «Продолжить», and a relaunch between `/clear` and the first prompt.
    @Test func continuedAndRelaunchedTabs() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = uuid()
        try write(id)
        let app = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
        #expect(try launch(app, .restored).restoring)
        hook(app, .sessionStart, id, source: "resume")
        hook(app, .prompt, id)
        #expect(list(app) == [id + ":resumed"])
        let after = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: "cleared"))
        hook(after, .prompt, "cleared")
        #expect(list(after) == ["cleared:?"])
    }

    @Test func codexIsNotedWithoutAnOrigin() {
        let app = makeApp(kind: .codex)
        app.handle(.event(EventMessage(tab: app.state.tasks[0].tabs[0].id, leaf: leaf(app).id, kind: .codexNotify, session: "x")))
        #expect(app.state.tasks[0].conversations == [ChatConversation(agent: .codex, id: "x", origin: nil)])
    }

    /// A nested `claude -p` (another pid) is not the chat's.
    @Test func nestedAgentIsNotNoted() {
        let app = makeApp()
        hook(app, .sessionStart, "own", source: "clear")
        app.handle(.event(EventMessage(tab: app.state.tasks[0].tabs[0].id, leaf: leaf(app).id, kind: .prompt, session: "nested", agentPid: 99)))
        #expect(list(app).isEmpty)
    }

    /// Its record is gone: a new conversation under a new id, and the tab says so; one nothing was said in starts silently.
    @Test func lostConversationSaysSo() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for (origin, lost) in [(ChatConversation.Origin?.some(.here), LostConversation.spoken), (.some(.resumed), .spoken), (nil, .unknown)] {
            let id = uuid()
            let app = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
            app.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: origin)) }
            let mode = try launch(app, .restored)
            let new = try #require(leaf(app).agentSessionId)
            #expect(mode.lost == lost && !mode.restoring && new != id)
            hook(app, .prompt, new)
            #expect(list(app).last == new + ":here")
        }
        let silent = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: uuid()))
        let before = leaf(silent).agentSessionId
        #expect(try launch(silent, .restored).lost == nil && leaf(silent).agentSessionId == before)
    }

    /// Nobody knows whether the conversation is there: nothing starts, the id stays; once readable it resumes.
    @Test func unreadableFolderStartsNothing() throws {
        let id = uuid()
        try write(id)
        let projects = root.appendingPathComponent("claude/projects").path
        let folder = projects + "/-tmp"
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
        app.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: .here)) }
        for path in [projects, folder] {
            try #require(chmod(path, 0) == 0)
            #expect(throws: LaunchError.conversationsUnreadable(path)) { try launch(app, .restored) }
            chmod(path, 0o700)
            #expect(leaf(app).agentSessionId == id)
        }
        #expect(try launch(app, .restored).restoring)
    }

    /// A launch that waits or cannot start leaves the tab's id alone: the next one still finds or misses the same conversation.
    @Test func failedLaunchKeepsTheId() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = uuid()
        let app = makeApp(Leaf(kind: .claude, cwd: root.path + "/gone", agentSessionId: id))
        app.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: .here)) }
        #expect(throws: LaunchError.missingCwd(root.path + "/gone")) { try launch(app, .restored) }
        #expect(leaf(app).agentSessionId == id)
        try FileManager.default.createDirectory(atPath: root.path + "/gone", withIntermediateDirectories: true)
        #expect(try launch(app, .restored).lost == .spoken)
    }

    /// Before `CLAUDE_CONFIG_DIR` is known, «not found» proves nothing.
    @Test func unknownClaudeFolderNeverSaysLost() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = uuid()
        let app = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
        app.findAgentDirs = { nil }  // never asked yet
        app.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: .here)) }
        #expect(try launch(app, .restored).lost == nil && leaf(app).agentSessionId == id)
    }

    /// The user is never locked out: still unreadable after ↩, a new conversation starts and says why; the old one stays listed.
    @Test func unreadableFolderHasAWayOn() throws {
        let id = uuid(), folder = root.appendingPathComponent("claude/projects/-tmp").path
        try write(id)
        defer { chmod(folder, 0o700); try? FileManager.default.removeItem(at: root) }
        let app = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
        app.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: .here)) }
        #expect(try launch(app, .retryOrNew).restoring)
        chmod(folder, 0)
        let mode = try launch(app, .retryOrNew)
        #expect(mode.lost == .unreadable(folder) && !mode.restoring && leaf(app).agentSessionId != id)
        #expect(list(app) == [id + ":here"])
    }

    /// Somebody else's closed folder in `projects` stops no tab: the conversation would not be opened from there anyway.
    @Test func foreignUnreadableFolderStopsNothing() throws {
        let folder = root.appendingPathComponent("claude/projects/-elsewhere").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        chmod(folder, 0)
        defer { chmod(folder, 0o700); try? FileManager.default.removeItem(at: root) }
        // Nothing known to be said in it: silently, under its id.
        let id = uuid(), quiet = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
        #expect(try launch(quiet, .restored).lost == nil && leaf(quiet).agentSessionId == id)
        let spoken = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
        spoken.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: .here)) }
        #expect(try launch(spoken, .restored).lost == .unreadable(folder) && leaf(spoken).agentSessionId != id)
        // Its own folder closed, but nothing was said: no reason to wait either.
        let own = root.appendingPathComponent("claude/projects/-tmp").path
        try FileManager.default.createDirectory(atPath: own, withIntermediateDirectories: true)
        chmod(own, 0)
        defer { chmod(own, 0o700) }
        #expect(try launch(makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: uuid())), .restored).lost == nil)
    }

    /// The login shell did not answer: `~/.claude` is a guess, so nothing found there proves anything. Asked again, it answers.
    @Test func silentShellReplacesNoConversation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for recorded in [nil, "/elsewhere"] {
            let id = uuid()
            if let recorded { try write(id, cwd: recorded) }
            let app = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
            app.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: .here)) }
            app.findAgentDirs = { nil }
            _ = await app.integrationFiles()
            #expect(!app.claudeFolderKnown)
            let mode = try launch(app, .restored)
            #expect(mode.restoring && mode.lost == nil && !mode.unlinked && leaf(app).agentSessionId == id)
            let real = root.appendingPathComponent("real").path
            app.findAgentDirs = { (real, nil) }
            _ = try launch(app, .restored)
            #expect(await waitUntil { app.claudeFolderKnown })
            #expect(app.claudeConfigDir.path == real)
            #expect(try launch(app, .restored).lost == .spoken)
        }
    }

    /// `CLAUDE_CODE_SHELL_PREFIX`: every hook runs under its own pid. The tab's marked prompt still counts, a foreign one never.
    @Test func everyHookWithItsOwnPid() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        _ = try launch(app, .created(prompt: nil))
        let own = try #require(leaf(app).agentSessionId)
        hook(app, .sessionStart, own, source: "startup", pid: 11)
        hook(app, .prompt, "stranger", pid: 12)
        hook(app, .prompt, own, pid: 13, tabAgent: false)
        #expect(list(app).isEmpty)
        hook(app, .prompt, own, pid: 14)
        #expect(list(app) == [own + ":here"])
        hook(app, .sessionStart, "foreign", source: "resume", pid: 15)
        hook(app, .prompt, "foreign", pid: 16)
        hook(app, .sessionStart, "next", source: "compact", pid: 17)
        hook(app, .prompt, "next", pid: 18)
        #expect(list(app) == [own + ":here", "foreign:resumed", "next:resumed"])
    }

    /// Hangar chose the id in this run: born here, also when the agent is started again before anything was said. An id it only
    /// found in the state may be a foreign conversation of another `CLAUDE_CONFIG_DIR`.
    @Test func onlyAnIdChosenByHangarIsBornHere() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let mode = try launch(app, .created(prompt: nil)), id = try #require(leaf(app).agentSessionId)
        _ = try launch(app, .relaunch(previous: mode, exitCode: 0))
        #expect(leaf(app).agentSessionId == id)
        hook(app, .prompt, id)
        #expect(list(app) == [id + ":here"])
        let found = uuid(), other = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: found))
        _ = try launch(other, .restored)
        hook(other, .sessionStart, found, source: "startup")
        hook(other, .prompt, found)
        #expect(list(other) == [found + ":?"])
    }

    /// Six restored tabs and a silent shell: one login shell at a time, its answer is everybody's.
    @Test func oneShellForAllTabs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: uuid()))
        app.findAgentDirs = { nil }
        _ = await app.integrationFiles()
        var asked = 0, running = 0, most = 0
        let real = root.appendingPathComponent("real").path
        app.findAgentDirs = {
            asked += 1; running += 1; most = max(most, running)
            try? await Task.sleep(for: .milliseconds(50))
            running -= 1
            return (real, nil)
        }
        for _ in 0..<6 { _ = try launch(app, .restored) }
        async let one = app.integrationFiles(), two: Void = app.learnClaudeFolder()
        let file = await one.claude.path
        await two
        #expect(await waitUntil { app.claudeFolderKnown })
        #expect(file == real + "/settings.json" && app.claudeConfigDir.path == real)
        // Also after the waiting launches had their turn.
        for _ in 0..<20 { await Task.yield() }
        #expect(asked == 1 && most == 1)
    }

    /// The shell stays silent and claude finds nothing to resume: one line, then ↩ starts a new one. A conversation that did
    /// resume here goes on being resumed, whatever its agent ended with.
    @Test func failedResumeUnderASilentShellHasAWayOn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for resumed in [false, true] {
            let id = uuid(), app = makeApp(Leaf(kind: .claude, cwd: "/tmp", agentSessionId: id))
            app.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: .here)) }
            app.findAgentDirs = { nil }
            _ = await app.integrationFiles()
            let first = try launch(app, .restored)
            #expect(first.restoring)
            if resumed { hook(app, .sessionStart, id, source: "resume") }
            #expect(try launch(app, .relaunch(previous: first, exitCode: 0)).restoring)
            if resumed {
                #expect(try launch(app, .relaunch(previous: first, exitCode: 1)).restoring)
                continue
            }
            // No hooks to tell of it, but it did run: whatever it ended with, it goes on.
            var used = first
            used.used = true
            #expect(try launch(app, .relaunch(previous: used, exitCode: 1)).restoring)
            #expect(throws: LaunchError.conversationNotResumed) { try launch(app, .relaunch(previous: first, exitCode: 1)) }
            #expect(leaf(app).agentSessionId == id)
            let new = try launch(app, .retryOrNew)
            #expect(new.lost == .notResumed && !new.restoring && leaf(app).agentSessionId != id && list(app) == [id + ":here"])
        }
    }
}
