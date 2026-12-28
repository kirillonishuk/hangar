import Foundation
import Testing
@testable import Workspace

@Suite struct ChatConversationsTests {
    private func roundTrip(_ s: WorkspaceState) throws -> WorkspaceState {
        try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(s))
    }

    private func json(_ s: WorkspaceState) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
    }

    private func decode(_ o: [String: Any]) throws -> WorkspaceState {
        try JSONDecoder().decode(WorkspaceState.self, from: JSONSerialization.data(withJSONObject: o))
    }

    /// One chat with a claude tab on `a` and a codex tab on `b`.
    private func make() -> (WorkspaceState, UUID) {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/p")
        let t = s.addTask(projectId: p, name: "t")
        s.addResumeTab(taskId: t, kind: .claude, cwd: "/p", sessionId: "a")
        s.addResumeTab(taskId: t, kind: .codex, cwd: "/p", sessionId: "b")
        s.addTab(taskId: t, kind: .shell)
        return (s, t)
    }

    /// The file as a build before HD-192 writes it.
    private func old(_ s: WorkspaceState) throws -> [String: Any] {
        var o = try json(s)
        o["tasks"] = (o["tasks"] as? [[String: Any]])?.map { t in
            var t = t
            t["conversations"] = nil
            t["conversationsPartial"] = nil
            return t
        }
        return o
    }

    @Test func emptyListIsSavedAndStaysWhole() throws {
        let (s, _) = make()
        let task = try #require((json(s)["tasks"] as? [[String: Any]])?.first)
        #expect((task["conversations"] as? [Any])?.isEmpty == true)
        let back = try roundTrip(s)
        // The tabs' ids were only looked at: they don't get on the list by a reload.
        #expect(back.tasks[0].conversations.isEmpty && !back.tasks[0].conversationsPartial)
    }

    @Test func oldFileTakesTheTabsIdsAndIsPartial() throws {
        var (s, t) = make()
        s.recordConversation(taskId: t, ChatConversation(agent: .claude, id: "closed", origin: .here))
        for archived in [false, true] {
            if archived { s.archiveTask(id: t) }
            let loaded = try decode(old(s))
            let task = loaded.tasks[0]
            #expect(task.conversations == [ChatConversation(agent: .claude, id: "a", origin: nil), ChatConversation(agent: .codex, id: "b", origin: nil)])
            #expect(task.conversationsPartial)
            // Saved in the new format it stays partial, and what is noted later joins the list.
            var later = try roundTrip(loaded)
            later.recordConversation(taskId: t, ChatConversation(agent: .claude, id: "c", origin: .here))
            #expect(try roundTrip(later).tasks[0].conversations.map(\.id) == ["a", "b", "c"])
            #expect(try roundTrip(later).tasks[0].conversationsPartial)
        }
    }

    @Test func originNeverChanges() {
        var (s, t) = make()
        s.recordConversation(taskId: t, ChatConversation(agent: .claude, id: "x", origin: .resumed))
        s.recordConversation(taskId: t, ChatConversation(agent: .claude, id: "x", origin: .here))
        s.recordConversation(taskId: t, ChatConversation(agent: .codex, id: "x", origin: nil))
        #expect(s.tasks[0].conversations == [ChatConversation(agent: .claude, id: "x", origin: .resumed), ChatConversation(agent: .codex, id: "x", origin: nil)])
    }

    @Test func listOutlivesTabsAndTheCopy() {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/p")
        let t = s.addTask(projectId: p, name: "t", mode: .worktree(path: "/p.worktrees/t", branch: "t", base: "main"))
        s.addResumeTab(taskId: t, kind: .claude, cwd: "/p.worktrees/t", sessionId: "a")
        s.recordConversation(taskId: t, ChatConversation(agent: .claude, id: "a", origin: .here))
        s.closeTab(taskId: t, tabId: s.tasks[0].tabs[0].id)
        #expect(s.tasks[0].conversations.map(\.id) == ["a"])
        s.detachWorktree(taskId: t)
        #expect(s.tasks[0].conversations.map(\.id) == ["a"])
    }

    /// An unknown origin (a newer build's) is «not known», an unreadable list is an old chat: never a lost state.
    @Test func damagedKeysDecode() throws {
        let (s, _) = make()
        func with(_ list: Any) throws -> HangarTask {
            var o = try json(s)
            var tasks = try #require(o["tasks"] as? [[String: Any]])
            tasks[0]["conversations"] = list
            o["tasks"] = tasks
            return try decode(o).tasks[0]
        }
        #expect(try with([["agent": "claude", "id": "z", "origin": "moon"]]).conversations == [ChatConversation(agent: .claude, id: "z", origin: nil)])
        let broken = try with([["agent": "other", "id": "z"]])
        #expect(broken.conversationsPartial && broken.conversations.map(\.id) == ["a", "b"])
    }

    @Test func deletedChatLeavesItsFolder() throws {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/p")
        for name in ["x", "y"] {
            let t = s.addTask(projectId: p, name: name, mode: .worktree(path: "/p.worktrees/x", branch: name, base: "main"))
            s.archiveTask(id: t)
            s.deleteTask(id: t)
        }
        let main = s.addTask(projectId: p, name: "main")
        s.deleteTask(id: main)  // open: not deleted, nothing kept
        s.archiveTask(id: main)
        s.deleteTask(id: main)
        #expect(s.projects[0].formerFolders == ["/p.worktrees/x"])
        #expect(try roundTrip(s).projects[0].formerFolders == ["/p.worktrees/x"])
    }
}
