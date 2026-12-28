import Exec
import Testing

@Suite struct ClaudeAgentsTests {
    @Test func readsTheList() {
        let json = #"[{"pid": 12, "cwd": "/a", "sessionId": "s-1", "status": "idle"}, {"pid": 13, "sessionId": "s-2"}]"#
        #expect(runningClaudes(json) == [RunningClaude(pid: 12, session: "s-1"), RunningClaude(pid: 13, session: "s-2")])
        #expect(runningClaudes("welcome\n[oh-my-zsh] hi\n[\n {\"pid\": 12,\n \"sessionId\": \"s-1\"}\n]\n") == [RunningClaude(pid: 12, session: "s-1")])
        #expect(runningClaudes("[]\n") == [])
    }

    /// Anything unclear is «unknown», never «nobody runs».
    @Test func unclearIsUnknown() {
        for bad in ["", "error", "{}", #"{"agents": []}"#, "[", "[1]", #"[{"pid": 12}]"#, #"[{"sessionId": "s"}]"#, #"[{"pid": 12, "sessionId": "--x"}]"#,
                    #"[{"pid": 12, "sessionId": "s"}, {"pid": 13}]"#] {
            #expect(runningClaudes(bad) == nil, "\(bad)")
        }
    }
}
