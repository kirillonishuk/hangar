import Foundation
import Testing
@testable import AgentStatus

@Suite struct SubagentListTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    private func list(_ events: [(SubagentEvent, TimeInterval)]) -> SubagentList {
        var l = SubagentList()
        for (e, s) in events { l.apply(e, now: at(s)) }
        return l
    }

    @Test func foregroundRunsAndReturns() {
        let l = list([
            (.launch(toolUseId: "t1", type: "Explore", title: "Find endpoints", prompt: "P"), 0),
            (.started(agentId: "a1", type: "Explore"), 1),
            (.stopped(agentId: "a1", result: "Found 12"), 90),
            (.returned(toolUseId: "t1", agentId: "a1", background: false), 91),
        ])
        let a = try! #require(l.items.first)
        #expect(l.items.count == 1 && a.agentId == "a1" && a.state == .done && a.result == "Found 12" && a.title == "Find endpoints")
        #expect(a.ended == at(90) && l.shown.count == 0)
    }

    @Test func defaultsWhenTheToolCallNamesNothing() {
        let l = list([(.launch(toolUseId: "t1", type: nil, title: "", prompt: nil), 0)])
        #expect(l.items.first?.type == "general-purpose" && l.items.first?.title == "general-purpose")
    }

    @Test func aStopBeforeTheLinkIsKeptUntilTheToolReturns() {
        // No SubagentStart hook (not updated yet): the tool result links the id and settles the earlier stop.
        let l = list([
            (.launch(toolUseId: "t1", type: "Plan", title: "Plan", prompt: nil), 0),
            (.stopped(agentId: "a1", result: "Plan ready"), 30),
            (.returned(toolUseId: "t1", agentId: "a1", background: false), 31),
        ])
        #expect(l.items.first?.state == .done && l.items.first?.result == "Plan ready" && l.items.first?.ended == at(30))
    }

    @Test func parallelLaunchesPairByTypeAndTheResultCorrectsAWrongGuess() {
        var l = list([
            (.launch(toolUseId: "t1", type: "Explore", title: "A", prompt: nil), 0),
            (.launch(toolUseId: "t2", type: "Plan", title: "B", prompt: nil), 0),
            (.launch(toolUseId: "t3", type: "Explore", title: "C", prompt: nil), 0),
            (.started(agentId: "p", type: "Plan"), 1),
            // Hooks raced: C's agent reported first and took A's row.
            (.started(agentId: "c", type: "Explore"), 1),
            (.started(agentId: "a", type: "Explore"), 1),
        ])
        #expect(l.items.map(\.agentId) == ["c", "p", "a"])
        l.apply(.returned(toolUseId: "t1", agentId: "a", background: false), now: at(5))
        #expect(l.items.map(\.agentId) == ["a", "p", "c"])
        #expect(l.items.map(\.state) == [.done, .running, .running])
    }

    @Test func backgroundAgentsOutliveTheTurnAndStayAfterWakingClaude() {
        var l = list([
            (.turnStart, 0),
            (.launch(toolUseId: "t1", type: "Explore", title: "Bg", prompt: nil), 1),
            (.returned(toolUseId: "t1", agentId: "a1", background: true), 2),
            (.launch(toolUseId: "t2", type: "Explore", title: "Fg", prompt: nil), 3),
            (.turnEnd(tasks: nil), 10),
        ])
        // A foreground agent still running at Stop never returned: interrupted.
        #expect(l.items.map(\.state) == [.running, .failed])
        l.apply(.stopped(agentId: "a1", result: "bg done"), now: at(60))
        // Claude's own turn after the background agent finished: the fresh result stays, the earlier failure goes.
        l.apply(.turnStart, now: at(61))
        #expect(l.items.map(\.title) == ["Bg"] && l.items.first?.state == .done)
        l.apply(.turnEnd(tasks: nil), now: at(70))
        l.apply(.turnStart, now: at(100))
        #expect(l.items.isEmpty)
    }

    /// Esc sends no Stop: the next prompt ends a foreground subagent still shown running; a background one runs on.
    @Test func aPromptEndsTheForegroundOnly() {
        var l = list([
            (.launch(toolUseId: "fg", type: nil, title: "Fg", prompt: nil), 0),
            (.launch(toolUseId: "bg", type: nil, title: "Bg", prompt: nil), 0),
            (.returned(toolUseId: "bg", agentId: "b1", background: true), 1),
        ])
        #expect(l.apply(.turnStart, now: at(5)) == true)
        #expect(l.items.map(\.state) == [.failed, .running] && l.items.first?.ended == at(5))
    }

    /// The owner's case: two background subagents, one interrupted (no SubagentStop); Stop lists only the other.
    @Test func stopsBackgroundTasksEndTheUnlisted() {
        var l = list([
            (.launch(toolUseId: "t1", type: nil, title: "LEAD-01", prompt: nil), 0),
            (.returned(toolUseId: "t1", agentId: "a1", background: true), 1),
            (.launch(toolUseId: "t2", type: nil, title: "Task 6", prompt: nil), 2),
            (.returned(toolUseId: "t2", agentId: "a2", background: true), 3),
            (.launch(toolUseId: "t3", type: nil, title: "No id", prompt: nil), 4),
            (.returned(toolUseId: "t3", agentId: nil, background: true), 5),
        ])
        // No list (older Claude Code, StopFailure): nothing is told ended.
        l.apply(.turnEnd(tasks: nil), now: at(9))
        #expect(l.shown.count == 3)
        // The list is full: one whose id never came is not in it either.
        l.apply(.turnEnd(tasks: [sub("a2"), BackgroundTask(id: "shell-1", kind: .command)]), now: at(10))
        #expect(l.items.map(\.state) == [.failed, .running, .failed] && l.shown.map(\.title) == ["Task 6"])
        // A stop that raced the Stop: it finished, not interrupted.
        l.apply(.stopped(agentId: "a1", result: "ok"), now: at(11))
        #expect(l.items.first?.state == .done && l.items.first?.result == "ok" && l.items.first?.ended == at(10))
    }

    /// Its own API error or limit ends the row: SubagentStop may never come, and a late one changes nothing. Retried, it is back.
    @Test func aSubagentsOwnErrorEndsItUntilItIsHeard() {
        func failed() -> SubagentList {
            var l = list([(.launch(toolUseId: "t1", type: nil, title: "A", prompt: nil), 0), (.returned(toolUseId: "t1", agentId: "a1", background: true), 1),
                          (.launch(toolUseId: "t2", type: nil, title: "B", prompt: nil), 2), (.returned(toolUseId: "t2", agentId: "a2", background: true), 3)])
            l.apply(.errored(agentId: "a1"), now: at(5))
            return l
        }
        var l = failed()
        #expect(l.shown.map(\.title) == ["B"] && l.items[0].state == .failed && l.items[0].ended == at(5))
        #expect(!l.apply(.errored(agentId: "a1"), now: at(6)) && !l.apply(.errored(agentId: "gone"), now: at(6)) && !l.apply(.heard(agentId: "a2"), now: at(6)))
        l.apply(.stopped(agentId: "a1", result: "API Error"), now: at(7))
        #expect(l.shown.map(\.title) == ["B"] && l.items[0].state == .failed && l.items[0].ended == at(5))
        // Its next hook, its next start, or Stop's list: it goes on, and ends as any other.
        for event in [SubagentEvent.heard(agentId: "a1"), .started(agentId: "a1", type: nil), .turnEnd(tasks: [sub("a1"), sub("a2")])] {
            var l = failed()
            l.apply(event, now: at(8))
            #expect(l.shown.map(\.title) == ["A", "B"] && l.items[0].ended == nil, "\(event)")
            l.apply(.stopped(agentId: "a1", result: nil), now: at(9))
            #expect(l.shown.map(\.title) == ["B"] && l.items[0].state == .done)
        }
        // Not named by the list, or the agent is gone: nothing brings it back.
        for event in [SubagentEvent.turnEnd(tasks: [sub("a2")]), .exited] {
            var l = failed()
            l.apply(event, now: at(8))
            #expect(l.items[0].state == .failed)
        }
        var gone = failed()
        gone.apply(.exited, now: at(8))
        gone.apply(.heard(agentId: "a1"), now: at(9))
        #expect(gone.shown.isEmpty)
    }

    private func sub(_ id: String, _ title: String? = nil, _ type: String? = nil) -> BackgroundTask {
        BackgroundTask(id: id, kind: .subagent, title: title, type: type)
    }

    @Test func aListedSubagentWithoutARowGetsOne() {
        var l = SubagentList()
        l.apply(.turnEnd(tasks: [sub("a1", "Audit", "Explore"), sub("a2"), BackgroundTask(id: "sh", kind: .command)]), now: at(5))
        #expect(l.shown.map(\.title) == ["Audit", "general-purpose"] && l.shown.map(\.type) == ["Explore", "general-purpose"])
        #expect(l.shown.allSatisfy { $0.background && !$0.startKnown } && l.shown.first?.agentId == "a1")
        l.apply(.stopped(agentId: "a1", result: "ok"), now: at(9))
        l.apply(.turnEnd(tasks: [sub("a2")]), now: at(10))
        #expect(l.shown.map(\.agentId) == ["a2"])
        // Its stop came first, the list was made earlier: it does not come back.
        l.apply(.stopped(agentId: "a3", result: nil), now: at(11))
        l.apply(.turnEnd(tasks: [sub("a3")]), now: at(12))
        #expect(l.shown.isEmpty)
    }

    @Test func moreListedThanFitKeepTheRowsThereAre() {
        var l = SubagentList()
        let many = (0..<40).map { sub("a\($0)") }
        l.apply(.turnEnd(tasks: many), now: at(1))
        let first = l.shown.map(\.id)
        l.apply(.turnEnd(tasks: many.reversed()), now: at(2))
        #expect(first.count == SubagentList.cap && l.shown.map(\.id) == first)
    }

    /// SubagentStart and the tool's result were lost: the row that is there takes the id, no twin appears.
    @Test func aListedSubagentTakesItsRowByTitle() {
        var l = list([(.launch(toolUseId: "t1", type: nil, title: "Audit", prompt: nil), 0)])
        l.apply(.turnEnd(tasks: [sub("a1", "Audit")]), now: at(5))
        #expect(l.items.count == 1 && l.shown.first?.agentId == "a1" && l.shown.first?.background == true && l.shown.first?.startKnown == true)
    }

    /// A parent sends SubagentStop while it waits for its own subagent, and is not in the list meanwhile.
    @Test func aParentWaitingForItsSubagentStays() {
        let nested: [(SubagentEvent, TimeInterval)] = [
            (.launch(toolUseId: "p", type: nil, title: "Parent", prompt: nil), 0), (.started(agentId: "P", type: nil), 0),
            (.returned(toolUseId: "p", agentId: "P", background: true), 1),
            (.launch(toolUseId: "c", type: nil, title: "Child", prompt: nil, parent: "P"), 2), (.started(agentId: "C", type: nil), 2),
            (.returned(toolUseId: "c", agentId: "C", background: true), 3),
            (.stopped(agentId: "P", result: nil), 4),
        ]
        var l = list(nested)
        #expect(l.shown.map(\.title) == ["Parent", "Child"])
        l.apply(.turnEnd(tasks: [sub("C")]), now: at(5))
        #expect(l.shown.map(\.title) == ["Parent", "Child"])
        var killed = l
        killed.apply(.turnEnd(tasks: []), now: at(6))
        #expect(killed.shown.isEmpty)
        l.apply(.stopped(agentId: "C", result: "x"), now: at(6))
        #expect(l.shown.map(\.title) == ["Parent"])
        l.apply(.started(agentId: "P", type: nil), now: at(7))
        l.apply(.stopped(agentId: "P", result: "done"), now: at(8))
        #expect(l.shown.isEmpty && l.items.first?.result == "done")
    }

    /// A background subagent's own foreground one outlives the main agent's turn, prompt and Esc — but not its parent.
    @Test func aForegroundSubagentOfABackgroundOneLivesWithIt() {
        let l = list([
            (.launch(toolUseId: "p", type: nil, title: "Parent", prompt: nil), 0), (.returned(toolUseId: "p", agentId: "P", background: true), 1),
            (.launch(toolUseId: "c", type: nil, title: "Child", prompt: nil, parent: "P"), 2), (.started(agentId: "C", type: nil), 2),
        ])
        for e in [SubagentEvent.turnEnd(tasks: [sub("P")]), .turnEnd(tasks: nil), .turnStart, .turnInterrupted, .cleared(session: nil)] {
            var next = l
            next.apply(e, now: at(5))
            #expect(next.shown.count == 2, "\(e)")
        }
        var ended = l
        ended.apply(.turnEnd(tasks: []), now: at(5))
        #expect(ended.shown.isEmpty)
    }

    @Test func escEndsTheForegroundAndAFailedLaunchItsRow() {
        var l = list([
            (.launch(toolUseId: "fg", type: nil, title: "Fg", prompt: nil), 0),
            (.launch(toolUseId: "bg", type: nil, title: "Bg", prompt: nil), 0), (.returned(toolUseId: "bg", agentId: "b", background: true), 1),
            (.launch(toolUseId: "no", type: nil, title: "No", prompt: nil), 2), (.launchFailed(toolUseId: "no"), 3),
        ])
        #expect(l.shown.map(\.title) == ["Fg", "Bg"])
        l.apply(.turnInterrupted, now: at(5))
        #expect(l.shown.map(\.title) == ["Bg"])
    }

    /// «Убрать из списка»: Stop's list does not bring it back, its own new start does.
    @Test func aHiddenRowReturnsOnlyByItsStart() {
        var l = list([(.launch(toolUseId: "t", type: nil, title: "X", prompt: nil), 0), (.returned(toolUseId: "t", agentId: "a", background: true), 1)])
        #expect(l.apply(.hidden(id: "t"), now: at(2)) == true && l.shown.isEmpty)
        l.apply(.turnEnd(tasks: [sub("a", "X")]), now: at(3))
        l.apply(.turnStart, now: at(4))
        #expect(l.shown.isEmpty)
        l.apply(.cleared(session: "s1"), now: at(5))
        l.apply(.turnEnd(tasks: [sub("a", "X")]), now: at(6))
        #expect(l.shown.isEmpty)
        l.apply(.started(agentId: "a", type: nil), now: at(7))
        #expect(l.shown.map(\.title) == ["X"])
    }

    @Test func clearKeepsTheBackgroundAndItsConversation() {
        var l = list([
            (.launch(toolUseId: "fg", type: nil, title: "Fg", prompt: nil), 0),
            (.launch(toolUseId: "bg", type: nil, title: "Bg", prompt: nil), 0), (.returned(toolUseId: "bg", agentId: "b", background: true), 1),
        ])
        l.apply(.cleared(session: "s1"), now: at(5))
        #expect(l.items.map(\.title) == ["Bg"] && l.items.first?.session == "s1")
        l.apply(.cleared(session: "s2"), now: at(6))
        #expect(l.items.first?.session == "s1")
        l.apply(.turnEnd(tasks: []), now: at(7))
        #expect(l.shown.isEmpty)
    }

    @Test func anInterruptedTranscriptEndsItsRow() {
        var l = list([(.launch(toolUseId: "t1", type: nil, title: "X", prompt: nil), 0), (.started(agentId: "a1", type: nil), 1)])
        #expect(l.apply(.interrupted(agentId: "other"), now: at(2)) == false)
        l.apply(.interrupted(agentId: "a1"), now: at(3))
        #expect(l.items.first?.state == .failed && l.items.first?.ended == at(3))
    }

    @Test func resumedAgentRunsAgain() {
        var l = list([
            (.launch(toolUseId: "t1", type: nil, title: "X", prompt: nil), 0),
            (.started(agentId: "a1", type: nil), 0),
            (.stopped(agentId: "a1", result: nil), 5),
        ])
        l.apply(.started(agentId: "a1", type: nil), now: at(9))
        #expect(l.items.first?.state == .running && l.items.first?.ended == nil)
    }

    @Test func exitFailsTheRunningAndResetClears() {
        var l = list([(.launch(toolUseId: "t1", type: nil, title: "X", prompt: nil), 0), (.exited, 3)])
        #expect(l.items.first?.state == .failed && l.items.first?.ended == at(3))
        l.apply(.reset, now: at(4))
        #expect(l.items.isEmpty)
    }

    @Test func unknownIdsAndDuplicatesChangeNothing() {
        var l = list([(.launch(toolUseId: "t1", type: nil, title: "X", prompt: nil), 0)])
        #expect(l.apply(.launch(toolUseId: "t1", type: nil, title: "Y", prompt: nil), now: at(1)) == false)
        #expect(l.apply(.returned(toolUseId: "nope", agentId: "z", background: false), now: at(1)) == false)
        // An internal agent's stop (prompt suggestions) is only remembered, never shown.
        l.apply(.stopped(agentId: "internal", result: nil), now: at(1))
        #expect(l.items.count == 1 && l.items.first?.state == .running)
    }

    @Test func capDropsTheOldestFinishedFirst() {
        var l = SubagentList()
        l.apply(.launch(toolUseId: "keep", type: nil, title: "running", prompt: nil), now: at(0))
        for i in 0..<SubagentList.cap {
            l.apply(.launch(toolUseId: "t\(i)", type: nil, title: "\(i)", prompt: nil), now: at(Double(i + 1)))
            l.apply(.returned(toolUseId: "t\(i)", agentId: nil, background: false), now: at(Double(i + 1)))
        }
        #expect(l.items.count == SubagentList.cap)
        #expect(l.items.first?.id == "keep" && l.items[1].id == "t1")
    }
}
