import AgentStatus
import Foundation
import Testing
@testable import ControlServer

/// HD-181: whose event it is and which call, also from a payload cut at the reader's limit.
@Suite struct HookPayloadTests {
    let tab = UUID(), leaf = UUID()

    private func event(_ kind: String, _ json: String, env: [String: String] = [:]) -> EventMessage? {
        let leafEnv = ["HANGAR_TAB_ID": tab.uuidString, "HANGAR_LEAF_ID": leaf.uuidString].merging(env) { $1 }
        return eventMessage(kind: kind, args: [], env: leafEnv, stdin: Data(json.utf8))
    }

    private let head = #"{"session_id":"s1","prompt_id":"p1","#
    private let huge = String(repeating: "x", count: 5000)

    @Test func cutPayloadKeepsWhatWasReadWhole() throws {
        // A big output: everything before it is there.
        let output = try #require(event("tool", head + #""tool_name":"Bash","tool_input":{"command":"ls"},"tool_response":{"stdout":""# + huge))
        #expect(output.session == "s1" && output.promptId == "p1" && output.tool == "Bash" && output.inSubagent == nil)
        #expect(output.fingerprint == toolFingerprint(tool: "Bash", input: ["command": "ls"]) && output.fingerprint != nil)
        // A big input of the main agent: the tool, no fingerprint, and it is the main agent's.
        for kind in ["tool", "tool-failure", "permission-request"] {
            let input = try #require(event(kind, head + #""tool_name":"Write","tool_input":{"file_path":"/x","content":""# + huge))
            #expect(input.tool == "Write" && input.fingerprint == nil && input.inSubagent == nil && input.fromAgent == nil, "\(kind)")
        }
        // Cut inside tool_name's own value: agent_id would have come before it.
        #expect(event("tool", head + #""tool_name":"Wri"#)?.inSubagent == nil && event("tool", head + #""tool_name":"Wri"#) != nil)
        let sub = try #require(event("tool", head + #""agent_id":"a1","tool_name":"Write","tool_input":{"content":""# + huge))
        #expect(sub.inSubagent == true && sub.fromAgent == "a1" && sub.tool == "Write")
    }

    @Test func cutBeforeTheOwnerIsDropped() {
        for kind in ["tool", "tool-failure", "permission-request", "subagent-start", "subagent-run", "subagent-stop"] {
            #expect(event(kind, head + #""cwd":"/x"#) == nil, "\(kind)")
        }
        // Prompt and Stop are the main agent's.
        #expect(event("prompt", head + #""prompt":"\#(huge)"#)?.session == "s1")
        #expect(event("stop", head + #""last_assistant_message":"\#(huge)"#)?.session == "s1")
        #expect(event("tool", "") != nil)  // no payload at all: as before
    }

    /// Text inside a value never passes for a field.
    @Test func fieldsInsideStringsDoNotCount() {
        let (members, cut) = leadingMembers(Data(#"{"a":"x\",\"agent_id\":\"evil","b":{"tool_name":"no"},"c":["#.utf8))
        #expect(members["a"] as? String == #"x","agent_id":"evil"# && members["agent_id"] == nil && members["tool_name"] == nil && cut == "c")
        #expect(leadingMembers(Data(#"{"tool_name":"#.utf8)).cutKey == "tool_name")
        #expect(leadingMembers(Data("garbage".utf8)).members.isEmpty)
    }

    @Test func fingerprintIsOfTheCall() throws {
        let asked = event("permission-request", head + #""tool_name":"Bash","tool_input":{"command":"ls","description":"d"}}"#)
        let ran = event("tool", head + #""tool_name":"Bash","tool_input":{"description":"d","command":"ls"},"tool_response":{}}"#)
        let print = try #require(asked?.fingerprint)
        #expect(ran?.fingerprint == print && print.utf8.count == 16)
        #expect(event("tool", head + #""tool_name":"Bash","tool_input":{"command":"ls -a","description":"d"}}"#)?.fingerprint != print)
        #expect(event("tool", head + #""tool_name":"Read","tool_input":{"command":"ls","description":"d"}}"#)?.fingerprint != print)
        // The answer is added to their input.
        for tool in ["AskUserQuestion", "ExitPlanMode"] {
            #expect(event("tool", head + #""tool_name":"\#(tool)","tool_input":{"a":1}}"#)?.fingerprint == nil)
        }
    }

    @Test func requestSaysWhatItIsAbout() {
        #expect(event("permission-request", #"{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which?"}]}}"#)?.message == "Which?")
        let edit = event("permission-request", #"{"tool_name":"Edit","tool_input":{"file_path":"/a/b.swift","old_string":"x"}}"#)
        #expect(edit?.message == "/a/b.swift" && edit?.command == nil)  // never something «Разрешить» takes for a command
        #expect(event("permission-request", #"{"tool_name":"WebFetch","tool_input":{"url":"https://example.com"}}"#)?.message == "https://example.com")
    }

    @Test func claudePidIsItsOwnField() throws {
        let m = try #require(event("prompt", #"{"session_id":"s1"}"#, env: ["CLAUDE_PID": "4242"]))
        #expect(m.claudePid == 4242 && m.agentPid == nil)
        #expect(ControlMessage.decode(ControlMessage.event(m).encoded().dropLast()) == .success(.event(m)))
        for bad in ["", "0", "-1", "12x", "99999999999"] {
            #expect(event("prompt", "{}", env: ["CLAUDE_PID": bad])?.claudePid == nil, "\(bad)")
        }
    }

    @Test func newKindsAndSessionEndReason() {
        for (kind, k) in [("tool-failure", HookKind.toolFailure), ("interrupt", .interrupt), ("elicitation-result", .elicitationResult), ("session-end", .sessionEnd)] {
            #expect(event(kind, #"{"session_id":"s1","tool_name":"Bash","reason":"clear"}"#)?.kind == k)
        }
        #expect(event("session-end", #"{"reason":"clear"}"#)?.source == "clear")
        #expect(event("made-up", "{}") == nil)
    }

    @Test func wireFieldsAreValidated() {
        func decoded(_ extra: String) -> EventMessage? {
            let line = #"{"v":1,"type":"event","tab":"\#(tab.uuidString)","leaf":"\#(leaf.uuidString)","kind":"tool"\#(extra)}"#
            guard case let .success(.event(m)) = ControlMessage.decode(Data(line.utf8)) else { return nil }
            return m
        }
        let good = decoded(#","fromAgent":"a1","promptId":"p-1","fingerprint":"0123456789abcdef","claudePid":7"#)
        #expect(good?.fromAgent == "a1" && good?.promptId == "p-1" && good?.fingerprint == "0123456789abcdef" && good?.claudePid == 7)
        let bad = decoded(#","fromAgent":"../x","promptId":"--x","fingerprint":"0123456789ABCDEF","claudePid":-7"#)
        #expect(bad != nil && bad?.fromAgent == nil && bad?.promptId == nil && bad?.fingerprint == nil && bad?.claudePid == nil)
    }
}
