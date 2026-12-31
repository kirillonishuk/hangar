import Darwin
import Foundation

/// What a terminal tab runs in front of its shell (HD-194), e.g. `npm run dev`.
public struct ForegroundProgram: Equatable, Sendable {
    public var name: String
    /// Its whole foreground group: a pipe, a runner and its children.
    public var pids: Set<Int32>
    public init(name: String, pids: Set<Int32>) { (self.name, self.pids) = (name, pids) }
}

struct ProcessRow: Equatable {
    var pid: Int32, parent: Int32, group: Int32
    /// The group its terminal's keyboard belongs to; `tty` — that terminal.
    var foreground: Int32, tty: Int32
    var command: String
    /// Has not exec'd since its fork: a subshell, with its shell's arguments.
    var forked = false
}

/// Marks a local tab's wrapper (`launchSpec`) by its leaf, after its `exit`: macOS lets nobody read the environment of /bin/zsh,
/// but the arguments of one's own processes are readable.
func leafMark(_ leaf: UUID) -> String { "; : " + leaf.uuidString }

/// The programs running in this app's local terminals, by leaf; nil when the process table can't be read. One look at it, on
/// demand; a shell at its prompt, what it keeps in the background, and terminals on a server (their wrapper has no mark) are not there.
public func foregroundPrograms() -> [UUID: ForegroundProgram]? {
    processTable().map { foregroundPrograms(table: $0, app: getpid(), arguments: processArguments, stdin: standardInput) }
}

/// `stdin`: the device a process reads its standard input from.
func foregroundPrograms(table: [ProcessRow], app: Int32, arguments: (Int32) -> [String], stdin: (Int32) -> Int32?) -> [UUID: ForegroundProgram] {
    let children = Dictionary(grouping: table, by: \.parent)
    var found: [UUID: ForegroundProgram] = [:]
    // Ghostty starts a tab through login(1), so the wrapper is a grandchild.
    for login in children[app] ?? [] {
        for wrapper in [login] + (children[login.pid] ?? []) where wrapper.tty > 0 && wrapper.foreground > 0 {
            // The wrapper in front: it still reads the user's rc files, or is about to end.
            guard let leaf = markedLeaf(arguments(wrapper.pid)), ![wrapper.pid, login.pid].contains(wrapper.foreground) else { continue }
            let group = table.filter { $0.group == wrapper.foreground && $0.tty == wrapper.tty }.sorted { $0.pid < $1.pid }
            let args = Dictionary(uniqueKeysWithValues: group.map { ($0.pid, arguments($0.pid)) })
            let bare = Set(group.filter { isBareShell(args[$0.pid] ?? [], command: $0.command) }.map(\.pid))
            let lead = group.first { $0.pid == wrapper.foreground }  // may have ended already (`cat log | less`)
            // A shell at its prompt: its own command line, read from the terminal. Whoever else is in its group is a helper its rc
            // files or prompt left there: what is typed gets a group of its own. A subshell (`(make; make test)`) has never exec'd.
            if let lead, bare.contains(lead.pid), !lead.forked, stdin(lead.pid) == lead.tty { continue }
            // The one that leads is what was typed, unless it is only the shell that runs it (`curl … | sh`).
            let named = group.filter { !bare.contains($0.pid) }
            guard let main = named.first(where: { $0.pid == lead?.pid }) ?? named.first(where: { bare.contains($0.parent) }) ?? named.first
                    ?? lead ?? group.first else { continue }
            let name = programName(bare.contains(main.pid) ? Array((args[main.pid] ?? []).prefix(1)) : args[main.pid] ?? [], command: main.command)
            // Closing the terminal only detaches from these: what runs in them goes on.
            guard !["tmux", "screen"].contains(name.split(separator: " ").first.map(String.init) ?? "") else { continue }
            found[leaf] = ForegroundProgram(name: name, pids: Set(group.map(\.pid)))
        }
    }
    return found
}

private func markedLeaf(_ args: [String]) -> UUID? {
    guard let script = args.last, let id = UUID(uuidString: String(script.suffix(36))), script.hasSuffix(leafMark(id)) else { return nil }
    return id
}

private let shells: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "elvish", "xonsh", "pwsh"]
/// A shell at its prompt, as tmux names it (`zsh`, `-bash`): nothing else runs in that terminal.
public func isShell(_ command: String) -> Bool { shells.contains(baseName(command)) }
private let interpreters: Set<String> = shells.union(["node", "bun", "deno", "python", "python3", "ruby", "perl", "php"])

/// "-/bin/zsh" (a login shell) → "zsh", "/opt/homebrew/bin/Python" → "Python".
private func baseName(_ path: String) -> String {
    let name = (path as NSString).lastPathComponent
    return name.hasPrefix("-") ? String(name.dropFirst()) : name
}

/// Options of a shell that take the next word.
private let shellValues: Set<String> = ["--rcfile", "--init-file", "-o", "+o", "-O", "+O", "-C", "--init-command", "--config", "--env-config"]

/// A shell given nothing to run: no script and no `-c`.
private func isBareShell(_ args: [String], command: String) -> Bool {
    guard shells.contains(baseName(args.first ?? command)) else { return false }
    var rest = args.dropFirst()
    while let word = rest.popFirst() {
        if shellValues.contains(word) { _ = rest.popFirst(); continue }
        guard word.hasPrefix("-") || word.hasPrefix("+"), word != "--command" else { return false }
        if word.hasPrefix("-"), !word.hasPrefix("--"), word.contains("c") { return false }
    }
    return true
}

/// As typed, roughly: `node /usr/local/bin/npm run dev` → "npm run dev"; at most 40 characters.
func programName(_ args: [String], command: String) -> String {
    // A program that renames itself (npm) leaves the rest of its arguments empty.
    var words = args.filter { !$0.isEmpty }
    guard let first = words.first else { return command }
    // Only the path of the program itself is cut: a new title may hold a path further on ("next dev /Users/…").
    let parts = first.split(separator: " ", maxSplits: 1).map(String.init)
    words[0] = ([baseName(parts.first ?? first)] + parts.dropFirst()).joined(separator: " ")
    if interpreters.contains(words[0].lowercased()), words.count > 1 {
        if shells.contains(words[0]), let c = words.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.hasSuffix("c") }), c + 1 < words.count {
            words = [words[c + 1]]
        } else if !words[1].hasPrefix("-") {
            words = [baseName(words[1])] + words.dropFirst(2)
        }
    }
    let line = words.joined(separator: " ").unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        .split(separator: " ").joined(separator: " ")
    return line.count > 40 ? line.prefix(39).trimmingCharacters(in: .whitespaces) + "…" : line
}

func processTable() -> [ProcessRow]? {
    let stride = MemoryLayout<kinfo_proc>.stride
    var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL], size = 0
    var rows: [kinfo_proc] = []
    // More may start between the two calls than there is room for: again.
    let read = (0..<3).contains { _ in
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return false }
        rows = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = rows.count * stride
        return sysctl(&mib, 3, &rows, &size, nil, 0) == 0
    }
    guard read else { return nil }
    return rows.prefix(size / stride).compactMap { row in
        guard row.kp_proc.p_stat != SZOMB else { return nil }
        let command = withUnsafeBytes(of: row.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ProcessRow(pid: row.kp_proc.p_pid, parent: row.kp_eproc.e_ppid, group: row.kp_eproc.e_pgid,
                          foreground: row.kp_eproc.e_tpgid, tty: row.kp_eproc.e_tdev, command: command,
                          forked: row.kp_proc.p_flag & 0x4000 == 0)  // P_EXEC
    }
}

private func standardInput(_ pid: Int32) -> Int32? {
    var info = vnode_fdinfo()
    let size = Int32(MemoryLayout<vnode_fdinfo>.size)
    guard proc_pidfdinfo(pid, 0, PROC_PIDFDVNODEINFO, &info, size) == size else { return nil }
    return Int32(bitPattern: info.pvi.vi_stat.vst_rdev)
}

/// argv without the environment; empty for another user's process (`sudo …`).
func processArguments(_ pid: Int32) -> [String] {
    var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
    var raw = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &raw, &size, nil, 0) == 0, size > 4 else { return [] }
    let count = raw.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
    // int argc, the executable's path, NULs up to a word, then the arguments, each ending in NUL.
    var rest = raw[4..<size].drop { $0 != 0 }.drop { $0 == 0 }
    var args: [String] = []
    while args.count < count, !rest.isEmpty {
        args.append(String(decoding: rest.prefix { $0 != 0 }, as: UTF8.self))
        rest = rest.drop { $0 != 0 }.dropFirst()
    }
    return args
}
