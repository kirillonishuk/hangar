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
    /// Submodules git can't look into: whatever they hold may be lost.
    public var unchecked: [String] = []
    /// Ignored files inside submodules (theirs too), relative to the copy: `status --ignored` of the copy never shows them.
    public var ignoredInSubmodules: [String] = []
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

/// Files git knows in folders with those names; and pathspec leaving out new files of the same caches when no `.gitignore`
/// names them (Finder's `.DS_Store`): a new file in a `dist` git does not ignore may be someone's work.
private let inCaches = reinstallableNames.sorted().map { "':(glob)**/\($0)' ':(glob)**/\($0)/**'" }.joined(separator: " ") + " ':(glob)**/vendor/bundle/**'"
private let exceptCaches = reinstallableNames.subtracting(["dist"]).sorted().map { "':(exclude,glob)**/\($0)' ':(exclude,glob)**/\($0)/**'" }.joined(separator: " ")
/// `case` pattern for a path with such a folder in it, slashes around.
private let cachePaths = (reinstallableNames.sorted().map { "*/'\($0)'/*" } + ["*/vendor/bundle/*"]).joined(separator: "|")

private let markName = "hangar-pending"
/// Next to the mark, in the copy's git dir: `-files` — every file there was when it was marked, so a deleted or moved one can
/// be told and named; `-git` — the git state at the look before the move; the rest are lists `look` works by.
private let listName = "hangar-pending-files"

/// `links DIR`: its submodules' paths.
private let submoduleShell = #"""
links() { list=$(git -c core.quotePath=false -C "$1" ls-files -s) || return 1; printf '%s\n' "$list" | sed -n 's/^160000 [0-9a-f]* [0-9]*\#t//p'; }

"""#

/// `plan`: what `find` with the caches cut off would miss in the copy — submodules inside folders with a cache's name, and
/// files there git tracks or shows as new (`pkg/dist/a.js`).
/// `look [MARK]`: the files (only those changed after MARK) of the copy, by that plan. A `!` line: something could not be read.
/// Both at `$base`, where the copy lies now. `at DIR …`: git in its folder DIR or a submodule's, told where the git dir is: found
/// by itself, git would note the new place of a copy moved aside in its record.
/// `gitstate`: HEAD, the index, the lock and the unfinished operation, without the folder.
private let scanShell = submoduleShell + #"""
at() (
  cd "$1" || exit 1; shift
  if [ . -ef "$base" ]; then g=$dir
  elif [ -d .git ]; then g=.git
  else g=$(sed -n 's/^gitdir: //p' .git); [ -n "$g" ] || exit 1
  fi
  git -c core.quotePath=false --git-dir="$g" --work-tree=. "$@"
)
subs() {
  at "$base/$1" ls-files -s | sed -n 's/^160000 [0-9a-f]* [0-9]*\#t//p' | while IFS= read -r s; do
    [ -d "$base/$1$s" ] || continue
    printf '%s\n' "$1$s"
    [ ! -e "$base/$1$s/.git" ] || subs "$1$s/"
  done
}
plan() {
  at "$base" ls-files --others --exclude-standard -- ':(glob)**/dist/**' > /dev/null || return 1
  all=$(subs "")
  { echo .; printf '%s\n' "$all" | while IFS= read -r p; do case "/$p/" in \#(cachePaths)) printf './%s\n' "$p" ;; esac; done; } > "$dir/\#(markName)-roots" || return 1
  { echo; [ -z "$all" ] || printf '%s\n' "$all"; } | while IFS= read -r p; do
    [ -e "$base/$p/.git" ] || continue
    { at "$base/$p" ls-files -z --cached -- \#(inCaches); at "$base/$p" ls-files -z --others --exclude-standard -- ':(glob)**/dist' ':(glob)**/dist/**' \#(exceptCaches); } \
      | xargs -0 sh -c 'p=$1; shift; for f; do printf "./%s%s\0" "$p" "$f"; done' sh "${p:+$p/}"
  done > "$dir/\#(markName)-known"
}
look() {
  (cd "$base" || { echo '!'; exit; }
    while IFS= read -r r; do
      find "$r/." \#(skipCaches) -o ! -type d ${1:+-cnewer "$1"} -print || echo '!'
    done < "$dir/\#(markName)-roots"
    xargs -0 sh -c 'm=$1; shift; [ $# -gt 0 ] || exit 0
      find "$@" -maxdepth 0 ! -type d ${m:+-cnewer "$m"} -print 2>/dev/null; exit 0' sh "${1:-}" < "$dir/\#(markName)-known" || echo '!') | sed 's#/\./#/#'
}
gitstate() {
  { git --git-dir="$dir" rev-parse --verify --quiet HEAD; git --git-dir="$dir" symbolic-ref --quiet HEAD
    git --git-dir="$dir" --work-tree="$dir" ls-files -s -z || echo "!$$"
    [ -e "$dir/locked" ] && { echo locked; cat "$dir/locked"; }
    for f in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do [ -e "$dir/$f" ] && echo "$f"; done
  } | git hash-object --stdin
}

"""#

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
        \#(submoduleShell)
        hidden() {
          git -c core.quotePath=false -C "$1" ls-files -v | LC_ALL=C sed -n 's/^[a-zS] //p' | (cd "$1" && while IFS= read -r f; do
            [ -f "$f" ] && [ ! -L "$f" ] || continue
            case "$(git ls-files -s -- ":(literal)$f")" in
              *" $(git hash-object -- "$f") "*) ;;
              *) printf 'hidden %s\n' "$2$f" ;;
            esac
          done)
        }
        subs() {
          links "$1" | while IFS= read -r s; do
            d=$1/$s p=$2$s
            [ -d "$d" ] || continue
            if [ ! -e "$d/.git" ]; then [ -z "$(ls -A "$d")" ] || printf 'unchecked %s\n' "$p"; continue; fi
            if top=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null) && [ "$top" -ef "$d" ] \
              && out=$(git -c core.quotePath=false -C "$d" ls-files --others --ignored --exclude-standard --directory 2>/dev/null); then
              printf '%s\n' "$out" | while IFS= read -r i; do [ -z "$i" ] || printf 'ignored %s/%s\n' "$p" "$i"; done
              hidden "$d" "$p/"
              subs "$d" "$p/"
            else printf 'unchecked %s\n' "$p"; fi
          done
        }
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
        hidden "$x" ""
        subs "$x" ""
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
            case "unchecked": risks.unchecked.append(value)
            case "ignored": risks.ignoredInSubmodules.append(value)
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

    /// Written before the last check: `changedSinceMark` compares against its time and the files there were.
    public func markPending(_ id: UUID, path: String) async throws {
        _ = try await sh(locate + scanShell + #"""
        base=$x
        [ -n "$dir" ] && [ -d "$x" ] && printf '%s\n' "$3" > "$dir/\#(markName)" && plan || exit 1
        look | LC_ALL=C sort -u > "$dir/\#(listName)" && ! grep -qx '!' "$dir/\#(listName)"
        """#, path, id.uuidString)
    }

    public func pendingMark(path: String) async throws -> UUID? {
        let out = try await sh(locate + #"[ -z "$dir" ] || [ ! -e "$dir/\#(markName)" ] || cat "$dir/\#(markName)""#, path)
        return UUID(uuidString: out.trimmed)
    }

    /// The mark in the git dir a copy moved aside belongs to; nil — git's record of it is gone, or it was never whole.
    public func pendingMark(movedTo aside: String) async throws -> UUID? {
        let out = try await sh(#"""
        g=$(sed -n 's/^gitdir: //p' "$1/.git" 2>/dev/null); [ -n "$g" ] && cd "$1" && cd "$g" 2>/dev/null || exit 0
        [ ! -e \#(markName) ] || cat \#(markName)
        """#, aside)
        return UUID(uuidString: out.trimmed)
    }

    /// Done when there is none; throws when it is still there.
    public func clearPendingMark(path: String) async throws {
        _ = try await sh(locate + #"[ -z "$dir" ] || rm -f -- "$dir/\#(markName)" "$dir/\#(markName)"-*"#, path)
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
        git worktree remove "$x"
        """#, path, mark?.uuidString ?? "", unlock ? "unlock" : "")
    }

    /// Before `worktree add` at `path` for `branch`: git's records that would block it though their folder is deleted go — this
    /// path's own, and any that holds the branch. Nothing else goes (`worktree prune` takes every missing folder's), and never one
    /// of a removal (`keeping`), of a copy moved aside, or when the folder may only be out of reach: locked, or on a disk that is
    /// not mounted (its place then is not there, or an empty folder; `copies`, the folder set for copies, may be so). Returns the path of such a one.
    public func forgetDeleted(path: String, branch: String, copies: String? = nil, keeping: [UUID] = []) async throws -> String? {
        let out = try await sh(#"""
        real() (
          p=$1; rest=
          while [ ! -d "$p" ]; do rest=/$(basename "$p")$rest; p=$(dirname "$p"); done
          p=$(cd "$p" && pwd -P) || exit 1
          printf '%s%s' "${p%/}" "$rest"
        )
        gone() (
          if [ -e "$1" ] || [ -L "$1" ]; then exit 1; fi
          p=$(dirname "$1"); direct=1
          while [ ! -d "$p" ]; do [ ! -L "$p" ] || exit 1; direct=; p=$(dirname "$p"); done
          [ -r "$p" ] && p=$(cd "$p" && pwd -P) || exit 1
          case "$p" in /media/*/*) ;; /Volumes|/mnt|/media|/media/*|/run/media|/run/media/*) exit 1 ;; esac
          # In the project or its folder for copies, or next to the project: reachable for sure.
          case "$p" in "$near"|"$main"|"$main"/*|"$main.worktrees"|"$main.worktrees"/*) exit 0 ;; esac
          case "$(real "$1")" in "$copies"/*) exit 0 ;; esac
          [ -n "$direct" ] && [ -n "$(ls -A "$p")" ]
        )
        main=$(cd "$2" && pwd -P) && near=$(dirname "$main") && want=$(real "$1") && copies=$(real "${5:-$2}") || exit 1
        [ -n "$copies" ] || copies=$main  # set to /
        common=$(cd "$main" && d=$(git rev-parse --git-common-dir) && cd "$d" && pwd -P) && cd "$main" || exit 1
        for a in "$common"/worktrees/*; do
          [ -f "$a/gitdir" ] || continue
          g=$(cat "$a/gitdir"); g=${g%/.git}
          case "$g" in /*) ;; *) g=$(real "$a/$g") ;; esac
          own=
          if [ "$(real "$g")" = "$want" ] || { [ "$(basename "$g")" = "$(basename "$1")" ] && [ "$(dirname "$g")" -ef "$(dirname "$1")" ]; }; then own=1; fi
          [ -n "$own" ] || [ "$(cat "$a/HEAD")" = "ref: refs/heads/$3" ] || continue
          if [ -e "$g" ] || [ -L "$g" ]; then continue; fi
          id=$(cat "$a/\#(markName)" 2>/dev/null)
          case " $4 " in *" ${id:-none} "*) continue ;; esac
          if [ -z "$own" ]; then
            aside=; for k in "$g".*.hangar-kept-aside; do [ ! -e "$k/.git" ] || aside=1; done
            [ -z "$aside" ] || continue
          fi
          if [ -e "$a/locked" ] || ! gone "$g"; then printf '%s' "$g"; exit 0; fi
          git worktree remove "$g" || exit 1
        done
        """#, path, branch, keeping.map(\.uuidString).joined(separator: " "), copies ?? "")
        return out.isEmpty ? nil : out
    }

    /// The one step that lets a copy moved aside be deleted: git forgets it, and in the same command it gets the name `tombstone`.
    /// Cut short anywhere, the folder still has its old name and stays. Throws when git's record is not the one this removal
    /// marked, or something sits at `path` again.
    public func giveUp(path: String, aside: String, tombstone: String, mark: UUID, unlock: Bool) async throws {
        _ = try await sh(#"if [ -e "$1" ] || [ -L "$1" ]; then echo "$1 is in use again" >&2; exit 1; fi"# + "\n" + locate + #"""
        [ -n "$dir" ] && [ "$(cat "$dir/\#(markName)")" = "$3" ] && cd "$2" || exit 1
        if [ "$4" = unlock ] && [ -e "$dir/locked" ]; then git worktree unlock "$x" || exit 1; fi
        git worktree remove "$x" && mv -- "$5" "$6"
        """#, path, mark.uuidString, unlock ? "unlock" : "", aside, tombstone)
    }

    /// One hash of HEAD, the status letters (new caches left out), the index, the lock and the unfinished operation.
    public func copyFingerprint(path: String) async throws -> String {
        try await sh(locate + #"""
        [ -n "$dir" ] && cd "$x" || exit 1
        # Checked apart: a failure inside the pipe below would only hash as an empty answer.
        git status --porcelain >/dev/null && git ls-files -s >/dev/null || exit 1
        { git rev-parse --verify --quiet HEAD; git symbolic-ref --quiet HEAD
          git status --porcelain=v1 -z --untracked-files=all --ignore-submodules=untracked -- . \#(exceptCaches); git ls-files -s -z
          [ -e "$dir/locked" ] && { echo locked; cat "$dir/locked"; }
          for f in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do [ -e "$dir/$f" ] && echo "$f"; done
        } | git hash-object --stdin
        """#, path).trimmed
    }

    /// One file of the copy (its submodules and their git dirs included) changed, added, moved or deleted after the mark,
    /// caches left out, as `./path`, or something else for a change in a git dir; nil — none. Times go last and by change time,
    /// so an edit with its old date put back shows too. Folders don't count: a cache or `.DS_Store` made in one changes it as well.
    /// `movedTo`: the copy lies there now, looked at the same way, against the git state the look before the move left in the git dir.
    public func changedSinceMark(path: String, movedTo aside: String? = nil) async throws -> String? {
        let first = try await sh(locate + scanShell + #"""
        m=$dir/\#(markName)
        [ -n "$dir" ] && [ -e "$m" ] && [ -e "$dir/\#(listName)" ] || exit 1
        base=${3:-$x}
        [ -d "$base" ] || exit 1
        if [ -z "$3" ]; then gitstate > "$m-git" || exit 1
        else [ "$(gitstate)" = "$(cat "$m-git")" ] || { echo git; exit 0; }
        fi
        plan || exit 1
        look | LC_ALL=C sort -u > "$m-now" || exit 1
        { look "$m"; [ ! -d "$dir/modules" ] || find "$dir/modules" -cnewer "$m" -print || echo '!'; } > "$m-new"
        cat "$m-now" "$m-new" | grep -qx '!' && exit 1
        { cat "$m-new"; LC_ALL=C comm -3 "$m-now" "$dir/\#(listName)" | tr -d '\t'; } | head -n 1
        """#, path, aside ?? "").trimmed
        return first.isEmpty ? nil : first
    }

    private func sh(_ script: String, _ path: String, _ more: String...) async throws -> String {
        let r = try await runner.run(["sh", "-c", script, "sh", path, repo] + more, "/")
        guard r.status == 0 else { throw GitError(args: ["checking", path], status: r.status, stderr: r.stderr.trimmed) }
        return r.stdout
    }
}
