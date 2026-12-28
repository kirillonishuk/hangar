import Exec
import Foundation

/// What only this copy (worktree) holds besides the files `dirtyFingerprint` and `ignoredFiles` list (decision HD-178).
public struct CopyRisks: Equatable, Sendable {
    /// `git worktree lock` on it: the reason, "" when none was given; nil — not locked.
    public var lock: String?
    /// An unfinished `rebase`, `merge`, `cherry-pick`, `revert` or `bisect`.
    public var operation: String?
    /// HEAD when no branch, tag or remote-tracking branch holds it (detached, commits made there).
    public var looseCommit: String?
    /// Submodules (deinitialised ones too) with commits or stashes that are on none of their remotes.
    public var submodules: [String] = []
    /// Nested checkouts with changes or commits of their own, relative to the copy.
    public var nested: [String] = []
    /// Tracked files whose edits git was told not to show (`skip-worktree`, `assume-unchanged`).
    public var hidden: [String] = []

    public init() {}
}

/// Shell shared by the scripts below. `$1` = the copy, `$2` = the main folder; sets `x` (the copy's real path) and `dir`
/// (its git dir; the folder itself may be gone, or be a plain one put there since). Files are read directly: `worktree list` shows locks since git 2.31 only.
private let locate = #"""
GIT_OPTIONAL_LOCKS=0; export GIT_OPTIONAL_LOCKS
dir=
if [ -e "$1/.git" ] && x=$(cd "$1" 2>/dev/null && pwd -P); then
  dir=$(cd "$x" && d=$(git rev-parse --git-dir) && cd "$d" && pwd -P) || exit 1
elif up=$(cd "$(dirname "$1")" 2>/dev/null && pwd -P); then
  x=$up/$(basename "$1")
  common=$(cd "$2" 2>/dev/null && d=$(git rev-parse --git-common-dir) && cd "$d" && pwd -P) || exit 0
  for a in "$common"/worktrees/*; do
    [ -f "$a/gitdir" ] || continue
    g=$(cat "$a/gitdir"); g=${g%/.git}
    case "$g" in /*) ;; *) g=$a/$g ;; esac
    [ "$(basename "$g")" = "$(basename "$x")" ] && [ "$(dirname "$g")" -ef "$up" ] && dir=$a
  done
fi

"""#

/// `find` expression skipping what `isReinstallable` calls a cache.
private let skipCaches: String = {
    let names = reinstallableNames.sorted().map { "-name '\($0)'" } + ["-path '*/vendor/bundle'"]
    return #"\( "# + names.joined(separator: " -o ") + #" \) -prune"#
}()

private let markName = "hangar-pending"

extension Git {
    /// `path` may be gone already: what its git record still holds is told then. `repo` is the main folder.
    public func copyRisks(path: String) async throws -> CopyRisks {
        let script = locate + #"""
        [ -n "$dir" ] || exit 0
        [ -e "$dir/locked" ] && printf 'lock %s\n' "$(tr '\n' ' ' < "$dir/locked")"
        for f in rebase-merge:rebase rebase-apply:rebase MERGE_HEAD:merge CHERRY_PICK_HEAD:cherry-pick REVERT_HEAD:revert BISECT_LOG:bisect; do
          [ -e "$dir/${f%%:*}" ] && { printf 'operation %s\n' "${f##*:}"; break; }
        done
        loose() { git --git-dir="$dir" rev-list --max-count=1 HEAD --not --branches --tags --remotes; }
        if git --git-dir="$dir" rev-parse --verify --quiet HEAD >/dev/null; then
          c=$(loose) || exit 1
          [ -z "$c" ] || printf 'loose %s\n' "$(git --git-dir="$dir" rev-parse HEAD)"
        fi
        own() { git --git-dir="$1" rev-list --max-count=1 HEAD --all --not --remotes 2>/dev/null \
          || git --git-dir="$1" rev-list --max-count=1 --all --not --remotes 2>/dev/null || echo unknown; }
        if [ -d "$dir/modules" ]; then
          find "$dir/modules" -name HEAD -type f | while IFS= read -r h; do
            m=${h%/HEAD}
            [ -d "$m/objects" ] && [ -n "$(own "$m")" ] && printf 'submodule %s\n' "${m#"$dir/modules/"}"
          done
        fi
        [ -d "$x" ] || exit 0
        cd "$x" || exit 1
        find . \#(skipCaches) -o -name .git -print -prune | while IFS= read -r g; do
          d=${g%/.git}; [ "$d" = . ] && continue
          if [ -d "$g" ]; then c=$(own "$g")
          else
            case "$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null)" in "$dir"/modules/*) continue ;; esac
            c=$(git -C "$d" rev-list --max-count=1 HEAD --not --branches --tags --remotes 2>/dev/null)
          fi
          { [ -n "$c" ] || [ -n "$(git -C "$d" status --porcelain 2>/dev/null | head -n 1)" ]; } && printf 'nested %s\n' "${d#./}"
        done
        git -c core.quotePath=false ls-files -v | LC_ALL=C sed -n 's/^[a-zS] //p' | while IFS= read -r f; do
          [ -f "$f" ] && [ ! -L "$f" ] || continue
          case "$(git ls-files -s -- ":(literal)$f")" in
            *" $(git hash-object -- "$f") "*) ;;
            *) printf 'hidden %s\n' "$f" ;;
          esac
        done
        exit 0
        """#
        var risks = CopyRisks()
        for line in try await sh(script, path).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let value = parts.count > 1 ? parts[1].trimmed : ""
            switch parts[0] {
            case "lock": risks.lock = value
            case "operation": risks.operation = value
            case "loose": risks.looseCommit = value
            case "submodule": risks.submodules.append(value.replacingOccurrences(of: "/modules/", with: "/"))
            case "nested": risks.nested.append(value)
            case "hidden": risks.hidden.append(value)
            default: break
            }
        }
        return risks
    }

    /// The branch that keeps a commit no other ref holds, made before the copy's git record goes (HD-178).
    public static func savedBranch(for commit: String) -> String { "hangar-saved-" + commit.prefix(12) }

    /// Nothing when some branch, tag or remote-tracking branch holds it already (an earlier try made the branch).
    public func saveCommit(_ commit: String) async throws {
        guard try await !exec(["rev-list", "--max-count=1", commit, "--not", "--branches", "--tags", "--remotes"]).trimmed.isEmpty else { return }
        try await exec(["branch", "--no-track", "--", Self.savedBranch(for: commit), commit])
    }

    // MARK: The mark of a pending removal, in the copy's git dir

    /// Written before the last check: `changedSinceMark` compares against its time.
    public func markPending(_ id: UUID, path: String) async throws {
        _ = try await sh(locate + #"[ -n "$dir" ] && printf '%s\n' "$3" > "$dir/\#(markName)""#, path, id.uuidString)
    }

    public func pendingMark(path: String) async throws -> UUID? {
        let out = try await sh(locate + #"[ -z "$dir" ] || [ ! -e "$dir/\#(markName)" ] || cat "$dir/\#(markName)""#, path)
        return UUID(uuidString: out.trimmed)
    }

    /// Done when there is none; throws when it is still there.
    public func clearPendingMark(path: String) async throws {
        _ = try await sh(locate + #"[ -z "$dir" ] || rm -f -- "$dir/\#(markName)""#, path)
    }

    /// Removes git's record of a copy whose folder is gone from `path`, and only that record (`worktree prune` takes those of
    /// every missing folder). Never with a folder at `path`: `worktree remove`, even without --force, deletes a live one that
    /// holds only ignored files. `mark`: only the record this removal marked. No record — done already.
    public func forgetWorktree(path: String, mark: UUID? = nil, unlock: Bool) async throws {
        _ = try await sh(#"if [ -e "$1" ] || [ -L "$1" ]; then exit 0; fi"# + "\n" + locate + #"""
        [ -n "$dir" ] || exit 0
        [ -z "$3" ] || [ "$(cat "$dir/\#(markName)" 2>/dev/null)" = "$3" ] || exit 0
        cd "$2" || exit 1
        if [ "$4" = unlock ] && [ -e "$dir/locked" ]; then git worktree unlock "$x" || exit 1; fi
        [ ! -e "$x" ] && [ ! -L "$x" ] || exit 0
        git worktree remove "$x"
        """#, path, mark?.uuidString ?? "", unlock ? "unlock" : "")
    }

    /// One hash of HEAD, the status letters, the index, the lock and the unfinished operation.
    public func copyFingerprint(path: String) async throws -> String {
        try await sh(locate + #"""
        [ -n "$dir" ] && cd "$x" || exit 1
        # Checked apart: a failure inside the pipe below would only hash as an empty answer.
        git status --porcelain >/dev/null && git ls-files -s >/dev/null || exit 1
        { git rev-parse --verify --quiet HEAD; git symbolic-ref --quiet HEAD
          git status --porcelain=v1 -z --untracked-files=all --ignore-submodules=none; git ls-files -s -z
          [ -e "$dir/locked" ] && { echo locked; cat "$dir/locked"; }
          for f in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do [ -e "$dir/$f" ] && echo "$f"; done
        } | git hash-object --stdin
        """#, path).trimmed
    }

    /// The first thing in the copy (its submodules' git dirs included) changed after the mark, caches left out; nil — nothing.
    /// By change time, so an edit with its old date put back, a file moved in and a deletion all show.
    public func changedSinceMark(path: String) async throws -> String? {
        let out = try await sh(locate + #"""
        [ -n "$dir" ] && [ -d "$x" ] && [ -e "$dir/\#(markName)" ] || exit 1
        set -- "$x"; [ -d "$dir/modules" ] && set -- "$x" "$dir/modules"
        out=$(find "$@" \#(skipCaches) -o -cnewer "$dir/\#(markName)" -print) || exit 1
        printf '%s\n' "$out" | head -n 1
        """#, path).trimmed
        return out.isEmpty ? nil : out
    }

    private func sh(_ script: String, _ path: String, _ more: String...) async throws -> String {
        let r = try await runner.run(["sh", "-c", script, "sh", path, repo] + more, "/")
        guard r.status == 0 else { throw GitError(args: ["checking", path], status: r.status, stderr: r.stderr.trimmed) }
        return r.stdout
    }
}
