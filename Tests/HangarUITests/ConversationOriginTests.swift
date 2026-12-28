import AgentStatus
import ControlServer
import Exec
import Foundation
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

    private func hook(_ app: AppState, _ kind: HookKind, _ session: String, source: String? = nil, pid: Int32 = 7) {
        app.handle(.event(EventMessage(tab: app.state.tasks[0].tabs[0].id, leaf: leaf(app).id, kind: kind, session: session,
                                       source: source, agentPid: pid, tabAgent: true)))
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
        for path in [projects, folder] {
            try #require(chmod(path, 0) == 0)
            #expect(throws: LaunchError.conversationsUnreadable) { try launch(app, .restored) }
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
        app.findAgentDirs = { (nil, nil) }
        app.perform { $0.recordConversation(taskId: $0.tasks[0].id, ChatConversation(agent: .claude, id: id, origin: .here)) }
        #expect(try launch(app, .restored).lost == nil && leaf(app).agentSessionId == id)
    }
}
