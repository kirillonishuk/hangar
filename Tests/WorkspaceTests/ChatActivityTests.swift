import Foundation
import Testing
@testable import Workspace

@Suite struct ChatActivityTests {
    private func world() -> (WorkspaceState, UUID) {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/tmp")
        let t = s.addTask(projectId: p, name: "t")
        return (s, t)
    }

    @Test func theEndOfATurnOutlivesARestart() throws {
        var (s, t) = world()
        s.setActivity(taskId: t, ChatActivity(at: Date(timeIntervalSince1970: 100), end: .failed, text: String(repeating: "я", count: 900), error: "server_error"))
        s.setSubagentsShown(taskId: t, true)
        let back = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(s))
        #expect(back.tasks[0].activity == s.tasks[0].activity && back.tasks[0].activity?.text?.count == ChatActivity.maxText && back.tasks[0].subagentsShown)
    }

    /// An older state has neither key; a broken one costs only itself.
    @Test func olderAndBrokenStatesLoad() throws {
        let (s, _) = world()
        var root = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        var tasks = try #require(root["tasks"] as? [[String: Any]])
        tasks[0]["activity"] = nil
        tasks[0]["subagentsShown"] = nil
        root["tasks"] = tasks
        let old = try JSONDecoder().decode(WorkspaceState.self, from: JSONSerialization.data(withJSONObject: root))
        #expect(old.tasks[0].activity == nil && !old.tasks[0].subagentsShown)
        tasks[0]["activity"] = ["at": 1, "end": "done", "unseen": 7] as [String: Any]
        root["tasks"] = tasks
        let half = try JSONDecoder().decode(WorkspaceState.self, from: JSONSerialization.data(withJSONObject: root))
        #expect(half.tasks[0].activity?.end == .done && half.tasks[0].activity?.unseen == nil)
        for bad: Any in ["x", ["at": "never"], ["at": 1, "end": "exploded"]] as [Any] {
            tasks[0]["activity"] = bad
            tasks[0]["subagentsShown"] = "yes"
            root["tasks"] = tasks
            let read = try JSONDecoder().decode(WorkspaceState.self, from: JSONSerialization.data(withJSONObject: root))
            #expect(read.tasks[0].name == "t" && read.tasks[0].activity == nil && !read.tasks[0].subagentsShown)
        }
    }
}
