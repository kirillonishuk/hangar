import Foundation
import Testing
import TestSupport
@testable import Exec

/// What a terminal runs in front of its shell (HD-194).
@Suite struct ForegroundProgramTests {
    let leaf = UUID()

    /// Hangar 10 → login 20 → wrapper 21 → the tab's shell 22 and what it runs; `foreground`: the group the keyboard belongs to.
    private func find(foreground: Int32, _ more: [(pid: Int32, group: Int32, command: String)] = [], args: [Int32: [String]] = [:],
                      mark: Bool = true) -> ForegroundProgram? {
        func row(_ pid: Int32, _ parent: Int32, _ group: Int32, _ command: String) -> ProcessRow {
            ProcessRow(pid: pid, parent: parent, group: group, foreground: foreground, tty: 5, command: command)
        }
        let table = [row(20, 10, 20, "login"), row(21, 20, 21, "zsh"), row(22, 21, 22, "zsh")] + more.map { row($0.pid, 22, $0.group, $0.command) }
        var args = args
        args[21] = ["-/bin/zsh", "-l", "-i", "-c", "'/bin/zsh' -l -i; exit $c" + (mark ? leafMark(leaf) : "")]
        args[22] = args[22] ?? ["/bin/zsh", "-l", "-i"]
        return foregroundPrograms(table: table, app: 10) { args[$0] ?? [] }[leaf]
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

    /// The real thing: `script` gives the wrapper a terminal of its own, as Ghostty does.
    @Test func seesARealTerminal() async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", "/bin/zsh", "-f", "-i", "-c", "/bin/zsh -f -i; exit 0" + leafMark(leaf)]
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        input.fileHandleForWriting.write(Data("/bin/sleep 60\n".utf8))
        #expect(await waitUntil { foregroundPrograms()[leaf]?.name == "sleep 60" })
        input.fileHandleForWriting.write(Data([3]))  // ⌃C: back at the prompt
        #expect(await waitUntil { foregroundPrograms()[leaf] == nil })
    }
}
