import Foundation
import Testing
@testable import Git
import TestSupport

/// The fetch before a new chat's copy can neither hang nor ask (HD-205), the user's own is git's; on real repositories; git's ssh is a fake one.
@Suite struct FetchTests {
    private func make(_ mode: String) throws -> (TempRepo, Git, GitSSH) {
        let t = try TempRepo()
        let ssh = try GitSSH(in: t.root, mode: mode)
        try t.git("config", "core.sshCommand", "'" + ssh.path + "'", in: t.repo)
        return (t, Git(repo: t.repo), ssh)
    }
    private func away(_ t: TempRepo) throws { try t.git("remote", "set-url", "origin", "ssh://git@dev/app.git", in: t.repo) }
    private func trouble(_ git: Git, within limit: Int) async throws -> FetchTrouble? {
        do { try await git.fetch(remote: "origin", within: limit) } catch let e as GitError { return e.fetchTrouble }
        return nil
    }
    private func leftovers(_ t: TempRepo) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: t.repo + "/.git").filter { $0.hasSuffix(".lock") || $0.contains("hangar-") }
    }

    @Test func aBoundedFetchBringsTheBranches() async throws {
        let (t, git, _) = try make("down"); defer { t.cleanup() }
        #expect(await git.baseFetched("origin/main", remote: "origin") == nil)  // cloned, never fetched
        let second = t.base + "/second"
        try t.git("clone", "-q", t.origin, second, in: t.base)
        try t.commit(file: "x.txt", on: "main", in: second)
        try t.git("push", "-q", "origin", "main", in: second)
        #expect(try await trouble(git, within: 30) == nil)
        #expect(try t.git("rev-parse", "origin/main", in: t.repo) == t.git("rev-parse", "main", in: second))
        let seen = try #require(await git.baseFetched("origin/main", remote: "origin"))
        #expect(abs(seen.timeIntervalSinceNow) < 120)
        #expect(await git.baseFetched("main", remote: "origin") == nil)
        #expect(try leftovers(t).isEmpty)
        // Pushed from here since: what the last fetch saw is not what is here now.
        try t.git("merge", "-q", "--ff-only", "origin/main", in: t.repo)
        try t.commit(file: "y.txt", on: "main")
        try t.git("push", "-q", "origin", "main", in: t.repo)
        #expect(await git.baseFetched("origin/main", remote: "origin") == nil)
    }

    /// No answer at all: stopped at the limit with everything git started; no lock stays, the former fetch is still known.
    @Test func aHangingFetchIsStopped() async throws {
        let (t, git, ssh) = try make("hang"); defer { t.cleanup() }
        try await git.fetch(remote: "origin")
        let before = try #require(await git.baseFetched("origin/main", remote: "origin"))
        try away(t)
        #expect(try await trouble(git, within: 1) == .slow)
        #expect(ssh.calls == 1)
        #expect(await waitUntil { ssh.running.isEmpty })
        #expect(await git.baseFetched("origin/main", remote: "origin") == before)
        #expect(try leftovers(t).isEmpty)
    }

    /// The caller left: git and its ssh go too.
    @Test func aCancelledFetchIsStopped() async throws {
        let (t, git, ssh) = try make("hang"); defer { t.cleanup() }
        try await git.fetch(remote: "origin")
        try away(t)
        let fetch = Task { try await git.fetch(remote: "origin", within: 600) }
        try #require(await waitUntil { ssh.running.count == 2 })
        fetch.cancel()
        await #expect(throws: CancellationError.self) { try await fetch.value }
        #expect(await waitUntil { ssh.running.isEmpty })
        #expect(await waitUntil { (try? self.leftovers(t).isEmpty) == true })
        #expect(await git.baseFetched("origin/main", remote: "origin") != nil)
    }

    /// Nobody can be asked: it ends at once and says what it was.
    @Test(arguments: [("refused", .refused), ("ask", .refused), ("unknown", .unknownHost), ("down", .unreachable)] as [(mode: String, why: FetchTrouble)])
    func theReasonIsTold(_ answer: (mode: String, why: FetchTrouble)) async throws {
        let (t, git, _) = try make(answer.mode); defer { t.cleanup() }
        try away(t)
        #expect(try await trouble(git, within: 30) == answer.why)
    }

    /// The button in «Git» and the sheet: git and ssh get the environment as it is, and may ask.
    @Test func theUsersOwnFetchMayAsk() async throws {
        let (t, git, ssh) = try make("env"); defer { t.cleanup() }
        try away(t)
        await #expect(throws: GitError.self) { try await git.fetch(remote: "origin") }
        let own = ProcessInfo.processInfo.environment
        #expect(ssh.asks == [own["SSH_ASKPASS"] ?? "", own["SSH_ASKPASS_REQUIRE"] ?? "", own["GIT_ASKPASS"] ?? ""])
        _ = try await trouble(git, within: 30)
        #expect(ssh.asks == ["false", "force", "false"])
    }

    @Test func otherReasons() async throws {
        let (t, git, _) = try make("down"); defer { t.cleanup() }
        try t.git("remote", "set-url", "origin", "git://127.0.0.1:1/app.git", in: t.repo)
        #expect(try await trouble(git, within: 30) == .unreachable)
        try t.git("remote", "set-url", "origin", "/nonexistent/x.git", in: t.repo)
        #expect(try await trouble(git, within: 30) == .other)
        for (text, why) in [("fatal: could not read Username for 'https://x': terminal prompts disabled", FetchTrouble.refused),
                            ("fatal: unable to access 'https://x/': The requested URL returned error: 403", .refused),
                            ("fatal: unable to access 'https://x/': Could not resolve host: x", .unreachable)] {
            #expect(GitError(args: [], status: 128, stderr: text).fetchTrouble == why)
        }
        #expect(GitError(args: [], status: 255, stderr: "").fetchTrouble == .unreachable)
    }
}
