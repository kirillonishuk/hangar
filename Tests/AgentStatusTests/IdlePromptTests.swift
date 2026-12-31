import Foundation
import Testing
@testable import AgentStatus

private func hook(_ kind: HookKind, _ type: String? = nil, _ detail: HookDetail = .init()) -> AgentSignal {
    .hook(kind, session: nil, notificationType: type, detail: detail)
}

private func run(_ signals: [AgentSignal]) -> LeafStatus { signals.reduce(LeafStatus()) { fold($0, $1, agent: .claude, now: Date(timeIntervalSince1970: 1_000_000)) } }

/// `idle_prompt` (HD-200): claude has stood at its prompt for about a minute, no background agent runs. It ends only what is stuck.
@Suite struct IdlePromptTests {
    private let idle = hook(.notification, "idle_prompt")

    @Test func aStuckTurnEnds() {
        let s = run([hook(.prompt), idle])  // its Stop was lost
        #expect(s.state == .idle && s.attention == nil && !s.unseen && !s.inTurn)
        #expect(run([hook(.prompt), .lost(.connection), idle]).state == .idle)
        #expect(run([.lost(.relaunch), idle]).state == .idle)
    }

    @Test func aResultStays() {
        let done = [hook(.prompt), hook(.stop, nil, HookDetail(text: "Ready"))]
        #expect(run(done + [idle]) == run(done))
        // Out of sight with a command left in the background: the answer is still what it was.
        let away = [hook(.prompt), hook(.stop, nil, HookDetail(text: "Ready", background: BackgroundWork(commands: 1))), .lost(.connection)]
        #expect(run(away).state == .unknown)
        let back = run(away + [idle])
        #expect(back.state == .done && back.unseen && back.attention?.text == "Ready")
        for error in ["rate_limit", "server_error"] {
            let failed = [hook(.prompt), hook(.stopFailure, nil, HookDetail(error: error))]
            #expect(run(failed + [idle]) == run(failed), "\(error)")
        }
        let limit = [hook(.prompt), hook(.stopFailure, nil, HookDetail(error: "rate_limit")), AgentSignal.lost(.connection)]
        #expect(run(limit + [idle]).state == .unknown)
    }

    @Test func whatStillRunsOrAsksStays() {
        let sub = HookDetail(agentId: "a1")
        let kept: [[AgentSignal]] = [
            [hook(.prompt), hook(.permissionRequest, nil, HookDetail(tool: "Bash", command: "make"))],
            [hook(.prompt), hook(.permissionRequest, nil, HookDetail(tool: "Bash", command: "make")), .lost(.connection)],
            [hook(.prompt), hook(.subagentStart)],
            [hook(.prompt), hook(.subagentRun, nil, sub)],
            [hook(.prompt), hook(.subagentRun, nil, sub), .lost(.connection)],
            [hook(.prompt), hook(.stop, nil, HookDetail(background: BackgroundWork(commands: 1))), hook(.prompt)],
        ]
        for signals in kept { #expect(run(signals + [idle]).state == run(signals).state, "\(signals)") }
    }

    /// Sent just before the user's next prompt, heard after it.
    @Test func aLateOneIsAboutTheEarlierPrompt() {
        let s = run([hook(.prompt, nil, HookDetail(promptId: "p1")), hook(.prompt, nil, HookDetail(promptId: "p2")),
                     hook(.notification, "idle_prompt", HookDetail(promptId: "p1"))])
        #expect(s.state == .working)
    }
}
