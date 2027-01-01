import AppKit
import ControlServer
import Exec
import Foundation
import Git
import Testing
@testable import HangarUI
import Workspace
import TestSupport

/// Git, inspector, worktrees and deletion of remote projects (HD-047), on the RemoteHostsTests harness (fake ssh only).
/// The project's path `<root>/mac/app` is a real repo on this Mac (a decoy); the fake ssh maps it to the "server"
/// repo `<root>/server/app`. Anything that reads the Mac's copy shows the decoy's data, anything that writes it
/// changes the decoy's snapshot.
@MainActor @Suite struct RemoteGitTests {
    typealias Harness = RemoteHostsTests.Harness

    struct Setup {
        let mac: String, server: String
        let project: UUID, task: UUID
    }

    nonisolated private static func git(_ args: [String], in dir: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-c", "commit.gpgsign=false", "-c", "user.name=T", "-c", "user.email=t@example.com"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw NSError(domain: "git \(args)", code: Int(p.terminationStatus)) }
    }

    /// Server: `main` with a.txt + .gitignore (`.env`), branch `old`; a.txt modified, new.txt untracked.
    /// Mac decoy: another repo at the project path, plus `app.worktrees/worktree-1` and `app.worktrees/old` folders.
    private func setUp(_ h: Harness, connect: Bool = true) async throws -> Setup {
        let mac = h.root + "/mac/app", server = h.root + "/server/app"
        try await RemoteHostsTests.offMain {
            let fm = FileManager.default
            for d in [mac, server, mac + ".worktrees/worktree-1", mac + ".worktrees/old"] {
                try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
            }
            try Self.git(["init", "-q", "-b", "main"], in: mac)
            try "decoy".write(toFile: mac + "/local.txt", atomically: true, encoding: .utf8)
            try Self.git(["add", "."], in: mac)
            try Self.git(["commit", "-q", "-m", "decoy"], in: mac)
            try Self.git(["init", "-q", "-b", "main"], in: server)
            try "one\n".write(toFile: server + "/a.txt", atomically: true, encoding: .utf8)
            try ".env\n".write(toFile: server + "/.gitignore", atomically: true, encoding: .utf8)
            try Self.git(["add", "."], in: server)
            try Self.git(["commit", "-q", "-m", "init"], in: server)
            try Self.git(["branch", "old"], in: server)
            try "one\ntwo\n".write(toFile: server + "/a.txt", atomically: true, encoding: .utf8)
            try "new\n".write(toFile: server + "/new.txt", atomically: true, encoding: .utf8)
            // The fake ssh maps the Mac path to the server one in every argument (the remote command line included).
            let inner = h.ssh + "-inner"
            try fm.moveItem(atPath: h.ssh, toPath: inner)
            // `<root>` from `$0` (see `writeScript`): `<root>/mac/app` → `<root>/server/app`.
            let wrapper = """
            #!/bin/sh
            R=${0%/*}
            for a; do shift; set -- "$@" "$(printf '%s' "$a" | sed "s#$R/mac/app#$R/server/app#g")"; done
            exec "$0-inner" "$@"
            """
            try writeScript(wrapper, to: h.ssh)
        }
        var project = UUID(), task = UUID()
        h.app.perform { s in
            project = s.addRemoteProject(name: "app", host: "dev", path: mac)
            task = s.addTask(projectId: project, name: "app")
        }
        if connect { #expect(await h.remote.connect("dev") == .connected) }
        return Setup(mac: mac, server: server, project: project, task: task)
    }

    /// Every file and folder under the decoy with its mtime and size.
    nonisolated private static func snapshot(_ dir: String) -> [String: String] {
        var out: [String: String] = [:]
        let fm = FileManager.default
        for rel in (fm.subpaths(atPath: dir) ?? []) + [""] {
            let a = (try? fm.attributesOfItem(atPath: dir + "/" + rel)) ?? [:]
            out[rel] = "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) \(a[.size] ?? 0)"
        }
        return out
    }

    private func gitCalls(_ h: Harness) -> Int {
        FakeSSH.calls(h.log).filter { ($0.last ?? "").contains(" git ") }.count
    }

    private func log(_ h: Harness) -> String { FakeSSH.calls(h.log).compactMap(\.last).joined(separator: "\n") }

    private func watch(_ h: Harness, select task: UUID) -> (InspectorWatch, NSWindow) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let watch = InspectorWatch(app: h.app, window: window)
        watch.windowVisible = { true }
        h.app.perform { $0.inspectorVisible = true }
        h.app.select(taskId: task)
        watch.update()
        return (watch, window)
    }

    private func settle(_ h: Harness) async {
        while let t = h.app.inspector.loading { await t.value }
    }

    @Test func inspectorLoadsOverSSH() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let before = Self.snapshot(h.root + "/mac")
        let (watch, _) = watch(h, select: s.task)
        await settle(h)
        let m = h.app.inspector
        #expect(m.isGit)
        #expect(m.error == nil)
        #expect(visibleRows(m.tree, expanded: m.expanded).map(\.id).sorted() == [".gitignore", "a.txt", "new.txt"])
        #expect(m.changes?.files.map(\.path).sorted() == ["a.txt", "new.txt"])
        m.loadDiff(path: "a.txt")
        await settle(h)
        guard case .loaded(.text(let hunks, _, _)) = m.diff else { Issue.record("diff \(m.diff)"); return }
        #expect(!hunks.isEmpty)
        #expect(log(h).contains(" status"))
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(watch.watcher == nil)
        #expect(Self.snapshot(h.root + "/mac") == before)
    }

    @Test func remoteRefreshTriggers() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let leaf = UUID()
        h.app.perform { st in
            let i = st.tasks.firstIndex { $0.id == s.task }!
            st.tasks[i].tabs = [Tab(title: "", root: .leaf(Leaf(id: leaf, kind: .claude, cwd: s.mac)), focusedLeafId: leaf)]
        }
        let (watch, window) = watch(h, select: s.task)
        await settle(h)
        var n = gitCalls(h)
        #expect(n > 0)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await settle(h)
        #expect(gitCalls(h) > n)
        n = gitCalls(h)
        h.app.onLeafDone?(leaf)
        await settle(h)
        #expect(gitCalls(h) > n)
        n = gitCalls(h)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(gitCalls(h) == n)
        #expect(watch.watcher == nil)
    }

    /// Branch switching on the server (HD-114): its HEAD, refused with changes, done once clean; the decoy is untouched.
    @Test func remoteBranchSwitch() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let before = Self.snapshot(h.root + "/mac")
        let task = h.app.state.tasks.first { $0.id == s.task }!
        h.app.selectedHead(task)
        await h.app.branchModel.idle()
        #expect(h.app.head(of: task) == .branch("main"))
        let choices = try await h.app.branchChoices(of: task)
        #expect(choices.uncommitted == 2)
        #expect(Set(choices.local.map(\.name)) == ["main", "old"])
        let old = Branch(name: "old", isRemote: false, lastCommit: .now)
        #expect(await h.app.switchBranch(of: task, to: old) == h.app.branchMessage(.dirty(files: 2), projectId: s.project))
        try await RemoteHostsTests.offMain {
            try Self.git(["checkout", "-q", "--", "a.txt"], in: s.server)
            try FileManager.default.removeItem(atPath: s.server + "/new.txt")
        }
        #expect(await h.app.switchBranch(of: task, to: old) == nil)
        await h.app.branchModel.idle()
        #expect(h.app.head(of: task) == .branch("old"))
        #expect(await h.app.createBranch(of: task, name: "fix/x", from: "main") == nil)
        await h.app.branchModel.idle()
        #expect(h.app.head(of: task) == .branch("fix/x"))
        #expect(Self.snapshot(h.root + "/mac") == before)
    }

    /// Window focus: one HEAD load for the selected chat (shared by its folder's twin) and the worktree
    /// list of the selected project (HD-134, HD-185); none for the others, all throttled; nothing with a lost host.
    @Test func remoteHeadsOnFocus() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        var twin = UUID()
        h.app.perform { s2 in
            twin = s2.addTask(projectId: s.project, name: "twin")
            _ = s2.addRemoteProject(name: "open", host: "dev", path: h.root + "/mac/open")
            let shut = s2.addRemoteProject(name: "shut", host: "dev", path: h.root + "/mac/shut")
            s2.hideTab(shut)
        }
        let chats = h.app.state.tasks.filter { $0.projectId == s.project }
        for c in chats { h.app.selectedHead(c) }
        await h.app.branchModel.idle()
        #expect(h.app.head(of: chats.first { $0.id == twin }!) == .branch("main"))
        h.app.perform { $0.select(taskId: s.task) }
        await h.app.worktreeChecksIdle()
        let t0 = Date()
        func calls(_ kind: String, in path: String? = nil) -> Int {
            FakeSSH.calls(h.log).compactMap(\.last).filter { line in
                line.contains(" git ") && line.contains(kind) && path.map { line.contains(" \($0) git ") } ?? true
            }.count
        }
        func lists() -> [Int] {
            [h.root + "/server/app", h.root + "/mac/open", h.root + "/mac/shut"].map { calls("worktree list", in: $0) }
        }
        func focus(_ seconds: TimeInterval) async {
            h.app.refreshHeadsOnFocus(now: t0.addingTimeInterval(seconds))
            await h.app.branchModel.idle()
            await h.app.worktreeChecksIdle()
        }
        var l = lists(), heads = calls("symbolic-ref")
        await focus(0)
        #expect(calls("symbolic-ref") == heads + 1)  // one folder, one `symbolic-ref`
        #expect(lists() == [l[0] + 1, l[1], l[2]])  // the selected project only
        var n = gitCalls(h)
        await focus(1)
        #expect(gitCalls(h) == n)
        h.app.perform { $0.select(taskId: nil) }
        l = lists(); heads = calls("symbolic-ref")
        await focus(10)
        #expect(calls("symbolic-ref") == heads)
        #expect(lists() == [l[0] + 1, l[1], l[2]])  // its tab is still selected, without a chat
        h.app.perform { $0.select(taskId: s.task) }
        h.app.remote.disconnect("dev")
        n = gitCalls(h)
        await focus(20)
        #expect(gitCalls(h) == n)
    }

    @Test func remoteWorktreeCreate() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let before = Self.snapshot(h.root + "/mac")
        let project = h.app.project(s.project)!
        let model = NewTaskModel(project: project, git: h.app.git(for: project), taskBranches: [])
        await model.load()
        #expect(model.availability == .ready)
        #expect(model.base == "main")
        model.worktree = true
        model.name = "Fix login"
        // The decoy's `app.worktrees/worktree-1` exists on this Mac only: the server's number is free.
        #expect(model.branch == "worktree-1")
        #expect(log(h).contains("ls -1A"))
        let mode = await model.create(skipFetch: false)
        #expect(mode == .worktree(path: s.mac + ".worktrees/worktree-1", branch: "worktree-1", base: "main"))
        #expect(FileManager.default.fileExists(atPath: s.server + ".worktrees/worktree-1/a.txt"))
        // The server's own folders and the chats there count, this Mac's chats don't.
        try FileManager.default.createDirectory(atPath: s.server + ".worktrees/worktree-2", withIntermediateDirectories: true)
        h.app.perform { st in
            _ = st.addTask(projectId: s.project, name: "c", mode: .worktree(path: s.mac + ".worktrees/worktree-3", branch: "gone", base: "main"))
            let here = st.addProject(name: "here", path: s.mac)
            _ = st.addTask(projectId: here, name: "d", mode: .worktree(path: s.mac + ".worktrees/worktree-4", branch: "gone", base: "main"))
        }
        let next = NewTaskModel(project: project, git: h.app.git(for: project), taskBranches: [], copyPaths: { h.app.copyPaths(host: "dev") })
        await next.load()
        #expect(next.branch == "worktree-4")
        #expect(log(h).contains(" worktree add "))
        #expect(log(h).contains("date -r"))
        #expect(Self.snapshot(h.root + "/mac") == before)
    }

    private final class Calls {
        var confirms: [String] = [], errors: [String] = []
    }

    private func deletion(_ h: Harness, _ s: Setup, branch: String, answer: Bool) -> (UUID, Calls, ActionContext) {
        let path = s.mac + ".worktrees/" + branch
        var id = UUID()
        h.app.perform { st in
            id = st.addTask(projectId: s.project, name: branch, mode: .worktree(path: path, branch: branch, base: "main"))
            st.archiveTask(id: id)
        }
        let calls = Calls()
        var ctx = ActionContext(app: h.app)
        ctx.confirm = { m, _, _, then in calls.confirms.append(m); if answer { then() } }
        ctx.showError = { calls.errors.append($0 + ": " + $1) }
        return (id, calls, ctx)
    }

    /// A copy on the server with an ignored `.env`, its open chat, and nothing waiting by itself.
    private func remoteCopy(_ h: Harness, _ s: Setup) async throws -> (UUID, String) {
        h.app.removalTimer = { _, _ in }
        let copy = s.server + ".worktrees/old"
        try await RemoteHostsTests.offMain {
            try Self.git(["worktree", "add", "-q", copy, "old"], in: s.server)
            try "SECRET=1".write(toFile: copy + "/.env", atomically: true, encoding: .utf8)
        }
        var id = UUID()
        h.app.perform { id = $0.addTask(projectId: s.project, name: "old", mode: .worktree(path: s.mac + ".worktrees/old", branch: "old", base: "main")) }
        return (id, copy)
    }

    /// The connection drops while the chat is being archived: it is open again and its copy untouched.
    @Test func connectionLostDuringArchive() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let (id, copy) = try await remoteCopy(h, s)
        var cut = false
        h.app.didChange = {
            if !cut, h.app.state.tasks.contains(where: { $0.id == id && $0.archived }) { cut = true; try? h.flag("fail", "refused") }
        }
        guard case .failed = await h.app.archiveRemovingWorktree(id, force: true) else { Issue.record("archived"); return }
        #expect(cut && h.app.state.tasks.contains { $0.id == id && !$0.archived } && h.app.state.pendingRemovals.isEmpty)
        #expect(try String(contentsOfFile: copy + "/.env", encoding: .utf8) == "SECRET=1")
    }

    /// The connection drops around the move: nothing is reported or lost, the next connect finishes the job.
    @Test(arguments: [false, true]) func connectionLostDuringTheMove(moved: Bool) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let (id, copy) = try await remoteCopy(h, s)
        #expect(await h.app.archiveRemovingWorktree(id, force: true) == .archived(worktreeRemoved: true))
        let r = try #require(h.app.state.pendingRemovals.first)
        // The answer to the rename never arrives; `moved`: the server had done it.
        let inner = h.ssh + "-inner", real = h.ssh + "-real"
        try FileManager.default.moveItem(atPath: inner, toPath: real)
        try writeScript("""
        #!/bin/sh
        R=${0%/*}
        case "$*" in *"mv --"*)
          \(moved ? #""$R/ssh-wrapper-real" "$@""# : ":")
          echo refused > "$R/fake/fail"; exit 255 ;;
        esac
        exec "$R/ssh-wrapper-real" "$@"
        """, to: inner)
        #expect(await !h.app.runRemoval(r.id))
        #expect(FileManager.default.fileExists(atPath: (moved ? r.movedAside : copy) + "/.env"))
        #expect(h.app.state.pendingRemovals.first?.stage == .removing && h.app.state.pendingRemovals.first?.keptReason == nil)
        #expect(h.app.worktreeRemovals.visible.isEmpty)
        try FileManager.default.removeItem(atPath: inner)
        try FileManager.default.moveItem(atPath: real, toPath: inner)
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        h.remote.disconnect("dev")
        #expect(await h.remote.connect("dev") == .connected)
        h.app.resumeRemovals(host: "dev")
        #expect(await waitUntil { h.app.state.pendingRemovals.isEmpty })
        #expect(!FileManager.default.fileExists(atPath: copy) && !FileManager.default.fileExists(atPath: r.movedAside))
    }

    /// The server drops during the last look, and the chat is asked back meanwhile: the next connect returns the folder.
    @Test func askedBackWhileTheServerIsAway() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let (id, copy) = try await remoteCopy(h, s)
        #expect(await h.app.archiveRemovingWorktree(id, force: true) == .archived(worktreeRemoved: true))
        let r = try #require(h.app.state.pendingRemovals.first)
        h.app.perform { $0.pendingRemovals[0].stage = .removing }
        try FileManager.default.moveItem(atPath: copy, toPath: r.movedAside)
        try h.flag("fail", "refused")
        guard case .failed = await h.app.restoreFromArchive(id) else { Issue.record("restored"); return }
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        h.remote.disconnect("dev")
        #expect(await h.remote.connect("dev") == .connected)
        h.app.resumeRemovals(host: "dev")
        #expect(await waitUntil { FileManager.default.fileExists(atPath: copy) || h.app.state.pendingRemovals.isEmpty })
        #expect(await waitUntil { h.app.state.pendingRemovals.first?.stage == .waiting })
        #expect(h.app.state.pendingRemovals.first?.keptReason == .restoreFailed)
        #expect(await h.app.restoreFromArchive(id) == .restored)
        #expect(FileManager.default.fileExists(atPath: copy + "/.env"))
    }

    /// The connection drops at the step that gives a folder up; `done`: the server had done it. Returns what mends it.
    private func cutAtTheEnd(_ h: Harness, done: Bool) throws -> () throws -> Void {
        let inner = h.ssh + "-inner", real = h.ssh + "-real"
        try FileManager.default.moveItem(atPath: inner, toPath: real)
        try writeScript("""
        #!/bin/sh
        R=${0%/*}
        case "$*" in *"worktree remove"*)
          \(done ? #""$R/ssh-wrapper-real" "$@""# : ":")
          echo refused > "$R/fake/fail"; exit 255 ;;
        esac
        exec "$R/ssh-wrapper-real" "$@"
        """, to: inner)
        return {
            try FileManager.default.removeItem(atPath: inner)
            try FileManager.default.moveItem(atPath: real, toPath: inner)
            try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
            h.remote.disconnect("dev")
        }
    }

    /// The server drops after the last look, before git forgets the copy; the chat is asked back meanwhile, in vain. The next
    /// connect returns the folder and stops there.
    @Test func askedBackBetweenTheLastLookAndTheEnd() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let (id, copy) = try await remoteCopy(h, s)
        #expect(await h.app.archiveRemovingWorktree(id, force: true) == .archived(worktreeRemoved: true))
        let r = try #require(h.app.state.pendingRemovals.first)
        let mend = try cutAtTheEnd(h, done: false)
        #expect(await !h.app.runRemoval(r.id))
        #expect(FileManager.default.fileExists(atPath: r.movedAside + "/.env"))
        guard case .failed = await h.app.restoreFromArchive(id) else { Issue.record("restored"); return }
        try mend()
        #expect(await h.remote.connect("dev") == .connected)
        h.app.resumeRemovals(host: "dev")
        #expect(await waitUntil { h.app.state.pendingRemovals.first?.stage != .removing && !FileManager.default.fileExists(atPath: r.movedAside) })
        #expect(h.app.state.pendingRemovals.first?.keptReason == .restoreFailed)
        #expect(FileManager.default.fileExists(atPath: copy + "/.env"))
        #expect(await h.app.restoreFromArchive(id) == .restored)
    }

    /// A real removal whose last answer is lost: only now the folder has the name that is deleted. Asked back, it is too late;
    /// the next connect finishes.
    @Test func connectionLostDuringTheDeletion() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let (id, copy) = try await remoteCopy(h, s)
        #expect(await h.app.archiveRemovingWorktree(id, force: true) == .archived(worktreeRemoved: true))
        let r = try #require(h.app.state.pendingRemovals.first)
        let mend = try cutAtTheEnd(h, done: true)
        #expect(await !h.app.runRemoval(r.id))
        #expect(FileManager.default.fileExists(atPath: r.tombstone + "/.env") && !FileManager.default.fileExists(atPath: r.movedAside))
        #expect(h.app.state.pendingRemovals.first?.keptReason == nil && h.app.worktreeRemovals.visible.isEmpty)
        guard case .failed = await h.app.restoreFromArchive(id) else { Issue.record("restored"); return }
        try mend()
        #expect(await h.remote.connect("dev") == .connected)
        #expect(await h.app.restoreFromArchive(id) == .restoredTooLate(branch: "old"))
        #expect(await waitUntil { h.app.state.pendingRemovals.isEmpty && !FileManager.default.fileExists(atPath: r.tombstone) })
        #expect(FileManager.default.fileExists(atPath: copy + "/a.txt"))
    }

    @Test func remoteDeleteChecksServer() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        let before = Self.snapshot(h.root + "/mac")
        // `old` has a folder on this Mac, none on the server: the server's answer counts (prune, branch -d).
        let (gone, calls, ctx) = deletion(h, s, branch: "old", answer: true)
        await deleteTaskPermanently(gone, alsoWorktree: true, ctx: ctx)
        #expect(await waitUntil { !h.app.state.tasks.contains { $0.id == gone } })
        #expect(await waitUntil { log(h).contains(" branch -d ") })
        #expect(calls.confirms.isEmpty)
        #expect(log(h).contains("git worktree remove "))
        #expect(Self.snapshot(h.root + "/mac") == before)

        // A server worktree holding only an ignored .env: asked first; declined keeps everything.
        try await RemoteHostsTests.offMain {
            try Self.git(["worktree", "add", "-q", "-b", "keep", s.server + ".worktrees/keep", "main"], in: s.server)
            try "SECRET=1".write(toFile: s.server + ".worktrees/keep/.env", atomically: true, encoding: .utf8)
        }
        let (keep, kept, no) = deletion(h, s, branch: "keep", answer: false)
        await deleteTaskPermanently(keep, alsoWorktree: true, ctx: no)
        #expect(await waitUntil { kept.confirms.count == 1 })
        #expect(kept.confirms == [L10n.deleteRiskTitle("keep")])
        #expect(FileManager.default.fileExists(atPath: s.server + ".worktrees/keep/.env"))
        #expect(h.app.state.tasks.contains { $0.id == keep })

        h.app.perform { $0.deleteTask(id: keep) }
        let (again, yes, ok) = deletion(h, s, branch: "keep", answer: true)
        await deleteTaskPermanently(again, alsoWorktree: true, ctx: ok)
        #expect(await waitUntil { !h.app.state.tasks.contains { $0.id == again } })
        #expect(yes.confirms == [L10n.deleteRiskTitle("keep")])
        #expect(!FileManager.default.fileExists(atPath: s.server + ".worktrees/keep"))
    }

    /// A copy on a server is known by its git record too: renamed and moved there, the chat follows (HD-207).
    @Test func remoteCopyIsFollowed() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        try await RemoteHostsTests.offMain { try Self.git(["worktree", "add", "-q", "-b", "wip", s.server + ".worktrees/wip", "main"], in: s.server) }
        var id = UUID()
        h.app.perform { st in id = st.addTask(projectId: s.project, name: "wip", mode: .worktree(path: s.mac + ".worktrees/wip", branch: "wip", base: "main")) }
        func chat() -> HangarTask? { h.app.state.tasks.first { $0.id == id } }
        h.app.recheckWorktree(of: id)
        await h.app.worktreeChecksIdle()
        #expect(chat()?.copyKey != nil && h.app.worktreePlaces[id] == .inPlace)
        try await RemoteHostsTests.offMain {
            try Self.git(["branch", "-m", "fix/map"], in: s.server + ".worktrees/wip")
            try Self.git(["worktree", "move", s.server + ".worktrees/wip", s.server + ".worktrees/map"], in: s.server)
        }
        h.app.recheckWorktree(of: id)
        await h.app.worktreeChecksIdle()
        #expect(chat()?.branch == "fix/map" && h.app.worktreePlaces[id] == .inPlace)
        #expect(h.app.path(of: .task(id)) == realPath(s.server + ".worktrees/map"))
    }

    /// Archive on a host: the tab's tmux session is killed (awaited) before the server's worktree is checked the last time; its .env
    /// is a copy of the main folder's (`cmp` on the server), so nothing is asked; removed with the branch kept;
    /// restore re-creates the worktree there. The Mac's decoy is never touched.
    @Test func remoteArchiveRemovesServerWorktree() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        try await RemoteHostsTests.offMain {
            try Self.git(["worktree", "add", "-q", "-b", "wip", s.server + ".worktrees/wip", "main"], in: s.server)
            try "SECRET=1".write(toFile: s.server + ".worktrees/wip/.env", atomically: true, encoding: .utf8)
            try "SECRET=1".write(toFile: s.server + "/.env", atomically: true, encoding: .utf8)
        }
        let before = Self.snapshot(h.root + "/mac")
        var id = UUID(), leaf = UUID()
        h.app.perform { st in
            id = st.addTask(projectId: s.project, name: "wip", mode: .worktree(path: s.mac + ".worktrees/wip", branch: "wip", base: "main"))
            _ = st.addTab(taskId: id, kind: .shell)
            leaf = st.tasks.first { $0.id == id }!.tabs[0].root.leaves[0].id
        }
        let calls = Calls()
        var ctx = ActionContext(app: h.app)
        ctx.confirm = { m, _, _, then in calls.confirms.append(m); then() }
        ctx.showError = { calls.errors.append($0 + ": " + $1) }
        Action.archive.perform(.task(id), ctx)
        #expect(await waitUntil { h.app.state.tasks.first { $0.id == id }?.archived == true })
        #expect(await waitUntil { !h.app.state.pendingRemovals.isEmpty })
        // The folder waits on the server; with the host away at its time it waits for the connection (HD-178).
        #expect(FileManager.default.fileExists(atPath: s.server + ".worktrees/wip/.env"))
        h.remote.disconnect("dev")
        #expect(await !h.app.runRemoval(h.app.state.pendingRemovals[0].id))
        #expect(h.app.state.pendingRemovals.first?.keptReason == nil && FileManager.default.fileExists(atPath: s.server + ".worktrees/wip/.env"))
        h.app.perform { $0.pendingRemovals[0].deadline = .distantPast }
        h.app.scheduledRemovals = []  // its timer has fired by then
        #expect(await h.remote.connect("dev") == .connected)
        #expect(await waitUntil { !FileManager.default.fileExists(atPath: s.server + ".worktrees/wip") && h.app.state.pendingRemovals.isEmpty })
        #expect(calls.confirms.isEmpty && calls.errors.isEmpty)
        #expect(await waitUntil { log(h).contains("kill-session") && log(h).contains("hangar-\(leaf.uuidString.lowercased())") })
        let lines = FakeSSH.calls(h.log).compactMap(\.last)
        let kill = try #require(lines.firstIndex { $0.contains("kill-session") })
        // Asked-about check first, with nothing stopped (HD-154); the deciding one after the kill.
        let status = try #require(lines.lastIndex { $0.contains("status --porcelain") })
        #expect(lines.firstIndex { $0.contains("status --porcelain") }! < kill)
        #expect(kill < status)  // stopped first, then checked
        #expect(try String(contentsOfFile: h.log, encoding: .utf8).contains("cmp -s"))
        #expect(FileManager.default.fileExists(atPath: s.server + "/.git/refs/heads/wip"))

        Action.restore.perform(.task(id), ctx)
        #expect(await waitUntil { h.app.state.tasks.first { $0.id == id }?.archived == false })
        #expect(FileManager.default.fileExists(atPath: s.server + ".worktrees/wip/a.txt"))
        #expect(calls.errors.isEmpty)
        #expect(Self.snapshot(h.root + "/mac") == before)
    }

    /// Host down: archive is refused ("not connected"), nothing is archived half-way.
    @Test func remoteArchiveOfflineRefused() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h, connect: false)
        var id = UUID()
        h.app.perform { st in
            id = st.addTask(projectId: s.project, name: "old", mode: .worktree(path: s.mac + ".worktrees/old", branch: "old", base: "main"))
        }
        let calls = Calls()
        var ctx = ActionContext(app: h.app)
        ctx.confirm = { m, _, _, then in calls.confirms.append(m); then() }
        ctx.showError = { calls.errors.append($0 + ": " + $1) }
        Action.archive.perform(.task(id), ctx)
        #expect(await waitUntil { calls.errors.count == 1 })
        #expect(calls.errors.first?.contains("not connected") == true)
        #expect(h.app.state.tasks.first { $0.id == id }?.archived == false)
        #expect(calls.confirms.isEmpty)
    }

    @Test func disconnectedIsCalm() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h, connect: false)
        // Deleting with the host down: refused (the server's worktree can't be checked), the task stays.
        let (id, calls, ctx) = deletion(h, s, branch: "old", answer: true)
        await deleteTaskPermanently(id, alsoWorktree: true, ctx: ctx)
        #expect(await waitUntil { calls.errors.count == 1 })
        #expect(h.app.state.tasks.contains { $0.id == id })
        #expect(calls.confirms.isEmpty)

        // The inspector: one calm notice, no git error, nothing run.
        let (_, _) = watch(h, select: s.task)
        await settle(h)
        #expect(h.app.inspector.offline)
        #expect(h.app.inspector.error == nil)
        #expect(!h.app.inspector.remoteNoGit)
        #expect(gitCalls(h) == 0)
        // Back online: the notice's load runs again.
        #expect(await h.remote.connect("dev") == .connected)
        #expect(await waitUntil { !h.app.inspector.offline && h.app.inspector.changes != nil })
    }

    /// The host coming back reloads the offline inspector only while it is shown (a hidden one loads when shown).
    @Test func hiddenInspectorNotReloadedOnConnect() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h, connect: false)
        let (_, _) = watch(h, select: s.task)
        await settle(h)
        #expect(h.app.inspector.offline)
        h.app.perform { $0.inspectorVisible = false }
        // The selected chat's HEAD (`symbolic-ref`, HD-114) does reload on connect: the branch button is always shown.
        let inspectorGit = { FakeSSH.calls(h.log).compactMap(\.last).filter { $0.contains("--no-optional-locks") && !$0.contains("symbolic-ref") }.count }
        #expect(await h.remote.connect("dev") == .connected)
        try? await Task.sleep(nanoseconds: 500_000_000)
        await settle(h)
        #expect(inspectorGit() == 0)
    }

    @Test func remoteNoGitShowsNotice() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        try FileManager.default.removeItem(atPath: s.server + "/.git")
        _ = watch(h, select: s.task)
        await settle(h)
        let m = h.app.inspector
        #expect(!m.isGit)
        #expect(m.remoteNoGit)
        #expect(m.tree.children(of: "")?.isEmpty ?? true)
    }

    @Test func remoteActionsDisabled() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let dev = h.app.state.projects.first { $0.host == "dev" }!
        let task = h.app.state.tasks.first { $0.projectId == dev.id }!
        for target in [ActionTarget.task(task.id), .project(dev.id)] {
            #expect(!Action.revealInFinder.isEnabled(for: target, app: h.app))
            #expect(!Action.openInEditor.isEnabled(for: target, app: h.app))
            #expect(Action.copyPath.isEnabled(for: target, app: h.app))
            var ctx = ActionContext(app: h.app)
            ctx.pasteboard = NSPasteboard(name: .init("hangar-test-\(UUID())"))
            Action.copyPath.perform(target, ctx)
            #expect(ctx.pasteboard.string(forType: .string) == "dev:/srv/app")
        }
        // /srv/app is not on this Mac: the host's state decides, not the disk.
        #expect(Action.newTask.isEnabled(for: .project(dev.id), app: h.app))
        #expect(h.app.isAvailable(dev))
        try h.flag("fail", "auth")
        _ = await h.remote.connect("dev")
        #expect(!h.app.isAvailable(dev))
        #expect(!Action.newTask.isEnabled(for: .project(dev.id), app: h.app))
        let r = await h.app.respond(1, .projectsList)
        guard case .success(let data) = r.body else { Issue.record("projects.list failed"); return }
        let info = try JSONDecoder().decode(ProjectsResult.self, from: data).projects.first { $0.id == dev.id }
        #expect(info?.host == "dev")
        #expect(info?.exists == false)
    }

    /// ssh drops (255) or the server's folder is gone: the chat says so and waits, it never starts in the project folder by itself.
    @Test(arguments: [true, false]) func aNewChatNeedsAnAnswer(dropped: Bool) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        let s = try await setUp(h)
        if dropped { try Data("offline".utf8).write(to: URL(fileURLWithPath: h.fakeDir + "/fail")) } else {
            try FileManager.default.moveItem(atPath: s.server, toPath: s.server + "-away")
        }
        let id = try #require(h.app.newChat(in: s.project))
        #expect(await waitUntil { h.app.chatCopies[id].map { $0.failure != nil } ?? true })
        let chat = try #require(h.app.state.tasks.first { $0.id == id })
        #expect(chat.awaitsCopy && chat.tabs.isEmpty)
        // The drop may be noticed before git is asked.
        let reason = try #require(h.app.chatCopies[id]?.failure?.reason)
        #expect(reason == L10n.copyGitRefused || dropped && reason == L10n.hostOffline("dev"))
    }
}
