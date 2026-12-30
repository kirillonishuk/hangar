import AgentStatus
import ControlServer
import Foundation
import Testing
@testable import HangarUI
import Workspace

/// What reaches a chat's row of its agent's work (HD-204).
@MainActor @Suite struct ChatWorkTests {
    private func makeApp(_ kind: LeafKind = .claude) -> (AppState, URL) {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/tmp")
        s.addTab(taskId: s.addTask(projectId: p, name: "t"), kind: kind)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-work-\(UUID())")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(),
                           configURL: dir.appendingPathComponent("c.toml"), socketPath: "/tmp/hg-test/hangar.sock")
        app.codexRead = nil
        app.keepAwake = .inert()
        return (app, dir)
    }

    private func send(_ app: AppState, _ kind: HookKind, _ change: (inout EventMessage) -> Void = { _ in }) {
        let tab = app.state.tasks[0].tabs[0]
        var e = EventMessage(tab: tab.id, leaf: tab.root.leaves[0].id, kind: kind)
        change(&e)
        app.handle(.event(e))
    }

    private func leaf(_ app: AppState) -> UUID { app.state.tasks[0].tabs[0].root.leaves[0].id }

    @Test func stepsFollowTheMainAgentAndEndWithItsTurn() {
        let (app, dir) = makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let edit = AgentStep(kind: .edit, detail: "a.ts")
        send(app, .prompt)
        send(app, .tool) { $0.tool = "Edit"; $0.step = edit }
        #expect(app.steps[leaf(app)] == edit)
        send(app, .tool) { $0.tool = "Read"; $0.step = AgentStep(kind: .read, detail: "b.ts"); $0.inSubagent = true; $0.fromAgent = "a1" }
        #expect(app.stepQueue.steps[leaf(app)] == edit)
        send(app, .stop) { $0.message = "**Готово**: `a.ts`\nещё" }
        #expect(app.steps.isEmpty)
        #expect(app.state.tasks[0].activity?.end == .done && app.state.tasks[0].activity?.text == "Готово: a.ts")
    }

    @Test func aBurstChangesTheRowsOnce() async throws {
        let (app, dir) = makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 500)
        app.clock = { now }
        send(app, .prompt)
        for i in 0..<100 { send(app, .tool) { $0.tool = "Read"; $0.step = AgentStep(kind: .read, detail: "f\(i)") } }
        #expect(app.steps[leaf(app)]?.detail == "f0")  // the rest waits for one more change
        #expect(app.stepQueue.steps[leaf(app)]?.detail == "f99")
        for _ in 0..<100 where app.steps[leaf(app)]?.detail != "f99" { try await Task.sleep(for: .milliseconds(100)) }
        #expect(app.steps[leaf(app)]?.detail == "f99")
    }

    @Test func aLostLinkAndAnEndedProcessDropTheStep() {
        for signal in [AgentSignal.lost(.connection), .exited(code: 1), .relaunched] {
            let (app, dir) = makeApp()
            defer { try? FileManager.default.removeItem(at: dir) }
            send(app, .prompt)
            send(app, .tool) { $0.tool = "Glob"; $0.step = AgentStep(kind: .search) }
            app.signal(signal, leaf: leaf(app))
            #expect(app.steps.isEmpty)
        }
    }

    @Test func howTheTurnEndedIsKept() {
        let (app, dir) = makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        app.clock = { Date(timeIntervalSince1970: 500) }
        send(app, .prompt)
        #expect(app.state.tasks[0].activity == ChatActivity(at: Date(timeIntervalSince1970: 500)))
        send(app, .stopFailure) { $0.error = "server_error"; $0.message = "API Error: 529" }
        var failed = ChatActivity(at: Date(timeIntervalSince1970: 500), end: .failed, text: "API Error: 529", error: "server_error")
        failed.unseen = [.init(leaf: app.state.tasks[0].tabs[0].root.leaves[0].id, at: failed.at, end: .failed, text: failed.text)]
        #expect(app.state.tasks[0].activity == failed)
        send(app, .prompt)
        send(app, .stopFailure) { $0.error = "rate_limit" }
        #expect(app.state.tasks[0].activity?.end == .limit)
        send(app, .prompt)
        send(app, .interrupt)
        #expect(app.state.tasks[0].activity?.end == .interrupted)
    }

    @Test func codexTellsOnlyItsAnswer() {
        let (app, dir) = makeApp(.codex)
        defer { try? FileManager.default.removeItem(at: dir) }
        send(app, .codexNotify) { $0.message = "Исправил\u{202E} три места" }
        #expect(app.state.tasks[0].activity?.text == "Исправил три места" && app.state.tasks[0].activity?.end == .done)
    }
}
