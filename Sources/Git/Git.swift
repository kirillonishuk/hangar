import Foundation
import Exec

public struct Branch: Equatable, Sendable {
    /// "origin/main" for remote branches, "main" for local ones.
    public var name: String
    public var isRemote: Bool
    public var lastCommit: Date

    public init(name: String, isRemote: Bool, lastCommit: Date) {
        self.name = name
        self.isRemote = isRemote
        self.lastCommit = lastCommit
    }
}

public struct GitError: Error, LocalizedError, Equatable, Sendable {
    public var args: [String]
    public var status: Int32
    /// Trimmed stderr of git.
    public var stderr: String

    public init(args: [String], status: Int32, stderr: String) { (self.args, self.status, self.stderr) = (args, status, stderr) }

    /// git's own message; falls back to the command line when stderr is empty.
    public var errorDescription: String? {
        stderr.isEmpty ? "git \(args.joined(separator: " ")) exited \(status)" : stderr
    }
}

/// Thin wrapper over the `git` CLI. Every command is an argv array run through `Runner` with cwd = `repo`;
/// output is parsed from machine-readable formats only.
public struct Git: Sendable {
    public let repo: String
    let runner: Runner
    /// A diff counting more lines than this is `.tooLarge` (not shown line by line).
    public static let diffMaxLines = 20_000

    public init(repo: String, runner: Runner = .local) {
        self.repo = repo
        self.runner = runner
    }

    // MARK: Probes (non-zero exit is an answer, not an error; read-only, so `--no-optional-locks` as in the inspector)

    /// Throws when git did not answer (the host is not connected, ssh dropped, the folder is gone): that is not "no repository".
    public func isRepository() async throws -> Bool { try await insideWorkTree().inside }

    /// 128 is git's own refusal, 127 — there is no git; anything else (ssh's 255, a failed `cd`) is no answer.
    private func insideWorkTree() async throws -> (inside: Bool, refusal: GitError?) {
        let args = ["--no-optional-locks", "rev-parse", "--is-inside-work-tree"]
        let r = try await runner.run(["git"] + args, repo)
        if r.status == 0 { return (r.stdout.trimmed == "true", nil) }
        let error = GitError(args: args, status: r.status, stderr: r.stderr.trimmed)
        guard r.status == 127 || r.status == 128 else { throw error }
        return (false, error)
    }

    /// `isRepository`, but a folder with a `.git` that git refuses (another owner, damaged) throws what git said: such a
    /// folder is not «not in git».
    public func isReadableRepository() async throws -> Bool {
        let answer = try await insideWorkTree()
        guard let refusal = answer.refusal else { return answer.inside }
        // 10: looked up to the root and there is none. Every other status is no answer.
        let find = #"d=$(pwd -P) || exit 2; while :; do { [ -e "$d/.git" ] || [ -L "$d/.git" ]; } && exit 0; [ -n "${d%/}" ] || exit 10; d=${d%/*}; done"#
        let r = try await runner.run(["sh", "-c", find], repo)
        switch r.status {
        case 10: return false
        case 0: throw refusal
        default: throw GitError(args: refusal.args, status: r.status, stderr: r.stderr.trimmed)
        }
    }

    public func hasCommits() async -> Bool { (try? await commitsExist()) ?? false }

    /// `hasCommits`, but throws when git did not answer.
    public func commitsExist() async throws -> Bool {
        // Without `--quiet` git itself says no with 128; 1 is then a server's failed `cd`.
        let args = ["--no-optional-locks", "rev-parse", "--verify", "HEAD"]
        let r = try await runner.run(["git"] + args, repo)
        guard r.status == 0 || r.status == 128 else { throw GitError(args: args, status: r.status, stderr: r.stderr.trimmed) }
        return r.status == 0
    }

    /// The output must be the name itself: `--branch` expands `@{-1}` and `@{-N}` to a previous branch.
    public func isValidBranchName(_ name: String) async -> Bool {
        let r = try? await runner.run(["git", "check-ref-format", "--branch", name], repo)
        return r?.status == 0 && r?.stdout.trimmed == name
    }

    // MARK: Branches

    /// nil = detached HEAD.
    public func currentBranch() async throws -> String? {
        try await probe(["symbolic-ref", "--quiet", "--short", "HEAD"])
    }

    /// origin/HEAD, else the first existing of origin/main, origin/master, main, master, else the current branch.
    /// nil when there are no commits.
    public func defaultBranch() async throws -> String? {
        guard await hasCommits() else { return nil }
        if let head = try await probe(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]),
           await refExists("refs/remotes/" + head) {
            return head
        }
        for candidate in ["origin/main", "origin/master", "main", "master"] {
            let ref = (candidate.hasPrefix("origin/") ? "refs/remotes/" : "refs/heads/") + candidate
            if await refExists(ref) { return candidate }
        }
        return try await currentBranch()
    }

    /// Remote branches first, then local; newest commit first within each group. Symbolic refs (origin/HEAD) are skipped.
    public func listBranches() async throws -> [Branch] {
        let out = try await exec([
            "for-each-ref", "--format=%(refname)%00%(symref)%00%(committerdate:unix)", "refs/remotes", "refs/heads",
        ])
        var branches: [Branch] = []
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[1].isEmpty, let ts = TimeInterval(parts[2]) else { continue }
            let ref = String(parts[0])
            let date = Date(timeIntervalSince1970: ts)
            if ref.hasPrefix("refs/remotes/") {
                branches.append(Branch(name: String(ref.dropFirst("refs/remotes/".count)), isRemote: true, lastCommit: date))
            } else if ref.hasPrefix("refs/heads/") {
                branches.append(Branch(name: String(ref.dropFirst("refs/heads/".count)), isRemote: false, lastCommit: date))
            }
        }
        return branches.sorted {
            if $0.isRemote != $1.isRemote { return $0.isRemote }
            return $0.lastCommit > $1.lastCommit
        }
    }

    public func deleteBranch(_ name: String) async throws {
        try await exec(["branch", "-d", "--", name])
    }

    // MARK: Remotes

    public func remotes() async throws -> [String] {
        try await exec(["remote"]).split(separator: "\n").map(String.init)
    }

    /// mtime of FETCH_HEAD in the common git dir (shared by worktrees); nil if never fetched or somebody's last fetch failed (empty file).
    public func lastFetch() async -> Date? {
        guard let dir = try? await exec(["rev-parse", "--git-common-dir"]).trimmed, !dir.isEmpty else { return nil }
        let base = dir.hasPrefix("/") ? dir : repo + "/" + dir
        // Through the runner (the repo may be on an ssh host). A failed fetch truncates FETCH_HEAD: empty is not a fetch.
        let r = try? await runner.run(["sh", "-c", #"[ -s "$1" ] && date -r "$1" +%s"#, "sh", base + "/FETCH_HEAD"], repo)
        guard let r, r.status == 0, let secs = TimeInterval(r.stdout.trimmed) else { return nil }
        return Date(timeIntervalSince1970: secs)
    }

    // MARK: Worktrees

    /// The branch first, on its own: `git branch` either creates it or refuses, so whose it is is never a guess (a
    /// refusal is a `GitError` with `args[0] == "branch"`). When the copy then fails, only what this call made is removed.
    /// `track`: the new branch follows `base` (a remote-only branch checked out as itself, HD-169); otherwise no upstream (HD-042).
    /// Returns the commit the branch starts from.
    @discardableResult
    public func addWorktree(path: String, newBranch: String, base: String, track: Bool = false) async throws -> String {
        let commit = try await exec(["rev-parse", "--verify", base + "^{commit}"]).trimmed
        try await exec(["branch", "--no-track", "--", newBranch, commit])
        do {
            // Apart from the creation: `--track` can make the branch, fail on the config and look like a refusal.
            if track { try await exec(["branch", "--set-upstream-to=" + base, newBranch]) }
            try await addWorktree(path: path, existingBranch: newBranch, undoing: true)
        } catch {
            // A commit made on it meanwhile keeps it; git itself refuses while something has it checked out.
            if (try? await exec(["rev-parse", "--verify", "--quiet", "refs/heads/" + newBranch]).trimmed) == commit {
                _ = try? await exec(["branch", "-D", "--", newBranch])
            }
            throw error
        }
        return commit
    }

    /// Checks out an existing branch: nothing is created but the copy. `undoing`: a failed add can still leave the copy (a
    /// `post-checkout` hook that failed), and it is then removed; restore (HD-057) keeps it, its next try finds it whole.
    public func addWorktree(path: String, existingBranch: String, undoing: Bool = false) async throws {
        let before = undoing ? Set(try await worktrees().map(\.path)) : []
        do { try await exec(["worktree", "add", "--", path, existingBranch]) } catch {
            // git lists real paths. Only a folder that is git's copy now, was not one before, and is on our branch.
            if undoing, let real = await resolvedPath(path), !before.contains(real),
               let now = try? await worktrees(), now.contains(where: { $0.path == real && $0.branch == existingBranch }) {
                _ = try? await exec(["worktree", "remove", "--force", "--", path])
            }
            throw error
        }
    }

    /// A git failure (not "no such branch") throws: restore must not offer dropping the worktree on a broken connection.
    public func hasBranch(_ name: String) async throws -> Bool {
        let args = ["--no-optional-locks", "rev-parse", "--verify", "--quiet", "refs/heads/" + name]
        let r = try await runner.run(["git"] + args, repo)
        if r.status == 0 { return true }
        if r.status == 1 { return false }
        throw GitError(args: args, status: r.status, stderr: r.stderr.trimmed)
    }

    public func removeWorktree(path: String, force: Bool) async throws {
        try await exec(["worktree", "remove"] + (force ? ["--force"] : []) + ["--", path])
    }

    /// Takes back a copy made a moment ago that nobody worked in. Without force: git keeps a folder with anything of its own in
    /// it, and then this throws. The branch goes by the same rules as later (`unusedBranch`).
    public func discardNewWorktree(path: String, branch: String, madeAt commit: String, base: String) async throws {
        try await removeWorktree(path: path, force: false)
        if let tip = try await unusedBranch(branch, madeAt: commit, base: base) { try await deleteBranch(branch, at: tip) }
    }

    /// Fixes the links between a worktree and the main repo (the worktree's `.git` file, the admin dir's `gitdir`).
    public func repairWorktree(path: String) async throws {
        try await exec(["worktree", "repair", "--", path])
    }

    /// Any `status --porcelain` output, untracked files included (`worktree remove` refuses those too).
    public func isDirty(path: String) async throws -> Bool {
        let r = try await runner.run(["git", "status", "--porcelain"], path)
        guard r.status == 0 else { throw GitError(args: ["status", "--porcelain"], status: r.status, stderr: r.stderr.trimmed) }
        return !r.stdout.trimmed.isEmpty
    }

    /// What `isDirty` sees, per path: `XY <blob hash of the file now>` (hash empty for a deleted path), untracked files
    /// one by one. Two equal results mean nothing uncommitted changed in between, also a further edit of a modified file
    /// (archive's «В архив всё равно» deletes only what the dialog saw, HD-154).
    /// A nested repository, a submodule or a link has no hash: git can't hash a folder, and one such path would fail the rest.
    public func dirtyFingerprint(path: String) async throws -> [String: String] {
        let args = ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"]
        let r = try await runner.run(["git"] + args, path)
        guard r.status == 0 else { throw GitError(args: args, status: r.status, stderr: r.stderr.trimmed) }
        var codes: [String: String] = [:]
        var fields = r.stdout.split(separator: "\0", omittingEmptySubsequences: true)[...]
        while let entry = fields.popFirst(), entry.count > 3 {
            let code = String(entry.prefix(2))
            codes[String(entry.dropFirst(3))] = code
            if code.contains("R") || code.contains("C") { _ = fields.popFirst() }  // the rename's source follows
        }
        let pick = #"for f; do [ -f "$f" ] && [ ! -L "$f" ] && printf '%s\0' "$f"; done; exit 0"#
        let files = codes.isEmpty ? "" : (try? await runner.run(["sh", "-c", pick, "sh"] + codes.keys.sorted(), path))?.stdout ?? ""
        let present = files.split(separator: "\0").map(String.init)
        var hashes: [String: String] = [:]
        if !present.isEmpty, let h = try? await runner.run(["git", "hash-object", "--"] + present, path), h.status == 0 {
            let lines = h.stdout.split(separator: "\n").map(String.init)
            if lines.count == present.count { hashes = Dictionary(uniqueKeysWithValues: zip(present, lines)) }
        }
        return codes.reduce(into: [:]) { $0[$1.key] = $1.value + " " + (hashes[$1.key] ?? "") }
    }

    /// Paths git ignores (`!!` entries of `status --porcelain --ignored`): `worktree remove` deletes them silently.
    public func ignoredFiles(path: String) async throws -> [String] {
        let args = ["--no-optional-locks", "status", "--porcelain", "--ignored"]
        let r = try await runner.run(["git"] + args, path)
        guard r.status == 0 else { throw GitError(args: args, status: r.status, stderr: r.stderr.trimmed) }
        return r.stdout.split(separator: "\n").filter { $0.hasPrefix("!! ") }.map { String($0.dropFirst(3)) }
    }

    // MARK: Helpers

    @discardableResult
    func exec(_ args: [String]) async throws -> String {
        let r = try await runner.run(["git"] + args, repo)
        guard r.status == 0 else { throw GitError(args: args, status: r.status, stderr: r.stderr.trimmed) }
        return r.stdout
    }

    /// Runs a "checking" command: exit 0 -> trimmed stdout, non-zero -> nil.
    func probe(_ args: [String]) async throws -> String? {
        let r = try await runner.run(["git", "--no-optional-locks"] + args, repo)
        guard r.status == 0 else { return nil }
        let s = r.stdout.trimmed
        return s.isEmpty ? nil : s
    }

    func refExists(_ ref: String) async -> Bool {
        let r = try? await runner.run(["git", "--no-optional-locks", "rev-parse", "--verify", "--quiet", ref], repo)
        return r?.status == 0
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
