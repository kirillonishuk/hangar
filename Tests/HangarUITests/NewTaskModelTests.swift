import Exec
import Foundation
import Git
import os
import Testing
@testable import HangarUI
import Workspace
import TestSupport

/// Real temp repositories (bare origin + clone); no mocked git output.
@MainActor @Suite struct NewTaskModelTests {
    private func model(_ t: TempRepo, path: String? = nil, worktreeByDefault: Bool = false, lastBase: String? = nil,
                       root: String? = nil) -> NewTaskModel {
        let dir = path ?? t.repo
        let project = Project(name: "p", location: .local(path: dir), lastBaseBranch: lastBase,
                              worktreeByDefault: worktreeByDefault, worktreeRoot: root)
        return NewTaskModel(project: project, git: Git(repo: dir), taskBranches: [])
    }

    // Fixtures run git synchronously: build them off the main actor so other suites' main-actor tasks keep running.
    private func repo() async throws -> TempRepo { try await TempRepo.offMain() }
    private func emptyRepo() async throws -> TempRepo { try await TempRepo.offMain { try TempRepo(emptyWithBranch: "main") } }

    /// Restarting the Mac asks about it (HD-194).
    @Test func typedTextCountsAsUnsaved() async throws {
        let m = model(try await repo())
        #expect(!m.hasTypedText)
        m.name = " \n"
        #expect(!m.hasTypedText)
        m.message = "fix it"
        #expect(m.hasTypedText)
        m.message = ""
        m.name = "login"
        #expect(m.hasTypedText)
    }

    private func copy(_ t: TempRepo, _ n: Int) -> TaskMode {
        .worktree(path: t.repo + ".worktrees/worktree-\(n)", branch: "worktree-\(n)", base: "origin/main")
    }

    private func wait(polls: Int = 3000, until condition: () -> Bool) async throws {
        try #require(await waitUntil(polls: polls, condition))
    }

    /// The branch is the next `worktree-N`, whatever the chat is called (HD-182); a typed one stays until cleared.
    @Test func branchIsTheNumberUntilEdited() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let m = model(t)
        await m.load()
        m.name = "Починить логин"
        #expect(m.branch == "worktree-1" && m.suggestedBranch == "worktree-1")
        // The field writing its unchanged text back (on focus) is not an edit.
        m.branch = m.branch
        #expect(m.branchIsSuggested)
        m.branch = "feat/login"
        m.name = "x"
        await m.refresh()
        #expect(m.branch == "feat/login" && !m.branchIsSuggested)
        m.branch = ""
        #expect(m.branchIsSuggested && m.suggestedBranch == "worktree-1")
    }

    /// Empty «Название» (decision HD-116): creatable; the chat is named by the message, else «Чат N»; the branch by neither.
    @Test func emptyNameNamesTheChatOnly() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        L10n.language = .ru
        defer { L10n.language = .system }
        let project = Project(name: "p", location: .local(path: t.repo), worktreeByDefault: true)
        let names = OSAllocatedUnfairLock(initialState: ["Чат 1"])
        let m = NewTaskModel(project: project, git: Git(repo: t.repo), taskBranches: [], chatNames: { names.withLock { $0 } })
        await m.load()
        #expect(m.head == .branch("main"))
        #expect(m.chatName == "Чат 2")
        #expect(m.canCreate == true)
        names.withLock { $0.append("Чат 2") }  // another window created one meanwhile
        #expect(m.chatName == "Чат 3")
        m.message = "Почини логин"
        #expect(m.chatName == "Почини логин")
        #expect(await m.create(skipFetch: false) == copy(t, 1))
    }

    @Test func defaultsFromProject() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        try await t.git("branch", "release", in: t.repo)
        try await t.pushBranch("release")
        let m = model(t, worktreeByDefault: true, lastBase: "origin/release")
        #expect(m.worktree == true)
        await m.load()
        #expect(m.availability == .ready)
        #expect(m.base == "origin/release")
        #expect(m.defaultBase == "origin/main")
    }

    @Test func staleLastBaseFallsBackToDefault() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let m = model(t, lastBase: "origin/gone")
        await m.load()
        #expect(m.base == "origin/main")
    }

    @Test func refreshFetchesNewRemoteBranches() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        try await t.git("branch", "only-remote", in: t.repo)
        try await t.pushBranch("only-remote")
        try await t.git("branch", "-r", "-d", "origin/only-remote", in: t.repo)
        let m = model(t)
        await m.load()
        #expect(m.fetch == .done)
        #expect(m.branches.contains { $0.name == "origin/only-remote" && $0.isRemote })
        #expect(m.lastFetch != nil)
    }

    /// «Создать чат» off says why next to it: the repository still loading, then no base branch.
    @Test func createBlockedSaysWhy() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let m = model(t)
        #expect(m.availability == .loading)
        #expect(m.createBlocked == nil)  // the project folder needs nothing
        m.worktree = true
        #expect(m.createBlocked == .loading)
        await m.load()
        #expect(m.createBlocked == nil && m.canCreate)
        m.base = nil
        #expect(m.createBlocked == .noBase && !m.canCreate)
    }

    /// An existing branch is taken as is (HD-169); one checked out in a folder (here the project's) is refused.
    @Test func branchValidation() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        try await t.git("branch", "fix", in: t.repo)
        let m = model(t, worktreeByDefault: true)
        await m.load()
        m.name = "n"
        m.branch = "fix"
        await m.validateBranch()
        #expect(m.copyBranch == .local("fix"))
        #expect(m.branchError == nil)
        m.branch = "main"
        await m.validateBranch()
        guard case .checkedOut("main", let folder) = m.copyBranch else { Issue.record("got \(m.copyBranch)"); return }
        #expect(m.branchError == L10n.branchCheckedOutAt("main", folder))
        #expect(m.canCreate == false)
        m.branch = "bad..x"
        await m.validateBranch()
        #expect(m.branchError == L10n.branchInvalid)
        m.branch = ""  // the suggested one again
        await m.validateBranch()
        #expect(m.branchError == nil)
        m.branch = "fresh"
        await m.validateBranch()
        #expect(m.branchError == nil)
        #expect(m.canCreate == true)
    }

    /// Each source takes its number on its own (HD-182): a local branch, a remote one, a branch under the name, a folder, a
    /// folder being deleted, a chat's copy (archived: neither folder nor branch is left) here, not one of another folder.
    @Test func takenNumbersAreSkipped() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        try await t.git("branch", "worktree-1", in: t.repo)
        try await t.git("branch", "worktree-2", in: t.repo)
        try await t.pushBranch("worktree-2")
        try await t.git("branch", "-D", "worktree-2", in: t.repo)                // remote only
        try await t.git("branch", "worktree-3/x", in: t.repo)
        for folder in ["worktree-4", "worktree-5.8f0c.hangar-removing"] {
            try FileManager.default.createDirectory(atPath: t.repo + ".worktrees/" + folder, withIntermediateDirectories: true)
        }
        let chats = [t.repo + ".worktrees/worktree-6", t.root + "/elsewhere/worktree-7"]
        let project = Project(name: "p", location: .local(path: t.repo), worktreeByDefault: true)
        let m = NewTaskModel(project: project, git: Git(repo: t.repo), taskBranches: [], copyPaths: { chats })
        await m.load()
        #expect(m.branch == "worktree-7")
        #expect(m.copyBranch == .new("worktree-7"))
        #expect(await m.create(skipFetch: false) == copy(t, 7))

        // A user-typed name that exists is that branch (HD-169); the folder still has the next number.
        let m2 = NewTaskModel(project: project, git: Git(repo: t.repo), taskBranches: [], copyPaths: { chats })
        await m2.load()
        m2.branch = "worktree-1"
        #expect(await m2.create(skipFetch: false) == .worktree(path: t.repo + ".worktrees/worktree-8", branch: "worktree-1", base: "origin/main"))
    }

    /// Copies deleted by hand stay registered in git, which refuses their paths: on another branch or on none, their numbers
    /// are taken, also when the whole folder is gone or the project's copies folder is written through a link.
    @Test(arguments: [false, true]) func registeredCopiesWithoutAFolderKeepTheirNumbers(linked: Bool) async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let folder = t.root + "/copies", root = linked ? t.root + "/link/copies" : folder
        if linked { try FileManager.default.createSymbolicLink(atPath: t.root + "/link", withDestinationPath: t.root) }
        try await t.git("worktree", "add", "-q", "-b", "feat/x", folder + "/worktree-1", "main", in: t.repo)
        try await t.git("worktree", "add", "-q", "--detach", folder + "/worktree-2", "main", in: t.repo)
        try await t.git("worktree", "add", "-q", "--detach", t.root + "/other/worktree-3", "main", in: t.repo)
        try FileManager.default.removeItem(atPath: folder)
        let project = Project(name: "p", location: .local(path: t.repo), worktreeByDefault: true, worktreeRoot: root)
        let m = NewTaskModel(project: project, git: Git(repo: t.repo), taskBranches: [])
        await m.load()
        #expect(m.branch == "worktree-3")
        #expect(await m.create(skipFetch: false) == .worktree(path: root + "/worktree-3", branch: "worktree-3", base: "origin/main"))
        // Nothing was pruned to get there.
        #expect(try await Git(repo: t.repo).worktrees().filter(\.prunable).count == 2)
    }

    /// Taken after the sheet opened: the number is counted again before the copy is made.
    @Test func numberIsRecountedBeforeCreate() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let m = model(t, worktreeByDefault: true)
        await m.load()
        #expect(m.branch == "worktree-1")
        try await t.git("branch", "worktree-1", in: t.repo)
        #expect(await m.create(skipFetch: false) == copy(t, 2))
    }

    /// `racing` makes the branch right before our `git branch`, as another program could; `every`: each time.
    private func racing(_ t: TempRepo, every: Bool, tries: OSAllocatedUnfairLock<Int>) -> Git {
        Git(repo: t.repo, runner: Runner(isLocal: true) { args, cwd in
            if args.starts(with: ["git", "branch", "--no-track"]) {
                let n = tries.withLock { $0 += 1; return $0 }
                if every || n == 1 { _ = try await Runner.local.run(["git", "branch", args[4]], cwd) }
            }
            return try await Runner.local.run(args, cwd)
        })
    }

    @Test func numberTakenInTheLastMomentGivesTheNext() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let project = Project(name: "p", location: .local(path: t.repo), worktreeByDefault: true)
        let tries = OSAllocatedUnfairLock(initialState: 0)
        let m = NewTaskModel(project: project, git: racing(t, every: false, tries: tries), taskBranches: [])
        await m.load()
        #expect(await m.create(skipFetch: false) == copy(t, 2))
        #expect(try await t.git("branch", "--list", "worktree-1", in: t.repo) != "")  // theirs

        tries.withLock { $0 = 0 }
        let m2 = NewTaskModel(project: project, git: racing(t, every: true, tries: tries), taskBranches: [])
        await m2.load()
        #expect(await m2.create(skipFetch: false) == nil)
        #expect(m2.createError != nil && tries.withLock { $0 } == 5)

        // A typed branch is never replaced.
        tries.withLock { $0 = 0 }
        let m3 = NewTaskModel(project: project, git: racing(t, every: true, tries: tries), taskBranches: [])
        await m3.load()
        m3.branch = "mine"
        #expect(await m3.create(skipFetch: false) == nil)
        #expect(m3.createError != nil && tries.withLock { $0 } == 1)
    }

    /// A failing `post-checkout` hook: its error is shown, nothing is left and no other number is tried.
    @Test func failedCopyIsNotRetried() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        try t.failingPostCheckoutHook()
        let m = model(t, worktreeByDefault: true)
        await m.load()
        #expect(await m.create(skipFetch: false) == nil)
        #expect(m.createError?.contains("hook says no") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: t.repo + ".worktrees").isEmpty)
        #expect(try await t.git("branch", "--list", "worktree-*", in: t.repo).isEmpty)
        #expect(!m.creating)
    }

    /// Two repositories with one copies folder, created at once through one queue: different numbers, both whole.
    @Test func sharedCopiesFolderAtOnce() async throws {
        let a = try await repo(), b = try await repo()
        defer { a.cleanup(); b.cleanup() }
        let root = a.root + "/shared", queue = CopyQueue()
        func model(_ t: TempRepo) async -> NewTaskModel {
            let m = NewTaskModel(project: Project(name: "p", location: .local(path: t.repo), worktreeByDefault: true, worktreeRoot: root),
                                 git: Git(repo: t.repo), taskBranches: [], copyQueue: queue)
            await m.load()
            return m
        }
        let models = [await model(a), await model(b), await model(a)]
        #expect(models.allSatisfy { $0.branch == "worktree-1" })
        async let one = models[0].create(skipFetch: false)
        async let two = models[1].create(skipFetch: false)
        async let three = models[2].create(skipFetch: false)
        let made = await [one, two, three]
        let paths = made.compactMap { mode -> String? in if case .worktree(let path, _, _)? = mode { path } else { nil } }
        #expect(Set(paths) == Set((1...3).map { root + "/worktree-\($0)" }))
        #expect(paths.allSatisfy { FileManager.default.fileExists(atPath: $0 + "/a.txt") })
    }

    /// A colleague's branch only on the remote: the copy gets a local branch of that name tracking it (HD-169).
    @Test func remoteOnlyBranchGetsTrackingCopy() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        try await t.git("checkout", "-q", "-b", "JS-14914", in: t.repo)
        try await t.commit(file: "c.txt", on: "JS-14914")
        try await t.pushBranch("JS-14914")
        try await t.git("checkout", "-q", "main", in: t.repo)
        try await t.git("branch", "-q", "-D", "JS-14914", in: t.repo)
        let m = model(t, worktreeByDefault: true)
        await m.load()
        m.name = "Dubai"
        m.pickBranch("origin/JS-14914")
        #expect(m.branch == "JS-14914")
        #expect(m.copyBranch == .remote(local: "JS-14914", upstream: "origin/JS-14914"))
        let path = t.repo + ".worktrees/worktree-1"
        #expect(await m.create(skipFetch: false) == .worktree(path: path, branch: "JS-14914", base: "origin/main"))
        #expect(m.createError == nil && m.branchError == nil)
        #expect(FileManager.default.fileExists(atPath: path + "/c.txt"))
        let upstream = try await t.git("rev-parse", "--abbrev-ref", "JS-14914@{upstream}", in: t.repo)
        #expect(upstream.trimmingCharacters(in: .whitespacesAndNewlines) == "origin/JS-14914")
    }

    /// A branch another chat's copy has open: named with that chat, and no git call.
    @Test func branchOpenInAChatIsRefused() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        try await t.git("worktree", "add", "-q", "-b", "busy", t.repo + ".worktrees/busy", "main", in: t.repo)
        let project = Project(name: "p", location: .local(path: t.repo), worktreeByDefault: true)
        let m = NewTaskModel(project: project, git: Git(repo: t.repo), taskBranches: [],
                             branchHolder: { $1.hasSuffix(".worktrees/busy") ? L10n.branchCheckedOutInChat($0, "Чужой чат") : nil })
        await m.load()
        m.name = "n"
        m.pickBranch("busy")
        await m.validateBranch()
        #expect(m.branchError == L10n.branchCheckedOutInChat("busy", "Чужой чат"))
        #expect(await m.create(skipFetch: false) == nil)
    }

    /// A host that isn't connected is «not connected», not «not a repository».
    @Test func offlineHostIsNotNotARepository() async {
        let project = Project(name: "p", location: .ssh(host: "dev", path: "/srv/app"), worktreeByDefault: true)
        let git = Git(repo: "/srv/app", runner: Runner { _, _ in throw RemoteHostError.notConnected("dev") })
        let m = NewTaskModel(project: project, git: git, taskBranches: [])
        await m.load()
        #expect(m.availability == .hostOffline("dev"))
        #expect(!m.worktree)
    }

    @Test func createMakesWorktreeFromBase() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let m = model(t, worktreeByDefault: true)
        await m.load()
        m.name = "Починить логин"
        let path = t.repo + ".worktrees/worktree-1"
        #expect(await m.create(skipFetch: false) == .worktree(path: path, branch: "worktree-1", base: "origin/main"))
        #expect(FileManager.default.fileExists(atPath: path + "/a.txt"))
        #expect(m.fetch == .done)
        #expect(m.creating == false)
    }

    @Test func worktreeRootIsUsed() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let root = t.root + "/wt root"
        let m = model(t, worktreeByDefault: true, root: root)
        await m.load()
        m.name = "a b"
        #expect(await m.create(skipFetch: false) == .worktree(path: root + "/worktree-1", branch: "worktree-1", base: "origin/main"))
        #expect(FileManager.default.fileExists(atPath: root + "/worktree-1/a.txt"))
    }

    @Test func fetchFailureBlocksUntilSkip() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        try await t.git("remote", "set-url", "origin", "/nonexistent", in: t.repo)
        let m = model(t, worktreeByDefault: true)
        await m.load()
        m.name = "task"
        #expect(await m.create(skipFetch: false) == nil)
        guard case .failed(let stderr) = m.fetch else { Issue.record("expected .failed, got \(m.fetch)"); return }
        #expect(!stderr.isEmpty)
        let path = t.repo + ".worktrees/worktree-1"
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(await m.create(skipFetch: true) == .worktree(path: path, branch: "worktree-1", base: "origin/main"))
        #expect(FileManager.default.fileExists(atPath: path))
    }

    /// Someone's folder appears at the path in the last moment: untouched, no other number tried, the sheet stays usable.
    @Test func foreignFolderKeepsSheetOpen() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let path = t.repo + ".worktrees/worktree-1"
        let git = Git(repo: t.repo, runner: Runner(isLocal: true) { args, cwd in
            if args.starts(with: ["git", "worktree", "add"]) {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                try "x".write(toFile: path + "/keep.txt", atomically: true, encoding: .utf8)
            }
            return try await Runner.local.run(args, cwd)
        })
        let m = NewTaskModel(project: Project(name: "p", location: .local(path: t.repo), worktreeByDefault: true), git: git, taskBranches: [])
        await m.load()
        #expect(await m.create(skipFetch: false) == nil)
        #expect(m.createError?.isEmpty == false)
        #expect(FileManager.default.fileExists(atPath: path + "/keep.txt"))
        #expect(try await t.git("branch", "--list", "worktree-*", in: t.repo).isEmpty)  // the failed add left no branch
        #expect(!m.creating && m.canCreate)
    }

    @Test func noRemoteSkipsFetch() async throws {
        let t = try await emptyRepo()
        defer { t.cleanup() }
        try await t.commit(file: "a.txt", on: "main")
        let m = model(t, worktreeByDefault: true)
        await m.load()
        #expect(m.fetch == .noRemote)
        #expect(m.base == "main")
        m.name = "t"
        #expect(await m.create(skipFetch: false) == .worktree(path: t.repo + ".worktrees/worktree-1", branch: "worktree-1", base: "main"))
    }

    @Test func emptyRepoDisablesWorktree() async throws {
        let t = try await emptyRepo()
        defer { t.cleanup() }
        let m = model(t, worktreeByDefault: true)
        await m.load()
        #expect(m.availability == .noCommits)
        // The switch shows off (and disabled): the remembered «worktree» can't block creating.
        #expect(m.worktree == false)
        m.name = "t"
        #expect(m.canCreate == true)
        #expect(await m.create(skipFetch: false) == .mainFolder)
    }

    @Test func nonRepositoryHidesWorktree() async throws {
        let dir = NSTemporaryDirectory() + "hangar-plain-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let project = Project(name: "p", location: .local(path: dir), worktreeByDefault: true)
        let m = NewTaskModel(project: project, git: Git(repo: dir), taskBranches: [])
        await m.load()
        #expect(m.availability == .notRepository)
        m.name = "t"
        #expect(m.canCreate == true)
        #expect(await m.create(skipFetch: false) == .mainFolder)
    }

    /// The probe answers before the sheet opens: a plain folder's sheet never starts with the copy chosen (HD-122).
    @Test func probedPlainFolderStartsWithoutCopy() async throws {
        let dir = NSTemporaryDirectory() + "hangar-plain-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let known = await NewTaskModel.probe(Git(repo: dir))
        #expect(known == NewTaskModel.Probe(availability: .notRepository))
        let project = Project(name: "p", location: .local(path: dir), worktreeByDefault: true)
        let m = NewTaskModel(project: project, git: Git(repo: dir), taskBranches: [], known: known)
        #expect(m.availability == .notRepository && !m.worktree)
        await m.load()
        #expect(m.availability == .notRepository && !m.worktree)

        let t = try await repo()
        defer { t.cleanup() }
        let ready = await NewTaskModel.probe(Git(repo: t.repo))
        #expect(ready == NewTaskModel.Probe(availability: .ready, head: .branch("main")))
        let r = NewTaskModel(project: Project(name: "r", location: .local(path: t.repo), worktreeByDefault: true),
                             git: Git(repo: t.repo), taskBranches: [], known: ready)
        #expect(r.availability == .loading && r.worktree && r.head == .branch("main"))
        // A remote project's remembered answer is shown but doesn't turn the copy off: `load` decides.
        let cached = NewTaskModel(project: project, git: Git(repo: dir), taskBranches: [],
                                  known: NewTaskModel.Probe(availability: .notRepository, cached: true))
        #expect(cached.availability == .notRepository && cached.worktree)
        await cached.load()
        #expect(!cached.worktree)
    }

    @Test func cancelStopsHangingFetch() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        // A remote that never answers (the helper just sleeps).
        try await t.git("config", "protocol.ext.allow", "always", in: t.repo)
        try await t.git("remote", "set-url", "origin", "ext::sleep 120", in: t.repo)
        let m = model(t, worktreeByDefault: true)
        let loading = Task { await m.load() }
        // Long deadlines: under a full parallel run load() and create's first awaits wait for busy git spawns.
        try await wait(polls: 4500) { m.fetch == .running }
        #expect(m.fetch == .running)
        await m.refresh()  // no-op while running
        #expect(m.fetch == .running)
        m.name = "t"
        let creating = Task { await m.create(skipFetch: false) }
        try await wait(polls: 4500) { m.creating }
        let clock = SuspendingClock(), started = clock.now
        m.cancelFetch()
        #expect(m.fetch == .cancelled)
        await loading.value
        #expect(await creating.value == nil)
        #expect(clock.now - started < .seconds(60))  // well under the helper's 120 s
        #expect(m.fetch == .cancelled)

        // While creating: ↻ starts no fetch, and edits made during create's awaits don't change what is created.
        let skipping = Task { await m.create(skipFetch: true) }
        await Task.yield()  // runs create up to its first git await
        #expect(m.creating)
        m.branch = "edited"
        await m.refresh()
        #expect(m.fetch == .cancelled)
        #expect(await skipping.value == .worktree(path: t.repo + ".worktrees/worktree-1", branch: "worktree-1", base: "origin/main"))
    }

    @Test func staleBranchValidationIsDropped() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let m = model(t)
        await m.load()
        m.branch = "main"  // exists: its (slower, git-backed) validation says so
        let first = Task { await m.validateBranch() }
        await Task.yield()  // runs it up to its first git await
        m.branch = ""
        await m.validateBranch()  // answers at once: the suggested branch
        await first.value
        #expect(m.branchError == nil)
    }

    @Test func clearingBranchClearsItsError() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let m = model(t)
        await m.load()
        m.branch = "main"
        await m.validateBranch()
        #expect(m.branchError != nil)
        m.branch = ""
        #expect(m.branchIsSuggested)
        #expect(m.branchError == nil)
    }

    @Test func loadCancelledBeforeFetchLeavesFetchIdle() async throws {
        let t = try await repo()
        defer { t.cleanup() }
        let m = model(t)
        let loading = Task { await m.load() }
        loading.cancel()
        await loading.value
        #expect(m.fetch == .idle)
    }

    @Test func createTaskRemembersChoice() throws {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/tmp/p")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-create-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(),
                           configURL: dir.appendingPathComponent("c.toml"))
        app.createTask(projectId: p, name: "t", firstMessage: "",
                       mode: .worktree(path: "/tmp/p.worktrees/t", branch: "t", base: "origin/dev"))
        let project = try #require(app.project(p))
        #expect(project.worktreeByDefault == true)
        #expect(project.lastBaseBranch == "origin/dev")
        let task = try #require(app.state.tasks.first)
        #expect(app.state.selectedTaskId == task.id)
        #expect(task.tabs.first?.root.leaves.first?.cwd == "/tmp/p.worktrees/t")
        #expect(app.taskBranches(p) == ["t"])

        app.createTask(projectId: p, name: "u", firstMessage: "", mode: .mainFolder)
        #expect(app.project(p)?.worktreeByDefault == false)
        #expect(app.project(p)?.lastBaseBranch == "origin/dev")
    }

    @Test func newStringsAreLocalized() {
        defer { L10n.language = .system }
        L10n.language = .ru
        #expect(L10n.branchExists("fix") == "Ветка «fix» уже существует")
        #expect(L10n.createWithoutFetch == "Создать без fetch")
        #expect(L10n.existingBranchTracksHelp("origin/x") == "Копия на этой ветке; git push и git pull агента — в origin/x")
        L10n.language = .en
        #expect(L10n.branchExists("fix") == "Branch “fix” already exists")
        #expect(L10n.noCommits == "the repository has no commits")
    }
}
