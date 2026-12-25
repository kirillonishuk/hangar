import AgentStatus
import ControlServer
import Foundation
import Testing
@testable import HangarUI
import Workspace

/// ⌘-click on a path an agent printed after it moved to another folder than its tab's (HD-173).
@MainActor @Suite struct TerminalLinkFlowTests {
    private static let doc = "docs/tasks/T-1/PLAN.md"

    /// repo/.claude/worktrees/w/docs/tasks/T-1/PLAN.md exists only in the copy; both agent tabs start in repo.
    private func make(_ kinds: [LeafKind] = [.claude, .claude]) throws -> (app: AppState, base: String, repo: String, copy: String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("link flow \(UUID().uuidString)").path
        let repo = base + "/repo", copy = repo + "/.claude/worktrees/w"
        try write(copy + "/" + Self.doc)
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: repo)
        let t = s.addTask(projectId: p, name: "t")
        for kind in kinds { s.addTab(taskId: t, kind: kind) }
        s.select(taskId: t)
        let dir = URL(fileURLWithPath: base + "/state")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        app.codexRead = nil
        return (app, base, repo, copy)
    }

    private func write(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: path))
    }

    private func leaf(_ app: AppState, _ n: Int) -> UUID { app.state.tasks[0].tabs[n].root.leaves[0].id }

    private func hook(_ app: AppState, _ n: Int, _ kind: HookKind, cwd: String, session: String = "s1", pid: Int32? = nil,
                      subagent: Bool = false) {
        var e = EventMessage(tab: app.state.tasks[0].tabs[n].id, leaf: leaf(app, n), kind: kind, session: session, agentPid: pid,
                             tabAgent: pid == nil ? nil : true, cwd: cwd)
        if subagent { e.inSubagent = true }
        app.handle(.event(e))
    }

    /// Files opened in editor tabs.
    private func opened(_ app: AppState) -> [String] {
        app.state.tasks[0].tabs.flatMap(\.root.leaves).filter { $0.kind == .editor }.compactMap(\.openFile)
    }

    /// The owner's case: the tab started in the project's folder, the agent entered `.claude/worktrees/<name>` mid-turn.
    @Test func opensFromTheWorktreeTheAgentEntered() throws {
        let f = try make()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        hook(f.app, 0, .prompt, cwd: f.repo, pid: 7)
        hook(f.app, 0, .tool, cwd: f.copy)  // the installed PostToolUse hook, no pid
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 0))
        #expect(opened(f.app) == [f.copy + "/" + Self.doc])
        #expect(f.app.state.tasks[0].tabs.last?.preview == true)
        #expect(f.app.inspector.segment == .files)
    }

    /// The agent went down into the copy but prints from the copy's top; the main checkout has the same file.
    @Test func pathFromTheTopOfTheAgentsCheckout() throws {
        let f = try make()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        let main = f.repo + "/" + Self.doc, sub = f.copy + "/packages/api"
        try write(main)
        try write(sub + "/index.ts")
        try FileManager.default.createDirectory(atPath: f.repo + "/.git", withIntermediateDirectories: true)
        try write(f.copy + "/.git")
        hook(f.app, 0, .prompt, cwd: sub, pid: 7)
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 0))
        #expect(opened(f.app) == [f.copy + "/" + Self.doc])
        // Its own folder still comes first.
        try write(sub + "/" + Self.doc)
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 0))
        #expect(opened(f.app) == [sub + "/" + Self.doc])
        // Outside any repository: the tab's folder is next.
        try write(f.base + "/elsewhere/a.txt")
        hook(f.app, 0, .tool, cwd: f.base + "/elsewhere")
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 0))
        #expect(opened(f.app) == [main])
    }

    /// Only the tab's own agent moves the folder: not its subagents, another conversation or another tab.
    @Test func othersDoNotRedirect() throws {
        let f = try make()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        let main = f.repo + "/" + Self.doc
        try write(main)
        hook(f.app, 0, .prompt, cwd: f.repo, pid: 7)
        hook(f.app, 0, .tool, cwd: f.copy, subagent: true)
        for kind in [HookKind.subagentRun, .subagentStop] { hook(f.app, 0, kind, cwd: f.copy) }
        hook(f.app, 0, .tool, cwd: f.copy, session: "nested")
        hook(f.app, 0, .prompt, cwd: f.copy, session: "nested", pid: 8)
        hook(f.app, 0, .codexNotify, cwd: f.copy)
        hook(f.app, 1, .prompt, cwd: f.copy, session: "s2", pid: 9)
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 0))
        #expect(opened(f.app) == [main])
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 1))
        #expect(opened(f.app) == [f.copy + "/" + Self.doc])  // the one preview tab, reused
    }

    @Test func codexNotifyMovesItsTab() throws {
        let f = try make([.codex])
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        hook(f.app, 0, .codexNotify, cwd: f.copy)
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 0))
        #expect(opened(f.app) == [f.copy + "/" + Self.doc])
    }

    /// The printed text stays after an exit, so its folder does too; a relaunched process starts in the tab's folder.
    @Test func relaunchForgetsTheFolder() throws {
        let f = try make()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        var toasts: [String] = []
        f.app.showToast = { toasts.append($0) }
        hook(f.app, 0, .prompt, cwd: f.copy, pid: 7)
        f.app.exited(leafId: leaf(f.app, 0), code: 1)
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 0))
        #expect(opened(f.app).count == 1 && toasts.isEmpty)
        f.app.relaunched(leafId: leaf(f.app, 0))
        f.app.openTerminalLink(Self.doc, leafId: leaf(f.app, 0))
        #expect(toasts == [L10n.terminalLinkMissing("PLAN.md")])
    }

    @Test func missingPathIsSaidOnceAndOpensNothing() throws {
        let f = try make()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        var toasts: [String] = []
        f.app.showToast = { toasts.append($0) }
        f.app.openTerminalLink("src/nope.swift:3", leafId: leaf(f.app, 0))
        #expect(toasts == [L10n.terminalLinkMissing("nope.swift")])
        f.app.openTerminalLink("smb://server/share", leafId: leaf(f.app, 0))
        #expect(toasts.count == 1 && opened(f.app).isEmpty)
        #expect(shortLinkName(String(repeating: "a", count: 500) + "\n.md").count == 60)
    }
}
