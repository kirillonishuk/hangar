import Foundation
import Testing
@testable import AgentStatus

private func hook(_ kind: HookKind, _ d: HookDetail = .init(), type: String? = nil, session: String? = nil, source: String? = nil) -> AgentSignal {
    .hook(kind, session: session, notificationType: type, source: source, detail: d)
}

/// A call of `owner` (nil — the main agent); `print` stands for its input.
private func call(_ command: String, tool: String = "Bash", owner: String? = nil, print: String? = nil, prompt: String? = nil) -> HookDetail {
    HookDetail(tool: tool, command: command, owner: owner, promptId: prompt, fingerprint: print ?? command)
}

private func run(_ signals: [AgentSignal], from start: LeafStatus = LeafStatus(), agent: SessionAgent? = .claude) -> LeafStatus {
    signals.reduce(start) { fold($0, $1, agent: agent) }
}

/// A board, so that requests have their keys.
private func board(_ signals: [AgentSignal], _ leaf: UUID, agent: SessionAgent? = .claude) -> StatusBoard {
    var b = StatusBoard()
    for s in signals { _ = b.apply(s, leaf: leaf, agent: agent) }
    return b
}

/// HD-181: what opens and what ends «ждёт».
@Suite struct RequestTests {
    @Test func onlyItsOwnToolEndsARequest() {
        let asked = run([hook(.prompt), hook(.permissionRequest, call("make"))])
        #expect(asked.state == .waiting && asked.inTurn)
        for other in [call("ls"), call("make", owner: "a1"), call("make", tool: "Edit", print: "x")] {
            #expect(run([hook(.tool, other)], from: asked).state == .waiting)
        }
        #expect(run([hook(.tool, call("make"))], from: asked).state == .working)
        #expect(run([hook(.toolFailure, call("make"))], from: asked).state == .working)
    }

    /// Parallel calls of one agent: each answer ends its own.
    @Test func parallelRequestsEndOneByOne() {
        var s = run([hook(.prompt), hook(.permissionRequest, call("a")), hook(.permissionRequest, call("b"))])
        #expect(s.requests.count == 2 && s.attention?.command == "b")
        s = run([hook(.tool, call("a"))], from: s)
        #expect(s.state == .waiting && s.attention?.command == "b")
        #expect(run([hook(.tool, call("b"))], from: s).state == .working)
    }

    @Test func identicalRequestsEndOneByOne() {
        let two = run([hook(.prompt), hook(.permissionRequest, call("a")), hook(.permissionRequest, call("a"))])
        let one = run([hook(.tool, call("a"))], from: two)
        #expect(one.requests.count == 1 && one.state == .waiting)
        #expect(run([hook(.tool, call("a"))], from: one).state == .working)
    }

    @Test func aQuestionEndsByItsToolWithoutAFingerprint() {
        let ask = HookDetail(tool: "AskUserQuestion", text: "Which one?")
        let s = run([hook(.prompt), hook(.permissionRequest, ask)])
        #expect(s.attention?.reason == .question && s.attention?.text == "Which one?")
        #expect(run([hook(.tool, HookDetail(tool: "AskUserQuestion"))], from: s).state == .working)
        #expect(run([hook(.tool, call("ls"))], from: s).state == .waiting)
    }

    /// A huge input leaves no fingerprint on either side: owner + tool, only while that names one request.
    @Test func withoutAFingerprintOnlyASingleCandidateEnds() {
        let huge = HookDetail(tool: "Write")
        let one = run([hook(.prompt), hook(.permissionRequest, huge)])
        #expect(run([hook(.tool, huge)], from: one).state == .working)
        let two = run([hook(.permissionRequest, huge)], from: one)
        #expect(run([hook(.tool, huge)], from: two).requests.count == 2)
        #expect(run([hook(.tool, HookDetail(tool: "Write", owner: "a1"))], from: one).state == .waiting)
    }

    @Test func aSubagentsRequestSurvivesTheMainAgent() {
        let sub = call("make", owner: "a1")
        let asked = run([hook(.prompt), hook(.permissionRequest, sub)])
        for main in [hook(.tool, call("ls")), hook(.prompt), hook(.stop), hook(.stopFailure)] {
            #expect(run([main], from: asked).state == .waiting, "\(main)")
        }
        // Stop's list: gone from it — ended; still in it — still asks.
        #expect(run([hook(.stop, HookDetail(going: ["a1"]))], from: asked).state == .waiting)
        #expect(run([hook(.stop, HookDetail(going: []))], from: asked).state == .done)
        #expect(run([hook(.subagentStop, HookDetail(agentId: "a2"))], from: asked).state == .waiting)
        #expect(run([hook(.subagentStop, HookDetail(agentId: "a1"))], from: asked).state == .working)
        // Answered after Stop: the chat is «готово» again, not «работает».
        let late = run([hook(.stop, HookDetail(text: "Ready")), hook(.tool, sub)], from: asked)
        #expect(late.state == .done && late.unseen && late.attention?.text == "Ready")
    }

    @Test func aSubagentsFailureEndsOnlyItsRequests() {
        let s = run([hook(.prompt), hook(.permissionRequest, call("a")), hook(.permissionRequest, call("b", owner: "a1")),
                     hook(.stopFailure, HookDetail(error: "server_error", owner: "a1"))])
        #expect(s.requests.map(\.owner) == [nil] && s.inTurn)
    }

    // MARK: Esc

    @Test func interruptEndsTheTurnAndForegroundSubagents() {
        let going = [hook(.prompt, HookDetail(promptId: "p1")), hook(.subagentRun, HookDetail(agentId: "fg")), hook(.subagentRun, HookDetail(agentId: "bg")),
                     hook(.tool, HookDetail(tool: "Agent", agentId: "bg", backgrounded: true, promptId: "p1"))]
        func asks(_ owner: String?) -> AgentSignal { hook(.permissionRequest, call("x", owner: owner)) }
        let esc = hook(.interrupt, HookDetail(promptId: "p1"))
        let main = run(going + [asks(nil), esc])
        #expect(main.state == .idle && main.attention == nil && !main.unseen)
        #expect(run(going + [asks("fg"), esc]).state == .idle)
        #expect(run(going + [asks("bg"), esc]).state == .waiting)
        // Never seen started: not known to be in the foreground, so its request stays.
        #expect(run(going + [asks("lost"), esc]).state == .waiting)
        #expect(run(going + [asks("bg"), esc]).inTurn == false)
    }

    @Test func onlyAnEarlierPromptsInterruptIsIgnored() {
        let two = run([hook(.prompt, HookDetail(promptId: "p1")), hook(.prompt, HookDetail(promptId: "p2"))])
        #expect(run([hook(.interrupt, HookDetail(promptId: "p1"))], from: two).state == .working)
        for id in ["p2", "never-seen", nil] {
            #expect(run([hook(.interrupt, HookDetail(promptId: id))], from: two).state == .idle, "\(id ?? "nil")")
        }
    }

    /// A tool that was still finishing when Esc came ends its request but not the pause.
    @Test func aLateToolDoesNotReviveTheTurn() {
        let s = run([hook(.prompt, HookDetail(promptId: "p1")), hook(.interrupt, HookDetail(promptId: "p1"))])
        #expect(run([hook(.tool, call("ls", prompt: "p1"))], from: s).state == .idle)
        #expect(run([hook(.prompt, HookDetail(promptId: "p1"))], from: s).state == .working)  // a wake-up may carry the same id
        #expect(run([hook(.tool, call("ls", prompt: "p2"))], from: s).state == .working)
        // After Stop the user's own Stop hook may go on with the turn.
        #expect(run([hook(.prompt, HookDetail(promptId: "p1")), hook(.stop), hook(.tool, call("ls", prompt: "p1"))]).state == .working)
    }

    @Test func interruptKeepsAFinishedAnswer() {
        let s = run([hook(.prompt), hook(.stop, HookDetail(text: "Ready")), hook(.interrupt)])
        #expect(s.state == .done && s.unseen && s.attention?.text == "Ready")
    }

    /// What Stop leaves running besides subagents stays known until the next Stop's list or a new process.
    @Test func backgroundWorkIsWhatTheLastStopSaid() {
        let work = BackgroundWork([BackgroundTask(id: "b1", kind: .command), BackgroundTask(id: "x", kind: .other), BackgroundTask(id: "a", kind: .subagent)],
                                  scheduled: 2)
        #expect(work == BackgroundWork(commands: 1, others: 1, scheduled: 2))
        let s = run([hook(.prompt), hook(.stop, HookDetail(background: work))])
        for kept in [hook(.prompt), hook(.stopFailure), hook(.stop), hook(.sessionStart, source: "clear"), hook(.interrupt)] {
            #expect(run([kept], from: s).background == work, "\(kept)")
        }
        for gone in [hook(.stop, HookDetail(background: BackgroundWork())), hook(.sessionStart, source: "startup"), hook(.sessionEnd, source: "other"),
                     .exited(code: 0), .relaunched] {
            #expect(run([gone], from: s).background == BackgroundWork(), "\(gone)")
        }
    }

    // MARK: Notifications

    @Test func notificationsWithoutARequest() {
        // The sandbox's network prompt: only a Notification; ends with a finished Bash.
        let net = run([hook(.prompt), hook(.notification, type: "permission_prompt")])
        #expect(net.attention?.reason == .permission)
        #expect(run([hook(.tool, call("x", tool: "Read"))], from: net).state == .waiting)
        #expect(run([hook(.tool, call("curl"))], from: net).state == .working)
        for type in ["elicitation_dialog", "elicitation_url_dialog"] {
            let form = run([hook(.prompt), hook(.notification, type: type)])
            #expect(form.attention?.reason == .question)
            #expect(run([hook(.elicitationResult)], from: form).state == .working)
            #expect(run([hook(.tool, call("x", tool: "mcp__a__b"))], from: form).state == .working)
            #expect(run([hook(.tool, call("x"))], from: form).state == .waiting)
        }
        #expect(run([hook(.prompt), hook(.notification, type: "agent_needs_input")]).state == .waiting)
        #expect(run([hook(.prompt), hook(.stop), hook(.notification, type: "agent_needs_input")]).state == .done)
        #expect(run([hook(.stopFailure), hook(.notification, type: "quota_auto_resume_fired")]).state == .working)
        #expect(run([hook(.stop), hook(.notification, type: "quota_auto_resume_fired")]).state == .done)
    }

    @Test func compactChangesNothing() {
        let s = run([hook(.prompt), hook(.permissionRequest, call("a"))])
        #expect(run([hook(.sessionStart, source: "compact")], from: s).requests.count == 1)
    }

    @Test func requestsAreCapped() {
        let s = run((0..<40).map { hook(.permissionRequest, call("c\($0)")) })
        #expect(s.requests.count == 16 && s.attention?.command == "c39")
    }

    // MARK: «Разрешить»

    @Test func allowOnlyWhenItsDialogIsSurelyOnScreen() {
        let leaf = UUID()
        func allowed(_ signals: [AgentSignal]) -> Bool {
            let s = board([hook(.prompt)] + signals, leaf).status(leaf)
            return s.canAllow(s.attention?.requestKey)
        }
        let a = hook(.permissionRequest, call("a")), b = hook(.permissionRequest, call("b"))
        #expect(allowed([a]))
        #expect(allowed([a, hook(.notification, type: "permission_prompt")]))
        // Two requests: of one agent, of two subagents, or the first one rejected with a comment (no hook says so).
        #expect(!allowed([a, b]))
        #expect(!allowed([hook(.permissionRequest, call("a", owner: "s1")), hook(.permissionRequest, call("b", owner: "s2"))]))
        // The newer one is done; the older may have been rejected long ago.
        #expect(!allowed([a, b, hook(.tool, call("b"))]))
        // The older one is done: only the newer dialog is left.
        #expect(allowed([a, b, hook(.tool, call("a"))]))
        // Its owner went on with another command: edited in the dialog, or rejected with a comment.
        #expect(!allowed([a, hook(.tool, call("a -n"))]))
        // Another agent's tool says nothing about this dialog.
        #expect(allowed([a, hook(.tool, call("ls", owner: "s1"))]))
        // Another dialog came without a request.
        #expect(!allowed([a, hook(.notification, type: "permission_prompt"), hook(.notification, type: "permission_prompt")]))
        // No exact command to show.
        #expect(!allowed([hook(.permissionRequest, HookDetail(tool: "Edit", text: "/x"))]))
        #expect(!allowed([hook(.notification, type: "permission_prompt")]))
    }

    /// A Notification names no agent: while a subagent lives it may be about that one's network dialog (HD-181).
    @Test func aNotificationWithALivingSubagentTakesAllowAway() {
        let leaf = UUID(), notice = hook(.notification, type: "permission_prompt")
        func allowed(_ signals: [AgentSignal]) -> Bool {
            let s = board([hook(.prompt)] + signals, leaf).status(leaf)
            #expect(s.state == .waiting)
            return s.canAllow(s.attention?.requestKey)
        }
        let own = hook(.permissionRequest, call("a")), subs = hook(.permissionRequest, call("a", owner: "bg"))
        let started = hook(.subagentRun, HookDetail(agentId: "bg"))
        let back = hook(.tool, HookDetail(tool: "Agent", agentId: "bg", backgrounded: true))
        let gone = hook(.subagentStop, HookDetail(agentId: "bg"))
        #expect(allowed([started, back, subs]))
        #expect(!allowed([started, back, subs, notice]))
        #expect(!allowed([subs, notice]))  // its start was missed
        #expect(!allowed([started, back, own, notice]))
        #expect(!allowed([hook(.subagentStart), own, notice]))  // launched, not reported yet
        #expect(!allowed([started, back, hook(.stop, HookDetail(going: ["bg"])), hook(.prompt), own, notice]))
        // A command left in the background may ask for the network too, until a Stop lists none.
        func left(_ n: Int) -> AgentSignal { hook(.stop, HookDetail(background: BackgroundWork(commands: n))) }
        #expect(allowed([left(1), hook(.prompt), own]))
        #expect(!allowed([left(1), hook(.prompt), own, notice]))
        #expect(!allowed([left(1), hook(.prompt), hook(.stopFailure), hook(.prompt), own, notice]))
        #expect(allowed([left(1), hook(.prompt), left(0), hook(.prompt), own, notice]))
        // None lives: the notification is this dialog's.
        #expect(allowed([started, back, gone, own, notice]))
        #expect(allowed([started, back, hook(.stop, HookDetail(going: [])), hook(.prompt), own, notice]))
        #expect(allowed([started, hook(.interrupt), hook(.prompt), own, notice]))
    }

    // MARK: The sandbox's network prompt (a Notification only)

    @Test func aNetworkPromptEndsByItsOwnAgentsCommand() {
        let notice = hook(.notification, type: "permission_prompt")
        let main = run([hook(.prompt), notice])
        #expect(run([hook(.tool, call("curl", owner: "a1"))], from: main).state == .waiting)
        #expect(run([hook(.tool, call("curl"))], from: main).state == .working)
        // A subagent lives: whose prompt it is is not known, so no command ends it, only the turn.
        let either = run([hook(.prompt), hook(.subagentRun, HookDetail(agentId: "a1")), notice])
        for d in [call("curl"), call("curl", owner: "a1")] { #expect(run([hook(.tool, d)], from: either).state == .waiting) }
        #expect(run([hook(.stop)], from: either).state == .done)
    }

    /// It came after «готово»: the list of the next turn may still name the subagent.
    @Test func aLateNetworkPromptEndsWithTheNextPromptOrTurn() {
        let listed = hook(.stop, HookDetail(going: ["bg"]))
        let late = run([hook(.prompt), hook(.subagentRun, HookDetail(agentId: "bg")), hook(.tool, HookDetail(tool: "Agent", agentId: "bg", backgrounded: true)),
                        listed, hook(.notification, type: "permission_prompt")])
        #expect(late.state == .waiting)
        #expect(run([hook(.prompt)], from: late).state == .working)
        #expect(run([listed], from: late).state == .done)
        #expect(run([hook(.stopFailure)], from: late).state == .limit)
        // A subagent's own API error is no end of the turn.
        #expect(run([hook(.stopFailure, HookDetail(owner: "other"))], from: late).state == .waiting)
        // Only that subagent can ask: its command ends it, another's does not.
        #expect(run([hook(.tool, call("curl", owner: "bg"))], from: late).state == .done)
        #expect(run([hook(.tool, call("curl", owner: "x"))], from: late).state == .waiting)
        // Two live: neither's command proves anything.
        let two = run([hook(.prompt), hook(.subagentRun, HookDetail(agentId: "bg")), hook(.subagentRun, HookDetail(agentId: "x")),
                       hook(.stop, HookDetail(going: ["bg", "x"])), hook(.notification, type: "permission_prompt")])
        #expect(run([hook(.tool, call("curl", owner: "x"))], from: two).state == .waiting)
        #expect(run([hook(.prompt)], from: two).state == .working && run([listed], from: two).state == .done)
        // Nobody is left to ask.
        #expect(run([hook(.subagentStop, HookDetail(agentId: "bg"))], from: late).state == .done)
    }

    @Test func typingTakesAllowAwayButNotTheRequest() {
        let leaf = UUID()
        var b = board([hook(.prompt), hook(.permissionRequest, call("a"))], leaf)
        let key = b.status(leaf).attention?.requestKey
        #expect(b.status(leaf).canAllow(key))
        let first = b.typed(leaf), again = b.typed(leaf)
        #expect(first && !again)
        #expect(!b.status(leaf).canAllow(key) && b.status(leaf).state == .waiting && b.status(leaf).attention?.requestKey == key)
    }

    @Test func allowedRequestReturnsToTheTurn() throws {
        let leaf = UUID()
        var b = board([hook(.prompt), hook(.permissionRequest, call("make"))], leaf)
        let key = try #require(b.status(leaf).attention?.requestKey)
        let stale = b.clearAnswered(leaf, requestKey: UUID()), done = b.clearAnswered(leaf, requestKey: key)
        #expect(!stale && done && b.status(leaf).state == .working)
    }

    /// An approved long command shows «ждёт» until it ends, yet the agent works: the Mac must not sleep.
    @Test func workingCountReadsTheTurn() {
        let leaf = UUID()
        let b = board([hook(.prompt), hook(.permissionRequest, call("make"))], leaf)
        #expect(b.status(leaf).state == .waiting && b.workingCount == 1)
        let ended = board([hook(.prompt), hook(.permissionRequest, call("make", owner: "a1")), hook(.stop)], leaf)
        #expect(ended.status(leaf).state == .waiting && ended.workingCount == 0)
    }
}

/// HD-181: a claude run by hand in a shell.
@Suite struct ShellAgentTests {
    private func shell(_ kind: HookKind, _ session: String, pid: Int32?, source: String? = nil) -> AgentSignal {
        hook(kind, HookDetail(claudePid: pid), session: session, source: source)
    }
    private func leading(pid: Int32? = 7) -> LeafStatus {
        run([shell(.sessionStart, "s1", pid: pid, source: "startup"), shell(.prompt, "s1", pid: pid)], agent: nil)
    }

    @Test func anotherSessionIsAskedAboutByPid() {
        let s = leading()
        #expect(s.shellSession == "s1" && s.shellPid == 7)
        #expect(shellClaim(s, kind: .stop, session: "s1", source: nil, claudePid: 7) == .own)
        #expect(shellClaim(s, kind: .sessionStart, session: "s2", source: "clear", claudePid: 7) == .own)
        #expect(shellClaim(s, kind: .sessionStart, session: "s2", source: "startup", claudePid: 8) == .ask(pid: 7))
        // Until that is answered nothing of it counts, its end included.
        for kind in [HookKind.sessionStart, .prompt, .tool, .stop, .sessionEnd] {
            let after = run([shell(kind, "s2", pid: 8)], from: s, agent: nil)
            #expect(after.state == .working && after.shellSession == "s1", "\(kind)")
        }
        #expect(run([shell(.sessionStart, "s2", pid: 7, source: "clear")], from: s, agent: nil).shellSession == "s2")
    }

    /// claude before 2.1.214 names no pid.
    @Test func withoutAPidTheTurnDecides() {
        let s = leading(pid: nil)
        #expect(shellClaim(s, kind: .sessionStart, session: "s2", source: "startup", claudePid: nil) == .foreign)
        let idle = run([shell(.stop, "s1", pid: nil)], from: s, agent: nil)
        #expect(shellClaim(idle, kind: .sessionStart, session: "s2", source: "startup", claudePid: nil) == .takeOver)
        // Killed mid-turn: the second prompt of the next claude takes over (a nested `claude -p` sends one).
        let once = run([shell(.sessionStart, "s2", pid: nil, source: "startup"), shell(.prompt, "s2", pid: nil)], from: s, agent: nil)
        #expect(once.shellSession == "s1")
        let twice = run([shell(.prompt, "s2", pid: nil)], from: once, agent: nil)
        #expect(twice.shellSession == "s2" && twice.state == .working)
    }

    @Test func sessionEndFreesTheShell() {
        #expect(run([shell(.sessionEnd, "s1", pid: 7, source: "prompt_input_exit")], from: leading(), agent: nil) == LeafStatus())
        #expect(run([shell(.sessionEnd, "s1", pid: 7, source: "clear")], from: leading(), agent: nil).inTurn)
        // `claude -p` by hand answers and exits at once: the answer is still news.
        let p = run([hook(.stop, HookDetail(text: "42", claudePid: 7), session: "s1"), shell(.sessionEnd, "s1", pid: 7, source: "other")],
                    from: leading(), agent: nil)
        #expect(p.state == .done && p.unseen && p.attention?.text == "42" && p.shellSession == nil)
        // Nobody leads: an end alone starts nothing.
        #expect(run([shell(.sessionEnd, "s9", pid: 9)], agent: nil) == LeafStatus())
    }

    @Test func takeOverStartsClean() {
        let leaf = UUID()
        var b = board([shell(.prompt, "s1", pid: 7), hook(.permissionRequest, call("make"), session: "s1")], leaf, agent: nil)
        b.takeOverShell(leaf, session: "s2", pid: 8)
        #expect(b.status(leaf).state == .idle && b.status(leaf).shellSession == "s2" && b.status(leaf).shellPid == 8)
    }

    /// The installed hook in a claude tab carries `CLAUDE_PID` too: it is not the pid of Hangar's own hooks (HD-119).
    @Test func claudePidDoesNotMarkTheTabsAgent() {
        let d = HookDetail(claudePid: 7)
        let s = run([hook(.prompt, d, session: "main")])
        #expect(s.state == .working && s.agentPid == nil && s.shellPid == nil)
        #expect(!fromTabAgent(s, kind: .prompt, session: "main", source: nil, detail: d))
    }

    @Test func sessionEndInATabOnlyEndsRequests() {
        let s = run([hook(.prompt, session: "m"), hook(.permissionRequest, call("a"), session: "m"), hook(.sessionEnd, session: "m", source: "other")])
        #expect(s.requests.isEmpty && s.inTurn)  // the exit of the process says the rest
    }
}
