import Foundation
import Testing
@testable import Git

@Suite struct WorktreePlaceTests {
    private func real(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }

    private func place(_ t: TempRepo, _ path: String, _ branch: String) async throws -> WorktreePlace {
        worktreePlace(path: path, branch: branch, in: try await Git(repo: t.repo).worktrees()) { real($0) == real($1) }
    }

    @Test func parsesPorcelainWithPrunableAndDetached() {
        let out = """
        worktree /r
        HEAD 1111
        branch refs/heads/main

        worktree /r.worktrees/a
        HEAD 2222
        branch refs/heads/feat/a

        worktree /r.worktrees/gone
        HEAD 3333
        branch refs/heads/gone
        prunable gitdir file points to non-existent location

        worktree /r.worktrees/det
        HEAD 4444
        detached

        """
        #expect(parseWorktreeList(out) == [
            WorktreeEntry(path: "/r", branch: "main"),
            WorktreeEntry(path: "/r.worktrees/a", branch: "feat/a"),
            WorktreeEntry(path: "/r.worktrees/gone", branch: "gone", prunable: true),
            WorktreeEntry(path: "/r.worktrees/det", branch: nil),
        ])
    }

    @Test func placeRules() {
        let list = [WorktreeEntry(path: "/r", branch: "feat/x"),
                    WorktreeEntry(path: "/r.worktrees/x", branch: "feat/x"),
                    WorktreeEntry(path: "/r.worktrees/old", branch: "y", prunable: true)]
        #expect(worktreePlace(path: "/r.worktrees/x", branch: "other", in: list) == .inPlace)  // a switched branch is still in place
        #expect(worktreePlace(path: "/r/.claude/worktrees/x", branch: "feat/x", in: list) == .moved(to: "/r.worktrees/x"))
        // Prunable (folder deleted) is not in place; the main checkout is never the new place.
        #expect(worktreePlace(path: "/r.worktrees/old", branch: "y", in: list) == .missing)
        #expect(worktreePlace(path: "/gone", branch: "feat/x", in: [list[0]]) == .missing)
    }

    /// A remote path is compared as written, then resolved on the server: a symlinked stored path is in place, not moved.
    @Test func resolvedPathDecidesBeforeMoved() async {
        let list = [WorktreeEntry(path: "/srv/r", branch: "main"), WorktreeEntry(path: "/data/r.worktrees/x", branch: "x")]
        let place = await worktreePlace(path: "/home/u/r.worktrees/x", branch: "x", in: list) { p in
            p == "/home/u/r.worktrees/x" ? "/data/r.worktrees/x" : nil
        }
        #expect(place == .inPlace)
        // In place as written: no resolution at all.
        #expect(await worktreePlace(path: "/data/r.worktrees/x", branch: "x", in: list) { _ in Issue.record("resolved"); return nil } == .inPlace)
        #expect(await worktreePlace(path: "/gone", branch: "x", in: list) { _ in nil } == .moved(to: "/data/r.worktrees/x"))
    }

    @Test func movedOutOfMainRepoWhileOldFolderStays() async throws {
        let t = try TempRepo(); defer { t.cleanup() }
        let old = t.repo + "/.claude/worktrees/feat-x"
        try t.git("worktree", "add", "-q", "-b", "feat/x", old, "main", in: t.repo)
        #expect(try await place(t, old, "feat/x") == .inPlace)

        let new = t.worktrees + "/feat-x"
        try FileManager.default.createDirectory(atPath: t.worktrees, withIntermediateDirectories: true)
        try t.git("worktree", "move", old, new, in: t.repo)
        // The old folder still exists inside the main checkout (an agent left a file there): git there answers as the main checkout.
        try FileManager.default.createDirectory(atPath: old + "/.claude", withIntermediateDirectories: true)
        try "x".write(toFile: old + "/.claude/.cc-writes", atomically: true, encoding: .utf8)
        #expect(try t.git("rev-parse", "--show-toplevel", in: old) == real(t.repo))
        #expect(try await place(t, old, "feat/x") == .moved(to: real(new)))
        #expect(try await place(t, new, "feat/x") == .inPlace)
    }

    @Test func deletedFolderIsMissingOrMoved() async throws {
        let t = try TempRepo(); defer { t.cleanup() }
        let wt = t.worktrees + "/a"
        try t.git("worktree", "add", "-q", "-b", "a", wt, "main", in: t.repo)
        try FileManager.default.removeItem(atPath: wt)
        #expect(try await place(t, wt, "a") == .missing)
        // The branch is checked out again somewhere else: offered as the new place.
        try t.git("worktree", "prune", in: t.repo)
        let other = t.worktrees + "/b"
        try t.git("worktree", "add", "-q", other, "a", in: t.repo)
        #expect(try await place(t, wt, "a") == .moved(to: real(other)))
    }

    // MARK: Which copy it is (HD-207)

    private func found(_ t: TempRepo, _ path: String, _ branch: String, _ key: String?) async throws -> (place: WorktreePlace, certain: Bool) {
        let git = Git(repo: t.repo)
        return await copyPlace(path: path, branch: branch, key: key, in: try await git.worktrees(), copies: try await git.copyPlaces()) { [self] in real($0) }
    }

    /// A copy `worktree-1` and what it is known by.
    private func copy(_ t: TempRepo) async throws -> (path: String, key: String) {
        let path = t.worktrees + "/worktree-1"
        try t.git("worktree", "add", "-q", "-b", "worktree-1", path, "main", in: t.repo)
        let copies = try await Git(repo: t.repo).copyPlaces()
        #expect(copies.count == 1 && copies.values.first == real(path))
        return (path, try #require(copies.keys.first))
    }

    /// Agents do both in one turn: by the branch alone the copy is lost, by its record it is found.
    @Test(arguments: [(true, false), (false, true), (true, true)], [false, true]) func renamedCopyIsFound(_ what: (branch: Bool, folder: Bool), _ folderFirst: Bool) async throws {
        let t = try TempRepo(); defer { t.cleanup() }
        let (old, key) = try await copy(t), new = t.worktrees + "/map form"
        func branch(in dir: String) throws { if what.branch { try t.git("branch", "-m", "fix/map", in: dir) } }
        if !folderFirst { try branch(in: old) }
        if what.folder { try t.git("worktree", "move", old, new, in: t.repo) }
        if folderFirst { try branch(in: what.folder ? new : old) }
        let now = try await found(t, old, "worktree-1", key)
        #expect(now.certain && now.place == (what.folder ? .moved(to: real(new)) : .inPlace))
        let byName = try await place(t, old, "worktree-1")
        #expect(byName == (!what.folder ? .inPlace : what.branch ? .missing : .moved(to: real(new))))
    }

    /// A plain `mv` is no answer until git knows the new folder.
    @Test func movedByHandCountsOnceRepaired() async throws {
        let t = try TempRepo(); defer { t.cleanup() }
        let (old, key) = try await copy(t), new = t.worktrees + "/by-hand"
        try t.git("branch", "-m", "fix/map", in: old)
        try FileManager.default.moveItem(atPath: old, toPath: new)
        let between = try await found(t, old, "worktree-1", key)
        #expect(between.place == .missing && !between.certain)
        try t.git("worktree", "repair", in: new)
        let after = try await found(t, old, "worktree-1", key)
        #expect(after.place == .moved(to: real(new)) && after.certain)
    }

    /// git gives a new copy the deleted one's record name: it is another copy.
    @Test func reusedRecordNameIsAnotherCopy() async throws {
        let t = try TempRepo(); defer { t.cleanup() }
        let (old, key) = try await copy(t)
        try t.git("worktree", "remove", old, in: t.repo)
        let new = t.worktrees + "/elsewhere/worktree-1"
        try t.git("worktree", "add", "-q", "-b", "other", new, "main", in: t.repo)
        let copies = try await Git(repo: t.repo).copyPlaces()
        #expect(copies.count == 1 && copies.keys.first?.hasPrefix("worktree-1 ") == true && copies[key] == nil)
        #expect(try await found(t, old, "worktree-1", key).place == .missing)
        // Its old branch checked out there: only the name says so.
        try t.git("switch", "-q", "worktree-1", in: new)
        let named = try await found(t, old, "worktree-1", key)
        #expect(named.place == .moved(to: real(new)) && !named.certain)
    }

    /// Its own copy moved away and another made in its old folder: it follows its own.
    @Test func anotherCopyInTheOldFolder() async throws {
        let t = try TempRepo(); defer { t.cleanup() }
        let (old, key) = try await copy(t), new = t.worktrees + "/mine"
        try t.git("worktree", "move", old, new, in: t.repo)
        try t.git("worktree", "add", "-q", "-b", "second", old, "main", in: t.repo)
        let now = try await found(t, old, "worktree-1", key)
        #expect(now.place == .moved(to: real(new)) && now.certain)
    }

    /// Paths of git's record can be relative to it.
    @Test func relativeRecordsAreRead() async throws {
        let t = try TempRepo(); defer { t.cleanup() }
        let (path, key) = try await copy(t)
        try "../../../../../проект с пробелом.worktrees/worktree-1/.git\n".write(toFile: t.repo + "/.git/worktrees/worktree-1/gitdir", atomically: true, encoding: .utf8)
        try "gitdir: ../../проект с пробелом/repo/.git/worktrees/worktree-1\n".write(toFile: path + "/.git", atomically: true, encoding: .utf8)
        #expect(try await Git(repo: t.repo).copyPlaces() == [key: real(path)])
    }
}
