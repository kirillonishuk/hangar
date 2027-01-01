import Foundation

/// Why the branches could not be refreshed, as far as git and ssh tell.
public enum FetchTrouble: Equatable, Sendable { case slow, unreachable, refused, unknownHost, other }

extension GitError {
    /// `fetch(remote:within:)` was stopped at its limit.
    static let fetchTimedOut: Int32 = 124

    public static func slowFetch(_ remote: String) -> GitError { GitError(args: ["fetch", remote], status: fetchTimedOut, stderr: "") }

    /// Of a failed `fetch(remote:within:)`: it runs with `LC_ALL=C`, so the texts are git's, curl's and ssh's own.
    public var fetchTrouble: FetchTrouble {
        if status == Self.fetchTimedOut { return .slow }
        func says(_ texts: String...) -> Bool { texts.contains { stderr.localizedCaseInsensitiveContains($0) } }
        if says("host key verification failed", "remote host identification has changed") { return .unknownHost }
        if says("permission denied (", "authentication failed", "could not read username", "could not read password", "terminal prompts disabled",
                "returned error: 401", "returned error: 403", "too many authentication failures") { return .refused }
        if status == 255 || says("could not resolve", "connection refused", "connection timed out", "operation timed out", "timed out after", "network is unreachable",
                                 "network is down", "no route to host", "failed to connect", "couldn't connect", "could not connect", "connection reset",
                                 "connection closed", "nodename nor servname", "host is down") { return .unreachable }
        return .other
    }
}

extension Git {
    /// The user's own fetch («Git», the sheet): as git is set up, whatever it asks for.
    public func fetch(remote: String) async throws {
        try await exec(["fetch", "--quiet", "--", remote])
    }

    /// The fetch nobody asked for, before a new chat's copy. Nothing can ask: a password, a passphrase or an unknown host key fails at once (keychains, agents and credential helpers
    /// still answer). `within`: after that many seconds git and every program it started are stopped, and it ends `.slow`; the
    /// limit holds on the repository's own machine, also when the connection to it is lost. A failed fetch empties `FETCH_HEAD`;
    /// the former one is put back, so that the time of the last fetch is still known.
    public func fetch(remote: String, within limit: Int) async throws {
        let script = #"""
        GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=false SSH_ASKPASS=false SSH_ASKPASS_REQUIRE=force GCM_INTERACTIVE=never LC_ALL=C
        export GIT_TERMINAL_PROMPT GIT_ASKPASS SSH_ASKPASS SSH_ASKPASS_REQUIRE GCM_INTERACTIVE LC_ALL
        f=$(git rev-parse --git-path FETCH_HEAD 2>/dev/null); old=
        if [ -n "$f" ] && [ -s "$f" ]; then old=$f.hangar-$$; cp -p -- "$f" "$old" 2>/dev/null || old=; fi
        back() { [ -z "$old" ] || if [ -s "$f" ]; then rm -f -- "$old"; else mv -f -- "$old" "$f"; fi; }
        trap back EXIT
        trap 'exit 143' TERM HUP INT
        tree() { for c in $(ps -A -o pid= -o ppid= | awk -v p="$1" '$2 == p { print $1 }'); do tree "$c"; done; echo "$1"; }
        alive() { for q in $all; do kill -0 "$q" 2>/dev/null && return 0; done; return 1; }
        git fetch --quiet -- "$1" & p=$!
        (
          trap - EXIT; z=
          trap '[ -z "$z" ] || kill "$z"; exit 0' TERM HUP INT
          sleep "$2" & z=$!
          wait "$z"
          trap '' TERM
          all=$(tree "$p")
          kill -TERM $all
          n=0; while [ "$n" -lt 20 ] && alive; do sleep 0.1; n=$((n + 1)); done
          kill -KILL $all
          exit 9
        ) </dev/null >/dev/null 2>&1 & w=$!
        wait "$p"; s=$?
        kill "$w" 2>/dev/null; wait "$w"
        [ $? -ne 9 ] || [ "$s" -eq 0 ] || s=124
        exit "$s"
        """#
        let r = try await runner.run(["sh", "-c", script, "sh", remote, String(limit)], repo)
        if r.status == GitError.fetchTimedOut { throw GitError.slowFetch(remote) }
        guard r.status == 0 else { throw GitError(args: ["fetch", "--quiet", "--", remote], status: r.status, stderr: r.stderr.trimmed) }
    }

    /// When the server was last seen to have `base` (`origin/x`) where it is here: the last fetch, if it covered this very branch and
    /// commit. nil — not known, or a local branch.
    public func baseFetched(_ base: String, remote: String) async -> Date? {
        guard base.hasPrefix(remote + "/") else { return nil }
        let script = #"""
        f=$(git rev-parse --git-path FETCH_HEAD) && tip=$(git rev-parse --verify --quiet "refs/remotes/$1^{commit}") && [ -s "$f" ] || exit 1
        awk -F '\t' -v t="$tip" -v s="branch '$2' of " '$1 == t && index($3, s) == 1 { ok = 1 } END { exit !ok }' "$f" && date -r "$f" +%s
        """#
        let r = try? await runner.run(["sh", "-c", script, "sh", base, String(base.dropFirst(remote.count + 1))], repo)
        guard let r, r.status == 0, let secs = TimeInterval(r.stdout.trimmed) else { return nil }
        return Date(timeIntervalSince1970: secs)
    }
}
