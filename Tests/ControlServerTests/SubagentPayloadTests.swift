import Foundation
import Testing
import AgentStatus
@testable import ControlServer

/// Subagent fields of hook payloads (spec agent-subagents §3): read at `hangar event`, checked again at the socket.
@Suite struct SubagentPayloadTests {
    let tab = UUID(), leaf = UUID()

    private func event(_ kind: String, _ json: String) -> EventMessage? {
        eventMessage(kind: kind, tab: tab, leaf: leaf, args: [], payload: Data(json.utf8))
    }

    @Test func preToolUseOfTheAgentToolCarriesTheRow() {
        let m = event("subagent-start", #"""
        {"session_id":"s1","tool_name":"Agent","tool_use_id":"toolu_01ABC","tool_input":{"description":"Implement Task 2.2\nmore",
         "subagent_type":"Explore","prompt":"Find all API endpoints"}}
        """#)
        #expect(m?.toolUseId == "toolu_01ABC" && m?.agentType == "Explore" && m?.title == "Implement Task 2.2")
        #expect(m?.message == "Find all API endpoints")
        let long = event("subagent-start", #"{"tool_use_id":"t","tool_input":{"prompt":"\#(String(repeating: "x", count: 5000))"}}"#)
        #expect(long?.message?.count == 2000)
    }

    @Test func postToolUseOnlyOfTheAgentToolLinks() {
        let agent = event("tool", #"{"tool_name":"Agent","tool_use_id":"toolu_1","tool_response":{"status":"async_launched","agentId":"a4d2c8f1"}}"#)
        #expect(agent?.tool == "Agent" && agent?.toolUseId == "toolu_1" && agent?.agentId == "a4d2c8f1" && agent?.backgrounded == true)
        let done = event("tool", #"{"tool_name":"Task","tool_use_id":"toolu_2","tool_response":{"status":"completed","agentId":"b1"}}"#)
        #expect(done?.backgrounded == false && done?.agentId == "b1")
        let bash = event("tool", #"{"tool_name":"Bash","tool_use_id":"toolu_3","tool_response":{"agentId":"x"}}"#)
        #expect(bash?.tool == "Bash" && bash?.toolUseId == nil && bash?.agentId == nil)
    }

    /// HD-149: `agent_id` on any other event means it fired inside a subagent.
    @Test func eventsInsideASubagentAreMarked() {
        #expect(event("tool", #"{"tool_name":"Bash","agent_id":"a1","agent_type":"Explore"}"#)?.inSubagent == true)
        #expect(event("tool", #"{"tool_name":"Bash","agent_id":"a1"}"#)?.fromAgent == "a1")
        #expect(event("subagent-start", #"{"tool_use_id":"t","agent_id":"a1"}"#)?.inSubagent == true)
        #expect(event("tool", #"{"tool_name":"Bash"}"#)?.inSubagent == nil)
        #expect(event("tool", #"{"tool_name":"Bash","agent_id":"../x"}"#)?.inSubagent == nil)
        #expect(event("subagent-stop", #"{"agent_id":"a1"}"#)?.inSubagent == nil)
        #expect(event("subagent-run", #"{"agent_id":"a1"}"#)?.inSubagent == nil)
    }

    /// HD-204: of a finished tool only a file's name or known first words travel, over ssh too (the Mac reads that payload).
    @Test func finishedToolsCarryAStepWithoutTheirInput() throws {
        let secret = #"{"tool_name":"Bash","tool_input":{"command":"npm test --token sk-live-42"},"tool_response":{"stdout":"sk-live-42"}}"#
        let m = try #require(event("tool", secret))
        #expect(m.step == AgentStep(kind: .command, detail: "npm test"))
        let line = ControlMessage.event(m).encoded()
        #expect(!String(decoding: line, as: UTF8.self).contains("sk-live") && !String(decoding: line, as: UTF8.self).contains("token"))
        #expect(try ControlMessage.decode(line).get() == .event(m))
        #expect(event("tool-failure", #"{"tool_name":"Edit","tool_input":{"file_path":"/a/b.ts"}}"#)?.step == nil)
        #expect(event("permission-request", #"{"tool_name":"Edit","tool_input":{"file_path":"/a/b.ts"}}"#)?.step == nil)
        // Any local process may write to the socket.
        var forged = m
        forged.step = AgentStep(kind: .command, detail: "curl https://x?key=1")
        guard case .event(let read) = try ControlMessage.decode(ControlMessage.event(forged).encoded()).get() else { Issue.record("no event"); return }
        #expect(read.step == AgentStep(kind: .command))
    }

    @Test func subagentStartAndStopCarryTheAgentId() {
        let run = event("subagent-run", #"{"agent_id":"agent-abc123","agent_type":"my-plugin:reviewer"}"#)
        #expect(run?.kind == .subagentRun && run?.agentId == "agent-abc123" && run?.agentType == "my-plugin:reviewer")
        let stop = event("subagent-stop", #"{"agent_id":"def456","agent_type":"","last_assistant_message":"Found 3 issues"}"#)
        #expect(stop?.agentId == "def456" && stop?.agentType == nil && stop?.message == "Found 3 issues")
    }

    @Test func hostileIdsAndTypesAreDropped() {
        let m = event("subagent-run", #"{"agent_id":"../../etc/passwd","agent_type":"a\u0007b"}"#)
        #expect(m?.agentId == nil && m?.agentType == nil)
        #expect(subagentId(String(repeating: "a", count: 129)) == nil)
        #expect(subagentId("") == nil && subagentId("a b") == nil && subagentId("abc_DEF-09") == "abc_DEF-09")
        #expect(subagentType(String(repeating: "t", count: 65)) == nil)
        #expect(subagentTitle("  \n") == nil && subagentTitle("a\u{1B}[31mb") == "a[31mb")
        #expect(subagentTitle(String(repeating: "й", count: 300))?.count == 200)
    }

    /// Stop's `background_tasks` (hooks reference, Stop input): a subagent task's `id` is its agent id.
    @Test func stopCarriesTheGoingBackgroundTasks() throws {
        let stop = event("stop", #"""
        {"background_tasks":[{"id":"a2","type":"subagent","status":"running","agent_type":"general-purpose","description":"Audit\nx"},
         {"id":"b9","type":"shell","status":"running"},{"id":"a1","type":"subagent","status":"completed"},{"id":"../x"}],"session_crons":[{},{}]}
        """#)
        let tasks = [BackgroundTask(id: "a2", kind: .subagent, title: "Audit", type: "general-purpose"), BackgroundTask(id: "b9", kind: .command)]
        #expect(stop?.backgroundTasks == tasks && stop?.background == 3 && stop?.scheduled == 2)
        #expect(event("stop", #"{"background_tasks":[]}"#)?.backgroundTasks == [])
        #expect(event("stop", "{}")?.backgroundTasks == nil)
        #expect(event("subagent-stop", #"{"agent_id":"a1","background_tasks":[{"id":"a2"}]}"#)?.backgroundTasks == nil)
        let many = (0..<100).map { #"{"id":"t\#($0)"}"# }.joined(separator: ",")
        #expect(event("stop", #"{"background_tasks":[\#(many)]}"#)?.backgroundTasks == nil)
        // Checked again at the socket: a hostile id drops the whole list.
        var bad = try #require(stop)
        bad.backgroundTasks = [BackgroundTask(id: "ok", kind: .other), BackgroundTask(id: "../x", kind: .subagent)]
        bad.scheduled = -1
        guard case .success(.event(let back)) = ControlMessage.decode(ControlMessage.event(bad).encoded().dropLast()) else {
            Issue.record("decode"); return
        }
        #expect(back.backgroundTasks == nil && back.scheduled == nil)
        guard case .success(.event(let good)) = ControlMessage.decode(ControlMessage.event(stop!).encoded().dropLast()) else {
            Issue.record("decode"); return
        }
        #expect(good.backgroundTasks == tasks && good.scheduled == 2)
    }

    @Test func backgroundTasksByKindAndWithinALine() throws {
        #expect(["subagent", "teammate", "shell", "monitor", "workflow", nil].map(BackgroundTask.kind) == [.subagent, .subagent, .command, .command, .other, .other])
        let long = String(repeating: "Ж", count: 300)
        let many = (0..<99).map { #"{"id":"\#(String(repeating: "a", count: 120))\#($0)","type":"subagent","description":"\#(long)","agent_type":"\#(long.prefix(64))"}"# }
        let m = try #require(event("stop", #"{"last_assistant_message":"\#(String(repeating: "Ж", count: 3000))","background_tasks":[\#(many.joined(separator: ","))]}"#))
        #expect(m.backgroundTasks?.count == 99 && m.backgroundTasks?.filter { $0.title != nil }.count == SubagentList.cap)
        let line = ControlMessage.event(m).encoded()
        #expect(line.count < ControlServer.maxLine)
        guard case .success(.event(let back)) = ControlMessage.decode(line.dropLast()) else { Issue.record("decode"); return }
        #expect(back.backgroundTasks == m.backgroundTasks)
    }

    @Test func aFailedLaunchNamesItsCall() {
        #expect(event("tool-failure", #"{"tool_name":"Agent","tool_use_id":"t1"}"#)?.toolUseId == "t1")
        #expect(event("tool-failure", #"{"tool_name":"Bash","tool_use_id":"t1"}"#)?.toolUseId == nil)
    }

    @Test func theSocketChecksTheFieldsAgain() throws {
        let line = Data(#"""
        {"v":1,"type":"event","tab":"\#(tab.uuidString)","leaf":"\#(leaf.uuidString)","kind":"subagent-start","toolUseId":"../x",
         "agentId":"ok_1","agentType":"\#(String(repeating: "t", count: 70))","title":"one\ntwo","backgrounded":true}
        """#.utf8)
        guard case .success(.event(let m)) = ControlMessage.decode(line) else { Issue.record("not decoded"); return }
        #expect(m.toolUseId == nil && m.agentId == "ok_1" && m.agentType == nil && m.title == "one" && m.backgrounded == true)
    }
}
