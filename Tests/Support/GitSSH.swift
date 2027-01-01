import Foundation

/// A fake `ssh` for git's own connections (`core.sshCommand`), in `<dir>/git-ssh`. The file `mode` beside it: `hang` — never answers,
/// with a child of its own; `refused`, `unknown`, `down` — what ssh says then; `ask` — asks for a password the way ssh does
/// without a terminal; `env` — notes who would ask. Every call adds its pid (and a hanging one its child's) to `pids`.
public struct GitSSH: Sendable {
    public let path: String
    private let dir: String

    public init(in dir: String, mode: String) throws {
        self.dir = dir + "/git-ssh"
        path = self.dir + "/ssh"
        try FileManager.default.createDirectory(atPath: self.dir, withIntermediateDirectories: true)
        try writeScript("""
        #!/bin/sh
        D=${0%/*}
        echo $$ >> "$D/pids"
        echo >> "$D/calls"
        case "$(cat "$D/mode")" in
          hang) sleep 600 & echo $! >> "$D/pids"; wait ;;
          refused) echo 'git@dev: Permission denied (publickey).' >&2 ;;
          unknown) echo 'Host key verification failed.' >&2 ;;
          ask) "$SSH_ASKPASS" "password: " >/dev/null || echo 'git@dev: Permission denied (publickey,password).' >&2 ;;
          env) printf '%s\n' "$SSH_ASKPASS" "$SSH_ASKPASS_REQUIRE" "$GIT_ASKPASS" > "$D/asks" ;;
          *) echo 'ssh: connect to host dev port 22: Connection refused' >&2 ;;
        esac
        exit 255
        """, to: path)
        try set(mode)
    }

    public func set(_ mode: String) throws { try mode.write(toFile: dir + "/mode", atomically: true, encoding: .utf8) }
    private func lines(_ file: String) -> [Substring] {
        ((try? String(contentsOfFile: dir + "/" + file, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    }
    /// `env`: `SSH_ASKPASS`, `SSH_ASKPASS_REQUIRE` and `GIT_ASKPASS` of the last call.
    public var asks: [String] { lines("asks").map(String.init) }
    public var calls: Int { lines("calls").count }
    /// Of the calls and their children, the ones still there.
    public var running: [pid_t] { lines("pids").compactMap { pid_t($0) }.filter { kill($0, 0) == 0 } }
}
