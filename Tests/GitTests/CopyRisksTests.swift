import Exec
import Foundation
import Testing
@testable import Git

/// Everything a copy holds that removing it would lose, and what changed in it since the removal was agreed to (HD-178).
@Suite struct CopyRisksTests {
    /// Linked worktree `<worktrees>/x` on branch x.
    private func make() throws -> (TempRepo, Git, String) {
        let t = try TempRepo(), wt = t.worktrees + "/x"
        try t.git("worktree", "add", "-q", "-b", "x", wt, "main", in: t.repo)
        return (t, Git(repo: t.repo), wt)
    }
    private func write(_ text: String, _ p: String) throws { try text.write(toFile: p, atomically: true, encoding: .utf8) }
    private func mkdir(_ p: String) throws { try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true) }

    @Test func nothingSpecialInAPlainCopy() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        try t.commit(file: "b.txt", on: "x", in: wt)  // on its branch: kept
        #expect(try await g.copyRisks(path: wt) == CopyRisks())
        #expect(try await g.copyRisks(path: t.root + "/nowhere/x") == CopyRisks())
    }

    @Test func lockAndLooseCommitAlsoWhenTheFolderIsGone() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        try t.git("checkout", "-q", "--detach", in: wt)
        #expect(try await g.copyRisks(path: wt).looseCommit == nil)  // main holds it
        try t.git("commit", "-q", "--allow-empty", "-m", "loose", in: wt)
        try t.git("worktree", "lock", "--reason", "on a usb disk", wt, in: t.repo)
        let sha = try t.git("rev-parse", "HEAD", in: wt).trimmed
        var expected = CopyRisks()
        expected.lock = "on a usb disk"
        expected.looseCommit = sha
        #expect(try await g.copyRisks(path: wt) == expected)
        try FileManager.default.removeItem(atPath: wt)
        #expect(try await g.copyRisks(path: wt) == expected)

        try await g.saveCommit(sha)
        try await g.saveCommit(sha)  // a second try: held now
        #expect(try t.git("rev-parse", Git.savedBranch(for: sha), in: t.repo).trimmed == sha)
        #expect(try await g.copyRisks(path: wt).looseCommit == nil)
    }

    @Test func unfinishedOperations() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        try t.git("bisect", "start", in: wt)
        #expect(try await g.copyRisks(path: wt).operation == "bisect")
        try t.git("bisect", "reset", in: wt)
        try write("theirs", t.repo + "/a.txt")
        try t.git("commit", "-qam", "theirs", in: t.repo)
        try write("ours", wt + "/a.txt")
        try t.git("commit", "-qam", "ours", in: wt)
        #expect(throws: (any Error).self) { try t.git("merge", "-q", "main", in: wt) }
        #expect(try await g.copyRisks(path: wt).operation == "merge")
        try t.git("merge", "--abort", in: wt)
        #expect(throws: (any Error).self) { try t.git("rebase", "-q", "main", in: wt) }
        #expect(try await g.copyRisks(path: wt).operation == "rebase")
    }

    /// A submodule's objects live in the copy's git dir: a stash and commits count, also after `deinit`.
    @Test func submoduleCommitsAndStash() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        let lib = t.root + "/lib"
        try t.git("init", "-q", "-b", "main", lib, in: t.root)
        try t.commit(file: "l.txt", on: "main", in: lib)
        try t.git("submodule", "--quiet", "add", lib, "libs/sub", in: wt)
        try t.git("commit", "-qm", "sub", in: wt)
        #expect(try await g.copyRisks(path: wt).submodules.isEmpty)
        let sub = wt + "/libs/sub"
        try write("stashed", sub + "/l.txt")
        try t.git("stash", "-q", in: sub)
        #expect(try await g.copyRisks(path: wt).submodules == ["libs/sub"])
        try t.git("submodule", "--quiet", "deinit", "-f", "libs/sub", in: wt)
        #expect(try await g.copyRisks(path: wt).submodules == ["libs/sub"])
        try t.git("submodule", "--quiet", "update", "--init", in: wt)
        try t.git("stash", "drop", "-q", in: sub)
        #expect(try await g.copyRisks(path: wt).submodules.isEmpty)
        try t.git("commit", "-q", "--allow-empty", "-m", "own", in: sub)
        let risks = try await g.copyRisks(path: wt)
        #expect(risks.submodules == ["libs/sub"] && risks.nested.isEmpty)
    }

    @Test func nestedCheckoutsWithWorkOfTheirOwn() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        try t.git("worktree", "add", "-q", "-b", "n", wt + "/.claude/worktrees/n", "main", in: t.repo)
        try t.git("clone", "-q", t.origin, wt + "/clone", in: t.root)
        try t.git("clone", "-q", t.origin, wt + "/node_modules/dep", in: t.root)
        try t.git("commit", "-q", "--allow-empty", "-m", "cache", in: wt + "/node_modules/dep")
        #expect(try await g.copyRisks(path: wt).nested.isEmpty)  // clean, and their commits live elsewhere
        try write("n", wt + "/.claude/worktrees/n/new.txt")
        try t.git("commit", "-q", "--allow-empty", "-m", "own", in: wt + "/clone")
        #expect(try await Set(g.copyRisks(path: wt).nested) == [".claude/worktrees/n", "clone"])
    }

    /// `git status` is silent about these. One git was told to skip and that is unchanged or absent is no loss.
    @Test func hiddenEdits() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        for f in ["skip me.txt", "assume.txt", "same.txt", "gone.txt"] { try t.commit(file: f, on: "x", in: wt) }
        try t.git("update-index", "--skip-worktree", "skip me.txt", "same.txt", "gone.txt", in: wt)
        try t.git("update-index", "--assume-unchanged", "assume.txt", in: wt)
        try FileManager.default.removeItem(atPath: wt + "/gone.txt")
        #expect(try await g.copyRisks(path: wt).hidden.isEmpty)
        try write("edit", wt + "/skip me.txt")
        try write("edit", wt + "/assume.txt")
        #expect(try await g.dirtyFingerprint(path: wt).isEmpty)
        #expect(try await Set(g.copyRisks(path: wt).hidden) == ["skip me.txt", "assume.txt"])
    }

    /// One nested repository no longer blanks the hashes of everything else.
    @Test func nestedRepositoryKeepsTheOtherHashes() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        try t.git("clone", "-q", t.origin, wt + "/clone", in: t.root)
        try write("one", wt + "/a.txt")
        let first = try await g.dirtyFingerprint(path: wt)
        try write("two", wt + "/a.txt")
        #expect(first["clone/"] != nil && first["a.txt"] != nil)
        #expect(try await g.dirtyFingerprint(path: wt)["a.txt"] != first["a.txt"])
    }

    @Test func mark() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        #expect(try await g.pendingMark(path: wt) == nil)
        try await g.clearPendingMark(path: wt)
        let id = UUID()
        try await g.markPending(id, path: wt)
        #expect(try await g.pendingMark(path: wt) == id)
        #expect(try await g.dirtyFingerprint(path: wt).isEmpty)  // in the git dir, not in the folder
        try await g.clearPendingMark(path: wt)
        #expect(try await g.pendingMark(path: wt) == nil)
        await #expect(throws: (any Error).self) { try await g.markPending(id, path: t.root + "/nowhere/x") }
        await #expect(throws: (any Error).self) { try await g.changedSinceMark(path: wt) }
    }

    @Test func fingerprintFollowsGitState() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        var seen = [try await g.copyFingerprint(path: wt)]
        #expect(try await g.copyFingerprint(path: wt) == seen[0])
        func step(_ what: String, _ change: () throws -> Void) async throws {
            try change()
            let now = try await g.copyFingerprint(path: wt)
            #expect(!seen.contains(now), "\(what)")
            seen.append(now)
        }
        try await step("new file") { try write("n", wt + "/n.txt") }
        try await step("staged") { try t.git("add", "n.txt", in: wt) }
        try await step("commit") { try t.git("commit", "-qm", "n", in: wt) }
        try await step("detached") { try t.git("checkout", "-q", "--detach", in: wt) }
        try await step("lock") { try t.git("worktree", "lock", wt, in: t.repo) }
        try await step("bisect") { try t.git("bisect", "start", in: wt) }
        await #expect(throws: (any Error).self) { try await g.copyFingerprint(path: t.root + "/nowhere/x") }
    }

    /// Every kind of change after the mark shows, reads and caches don't.
    @Test func changesSinceTheMark() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        let fm = FileManager.default
        for d in ["/node_modules", "/src", "/ign"] { try mkdir(wt + d) }
        for f in ["/.env", "/src/del", "/ign/deep"] { try write("1", wt + f) }
        try mkdir(t.root + "/out/d")
        try write("1", t.root + "/out/old"); try write("1", t.root + "/out/d/in")
        func fresh() async throws {
            try await Task.sleep(for: .milliseconds(20))
            try await g.markPending(UUID(), path: wt)
            try await Task.sleep(for: .milliseconds(20))
            #expect(try await g.changedSinceMark(path: wt) == nil)
        }
        try await fresh()
        _ = try Data(contentsOf: URL(fileURLWithPath: wt + "/.env"))
        try write("1", wt + "/node_modules/new.js")
        _ = try await g.copyFingerprint(path: wt)
        _ = try await g.copyRisks(path: wt)
        #expect(try await g.changedSinceMark(path: wt) == nil)

        let handle = try #require(FileHandle(forWritingAtPath: wt + "/.env"))  // in place, then its old date back
        try handle.write(contentsOf: Data("2".utf8)); try handle.close()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: wt + "/.env")
        #expect(try await g.changedSinceMark(path: wt)?.hasSuffix("/.env") == true)
        try await fresh()
        try write("2", wt + "/ign/deep")
        #expect(try await g.changedSinceMark(path: wt) != nil)
        try await fresh()
        try fm.moveItem(atPath: t.root + "/out/old", toPath: wt + "/src/old")
        #expect(try await g.changedSinceMark(path: wt) != nil)
        try await fresh()
        try fm.moveItem(atPath: t.root + "/out/d", toPath: wt + "/d")
        #expect(try await g.changedSinceMark(path: wt) != nil)
        try await fresh()
        try fm.removeItem(atPath: wt + "/src/del")
        #expect(try await g.changedSinceMark(path: wt) != nil)
    }

    /// Submodule `libs/sub` with a submodule `deep` of its own, both clean; their `.gitignore` names `.env` and `node_modules`.
    private func addSubmodules(_ t: TempRepo, _ wt: String) throws {
        for (name, inner) in [("deep", nil), ("lib", "deep")] as [(String, String?)] {
            let repo = t.root + "/" + name
            try t.git("init", "-q", "-b", "main", repo, in: t.root)
            try write(".env\nnode_modules/\n", repo + "/.gitignore")
            try write("1", repo + "/l.txt")
            if let inner { try t.git("submodule", "--quiet", "add", t.root + "/" + inner, inner, in: repo) }
            try t.git("add", "-A", in: repo)
            try t.git("commit", "-qm", "1", in: repo)
        }
        try t.git("submodule", "--quiet", "add", t.root + "/lib", "libs/sub", in: wt)
        try t.git("submodule", "--quiet", "update", "--init", "--recursive", in: wt)
        try t.git("commit", "-qm", "sub", in: wt)
    }

    /// `status --ignored` of the copy says nothing about these.
    @Test func ignoredAndHiddenFilesOfSubmodules() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        try addSubmodules(t, wt)
        #expect(try await g.copyRisks(path: wt) == CopyRisks())
        try write("S=1", wt + "/libs/sub/.env")
        try write("S=2", wt + "/libs/sub/deep/.env")
        #expect(try await g.ignoredFiles(path: wt).isEmpty)
        #expect(try await g.dirtyFingerprint(path: wt).isEmpty)
        #expect(try await Set(g.copyRisks(path: wt).ignoredInSubmodules) == ["libs/sub/.env", "libs/sub/deep/.env"])
        try t.git("update-index", "--skip-worktree", "l.txt", in: wt + "/libs/sub/deep")
        try write("edit", wt + "/libs/sub/deep/l.txt")
        #expect(try await g.copyRisks(path: wt).hidden == ["libs/sub/deep/l.txt"])
    }

    /// Files where a submodule is not set up: git shows nothing at all.
    @Test func submoduleGitCannotReadIsNamed() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        try addSubmodules(t, wt)
        try t.git("submodule", "--quiet", "deinit", "-f", "libs/sub", in: wt)
        #expect(try await g.copyRisks(path: wt).unchecked.isEmpty)
        try write("mine", wt + "/libs/sub/notes.txt")
        #expect(try await g.copyRisks(path: wt).unchecked == ["libs/sub"])
        try FileManager.default.removeItem(atPath: wt + "/libs/sub/notes.txt")
        try write("gitdir: /nowhere", wt + "/libs/sub/.git")
        #expect(try await g.copyRisks(path: wt).unchecked == ["libs/sub"])
    }

    /// Caches made anywhere are no change; a file that came, went or moved is, and is named.
    @Test func cachesMadeAfterTheMarkAreNoChange() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        try addSubmodules(t, wt)
        for d in ["/src/old", "/pkg/dist"] { try mkdir(wt + d) }
        for f in ["/src/del", "/src/old/f", "/pkg/dist/a.js"] { try write("1", wt + f) }
        try t.git("add", "-f", "pkg/dist/a.js", in: wt)
        try t.git("commit", "-qm", "built", in: wt)
        try write("2", wt + "/pkg/dist/a.js")  // changed already, agreed to
        func fresh() async throws {
            try await Task.sleep(for: .milliseconds(20))
            try await g.markPending(UUID(), path: wt)
            try await Task.sleep(for: .milliseconds(20))
            #expect(try await g.changedSinceMark(path: wt) == nil)
        }
        let real = try await Runner.local.run(["/bin/pwd", "-P"], wt).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try await fresh()
        let before = try await g.copyFingerprint(path: wt)
        for d in ["/src/__pycache__", "/node_modules/x", "/.claude/.cache", "/libs/sub/node_modules"] { try mkdir(wt + d) }
        for f in ["/.DS_Store", "/src/.DS_Store", "/src/__pycache__/a.pyc", "/.claude/.cache/x", "/libs/sub/node_modules/y"] { try write("1", wt + f) }
        #expect(try await g.changedSinceMark(path: wt) == nil)
        #expect(try await g.copyFingerprint(path: wt) == before)
        try write("3", wt + "/pkg/dist/a.js")  // the second edit of a changed tracked file
        #expect(try await g.changedSinceMark(path: wt) == real + "/pkg/dist/a.js")
        try await fresh()
        try write("work", wt + "/pkg/dist/new.ts")
        #expect(try await g.changedSinceMark(path: wt) == real + "/pkg/dist/new.ts")
        try await fresh()
        try FileManager.default.removeItem(atPath: wt + "/src/del")
        #expect(try await g.changedSinceMark(path: wt) == real + "/src/del")
        try await fresh()
        try FileManager.default.moveItem(atPath: wt + "/src/old", toPath: wt + "/src/new")
        #expect(try await g.changedSinceMark(path: wt)?.hasPrefix(real + "/src/") == true)
        try await fresh()
        try write("S", wt + "/libs/sub/deep/.env")
        #expect(try await g.changedSinceMark(path: wt) == real + "/libs/sub/deep/.env")
    }

    /// The record goes only for the removal that marked it.
    @Test func forgetAsksForItsOwnMark() async throws {
        let (t, g, wt) = try make(); defer { t.cleanup() }
        let id = UUID()
        try await g.markPending(id, path: wt)
        try FileManager.default.moveItem(atPath: wt, toPath: t.root + "/aside")
        try await g.forgetWorktree(path: wt, mark: UUID(), unlock: true)
        #expect(try await g.pendingMark(path: wt) == id)
        try await g.forgetWorktree(path: wt, mark: id, unlock: true)
        #expect(try await g.pendingMark(path: wt) == nil)
    }
}
