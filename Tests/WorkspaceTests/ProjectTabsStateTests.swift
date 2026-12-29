import Foundation
import Testing
@testable import Workspace

/// Project tabs in the state: the selected chat always belongs to the selected tab, or no chat is selected.
@Suite struct ProjectTabsStateTests {
    private func holds(_ s: WorkspaceState) -> Bool {
        if let tab = s.selectedProjectId, s.projects.first(where: { $0.id == tab })?.tabHidden != false { return false }
        guard let id = s.selectedTaskId else { return true }
        guard let task = s.tasks.first(where: { $0.id == id && !$0.archived }) else { return false }
        return s.selectedTab == s.tab(of: task)
    }

    private struct World {
        var s = WorkspaceState()
        let a: UUID, b: UUID, c: UUID, a1: UUID, a2: UUID, b1: UUID, free: UUID
        init() {
            s.chatsFolder = "/chats"
            a = s.addProject(name: "a", path: "/a")
            b = s.addProject(name: "b", path: "/b")
            c = s.addProject(name: "c", path: "/c")
            a1 = s.addTask(projectId: a, name: "a1")
            a2 = s.addTask(projectId: a, name: "a2")
            b1 = s.addTask(projectId: b, name: "b1")
            free = s.addFreeChat(name: "f", kind: .claude, autoNamed: false, at: Date(timeIntervalSinceReferenceDate: 800_000_000)).task
        }
    }

    private func reloaded(_ s: WorkspaceState, _ edit: (inout [String: Any]) -> Void = { _ in }) throws -> WorkspaceState {
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        edit(&json)
        return try JSONDecoder().decode(WorkspaceState.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func selectingAChatOpensItsTab() {
        var w = World()
        #expect(w.s.selectedTaskId == w.free && w.s.selectedTab == .chats)
        w.s.hideTab(w.a)
        w.s.select(taskId: w.a1)
        #expect(w.s.selectedProjectId == w.a && !w.s.projects[0].tabHidden && w.s.projects[0].lastTaskId == w.a1)
        w.s.select(taskId: nil)
        #expect(w.s.selectedProjectId == w.a && w.s.selectedTaskId == nil)
        // Archived and unknown ids change nothing.
        w.s.archiveTask(id: w.b1)
        w.s.select(taskId: w.a2)
        for id in [w.b1, UUID()] { w.s.select(taskId: id) }
        #expect(w.s.selectedTaskId == w.a2 && w.s.selectedProjectId == w.a)
    }

    /// A click on a tab shows its last chat only if it is open there; nothing is picked instead, restored or woken.
    @Test func tabShowsItsLastOpenChatOnly() {
        var w = World()
        w.s.select(taskId: w.a1)
        w.s.selectProject(w.b)
        #expect(w.s.selectedTaskId == nil && w.s.selectedProjectId == w.b)  // never had one
        w.s.selectProject(w.a)
        #expect(w.s.selectedTaskId == w.a1)
        w.s.archiveTask(id: w.a1)
        #expect(w.s.selectedTaskId == nil && w.s.selectedProjectId == w.a)
        w.s.selectProject(w.b)
        w.s.selectProject(w.a)
        #expect(w.s.selectedTaskId == nil && w.s.tasks.first { $0.id == w.a1 }?.archived == true)  // archived
        w.s.deleteTask(id: w.a1)
        w.s.selectProject(w.a)
        #expect(w.s.selectedTaskId == nil)  // deleted
        w.s.select(tab: .chats)
        #expect(w.s.selectedTaskId == w.free)
        w.s.sleepFreeChat(taskId: w.free)
        w.s.selectProject(w.a)
        w.s.select(tab: .chats)
        #expect(w.s.selectedTaskId == nil && w.s.tasks.first { $0.id == w.free }?.archived == true)  // asleep
        w.s.selectProject(UUID())
        #expect(w.s.selectedTab == .chats)
    }

    /// Servers' terminals and chats without a project each have their tab, with its own last one, also after a restart.
    @Test func chatsAndServersAreTwoTabs() throws {
        var w = World()
        let shell = w.s.openHostShell(host: "dev").task
        #expect(w.s.selectedTab == .servers && w.s.selectedProjectId == nil && w.s.selectedTaskId == shell)
        w.s.select(tab: .chats)
        #expect(w.s.selectedTaskId == w.free)
        w.s.select(tab: .servers)
        #expect(w.s.selectedTaskId == shell)
        w.s.select(taskId: nil)
        #expect(try reloaded(w.s).selectedTab == .servers)
        w.s.select(taskId: w.free)
        #expect(w.s.selectedTab == .chats)
        w.s.select(tab: .servers)
        w.s.closeHostShell(host: "dev")
        #expect(w.s.selectedTaskId == nil && w.s.lastChatId == w.free)
        // A released version's file on a server's terminal opens on its tab.
        _ = w.s.openHostShell(host: "dev")
        #expect(try reloaded(w.s) { $0["selectedTab"] = nil }.selectedTab == .servers)
    }

    @Test func closingATabHandsOverToANeighbour() {
        var w = World()
        w.s.select(taskId: w.a1)
        w.s.hideTab(w.c)
        #expect(w.s.selectedTaskId == w.a1)  // another tab: only hidden
        w.s.hideTab(w.a)
        #expect(w.s.selectedProjectId == w.b)
        w.s.hideTab(w.b)
        #expect(w.s.selectedTab == .chats && w.s.projects.allSatisfy(\.tabHidden) && w.s.tasks.count == 4)
        w.s.showTab(w.a)
        w.s.showTab(w.c)
        #expect(w.s.selectedTab == .chats && w.s.projects.map(\.tabHidden) == [false, true, false])
        w.s.selectProject(w.c)
        w.s.hideTab(w.c)
        #expect(w.s.selectedProjectId == w.a)  // nothing to the right: the left one
    }

    @Test func removingTheSelectedProjectGoesToTheNeighbour() {
        var w = World()
        w.s.select(taskId: w.b1)
        w.s.select(taskId: w.a1)
        w.s.removeProject(id: w.c)
        #expect(w.s.selectedTaskId == w.a1)
        w.s.removeProject(id: w.a)
        #expect(w.s.selectedProjectId == w.b && w.s.selectedTaskId == w.b1)
        w.s.removeProject(id: w.b)
        #expect(w.s.projects.isEmpty && w.s.selectedTab == .chats)
    }

    @Test func subChatChangesNeitherChatNorTab() {
        var w = World()
        w.s.select(taskId: w.a1)
        #expect(w.s.addSubSession(parent: w.free, name: "sub", kind: .claude) != nil)
        #expect(w.s.addSubSession(parent: w.b1, name: "sub", kind: .claude) != nil)
        #expect(w.s.selectedTaskId == w.a1 && w.s.selectedProjectId == w.a && w.s.lastChatId == w.free)
    }

    /// The rule after every step of a long random walk.
    @Test func theRuleHoldsWhateverHappens() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<40 {
            var w = World()
            var log: [Int] = []
            for _ in 0..<60 {
                let task = w.s.tasks.randomElement(using: &random)?.id ?? UUID(), project = w.s.projects.randomElement(using: &random)?.id
                let step = Int.random(in: 0..<14, using: &random)
                log.append(step)
                switch step {
                case 0, 1: w.s.select(taskId: task)
                case 2: w.s.select(taskId: nil)
                case 3: if let project { w.s.selectProject(project) }
                case 4: w.s.select(tab: .servers)
                case 5: w.s.select(tab: .chats)
                case 6: if let project { w.s.hideTab(project) }
                case 7: if let project { w.s.showTab(project) }
                case 8: w.s.archiveTask(id: task)
                case 9: w.s.restoreTask(id: task)
                case 10: w.s.deleteTask(id: task)
                case 11: if w.s.projects.count > 1, let project { w.s.removeProject(id: project) }
                case 12: _ = w.s.openHostShell(host: "dev")
                default: if Bool.random(using: &random) { w.s.closeHostShell(host: "dev") } else { w.s.removeFreeChat(taskId: task) }
                }
                guard holds(w.s) else { Issue.record("broken after \(log)"); return }
            }
        }
    }

    // MARK: Loading

    /// Launch with a chat in A, tab B, tab A again: the chat is shown, although the old file knew no last chats.
    @Test func oldFileOpensOnItsChatAndRemembersIt() throws {
        var w = World()
        w.s.select(taskId: w.a2)
        var s = try reloaded(w.s) { json in
            for key in ["selectedTab", "lastChatId", "lastServerId"] { json[key] = nil }
            json["projects"] = (json["projects"] as? [[String: Any]])?.map { p in p.filter { $0.key != "tabHidden" && $0.key != "lastTaskId" } }
        }
        #expect(s.selectedProjectId == w.a && s.selectedTaskId == w.a2 && s.projects.allSatisfy { !$0.tabHidden })
        s.selectProject(w.b)
        #expect(s.selectedTaskId == nil)
        s.selectProject(w.a)
        #expect(s.selectedTaskId == w.a2)
    }

    @Test func tabWithoutAChatSurvivesARestart() throws {
        var w = World()
        w.s.hideTab(w.b)
        w.s.selectProject(w.c)
        var s = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(w.s))
        s.chatsFolder = w.s.chatsFolder  // the app sets it, the file does not carry it
        #expect(s == w.s)
        #expect(s.selectedProjectId == w.c && s.selectedTaskId == nil && s.projects[1].tabHidden)
    }

    /// Unknown ids, an archived selected chat, broken values of the new keys: «Чаты» or the saved tab, never a lost file.
    @Test func brokenSelectionIsSettled() throws {
        var w = World()
        w.s.selectProject(w.c)
        #expect(try reloaded(w.s) { $0["selectedTab"] = UUID().uuidString }.selectedTab == .chats)
        let odd = try reloaded(w.s) { $0["selectedTab"] = 5; $0["lastChatId"] = "x" }
        #expect(odd.selectedTab == .chats && odd.tasks.count == 4)
        w.s.archiveTask(id: w.a1)
        let archived = try reloaded(w.s) { $0["selectedTaskId"] = w.a1.uuidString }
        #expect(archived.selectedTaskId == nil && archived.selectedProjectId == w.c)
        // The chat wins over a tab of another project (an older build changed only the chat).
        #expect(try reloaded(w.s) { $0["selectedTaskId"] = w.b1.uuidString }.selectedProjectId == w.b)
    }
}
