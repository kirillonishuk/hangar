import ControlServer
import Foundation
import Testing
@testable import HangarUI
import Workspace

/// The tab rule through the app: every way to a chat brings its project's tab back; CLI/MCP never change the selection.
@MainActor @Suite struct ProjectTabsTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-tabs-\(UUID().uuidString)")
    private func cleanup() { try? FileManager.default.removeItem(at: dir) }

    private func folder(_ name: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// Projects «shown» (a chat, selected) and «hidden» (a chat with a claude tab, its tab closed).
    private func makeApp() throws -> (AppState, shown: UUID, hidden: UUID, chat: UUID, leaf: UUID) {
        var s = WorkspaceState()
        let shown = s.addProject(name: "shown", path: try folder("shown")), hidden = s.addProject(name: "hidden", path: try folder("hidden"))
        let chat = s.addTask(projectId: hidden, name: "h")
        _ = s.addTab(taskId: chat, kind: .claude)
        s.select(taskId: s.addTask(projectId: shown, name: "s"))
        s.hideTab(hidden)
        let app = AppState(state: s, store: StateStore(directory: dir.appendingPathComponent("state")),
                           config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        return (app, shown, hidden, chat, s.tasks[0].tabs[0].root.leaves[0].id)
    }

    @Test(arguments: ["row", "notification", "link", "history", "created"]) func everyWayToAChatBringsItsTabBack(_ way: String) async throws {
        let (app, _, hidden, chat, leaf) = try makeApp()
        defer { cleanup() }
        switch way {
        case "row": app.select(taskId: chat)
        case "notification": app.reveal(leafId: leaf)
        case "link": _ = app.openLink(HangarLink(kind: .task, ref: chat.uuidString).url)
        case "history": app.perform { $0.select(taskId: $0.addTask(projectId: hidden, name: "resumed")) }
        default: app.createTask(projectId: hidden, name: "new", firstMessage: "", mode: .mainFolder)
        }
        #expect(app.state.selectedProjectId == hidden && app.project(hidden)?.tabHidden == false)
        #expect(app.selectedTask?.projectId == hidden)
    }

    @Test func cliWorksInAHiddenProjectWithoutShowingIt() async throws {
        let (app, shown, hidden, chat, _) = try makeApp()
        defer { cleanup() }
        let before = app.state.selectedTaskId
        for call in [ControlCall.tasksCreate(project: "hidden", name: "n", worktree: false, base: nil, prompt: nil),
                     .tasksSpawn(parent: chat.uuidString, name: "sub", prompt: "p", agent: nil, worktree: false, base: nil)] {
            guard case .success = await app.respond(1, call).body else { Issue.record("\(call)"); return }
        }
        #expect(app.state.tasks.count == 4)
        #expect(app.project(hidden)?.tabHidden == true && app.state.selectedProjectId == shown && app.state.selectedTaskId == before)
    }

    /// The same folder again, through a symlink too: the same project with its tab back; only the window goes to it.
    @Test func knownFolderIsNotAddedTwice() async throws {
        let (app, shown, hidden, _, _) = try makeApp()
        defer { cleanup() }
        let link = dir.path + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: dir.path + "/hidden")
        guard case .success(let data) = await app.respond(1, .projectsAdd(path: link)).body else { Issue.record("not answered"); return }
        let result = try JSONDecoder().decode(ProjectAddResult.self, from: data)
        #expect(!result.added && result.project.id == hidden)
        #expect(app.state.projects.count == 2 && app.project(hidden)?.tabHidden == false && app.state.selectedProjectId == shown)

        app.perform { $0.hideTab(hidden) }
        #expect(app.addProject(path: link + "/", select: true) == hidden)
        #expect(app.state.projects.count == 2 && app.state.selectedProjectId == hidden && app.project(hidden)?.tabHidden == false)
        // A new folder: the window goes to its tab, the CLI does not.
        let new = app.addProject(path: try folder("new"), select: true)
        #expect(app.state.selectedProjectId == new && app.selectedTask == nil)
        _ = await app.respond(2, .projectsAdd(path: try folder("cli")))
        #expect(app.state.projects.count == 4 && app.state.selectedProjectId == new)
        // With a chat open: the same tab, the same chat, for a known folder and for a new one.
        let chat = try #require(app.state.tasks.first { $0.projectId == shown }).id
        app.select(taskId: chat)
        for (i, path) in [link, try folder("cli2")].enumerated() {
            _ = await app.respond(3 + i, .projectsAdd(path: path))
            #expect(app.selectedTask?.id == chat && app.state.selectedProjectId == shown)
        }
    }

    @Test func knownServerFolderIsNotAddedTwice() throws {
        let (app, shown, _, _, _) = try makeApp()
        defer { cleanup() }
        let id = app.addRemoteProject(host: "dev", path: "/srv/app")
        app.perform { $0.hideTab(id) }
        #expect(app.addRemoteProject(host: "dev", path: "/srv/app") == id)
        #expect(app.project(id)?.tabHidden == false && app.state.selectedProjectId == shown)
        #expect(app.addRemoteProject(host: "dev", path: "/srv/app", select: true) == id && app.state.selectedProjectId == id)
        #expect(app.addRemoteProject(host: "other", path: "/srv/app") != id)
    }
}
