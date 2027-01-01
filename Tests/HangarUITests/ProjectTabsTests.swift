import AgentStatus
import AppKit
import ControlServer
import Exec
import Foundation
import Testing
import TestSupport
@testable import HangarUI
import SwiftUI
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

    // MARK: What a tab shows

    @Test func theMostUrgentChatIsTheTabsStatus() {
        let order: [(AgentState, Bool)] = [(.waiting, false), (.limit, false), (.failed, false), (.done, false), (.working, false), (.unknown, false), (.done, true)]
        for i in order.indices {
            // Whatever follows it in the order, in any place of the list.
            let rest = Array(order[i...]).map { (state: $0.0, seen: $0.1) } + [(state: AgentState.idle, seen: false)]
            #expect(projectBadge(rest.reversed()) == ProjectBadge(state: order[i].0, seen: order[i].1), "\(i)")
        }
        #expect(projectBadge([]) == nil && projectBadge([(.idle, true)]) == nil)
        #expect(AgentState.allCases.filter(needsAction) == [.waiting, .failed, .limit])
    }

    /// A tab, chosen or not, has the icon and the line of its most urgent chat; a seen answer leaves it quiet (HD-206).
    @Test func aTabDrawsItsStateChosenOrNot() throws {
        let (app, shown, hidden, chat, leaf) = try makeApp()
        defer { cleanup() }
        let tab = app.state.tasks[0].tabs[0].id, own = WindowTab.project(hidden)
        func hook(_ kind: HookKind, type: String? = nil, error: String? = nil) {
            app.handle(.event(EventMessage(tab: tab, leaf: leaf, kind: kind, notificationType: type, message: "m", error: error)))
        }
        #expect(app.tabStates(own).isEmpty && app.tabStatusLine(own) == "")
        hook(.prompt)
        #expect(app.tabStates(own).first == .working && app.tabStatusLine(own) == "\n" + L10n.statusLabel(.working))
        hook(.notification, type: "permission_prompt")
        #expect(app.tabStates(own).first == .waiting)
        app.selectProject(hidden)
        #expect(app.tabStates(own).first == .waiting && app.tabStatusLine(own) != "")
        app.selectProject(shown)
        #expect(app.tabStates(own).first == .waiting)
        hook(.prompt)
        hook(.stopFailure, error: "boom")
        #expect(app.tabStates(own).first == .failed)
        hook(.prompt)
        hook(.stopFailure, error: "rate_limit")
        #expect(app.tabStates(own).first == .limit)
        hook(.prompt)
        hook(.stop)
        #expect(app.tabStates(own) == [.done])
        #expect(ProjectStrip.closes(hover: true, lifted: false) && !ProjectStrip.closes(hover: true, lifted: true) && !ProjectStrip.closes(hover: false, lifted: false))
        app.select(taskId: chat)
        app.statuses.markSeen(leaf)
        app.selectProject(shown)
        #expect(app.tabStates(own).isEmpty)
    }

    /// Every state inside a project once, in one order; «?» speaks for the limit too, the tooltip names all (HD-206).
    @Test func aTabHasAnIconForEachState() throws {
        L10n.language = .ru
        defer { L10n.language = .system }
        let (app, _, hidden, _, _) = try makeApp()
        defer { cleanup() }
        let own = WindowTab.project(hidden)
        func chat(_ end: HookKind?, type: String? = nil, error: String? = nil, subagent: Bool = false) throws {
            var id = UUID()
            app.perform { id = $0.addTask(projectId: hidden, name: "c"); $0.addTab(taskId: id, kind: .claude) }
            let tab = try #require(app.state.tasks.first { $0.id == id }).tabs[0], leaf = tab.root.leaves[0].id
            func hook(_ kind: HookKind, _ change: (inout EventMessage) -> Void = { _ in }) {
                var e = EventMessage(tab: tab.id, leaf: leaf, kind: kind, notificationType: type, error: error)
                change(&e)
                app.handle(.event(e))
            }
            hook(.prompt)
            if subagent { hook(.subagentStart) { $0.toolUseId = "t" }; hook(.subagentRun) { $0.agentId = "a" } }
            if let end { hook(end) { if subagent { $0.backgroundTasks = [BackgroundTask(id: "a", kind: .subagent)] } } }
        }
        try chat(nil)
        #expect(app.tabStates(own) == [.working])
        try chat(nil)
        #expect(app.tabStates(own) == [.working])  // each once
        try chat(.stop)
        #expect(app.tabStates(own) == [.done, .working] && app.tabStatusLine(own) == "\n" + L10n.statusLabel(.done, seen: false) + " · работает")
        try chat(.stopFailure, error: "boom")
        try chat(.stopFailure, error: "rate_limit")
        #expect(app.tabStates(own) == [.limit, .failed, .done, .working])
        try chat(.notification, type: "permission_prompt")
        #expect(app.tabStates(own) == [.waiting, .limit, .failed, .done, .working] && app.tabBadge(own) == ProjectBadge(state: .waiting))
        #expect(app.tabStatusLine(own) == "\n" + [AgentState.waiting, .limit, .failed, .done, .working].map { L10n.statusLabel($0, seen: false) }.joined(separator: " · "))
        let item = try #require(app.projectMenu("").compactMap(\.item).first { $0.title == "hidden" })
        #expect(item.status == ProjectBadge(state: .waiting) && item.moreStatuses == [.failed, .done, .working])
        #expect(PopoverMenuLayout(app.projectMenu("")).moreStatuses == 3)
        // One chat alone: its answer is new, its subagent works on.
        let other = app.addProject(path: try folder("other"), select: false)
        var id = UUID()
        app.perform { id = $0.addTask(projectId: other, name: "c"); $0.addTab(taskId: id, kind: .claude) }
        let tab = try #require(app.state.tasks.first { $0.id == id }).tabs[0], leaf = tab.root.leaves[0].id
        for (kind, change) in [(.prompt, { _ in }), (.subagentStart, { $0.toolUseId = "t" }), (.subagentRun, { $0.agentId = "a" }),
                               (.stop, { $0.backgroundTasks = [BackgroundTask(id: "a", kind: .subagent)] })] as [(HookKind, (inout EventMessage) -> Void)] {
            var e = EventMessage(tab: tab.id, leaf: leaf, kind: kind)
            change(&e)
            app.handle(.event(e))
        }
        #expect(app.tabStates(.project(other)) == [.done, .working])
        app.statuses.markSeen(leaf)
        #expect(app.tabStates(.project(other)) == [.working])
    }

    /// No room for all: the leading one and «works», else the next. Asked of the full widths, so what is drawn never changes the answer.
    @Test func aCrowdedBarHasTwoIconsAtMost() {
        let all: [AgentState] = [.waiting, .limit, .failed, .done, .working, .unknown]
        #expect(ProjectStrip.icons(all, two: false) == [.waiting, .failed, .done, .working, .unknown])
        #expect(ProjectStrip.icons(all, two: true) == [.waiting, .working])
        #expect(ProjectStrip.icons([.limit, .failed, .done], two: true) == [.limit, .failed])
        #expect(ProjectStrip.icons([.done, .working], two: true) == [.done, .working] && ProjectStrip.icons([], two: true).isEmpty)
        let one = ProjectStrip.natural(name: "api", server: false, icons: 1)
        #expect(one == ProjectStrip.natural(name: "api", server: false) && ProjectStrip.natural(name: "api", server: false, icons: 3) == one + 32)
        let full = [ProjectStrip.natural(name: "api", server: false, icons: 3), one], fits = TabStrip.content(full)
        #expect(!ProjectStrip.crowded(full: full, room: fits) && ProjectStrip.crowded(full: full, room: fits - 1))
        #expect(TabStrip.content([one + 16, one]) <= fits - 1)  // two icons fit there; the answer stays, it knows only the full widths
        // The name gives way first: the tab is never over its limit.
        #expect(!ProjectStrip.crowded(full: [500], room: Theme.ProjectTabs.maxWidth))
    }

    /// Under the pointer the first icon tells the state at once, the others and the number of places wait.
    @Test func thePointerHoldsTheIcons() {
        let drawn: [AgentState?] = [.waiting, .done, .working]
        #expect(ProjectStrip.held([.failed, .working], as: drawn) == [.failed, .done, .working])
        #expect(ProjectStrip.held([.done, .working], as: drawn) == [.done, nil, .working])
        #expect(ProjectStrip.held([], as: drawn) == [nil, .done, .working])
        #expect(ProjectStrip.held([.waiting, .working], as: []) == [.waiting] && ProjectStrip.held([.done, .working], as: [.working]) == [.done])
        #expect(ProjectStrip.held([], as: [.working]).isEmpty)
    }

    /// The line: every colour role that says something; a lost sight has none, a quiet tab neither.
    @Test func whichStatesHaveTheLine() {
        for state in AgentState.allCases where state != .idle {
            #expect(ProjectStrip.hasLine(state) == (state != .unknown), "\(state)")
        }
        #expect(!ProjectStrip.hasLine(nil))
    }

    /// The width is the letters as seen and two sides; a cut name still fits, whatever it is made of.
    @Test func aLongNameIsCutToItsRoom() {
        #expect(ProjectStrip.label("api", max: 100).text == "api" && ProjectStrip.label("", max: 100).width == 0)
        for name in ["warehouse-inventory-service", "Интернет-магазин инструментов", "🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀", String(repeating: "j", count: 400)] {
            for max in [CGFloat(20), 62, 134, 152] {
                let cut = ProjectStrip.label(name, max: max)
                #expect(cut.width <= max && cut.text.hasSuffix("…"), "\(name) \(max) \(cut)")
            }
        }
        #expect(ProjectStrip.natural(name: "api", server: true) == ProjectStrip.natural(name: "api", server: false) + ProjectStrip.serverMark)
    }

    /// The strokes of every icon fill the same 12, whatever margins the glyph has on its grid.
    @Test func iconsAreFittedByTheirStrokes() {
        for state in [AgentState.working, .failed, .done, .limit, .unknown] {
            let icon = StatusMark.icon(state)!, fit = icon.fitted(Theme.Icon.inline), scale = fit.size / Theme.iconGrid
            let high = icon.outline.bounds.height * scale + Theme.iconStroke
            #expect(abs(max(fit.width, high) - Theme.Icon.inline) < 0.01 && fit.width <= Theme.Icon.inline + 0.01, "\(state) \(fit)")
        }
    }

    /// A chat that waits in a closed tab counts on «⌄» also when every other tab fits, and leads the menu.
    @Test func closedTabThatWaitsIsCountedAndListed() throws {
        L10n.language = .ru
        defer { L10n.language = .system }
        let (app, shown, hidden, _, leaf) = try makeApp()
        defer { cleanup() }
        let tab = app.state.tasks[0].tabs[0].id
        #expect(app.unseenProjects(visible: [shown]) == nil)
        #expect(app.projectMenu("").compactMap(\.item?.title) == ["shown", "hidden"])
        app.handle(.event(EventMessage(tab: tab, leaf: leaf, kind: .stopFailure, error: "boom")))
        #expect(app.tabBadge(.project(hidden))?.state == .failed && app.tabBadge(.project(shown)) == nil)
        let failed = app.unseenProjects(visible: [shown])
        #expect(failed?.count == 1 && failed?.state == .failed)
        app.handle(.event(EventMessage(tab: tab, leaf: leaf, kind: .notification, notificationType: "permission_prompt", message: "p")))
        let waiting = app.unseenProjects(visible: [shown])
        #expect(waiting?.count == 1 && waiting?.state == .waiting)
        let menu = app.projectMenu("")
        #expect(menu.first == .header(L10n.projectsUrgent) && menu[1].item?.title == "hidden" && menu[1].item?.note == "ждёт")
        #expect(menu[2] == .header(L10n.projectsRest) && menu[3].item?.note == "открыт")
        #expect(app.projectMenu("HID").compactMap(\.item?.title) == ["hidden"])
        #expect(app.projectMenu("zzz") == [.header(L10n.shortcutsNothing)])
        // A pick brings the tab back and shows no other chat's agent.
        menu[1].item?.action()
        #expect(app.state.selectedProjectId == hidden && app.unseenProjects(visible: [shown, hidden]) == nil)
    }

    /// Out of sight on its limit: the hourglass, not «?» — nobody asks anything.
    @Test func closedTabOnItsLimitShowsTheLimit() throws {
        let (app, shown, _, _, leaf) = try makeApp()
        defer { cleanup() }
        app.handle(.event(EventMessage(tab: app.state.tasks[0].tabs[0].id, leaf: leaf, kind: .stopFailure, error: "rate_limit")))
        let unseen = app.unseenProjects(visible: [shown])
        #expect(unseen?.count == 1 && unseen?.state == .limit)
    }

    @Test func keysWalkTheShownTabs() throws {
        let (app, shown, hidden, _, _) = try makeApp()
        defer { cleanup() }
        let third = app.addProject(path: try folder("third"))
        app.selectProject(number: 2)
        #expect(app.state.selectedProjectId == third)  // the closed one has no number
        app.selectProject(number: 3)
        #expect(app.state.selectedProjectId == third)
        app.selectProject(number: 1)
        #expect(app.state.selectedProjectId == shown)
        app.selectProject(number: 9)
        #expect(app.state.selectedProjectId == third)
        var seen: [UUID?] = []
        for _ in 0..<4 { app.cycleProject(1); seen.append(app.state.selectedProjectId) }
        #expect(seen == [nil, shown, third, nil])
        app.cycleProject(-1)
        #expect(app.state.selectedProjectId == third && app.project(hidden)?.tabHidden == true)
        // With a server its tab is between «Чаты» and the projects.
        app.configHostList = ["dev"]
        app.cycleProject(1)
        app.cycleProject(1)
        #expect(app.state.selectedTab == .servers)
        app.cycleProject(1)
        #expect(app.state.selectedProjectId == shown)
    }

    /// «Серверы» is there only while there is a server; when the last one goes with the tab open, «Чаты» take its place.
    @Test func theServersTabComesAndGoesWithTheServers() throws {
        let (app, shown, _, _, _) = try makeApp()
        defer { cleanup() }
        #expect(!app.windowTabs.contains(.servers))
        app.openHostShell("dev")
        #expect(app.windowTabs == [.chats, .servers, .project(shown)] && app.state.selectedTab == .servers)
        app.perform { $0.closeHostShell(host: "dev") }
        #expect(app.state.selectedTab == .chats && !app.windowTabs.contains(.servers))
        // The server of a removed project too.
        let remote = app.addRemoteProject(host: "box", path: "/srv", select: false)
        app.selectTab(.servers)
        #expect(app.state.selectedTab == .servers)
        app.perform { $0.removeProject(id: remote) }
        #expect(app.state.selectedTab == .chats)
        // ⌘N on «Серверы» makes a chat without a project and shows it on «Чаты».
        app.openHostShell("dev")
        app.newChat()
        #expect(app.state.selectedTab == .chats && app.selectedTask.map(app.state.isFreeChatTask) == true)
    }

    /// Showing a server's terminal that does not run would log in there: only its own row does that.
    @Test func theServersTabStartsNoLogin() throws {
        let (first, _, _, _, _) = try makeApp()
        defer { cleanup() }
        first.openHostShell("alpha")
        first.openHostShell("beta")
        first.selectTab(.chats)
        let app = AppState(state: first.state, store: StateStore(directory: dir.appendingPathComponent("state")),
                           config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        app.keepAwake = .inert()
        let alpha = try #require(app.state.hostShellTask(host: "alpha")), beta = try #require(app.state.hostShellTask(host: "beta"))
        func leaf(_ t: HangarTask) -> UUID { t.tabs[0].root.leaves[0].id }
        let ways: [(AppState) -> Void] = [{ $0.selectTab(.servers) }, { $0.cycleProject(1) }, { _ = $0.openLink(URL(string: "hangar://host/alpha")!) },
                                          { _ = $0.openLink(URL(string: "hangar://host/beta")!) }]
        for way in ways {
            app.selectTab(.chats)
            way(app)
            #expect(app.state.selectedTab == .servers && app.state.selectedTaskId == nil)
        }
        // A click on its row starts it; from then on the tab, the keys and its link show it. Another server's link does not.
        app.select(taskId: beta.id)
        _ = app.launchContext(for: leaf(beta))
        for (i, way) in ways.enumerated() {
            app.selectTab(.chats)
            way(app)
            #expect(app.state.selectedTab == .servers && app.state.selectedTaskId == (i == 2 ? nil : beta.id))
        }
        // The login ended: Enter there or the row starts a new one. On screen it stays.
        app.exited(leafId: leaf(beta), code: 255)
        app.selectTab(.servers)
        #expect(app.state.selectedTaskId == beta.id)
        app.selectTab(.chats)
        app.selectTab(.servers)
        #expect(app.state.selectedTaskId == nil)
        app.select(taskId: beta.id)
        app.relaunched(leafId: leaf(beta))
        app.selectTab(.chats)
        app.selectTab(.servers)
        #expect(app.state.selectedTaskId == beta.id && alpha.id != beta.id)
    }

    /// Servers from the ssh config alone: «Серверы» speaks of servers, and its button connects to one.
    @Test func theEmptyServersTabSpeaksOfServers() throws {
        let app = AppState(state: WorkspaceState(), store: StateStore(directory: dir.appendingPathComponent("state")),
                           config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        defer { cleanup() }
        app.keepAwake = .inert()
        app.configHostList = ["box"]
        #expect(app.showsFirstStart)
        app.selectTab(.servers)
        #expect(app.state.selectedTab == .servers && !app.showsFirstStart)
        var asked = 0
        app.emptyAreaButton { asked += 1 }
        #expect(asked == 1 && app.state.tasks.isEmpty)
        app.selectTab(.chats)
        app.emptyAreaButton { asked += 1 }
        #expect(asked == 1 && app.state.tasks.count == 1)
    }

    /// ⇧⌘[ and ⇧⌘] on «Серверы» change nothing: they would log in to a server.
    @Test func chatKeysDoNothingOnTheServersTab() throws {
        let (app, _, _, _, _) = try makeApp()
        defer { cleanup() }
        app.newFreeChat()  // what the keys would walk to without the rule
        app.openHostShell("alpha")
        let beta = try #require(app.openHostShell("beta")).task
        for offset in [1, -1] {
            app.selectTask(offset: offset)
            #expect(app.state.selectedTaskId == beta)
        }
        app.perform { $0.select(taskId: nil) }
        app.selectTask(offset: 1)
        #expect(app.state.selectedTab == .servers && app.state.selectedTaskId == nil)
    }

    /// Settings and removal of the project in front are in the palette's commands, found by its name too.
    @Test func thePaletteReachesTheProject() throws {
        let (app, shown, _, _, _) = try makeApp()
        defer { cleanup() }
        let items = paletteProjectCommands(app)
        #expect(items.map(\.target) == [.project(shown, .projectSettings), .project(shown, .removeProject)])
        #expect(items.allSatisfy { $0.kind == .command && $0.subtitle == "shown" } && Set(items.map(\.id)).count == 2)
        app.selectTab(.chats)
        #expect(paletteProjectCommands(app).isEmpty)
    }

    @Test func aServersProblemMarksItsTab() {
        var info = HostInfo()
        for state in [HostState.disconnected, .connecting, .reconnecting(attempt: 2)] { info.state = state; #expect(!info.hasProblem) }
        info.state = .unreachable("refused")
        #expect(info.hasProblem)
        info.state = .connected
        info.report = nil
        #expect(!info.hasProblem)
        // Connected, but no statuses arrive: something to check.
        info.report = parseServerReport("HANGAR home /home/u\nHANGAR end\n")
        #expect(info.hasProblem)
    }

    /// History covers the window: a click on any tab, the selected one too, leaves it.
    @Test func aTabLeavesHistory() throws {
        let (app, shown, _, _, _) = try makeApp()
        defer { cleanup() }
        let chat = app.state.selectedTaskId
        for tab in [.project(shown), .chats, .servers] as [WindowTab] {
            app.showSessionsView()
            #expect(app.sessionsViewVisible)
            app.selectTab(tab)
            #expect(!app.sessionsViewVisible)
        }
        app.selectProject(shown)
        #expect(app.state.selectedTaskId == chat)
    }

    #if DEBUG
    /// The selected tab scrolled out of sight comes back when it is chosen again, and when a drag of it ends.
    @Test func theBarScrollsBackToTheChosenTab() async throws {
        let (app, shown, _, _, _) = try makeApp()
        defer { cleanup() }
        for n in 0..<12 { app.addProject(path: try folder("project-\(n)"), select: false) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectTabsView(app: app, ctx: ActionContext(app: app)))
        defer { window.contentView = nil; window.close() }
        func settle() async throws {
            for _ in 0..<4 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        }
        /// The bar scrolls by itself some turns after the choice, later under load.
        func scrolls(to x: CGFloat) async -> Bool {
            await waitUntil { window.contentView?.layoutSubtreeIfNeeded(); return app.debugProjectScroll?(nil) == x }
        }
        #expect(await scrolls(to: 0))
        try await settle()
        let scroll = try #require(app.debugProjectScroll), drag = try #require(app.debugProjectDrag)
        #expect(app.state.selectedProjectId == shown && scroll(nil) == 0)
        _ = scroll(400)
        try await settle()
        #expect(scroll(nil) == 400)  // nothing chosen: it stays where it was scrolled
        app.selectProject(shown)
        #expect(await scrolls(to: 0), "\(scroll(nil))")
        _ = scroll(400)
        drag(shown, 1)
        try await settle()
        #expect(scroll(nil) == 400)
        drag(shown, nil)
        #expect(await scrolls(to: 0), "\(scroll(nil))")
    }
    #endif

    /// «×» only hides; the project's name is edited on its tab, in the rail too, and in the sidebar while the tab is closed.
    @Test func closeAndRenameFromTheMenu() throws {
        let (app, shown, hidden, _, _) = try makeApp()
        defer { cleanup() }
        let ctx = ActionContext(app: app)
        #expect(Action.list(for: .project(shown), app: app).contains(.closeProjectTab) && !Action.list(for: .project(hidden), app: app).contains(.closeProjectTab))
        #expect(addProjectMenu(ctx).compactMap(\.item?.title).last == "hidden")
        app.autoRailsSidebar = true
        #expect(Action.rename.isEnabled(for: .project(shown), app: app) && !Action.rename.isEnabled(for: .project(hidden), app: app))
        Action.closeProjectTab.perform(.project(shown), ctx)
        #expect(app.project(shown)?.tabHidden == true && app.state.selectedTab == .chats && app.state.tasks(in: shown).count == 1)
    }

    // MARK: Geometry

    /// 1, 8 and 30 projects at 1280 and 640: the selected tab is always whole, a full bar scrolls, one long name fits.
    @Test func theSelectedTabIsAlwaysWhole() {
        for bar in [107, 225, 393, 900] as [CGFloat] {
            let room = ProjectStrip.room(width: bar, fixed: 2)
            #expect(room >= 0 && room <= bar)
            for count in [1, 8, 30] {
                let widths = ProjectStrip.widths(natural: (0..<count).map { 90 + CGFloat($0 * 37 % 160) }, room: room)
                let content = TabStrip.content(widths), port = min(content, room)
                #expect(widths.allSatisfy { $0 <= Theme.ProjectTabs.maxWidth })
                guard room >= Theme.ProjectTabs.iconWidth else { continue }
                var offset: CGFloat = 0
                for i in widths.indices.reversed() {
                    offset = TabStrip.reveal(index: i, widths: widths, offset: offset, viewport: port)
                    #expect(TabStrip.whole(widths: widths, offset: offset, viewport: port)[i], "bar \(bar), \(count) tabs, \(i)")
                }
            }
        }
        // The empty place for dragging the window is there unless one tab needs it.
        let fixed = ProjectStrip.controls(2)
        #expect(ProjectStrip.room(width: fixed + 300, fixed: 2) == 300 - Theme.ProjectTabs.dragGap)
        #expect(ProjectStrip.room(width: fixed + 120, fixed: 2) == Theme.ProjectTabs.minWidth)
    }

    /// The window at its least, 12 projects, «Серверы» there: the first two tabs of usual names show whole, 40 is left to drag by.
    @Test func twoTabsFitTheNarrowestWindow() {
        let names = ["shop-web", "docs-site", "mobile-app", "api", "design-kit", "payments", "landing", "analytics", "search-service", "admin-panel", "mailer", "importer"]
        let button = Theme.Height.controlRegular + Theme.Space.s2, lights: CGFloat = 84
        let bar = 640 - lights - Theme.Space.s3 - 4 * button
        let room = ProjectStrip.room(width: bar, fixed: 2)
        let widths = ProjectStrip.widths(natural: names.map { ProjectStrip.natural(name: $0, server: $0 == "api") }, room: room)
        #expect(TabStrip.whole(widths: widths, offset: 0, viewport: room).filter { $0 }.count == 2, "\(widths.prefix(2)) in \(room)")
        #expect(bar - ProjectStrip.controls(2) - room + Theme.Space.s2 >= 40)
    }

    #if DEBUG
    private func pointerWatch(in view: NSView) -> PointerWatch.WatchView? {
        view as? PointerWatch.WatchView ?? view.subviews.lazy.compactMap { self.pointerWatch(in: $0) }.first
    }

    /// One state changes its own tab alone: icon and name stand between equal sides, the tab is as wide as before, nothing else in the bar
    /// moves. Nor does «×».
    @Test func aStateMovesNothing() async throws {
        let (app, _, hidden, chat, leaf) = try makeApp()
        defer { cleanup() }
        app.perform { $0.showTab(hidden) }
        let third = app.addProject(path: try folder("third"), select: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: ProjectTabsView(app: app, ctx: ActionContext(app: app)))
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        /// The bar's picture, once two in a row are the same.
        func picture() async throws -> NSBitmapImageRep {
            var last: NSBitmapImageRep?
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(30))
                view.layoutSubtreeIfNeeded()
                let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                if let last, columns(last, rep).isEmpty { return rep }
                last = rep
            }
            return try #require(last)
        }
        /// The points across where two pictures differ.
        func columns(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> [CGFloat] {
            (0..<a.pixelsWide).filter { x in (0..<a.pixelsHigh).contains { a.colorAt(x: x, y: $0) != b.colorAt(x: x, y: $0) } }
                .map { CGFloat($0) * view.bounds.width / CGFloat(a.pixelsWide) }
        }
        let before = try await picture()
        let widths = app.shownProjects.map { ProjectStrip.natural(name: $0.name, server: false) }
        let start = 2 + 3 * Theme.Space.s1 + Theme.ProjectTabs.iconWidth
        let end = start + widths[0] + Theme.tabGap + widths[1]  // of the second tab
        /// How far what is drawn in the second tab at the name's height stands from its sides.
        func sides(_ rep: NSBitmapImageRep) throws -> (left: CGFloat, right: CGFloat) {
            let scale = CGFloat(rep.pixelsWide) / view.bounds.width, middle = rep.pixelsHigh / 2, half = Int(6 * scale)
            let empty = rep.colorAt(x: Int((end - 2) * scale), y: middle)
            let drawn = (Int((end - widths[1] + 1) * scale)..<Int((end - 1) * scale)).filter { x in (middle - half..<middle + half).contains { rep.colorAt(x: x, y: $0) != empty } }
            return (CGFloat(try #require(drawn.first)) / scale - (end - widths[1]), end - CGFloat(try #require(drawn.last) + 1) / scale)
        }
        let quiet = try sides(before)
        #expect(abs(quiet.left - quiet.right) <= 1 && abs(quiet.left - Theme.ProjectTabs.side) <= 1, "\(quiet)")
        func hook(_ kind: HookKind, type: String? = nil, error: String? = nil) {
            app.handle(.event(EventMessage(tab: app.state.tasks[0].tabs[0].id, leaf: leaf, kind: kind, notificationType: type, error: error)))
        }
        for state in [AgentState.waiting, .failed, .limit, .done] {
            hook(.prompt)
            switch state {
            case .waiting: hook(.notification, type: "permission_prompt")
            case .done: hook(.stop)
            default: hook(.stopFailure, error: state == .limit ? "rate_limit" : "boom")
            }
            #expect(app.tabStates(.project(hidden)).first == state)
            let now = try await picture(), changed = columns(before, now), side = try sides(now)
            #expect(!changed.isEmpty && changed.allSatisfy { $0 >= end - widths[1] && $0 <= end }, "\(state) \(changed)")
            #expect(abs(side.left - side.right) <= 1 && (state == .limit || abs(side.left - 15) <= 1), "\(state) \(side)")
        }
        #expect(app.tabStates(.project(hidden)) == [.done] && app.state.tasks[0].id == chat)
        // Under the pointer a second state waits: the first icon and the line are as they were, no tab moves. The pointer gone, the tab is 16 wider.
        let one = try await picture(), watch = try #require(pointerWatch(in: view))
        var over = true, covered = false
        watch.isActive = { true }
        watch.isOnTop = { _ in !covered }
        watch.pointer = { [unowned watch] _ in over ? watch.convert(NSPoint(x: watch.bounds.midX, y: watch.bounds.midY), to: nil) : NSPoint(x: -50, y: -50) }
        func move(_ type: NSEvent.EventType) throws {
            let event = try #require(NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                            context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
            if type == .mouseEntered { watch.mouseEntered(with: event) } else { watch.mouseExited(with: event) }
        }
        app.perform { let t = $0.addTask(projectId: hidden, name: "second"); $0.addTab(taskId: t, kind: .claude) }
        let second = try #require(app.state.tasks.last { $0.projectId == hidden }).tabs[0]
        func works(_ on: Bool) {
            app.handle(.event(EventMessage(tab: second.id, leaf: second.root.leaves[0].id, kind: on ? .prompt : .interrupt)))
            #expect(app.tabStates(.project(hidden)) == (on ? [.done, .working] : [.done]))
        }
        func isWider() async throws -> Bool { columns(one, try await picture()).contains { $0 > end + Theme.tabGap } }
        /// The size ends as it was, so the pictures compare.
        func resize() {
            let frame = window.frame
            window.setFrame(frame.insetBy(dx: 0, dy: -5), display: false)
            window.setFrame(frame, display: false)
        }
        /// Hangar's own has no sender: a pane drag in another suite, which asks for it, is not ended.
        func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: name.rawValue.hasPrefix("NSWindow") ? window : nil) }
        let ends: [(String, Bool, () throws -> Void)] = [
            ("left", false, { try move(.mouseExited) }),
            ("miniaturised", true, { post(NSWindow.didMiniaturizeNotification) }),
            ("deactivated", true, { post(NSApplication.didResignActiveNotification) }),
            ("resized away", false, { resize() }),
        ]
        for (name, stays, end) in ends {
            over = true
            try move(.mouseEntered)
            works(true)
            let under = columns(one, try await picture())
            #expect(under.isEmpty, "\(name) \(under)")
            over = stays
            try end()
            var wider = try await isWider()
            #expect(wider, "\(name)")
            // Nothing holds the width any more.
            works(false)
            wider = try await isWider()
            #expect(!wider, "\(name)")
        }
        // Resized or back in Hangar with the pointer still there: the bar is held anew, as it is now. Without it — not.
        let returns: [(String, () -> Void)] = [
            ("resized", { resize() }),
            ("activated", { post(NSApplication.didBecomeActiveNotification) }),
            ("restored", { post(NSWindow.didDeminiaturizeNotification) }),
        ]
        for (name, comeBack) in returns {
            for (there, under) in [(true, false), (false, false), (true, true)] {
                (over, covered) = (there, under)
                works(true)
                comeBack()
                works(false)
                let wider = try await isWider()
                #expect(wider == (there && !under), "\(name) \(there) \(under)")
                try move(.mouseExited)
                covered = false
            }
        }
        let back = columns(one, try await picture())
        #expect(back.isEmpty, "\(back)")
        let done = columns(before, try await picture())
        // Under the pointer: the third tab changes inside itself.
        app.debugHover = .project(third)
        let hovered = columns(before, try await picture()).filter { !done.contains($0) }
        #expect(!hovered.isEmpty && hovered.allSatisfy { $0 >= end + Theme.tabGap && $0 <= end + Theme.tabGap + widths[2] }, "\(hovered)")
    }
    #endif

    /// Renames and other tabs' «×» or additions: the selected tab stays in sight if it was, and a bar scrolled away
    /// from it stays where it is. A choice, of the selected tab too, always brings it into sight.
    @Test func theStripFollowsTheSelectedTabOnlyWhenItWasInSight() {
        let ids = (0..<8).map { _ in UUID() }
        let laid = { (ids: [UUID], widths: [CGFloat]) in ProjectStrip.Laid(ids: ids, widths: widths, room: 400) }
        let old = laid(ids, Array(repeating: 120, count: 8)), step = 120 + Theme.tabGap
        let end = old.clamp(.infinity)
        func scroll(_ from: CGFloat, _ new: ProjectStrip.Laid, _ i: Int, chosen: Bool = false) -> CGFloat {
            ProjectStrip.scroll(from, from: old, to: new, tab: ids[i], chosen: chosen)
        }
        #expect(old.shows(ids[2], at: 0) && !old.shows(ids[3], at: 0))
        // Its own name, or one to its left, grows.
        for renamed in [2, 0] {
            var w = old.widths
            w[renamed] = 200
            #expect(!laid(ids, w).shows(ids[2], at: 0))
            #expect(laid(ids, w).shows(ids[2], at: scroll(0, laid(ids, w), 2)))
        }
        // Scrolled to the far end from a selected first tab: others are closed one by one, one is added.
        let closed = laid(ids.filter { $0 != ids[6] }, Array(repeating: 120, count: 7))
        #expect(scroll(end, closed, 0) == closed.clamp(.infinity) && !closed.shows(ids[0], at: closed.clamp(.infinity)))
        let added = laid(ids + [UUID()], Array(repeating: 120, count: 9))
        #expect(scroll(step, added, 0) == step)
        // Chosen again, and the first layout of the window.
        #expect(scroll(end, old, 0, chosen: true) == 0)
        #expect(ProjectStrip.scroll(0, from: .init(ids: ids, widths: old.widths, room: 0), to: old, tab: ids[7], chosen: false) == end)
        // «Чаты» have no place in the strip.
        #expect(ProjectStrip.scroll(end + 500, from: old, to: old, tab: nil, chosen: true) == end)
    }

    /// The same project again is a choice too: its tab may be scrolled away.
    @Test func everyChoiceOfAProjectCounts() throws {
        let (app, shown, _, _, _) = try makeApp()
        defer { cleanup() }
        let before = app.projectChoice
        app.selectProject(shown)
        app.selectProject(number: 1)
        app.projectMenu("shown").compactMap(\.item).first?.action()
        app.addProject(path: try #require(app.project(shown)?.path), select: true)
        #expect(app.projectChoice == before + 4 && app.state.selectedProjectId == shown)
        app.addProject(path: try folder("cli"))
        #expect(app.projectChoice == before + 4)
    }

    /// Slots count the shown tabs, the list also has closed ones: the tab lands right before the shown one it was dropped at.
    @Test func aDropLandsBetweenTheShownNeighbours() throws {
        let ids = (0..<5).map { _ in UUID() }  // 1 and 3 are closed
        let shown = [ids[0], ids[2], ids[4]]
        for (moved, slot, want) in [(0, 1, [1, 2, 3, 0, 4]), (0, 2, [1, 2, 3, 4, 0]), (4, 0, [4, 0, 1, 2, 3]), (4, 1, [0, 1, 4, 2, 3]), (2, 2, [0, 1, 3, 4, 2])] {
            var all = ids.filter { $0 != ids[moved] }
            all.insert(ids[moved], at: ProjectStrip.modelIndex(of: ids[moved], slot: slot, shown: shown, all: ids))
            #expect(all == want.map { ids[$0] }, "\(moved) → \(slot)")
        }
        let (app, a, b, _, _) = try makeApp()
        defer { cleanup() }
        let c = app.addProject(path: try folder("c"))
        app.moveProjectTab(a, to: 1)
        #expect(app.state.projects.map(\.id) == [b, c, a])
    }

    // MARK: The bar in the window

    /// The bar lies in the titlebar: a press on a tab goes to the tab, only the empty places move the window (`DragView`).
    @Test func onlyEmptyPlacesMoveTheWindow() async throws {
        let (app, _, _, _, _) = try makeApp()
        defer { cleanup() }
        _ = app.addRemoteProject(host: "dev", path: "/srv/app")
        let split = NSSplitViewController()
        split.addSplitViewItem(NSSplitViewItem(viewController: NSHostingController(rootView: EmptyView())))
        let root = WindowRootController(app: app, split: split)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentViewController = root
        window.setContentSize(NSSize(width: 900, height: 400))
        root.view.layoutSubtreeIfNeeded()
        let bar = root.titleBar
        let moves = { (x: CGFloat) in bar.hitTest(NSPoint(x: x, y: bar.frame.midY)) is WindowDragArea.DragView }
        func places() -> (tabs: [CGFloat], empty: [CGFloat]) {
            let toggle = root.metrics.leading, common = toggle + Theme.Height.controlRegular + Theme.Space.s2 + 1 + Theme.Space.s1
            let first = common + 2 * Theme.ProjectTabs.iconWidth + 1 + 2 * Theme.Space.s1
            return ([toggle + 14, common + 4, common + 28, first + 4, first + 40, first + 70, 802, 830, 880], [toggle - 6, 600, 700, 780, 896])
        }
        // SwiftUI lays the bar out some turns later.
        _ = await waitUntil { root.view.layoutSubtreeIfNeeded(); return !places().tabs.contains(where: moves) && places().empty.allSatisfy(moves) }
        for x in places().tabs { #expect(!moves(x), "\(x)") }
        for x in places().empty { #expect(moves(x), "\(x)") }
        // Over the tabs, the selected one (the first) too, the bar's top edge still moves the window; between it and the
        // bottom the tab takes the press.
        let y = { (down: CGFloat) in root.view.isFlipped ? bar.frame.minY + down : bar.frame.maxY - down }
        let first = places().tabs[3], second = first + ProjectStrip.natural(name: "shown", server: false) + Theme.tabGap
        for x in [first + 20, second + 20] {
            #expect(bar.hitTest(NSPoint(x: x, y: y(2))) is WindowDragArea.DragView, "\(x)")
            for down in [6, 30] as [CGFloat] { #expect(!(bar.hitTest(NSPoint(x: x, y: y(down))) is WindowDragArea.DragView), "\(x) \(down)") }
        }
        window.contentViewController = nil
        window.close()
    }
}

/// `TabStrip.bar` counts on these: a button wider than its number would push the tabs out of the bar.
@MainActor @Suite struct ChatBarButtonTests {
    @Test func buttonsAreAsWideAsCounted() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-bar-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var s = WorkspaceState()
        let task = s.addTask(projectId: s.addProject(name: "p", path: "/tmp"), name: "t")
        let app = AppState(state: s, store: StateStore(directory: dir), config: .init(), configURL: dir.appendingPathComponent("c.toml"), socketPath: "/tmp/hg-test/hangar.sock")
        let chat = try #require(app.state.tasks.first { $0.id == task })
        for name in ["main", "feature/a-really-long-branch-name-that-never-ends"] {
            for w in [nil, 47, BranchButton.nameWidth(name)] as [CGFloat?] {
                #expect(NSHostingView(rootView: BranchButton(app: app, task: chat, branch: name, name: w)).fittingSize.width == BranchButton.width(name: w))
            }
            var copy = chat
            copy.mode = .worktree(path: "/tmp/w", branch: name, base: "main")
            let tag = try #require(BranchButton.tagWidth(of: copy, branch: name)), width = BranchButton.nameWidth(name)
            #expect(NSHostingView(rootView: BranchButton(app: app, task: copy, branch: name, name: width, tagged: true)).fittingSize.width
                == BranchButton.width(name: width, tag: tag))
            #expect(BranchButton.tagWidth(of: chat, branch: name) == nil && BranchButton.tagWidth(of: copy, branch: "worktree-12") == nil)
            let action = ResolvedAction(ProjectAction(name: name, command: "true"), source: .repo)
            for shows in [true, false] {
                #expect(NSHostingView(rootView: RunActionButton(app: app, task: chat, action: action, showsName: shows)).fittingSize.width
                    == RunActionButton.width(name: shows ? RunActionButton.nameWidth(name) : nil))
            }
        }
    }

    /// «Обновить до X» gives up its words before the selected tab goes under its least or the drag place goes, with the
    /// traffic lights and without them (full screen).
    @Test func theUpdateOfferGivesWayBeforeTheTab() {
        #expect(!ProjectStrip.namesUpdate(width: 640, leading: 90, offer: 130, icons: 3, fixed: 2))
        #expect(ProjectStrip.namesUpdate(width: 900, leading: 90, offer: 130, icons: 3, fixed: 2))
        #expect(ProjectStrip.namesUpdate(width: 1440, leading: 90, offer: 130, icons: 3, fixed: 2))
        for leading in [Theme.Space.s2, 90] {
            for width in stride(from: CGFloat(640), through: 1440, by: 10) {
                let button = Theme.Height.controlRegular + Theme.Space.s2
                let named = ProjectStrip.namesUpdate(width: width, leading: leading, offer: 130, icons: 3, fixed: 2)
                let offer = named ? 130 : Theme.Icon.row + 2 * Theme.Space.s2
                let strip = width - leading - Theme.Space.s3 - 4 * button - offer - Theme.Space.s2
                let room = ProjectStrip.room(width: strip, fixed: 2)
                #expect(room >= Theme.ProjectTabs.minWidth)
                #expect(strip - ProjectStrip.controls(2) - room >= Theme.ProjectTabs.dragGap, "\(width)")
            }
        }
    }
}
