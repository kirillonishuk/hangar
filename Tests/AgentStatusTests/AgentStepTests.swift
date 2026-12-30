import Foundation
import Testing
@testable import AgentStatus

/// The last finished action (HD-204): what may leave a hook's input, and how often it moves the screen.
@Suite struct AgentStepTests {
    private func step(_ tool: String, _ input: [String: Any], failed: Bool = false) -> AgentStep? { finishedStep(tool: tool, input: input, failed: failed) }

    @Test func toolsBecomeSteps() {
        #expect(step("Edit", ["file_path": "/w/src/checkout.ts"]) == AgentStep(kind: .edit, detail: "checkout.ts"))
        #expect(step("NotebookEdit", ["notebook_path": "/w/a.ipynb"]) == AgentStep(kind: .edit, detail: "a.ipynb"))
        #expect(step("Read", ["file_path": "/w/Отчёт за май.md"]) == AgentStep(kind: .read, detail: "Отчёт за май.md"))
        #expect(step("Grep", ["pattern": "sk-secret"]) == AgentStep(kind: .search))
        #expect(step("WebFetch", ["url": "https://example.com/?token=1"]) == AgentStep(kind: .web))
        #expect(step("mcp__db__query", ["sql": "select"]) == AgentStep(kind: .other))
        #expect(step("TodoWrite", [:]) == nil && finishedStep(tool: nil, input: nil) == nil)
        #expect(step("Edit", [:]) == AgentStep(kind: .edit) && finishedStep(tool: "Bash", input: 7) == AgentStep(kind: .command))
        #expect(step("Edit", ["file_path": "/a.ts"], failed: true) == nil && step("Bash", ["command": "swift test"], failed: true)?.detail == "swift test")
    }

    @Test(arguments: [
        ("npm test", "npm test"), ("npm run test -- --watch", "npm run test"), ("npm run sk-live-1", "npm run"), ("npm run migrate", "npm run migrate"), ("pnpm db:seed --x", "pnpm db:seed"), ("yarn build-storybook", "yarn build-storybook"),
        ("make TOKEN=abc", "make"), ("make deploy_dev", "make deploy_dev"), ("npm run a1b2c3d4", "npm run"), ("npm hunter", "npm"), ("yarn run ghp_abc", "yarn run"),
        ("npm run migrate;echo $KEY", "npm run"), ("npm run AVeryLongNameThatMayWellBeAToken", "npm run"),
        ("git commit -m 'пароль 123'", "git commit"),
        ("cd \"/Users/a b/x\" && swift build -j 3", "swift build"), ("cd /x; cd y && make", "make"), ("./scripts/deploy.sh --key abc", "deploy.sh"),
        ("/usr/bin/git status", "git status"), ("curl -H 'Authorization: Bearer abc' https://x", "curl"), ("  ls\nrm -rf x", "ls"),
        ("python3 -c 'k=\"abc\"'", "python3"), ("git -C /secret/place log", "git"),
    ]) func commandsShowOnlyTheirFirstWords(_ command: String, _ words: String) {
        #expect(commandWords(command) == words)
        #expect(commandWords(words) == words)  // the socket checks it by the same rule
    }

    @Test(arguments: ["API_KEY=sk-123 npm test", "export TOKEN=abc", "sk-live-0123456789", "echo\u{202E}x", "$(cat key)", "mysql-root-pw!", "", "   ", "cd", "cd /x &&",
                      "/run/secrets/ghp_abcdef", "ghp_0123456789abcdef.sh", "\"npm\" test", "npm\u{0}test"])
    func anythingElseShowsNothing(_ command: String) { #expect(commandWords(command) == nil) }

    @Test func fileNamesAreOneCleanBoundedLine() {
        #expect(stepFileName("/a/b\n\u{1B}[31m\u{202E}c\u{200B}.ts") == "b[31mc.ts")
        #expect(stepFileName("/a/" + String(repeating: "x", count: 9000))?.count == 64)
        #expect(stepFileName("/a/..") == nil && stepFileName("/") == nil && stepFileName("") == nil && stepFileName("/a/\u{200B}") == nil)
    }

    @Test func theWireIsCheckedByTheSameRules() throws {
        #expect(AgentStep(kind: .command, detail: "npm test").validated.detail == "npm test")
        for detail in ["npm test --token abc", "TOKEN=1", "rm -rf /"] { #expect(AgentStep(kind: .command, detail: detail).validated == AgentStep(kind: .command)) }
        #expect(AgentStep(kind: .edit, detail: "/etc/x\u{7}").validated == AgentStep(kind: .edit))
        #expect(AgentStep(kind: .web, detail: "https://x?key=1").validated == AgentStep(kind: .web))
        #expect(try JSONDecoder().decode(AgentStep.self, from: Data(#"{"kind":"later"}"#.utf8)) == AgentStep(kind: .other))
    }

    @Test func manyStepsMakeOneChangeASecond() {
        var q = StepQueue()
        let a = UUID(), b = UUID(), t = Date(timeIntervalSince1970: 1000)
        #expect(q.note(a, AgentStep(kind: .read, detail: "0"), now: t) == .publish)
        #expect(q.note(a, AgentStep(kind: .read, detail: "1"), now: t.addingTimeInterval(0.25)) == .wait(0.75))
        for i in 2..<40 { #expect(q.note(i % 2 == 0 ? a : b, AgentStep(kind: .read, detail: "\(i)"), now: t.addingTimeInterval(0.3)) == .nothing) }
        q.waited(now: t.addingTimeInterval(1))
        #expect(q.steps[a]?.detail == "38" && q.steps[b]?.detail == "39")
        #expect(q.note(a, AgentStep(kind: .read, detail: "38"), now: t.addingTimeInterval(9)) == .nothing)  // the same: nothing to draw
        #expect(q.note(a, AgentStep(kind: .edit), now: t.addingTimeInterval(9)) == .publish)
        #expect(q.note(a, AgentStep(kind: .other), now: t.addingTimeInterval(20)) == .publish)
        #expect(q.steps[a] == nil)
        let had = q.clear(b), again = q.clear(b)
        #expect(had && !again)
        #expect(q.note(b, AgentStep(kind: .edit), now: t) == .publish)  // the clock was set back
    }

    // MARK: When the turn began

    private func hook(_ s: LeafStatus, _ kind: HookKind, _ at: TimeInterval, prompt: String? = "p1", sub: Bool = false) -> LeafStatus {
        fold(s, .hook(kind, session: nil, notificationType: nil, detail: HookDetail(subagent: sub, promptId: prompt)), agent: .claude, now: Date(timeIntervalSince1970: at))
    }

    @Test func theTurnBeginsWithItsPrompt() {
        var s = hook(LeafStatus(), .prompt, 10)
        s = hook(s, .tool, 20)
        s = hook(s, .prompt, 25, prompt: "p2", sub: true)
        #expect(s.turnStart == Date(timeIntervalSince1970: 10))
        s = hook(hook(s, .stop, 30), .prompt, 40, prompt: "p2")
        #expect(s.turnStart == Date(timeIntervalSince1970: 40))
        #expect(hook(LeafStatus(), .tool, 20).turnStart == nil)  // its prompt was missed
    }

    @Test func afterALostLinkOnlyTheSamePromptKeepsItsTime() {
        let lost = fold(hook(LeafStatus(), .prompt, 10), .lost(.connection), agent: .claude, now: Date(timeIntervalSince1970: 50))
        #expect(lost.state == .unknown)
        #expect(hook(lost, .tool, 60).turnStart == Date(timeIntervalSince1970: 10))
        #expect(hook(lost, .tool, 60, prompt: "p7").turnStart == nil)
        #expect(hook(lost, .tool, 60, prompt: nil).turnStart == nil)
        #expect(hook(hook(lost, .tool, 60, prompt: "p7"), .tool, 61, prompt: "p7").turnStart == nil)
    }
}
