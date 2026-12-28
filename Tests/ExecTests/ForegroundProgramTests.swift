import Foundation
import Testing
import TestSupport
@testable import Exec

/// What a terminal runs in front of its shell (HD-194).
@Suite struct ForegroundProgramTests {
    let leaf = UUID()

    /// Hangar 10 → login 20 → wrapper 21 → the tab's shell 22 and what it runs; `foreground`: the group the keyboard belongs to.
    private func find(foreground: Int32, _ more: [(pid: Int32, group: Int32, command: String)] = [], args: [Int32: [String]] = [:],
                      mark: Bool = true, forked: Set<Int32> = [], piped: Set<Int32> = []) -> ForegroundProgram? {
        func row(_ pid: Int32, _ parent: Int32, _ group: Int32, _ command: String) -> ProcessRow {
            ProcessRow(pid: pid, parent: parent, group: group, foreground: foreground, tty: 5, command: command, forked: forked.contains(pid))
        }
        let table = [row(20, 10, 20, "login"), row(21, 20, 21, "zsh"), row(22, 21, 22, "zsh")] + more.map { row($0.pid, 22, $0.group, $0.command) }
        var args = args
        args[21] = ["-/bin/zsh", "-l", "-i", "-c", "'/bin/zsh' -l -i; exit $c" + (mark ? leafMark(leaf) : "")]
        args[22] = args[22] ?? ["/bin/zsh", "-l", "-i"]
        return foregroundPrograms(table: table, app: 10, arguments: { args[$0] ?? [] }, stdin: { piped.contains($0) ? 0 : 5 })[leaf]
    }

    @Test func promptIsNoProgram() {
        #expect(find(foreground: 22) == nil)
        // Helpers of the prompt and jobs in the background are in groups of their own.
        #expect(find(foreground: 22, [(30, 30, "gitstatusd")], args: [30: ["gitstatusd"]]) == nil)
        // The wrapper itself, still reading the user's rc files or about to end.
        #expect(find(foreground: 21) == nil)
        #expect(find(foreground: 20) == nil)
        // bash run by hand, waiting at its prompt.
        #expect(find(foreground: 30, [(30, 30, "bash")], args: [30: ["bash", "--norc", "-i"]]) == nil)
        #expect(find(foreground: 30, [(30, 30, "bash")], args: [30: ["bash", "--rcfile", "x", "-O", "extglob"]]) == nil)
        // A helper its rc files or prompt left in the shell's own group; the wrapper's rc files running something.
        #expect(find(foreground: 22, [(30, 22, "gitstatusd")], args: [30: ["gitstatusd"]]) == nil)
        #expect(find(foreground: 21, [(30, 21, "brew")], args: [30: ["brew", "shellenv"]]) == nil)
    }

    @Test func namesWhatWasTyped() {
        #expect(find(foreground: 30, [(30, 30, "node"), (31, 30, "node")], args: [30: ["npm run dev", "", ""], 31: ["node", "/w/vite"]])
            == ForegroundProgram(name: "npm run dev", pids: [30, 31]))
        // Its leader has ended: whoever is left.
        #expect(find(foreground: 30, [(31, 30, "less")], args: [31: ["less"]])?.name == "less")
        // `exec npm run dev` took the shell's place; `sudo` belongs to root, its arguments are not readable.
        #expect(find(foreground: 22, args: [22: ["node", "/usr/local/bin/npm", "run", "dev"]])?.name == "npm run dev")
        #expect(find(foreground: 30, [(30, 30, "sudo")])?.name == "sudo")
        // A shell with something to run is a program.
        #expect(find(foreground: 30, [(30, 30, "bash")], args: [30: ["bash", "./deploy.sh", "prod"]])?.name == "deploy.sh prod")
    }

    /// A shell that leads the group without a prompt of its own: what it runs is named, its own name only when it runs nothing.
    @Test func bareShellInFront() {
        let sh: [(pid: Int32, group: Int32, command: String)] = [(30, 30, "sh"), (31, 30, "cat"), (32, 30, "make")]
        let args: [Int32: [String]] = [30: ["sh"], 31: ["cat"], 32: ["make", "all"]]
        #expect(find(foreground: 30, sh, args: args, piped: [30]) == ForegroundProgram(name: "cat", pids: [30, 31, 32]))
        #expect(find(foreground: 30, Array(sh.prefix(1)), args: args, piped: [30])?.name == "sh")
        let subshell: [Int32: [String]] = [30: ["/bin/zsh", "-l", "-i"]]
        #expect(find(foreground: 30, [(30, 30, "zsh")], args: subshell, forked: [30])?.name == "zsh")
        #expect(find(foreground: 30, [(30, 30, "zsh")], args: subshell) == nil)
    }

    @Test func notOurs() {
        let vim: [(pid: Int32, group: Int32, command: String)] = [(30, 30, "vim")]
        #expect(find(foreground: 30, vim, args: [30: ["vim"]])?.name == "vim")
        #expect(find(foreground: 30, vim, args: [30: ["vim"]], mark: false) == nil)  // ssh to a server
        #expect(find(foreground: 30, vim, args: [30: ["/opt/homebrew/bin/tmux", "attach"]]) == nil)  // goes on without the terminal
    }

    @Test func names() {
        #expect(programName(["/opt/homebrew/bin/htop"], command: "htop") == "htop")
        #expect(programName(["next dev /w/web"], command: "node") == "next dev /w/web")
        #expect(programName(["/bin/zsh", "-i", "-c", "npm ci\n&& make"], command: "zsh") == "npm ci && make")
        #expect(programName(["node", "--watch", "server.js"], command: "node") == "node --watch server.js")
        let long = programName(["curl", String(repeating: "x", count: 90)], command: "curl")
        #expect(long.count == 40 && long.hasSuffix("…"))
    }

    /// The real thing: `script` gives the wrapper a terminal of its own, as Ghostty does. `typed` goes to `shell`.
    private func onTerminal(_ shell: String, env: [String: String] = [:], _ typed: String,
                            _ body: (_ type: (String) -> Void) async throws -> Void) async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", "/bin/zsh", "-f", "-i", "-c", shell + "; exit 0" + leafMark(leaf)]
        p.environment = ["PATH": "/usr/bin:/bin", "TERM": "xterm", "HOME": NSTemporaryDirectory()].merging(env) { $1 }
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        let type = { (text: String) in input.fileHandleForWriting.write(Data(text.utf8)) }
        type(typed)
        try await body(type)
    }

    @Test func seesARealTerminal() async throws {
        try await onTerminal("/bin/zsh -f -i", "/bin/sleep 60\n") { type in
            #expect(await waitUntil { foregroundPrograms()?[leaf]?.name == "sleep 60" })
            type("\u{3}")  // ⌃C: back at the prompt
            #expect(await waitUntil { foregroundPrograms()?[leaf] == nil })
        }
    }

    /// A shell that leads the group without a prompt of its own hides nothing: what it runs is named.
    @Test(arguments: [
        ("zsh", "echo '/bin/sleep 61' | sh\n"), ("zsh", "cat a.sh | bash\n"), ("zsh", "sh < a.sh\n"), ("zsh", "sh <<X\n/bin/sleep 61\nX\n"),
        ("zsh", "(/bin/sleep 61; echo done)\n"), ("zsh", "for i in 1 2; do /bin/sleep 61; done | cat\n"),
        ("bash", "ls / | while read f; do /bin/sleep 61; done\n"), ("bash", "(/bin/sleep 61; echo done)\n"),
        ("bash", "for i in 1 2; do /bin/sleep 61; done | cat\n"),
    ]) func seesWhatABareShellRuns(shell: String, typed: String) async throws {
        let dir = try fixture(["a.sh": "/bin/sleep 61\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try await onTerminal(shell == "zsh" ? "cd '\(dir.path)'; /bin/zsh -f -i" : "/bin/bash --norc --noprofile -i", typed) { _ in
            #expect(await waitUntil { foregroundPrograms()?[leaf]?.name == "sleep 61" }, "\(typed)")
        }
    }

    /// Helpers an rc file or a prompt leaves behind stay in the waiting shell's own group: still a prompt, no question.
    @Test(arguments: [
        ("/bin/zsh -i", ""), ("/bin/bash --rcfile rc -i", ""), ("/bin/zsh -f -i", "/bin/bash --rcfile rc\n"),
    ]) func promptWithHelpersIsIdle(shell: String, typed: String) async throws {
        let helpers = "PS1='> '\nh() { x=$(/bin/sleep 62 >/dev/null 2>&1 & echo hi); exec 7< <(/bin/sleep 63); }\n"
        let dir = try fixture([".zshrc": helpers + "precmd_functions=(h)\n", "rc": helpers + "PROMPT_COMMAND='h; PROMPT_COMMAND='\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try await onTerminal("cd '\(dir.path)'; " + shell, env: ["ZDOTDIR": dir.path], typed) { _ in
            let helper = { () -> Bool in
                let table = processTable() ?? []
                guard let wrapper = table.first(where: { processArguments($0.pid).last?.hasSuffix(leafMark(leaf)) == true && $0.command == "zsh" }) else { return false }
                return table.contains { $0.tty == wrapper.tty && $0.group == $0.foreground && processArguments($0.pid) == ["/bin/sleep", "62"] }
            }
            try #require(await waitUntil(helper))
            #expect(await waitUntil { foregroundPrograms()?[leaf] == nil })
            try await Task.sleep(for: .milliseconds(300))
            #expect(foregroundPrograms()?[leaf] == nil)
        }
    }

    @Test(arguments: ["/bin/zsh -f -i", "/bin/bash --norc --noprofile -i"]) func plainPromptIsIdle(shell: String) async throws {
        try await onTerminal(shell, "/bin/sleep 64\n") { type in
            try #require(await waitUntil { foregroundPrograms()?[leaf]?.name == "sleep 64" })
            type("\u{3}")
            #expect(await waitUntil { foregroundPrograms()?[leaf] == nil })
        }
    }

    private func fixture(_ files: [String: String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-fg-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, text) in files { try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        return dir
    }
}
