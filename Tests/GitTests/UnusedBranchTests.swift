import Exec
import Foundation
import Testing
@testable import Git
import TestSupport

/// Which branch may go with its copy (HD-205), on real repositories.
@Suite struct UnusedBranchTests {
    /// `worktree-1` made from `origin/main` in a copy that is gone again.
    private func make() async throws -> (TempRepo, Git, String) {
        let t = try TempRepo(), git = Git(repo: t.repo)
        let commit = try await git.addWorktree(path: t.worktrees + "/worktree-1", newBranch: "worktree-1", base: "origin/main")
        #expect(try t.git("rev-parse", "origin/main", in: t.repo) == commit)
        try await git.removeWorktree(path: t.worktrees + "/worktree-1", force: false)
        return (t, git, commit)
    }

    @Test func anUntouchedOneGoesAndComesBack() async throws {
        let (t, git, commit) = try await make(); defer { t.cleanup() }
        try t.git("config", "branch.worktree-1.vscode-merge-base", "origin/main", in: t.repo)
        #expect(try await git.unusedBranch("worktree-1", madeAt: commit, base: "origin/main") == commit)
        try await git.deleteBranch("worktree-1", at: commit)
        #expect(try await !git.hasBranch("worktree-1"))
        #expect(try !t.git("config", "--list", in: t.repo).contains("worktree-1"))
        #expect(try await git.unusedBranch("worktree-1", madeAt: commit, base: "origin/main") == nil)
        #expect(try await git.recreateBranch("worktree-1", at: commit))
        #expect(try t.git("rev-parse", "worktree-1", in: t.repo) == commit)
        #expect(try await !git.recreateBranch("other", at: String(repeating: "1", count: 40)))
        await #expect(throws: GitError.self) { _ = try await git.recreateBranch("main", at: commit) }
    }

    /// Moved on with the base, nothing of its own.
    @Test func followingTheBaseIsNotWork() async throws {
        let (t, git, commit) = try await make(); defer { t.cleanup() }
        try t.commit(file: "b.txt", on: "main")
        try t.git("push", "-q", "origin", "main", in: t.repo)
        try t.git("branch", "-f", "--no-track", "worktree-1", "origin/main", in: t.repo)
        let tip = try t.git("rev-parse", "main", in: t.repo)
        #expect(try await git.unusedBranch("worktree-1", madeAt: commit, base: "origin/main") == tip)
    }

    enum Kept: CaseIterable { case commit, undoneCommit, lastHolder, checkedOut, inProject, rebase, upstream, description, tracked, onServer, base, symbolic }

    @Test(arguments: Kept.allCases) func itStays(why: Kept) async throws {
        let (t, git, made) = try await make(); defer { t.cleanup() }
        var base = "origin/main", commit = made
        switch why {
        case .commit: try t.commit(file: "w.txt", on: "worktree-1"); try t.git("checkout", "-q", "main", in: t.repo)
        case .undoneCommit:  // only its reflog has the commit
            try t.commit(file: "w.txt", on: "worktree-1")
            try t.git("reset", "-q", "--hard", "HEAD~1", in: t.repo)
            try t.git("checkout", "-q", "main", in: t.repo)
        case .lastHolder:  // made from a branch that is gone since
            try t.git("checkout", "-q", "-b", "dev", in: t.repo)
            try t.commit(file: "d.txt", on: "dev")
            try t.git("checkout", "-q", "main", in: t.repo)
            try t.git("branch", "-f", "worktree-1", "dev", in: t.repo)
            commit = try t.git("rev-parse", "dev", in: t.repo)
            try t.git("branch", "-D", "dev", in: t.repo)
        case .checkedOut: try t.git("worktree", "add", "-q", t.worktrees + "/other", "worktree-1", in: t.repo)
        case .inProject: try t.git("checkout", "-q", "worktree-1", in: t.repo)
        case .rebase:
            let admin = t.repo + "/.git/rebase-merge"
            try FileManager.default.createDirectory(atPath: admin, withIntermediateDirectories: true)
            try "refs/heads/worktree-1\n".write(toFile: admin + "/head-name", atomically: true, encoding: .utf8)
        case .upstream: try t.git("branch", "--set-upstream-to=origin/main", "worktree-1", in: t.repo)
        case .description: try t.git("config", "branch.worktree-1.description", "mine", in: t.repo)
        case .tracked:
            try t.git("branch", "--track", "child", "worktree-1", in: t.repo)
            #expect(try t.git("config", "branch.child.remote", in: t.repo) == ".")
        case .onServer: try t.git("push", "-q", "origin", "worktree-1", in: t.repo)
        case .base: base = "worktree-1"
        case .symbolic:
            try t.git("branch", "-D", "worktree-1", in: t.repo)
            try t.git("symbolic-ref", "refs/heads/worktree-1", "refs/heads/main", in: t.repo)
        }
        #expect(try await git.unusedBranch("worktree-1", madeAt: commit, base: base) == nil)
    }

    /// A commit made between the look and the deletion keeps the branch.
    @Test func theRaceIsWonByTheCommit() async throws {
        let (t, git, commit) = try await make(); defer { t.cleanup() }
        let tip = try #require(try await git.unusedBranch("worktree-1", madeAt: commit, base: "origin/main"))
        try t.commit(file: "w.txt", on: "worktree-1")
        try t.git("checkout", "-q", "main", in: t.repo)
        await #expect(throws: GitError.self) { try await git.deleteBranch("worktree-1", at: tip) }
        #expect(try t.git("ls-tree", "--name-only", "worktree-1", in: t.repo).contains("w.txt"))
    }

    @Test func noAnswerThrows() async throws {
        let lost = Git(repo: "/app", runner: Runner { _, _ in RunResult(status: 255, stdout: "", stderr: "lost") })
        await #expect(throws: GitError.self) { _ = try await lost.unusedBranch("worktree-1", madeAt: "1", base: "main") }
        await #expect(throws: GitError.self) { _ = try await lost.recreateBranch("worktree-1", at: "1") }
    }
}
