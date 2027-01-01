import Foundation

/// The branch made for a chat's copy goes with the copy when nothing was done on it (HD-205).
extension Git {
    /// The commit `name` is on, if it can go with nothing lost; nil — keep it. `madeAt`: the commit it was created from. Kept when
    /// it has a commit of its own beyond `base`, when a commit it is or was on (its reflog) is on no other branch or tag, when it is
    /// in use in any worktree (an unfinished rebase or bisect too), has an upstream, a description or a remote branch of its name, or is
    /// the upstream of another local branch.
    /// Throws when git could not tell.
    public func unusedBranch(_ name: String, madeAt commit: String, base: String) async throws -> String? {
        let script = #"""
        GIT_OPTIONAL_LOCKS=0; export GIT_OPTIONAL_LOCKS
        b=$1; r=refs/heads/$b
        git rev-parse --git-dir >/dev/null || exit 1
        tip=$(git rev-parse --verify --quiet "$r^{commit}") || exit 0
        [ "$b" != "$3" ] && [ -z "$(git symbolic-ref --quiet "$r")" ] || exit 0
        if [ "$tip" != "$2" ]; then
          git merge-base --is-ancestor "$tip" "$3"
          case $? in 0) ;; 1) exit 0 ;; *) exit 1 ;; esac
        fi
        list=$(git worktree list --porcelain) || exit 1
        printf '%s\n' "$list" | grep -qxF "branch $r" && exit 0
        c=$(cd -- "$(git rev-parse --git-common-dir)" && pwd -P) || exit 1
        for f in "$c"/rebase-*/head-name "$c"/BISECT_START "$c"/worktrees/*/rebase-*/head-name "$c"/worktrees/*/BISECT_START; do
          [ -f "$f" ] || continue
          v=$(cat "$f") || exit 1
          [ "$v" != "$r" ] && [ "$v" != "$b" ] || exit 0
        done
        for k in remote merge pushRemote description; do
          git config --get "branch.$b.$k" >/dev/null
          case $? in 0) exit 0 ;; 1) ;; *) exit 1 ;; esac
        done
        up=$(git for-each-ref --format='%(upstream)' refs/heads) || exit 1
        printf '%s\n' "$up" | grep -qxF "$r" && exit 0
        remote=$(git for-each-ref --format='%(refname)' refs/remotes) || exit 1
        printf '%s\n' "$remote" | awk -v n="/$b" 'substr($0, length($0) - length(n) + 1) == n { f = 1 } END { exit !f }' && exit 0
        was=
        if git reflog exists "$r"; then was=$(git reflog show --format=%H "$r" --) || exit 1; fi
        own=$(git rev-list --max-count=1 $tip $was --not --exclude="$b" --branches --tags --remotes) || exit 1
        [ -n "$own" ] || printf '%s' "$tip"
        """#
        let r = try await runner.run(["sh", "-c", script, "sh", name, commit, base], repo)
        guard r.status == 0 else { throw GitError(args: ["checking", name], status: r.status, stderr: r.stderr.trimmed) }
        let tip = r.stdout.trimmed
        return tip.isEmpty ? nil : tip
    }

    /// Only while it is still on `tip`: git compares and deletes in one step, a commit made meanwhile keeps the branch (this throws).
    public func deleteBranch(_ name: String, at tip: String) async throws {
        try await exec(["update-ref", "--no-deref", "-d", "refs/heads/" + name, tip])
        _ = try? await runner.run(["git", "config", "--remove-section", "branch." + name], repo)  // what editors note there
    }

    /// Brings a deleted branch back; false: its commit is gone.
    public func recreateBranch(_ name: String, at tip: String) async throws -> Bool {
        let args = ["cat-file", "-e", tip + "^{commit}"]
        let r = try await runner.run(["git"] + args, repo)
        guard r.status == 0 || r.status == 1 || r.status == 128 else { throw GitError(args: args, status: r.status, stderr: r.stderr.trimmed) }
        guard r.status == 0 else { return false }
        try await exec(["branch", "--no-track", "--", name, tip])
        return true
    }
}
