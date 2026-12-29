import Exec
import Foundation
import Testing
@testable import HangarUI
import TestSupport
@testable import Workspace

/// Deleting a closed chat with its conversations (HD-192): every reason to stay, and a failure or a stop at every step.
/// Claude's folder, the state, the Trash and `claude agents` are all stand-ins in a temporary folder.
@MainActor @Suite struct ChatRemovalTests {
    private struct Stop: Error {}

    final class World {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/hangar-removal-\(UUID())"
        var claude: String { root + "/claude" }
        var state: String { root + "/state" }
        var trash: String { root + "/Trash" }
        let app: AppState
        let project: UUID
        /// Closed half an hour ago; `own` begun here, `foreign` resumed, `unknown` from before HD-192.
        let chat: UUID
        let own = UUID().uuidString.lowercased(), foreign = UUID().uuidString.lowercased(), unknown = UUID().uuidString.lowercased()

        @MainActor init(closed: TimeInterval = 1800) throws {
            for d in ["claude/projects", "state", "Trash"] {
                try FileManager.default.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true)
            }
            var s = WorkspaceState()
            project = s.addProject(name: "p", path: "/p")
            s.addTask(projectId: project, name: "before")
            chat = s.addTask(projectId: project, name: "Чат/1", mode: .worktree(path: "/p.worktrees/x", branch: "x", base: "main"))
            s.addTask(projectId: project, name: "after")
            s.addResumeTab(taskId: chat, kind: .claude, cwd: "/p.worktrees/x", sessionId: own)
            for (id, origin) in [(own, ChatConversation.Origin?.some(.here)), (foreign, .resumed), (unknown, nil)] {
                s.recordConversation(taskId: chat, ChatConversation(agent: .claude, id: id, origin: origin))
            }
            s.archiveTask(id: chat, at: Date(timeIntervalSinceNow: -closed))
            app = World.app(s, root: root)
            for id in [own, foreign, unknown] {
                try write("projects/-p/\(id).jsonl", id)
                try write("projects/-p/\(id)/sub.jsonl", "sub " + id)
            }
            try write("projects/-q/\(own).jsonl", "copy")
            try write("projects/-p/memory/M.md", "memory")
            try app.saveState()
        }
        deinit { try? FileManager.default.removeItem(atPath: root) }

        @MainActor static func app(_ s: WorkspaceState, root: String) -> AppState {
            let dir = URL(fileURLWithPath: root + "/state")
            let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: URL(fileURLWithPath: root + "/c.toml"))
            app.codexRead = nil
            app.keepAwake = .inert()
            app.claudeSettingsURL = URL(fileURLWithPath: root + "/claude/settings.json")
            app.findAgentDirs = nil
            app.conversationRemovalAllowed = true
            app.agentLeavePoll = .milliseconds(1)
            app.askClaudeAgents = { [] }
            let trash = root + "/Trash/"
            app.chatTrash = { try FileManager.default.moveItem(atPath: $0, toPath: trash + ($0 as NSString).lastPathComponent) }
            return app
        }

        /// «Recent» is two minutes: a run stalled by other suites must not outlast it.
        @MainActor func stopClock() {
            let now = Date()
            app.clock = { now }
        }

        func write(_ path: String, _ text: String, age: TimeInterval = 3600) throws {
            let full = claude + "/" + path
            try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: full, atomically: false, encoding: .utf8)
            // Its folder's date too: a new file inside changes it, and it counts as the conversation's.
            for item in [full, (full as NSString).deletingLastPathComponent] {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: item)
            }
        }

        /// Claude's files wherever they are now, by their path in its folder (the notes and the state left out).
        nonisolated static func files(_ folder: String) -> [String: String] {
            var out: [String: String] = [:]
            for case let path as String in FileManager.default.enumerator(atPath: folder) ?? .init() where path.contains("projects/") {
                if let text = try? String(contentsOfFile: folder + "/" + path, encoding: .utf8) {
                    out[String(path[path.range(of: "projects/")!.lowerBound...])] = text
                }
            }
            return out
        }

        @MainActor var task: HangarTask? { app.state.tasks.first { $0.id == chat } }
        @MainActor func check() async -> [ConversationState] { await app.checkConversations(of: task!) }
        @MainActor func stays() async -> [String: StayReason] {
            Dictionary(uniqueKeysWithValues: await check().compactMap { c in c.stays.map { (c.conversation.id, $0) } })
        }
        @MainActor func waitForCopy(_ tasks: [UUID], host: String? = nil) {
            app.removalTimer = { _, _ in }
            let removal = PendingRemoval(id: UUID(), projectId: project, taskIds: tasks, name: "x", host: host, path: "/x", realPath: "/x",
                                         mainFolder: "/p", deadline: Date(timeIntervalSince1970: 4e9), fingerprint: "f", lockAgreed: false)
            app.perform { $0.pendingRemovals = [removal] }
        }
        /// Looks, agrees to what it was told, and deletes with `ids`.
        @MainActor func remove(_ ids: [String]) async -> ChatRemovalOutcome {
            await app.removeChat(chat, moving: Set(ids), shown: await check())
        }
        /// What a relaunch would read.
        @MainActor var saved: WorkspaceState? {
            if case .loaded(let s) = StateStore(directory: URL(fileURLWithPath: state)).load() { s } else { nil }
        }
        /// The chat, its files and the state file are exactly as `before`; nothing is left over.
        @MainActor func expectUntouched(_ before: WorkspaceState, _ files: [String: String], _ why: Comment, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(app.state == before, why, sourceLocation: sourceLocation)
            #expect(saved?.tasks == before.tasks && saved?.projects == before.projects, why, sourceLocation: sourceLocation)
            #expect(World.files(claude) == files, why, sourceLocation: sourceLocation)
            #expect(World.files(trash).isEmpty && !FileManager.default.fileExists(atPath: state + "/Removing"), why, sourceLocation: sourceLocation)
        }
    }

    // MARK: It works

    @Test func movesOnlyWhatWasNamed() async throws {
        let w = try World()
        let before = World.files(w.claude)
        #expect(await w.stays().isEmpty)
        #expect(await w.remove([w.own]) == .removed)
        #expect(w.task == nil && w.saved?.tasks.map(\.name) == ["before", "after"])
        #expect(World.files(w.trash) == before.filter { $0.key.contains(w.own) })
        #expect(World.files(w.claude) == before.filter { !$0.key.contains(w.own) })
        #expect(!FileManager.default.fileExists(atPath: w.state + "/Removing"))
        // History still looks where its copy was.
        #expect(w.app.sessionFolders(w.project) == ["/p", "/p.worktrees/x"])
        let folder = try #require(FileManager.default.contentsOfDirectory(atPath: w.trash).first)
        #expect(folder.hasPrefix("Hangar — Чат 1 — "))
        let note = try String(contentsOfFile: w.trash + "/" + folder + "/" + L10n.removalNoteFile, encoding: .utf8)
        #expect(note.contains(w.claude + "/projects/-q/\(w.own).jsonl") && !note.contains(w.foreign))
    }

    @Test func withoutConversationsNothingOnDiskMoves() async throws {
        let w = try World()
        let before = World.files(w.claude)
        #expect(await w.remove([]) == .removed)
        #expect(w.task == nil && World.files(w.claude) == before && World.files(w.trash).isEmpty)
    }

    @Test func chatWithoutAProject() async throws {
        let w = try World()
        let id = UUID().uuidString.lowercased()
        var free = UUID()
        w.app.perform { s in
            free = s.addFreeChatTask(name: "free", autoNamed: false)
            s.recordConversation(taskId: free, ChatConversation(agent: .claude, id: id, origin: .here))
            s.archiveTask(id: free, at: Date(timeIntervalSinceNow: -1800))
        }
        try w.write("projects/-c/\(id).jsonl", "free")
        let before = w.app.state
        w.app.chatTrash = { _ in throw Stop() }
        let shown = await w.app.checkConversations(of: try #require(before.tasks.last))
        guard case .failed(.trash, [], nil) = await w.app.removeChat(free, moving: [id], shown: shown) else { Issue.record("not failed"); return }
        #expect(w.app.state == before)
        w.app.chatTrash = { try FileManager.default.removeItem(atPath: $0) }
        #expect(await w.app.removeChat(free, moving: [id], shown: shown) == .removed)
        #expect(w.app.state.freeChats.isEmpty && !w.app.state.tasks.contains { $0.id == free })
    }

    // MARK: When a conversation stays

    /// Told so by the check; named all the same, nothing at all happens.
    private func expectStays(_ reason: StayReason, _ why: Comment, closed: TimeInterval = 1800, sourceLocation: SourceLocation = #_sourceLocation,
                             _ arrange: @MainActor (World) throws -> Void) async throws {
        let w = try World(closed: closed)
        w.stopClock()
        try arrange(w)
        try w.app.saveState()
        let before = w.app.state, files = World.files(w.claude)
        #expect(await w.stays()[w.own] == reason, why, sourceLocation: sourceLocation)
        guard case .changed(let now) = await w.remove([w.own]) else { Issue.record(why, sourceLocation: sourceLocation); return }
        #expect(now.first { $0.conversation.id == w.own }?.stays == reason, why, sourceLocation: sourceLocation)
        w.expectUntouched(before, files, why, sourceLocation: sourceLocation)
        guard case .postponed = await w.app.removeChatAutomatically(w.chat, withConversations: true, agents: ClaudeAgentsAnswer(list: w.app.askClaudeAgents()))
        else { Issue.record("automatic: \(why)", sourceLocation: sourceLocation); return }
        w.expectUntouched(before, files, why, sourceLocation: sourceLocation)
    }

    @Test func row1AnotherChatHasIt() async throws {
        for closed in [false, true] {
            for inTab in [false, true] {
                try await expectStays(.otherChat("after"), "closed \(closed), tab \(inTab)") { w in
                    w.app.perform { s in
                        let other = s.tasks[2].id
                        if inTab { s.addResumeTab(taskId: other, kind: .claude, cwd: "/p", sessionId: w.own) }
                        else { s.recordConversation(taskId: other, ChatConversation(agent: .claude, id: w.own.uppercased(), origin: .resumed)) }
                        if closed { s.archiveTask(id: other) }
                    }
                }
            }
        }
    }

    @Test func row2ChangedRecently() async throws {
        try await expectStays(.recent, "transcript") { try $0.write("projects/-p/\($0.own).jsonl", "now", age: 60) }
        try await expectStays(.recent, "in its folder") { try $0.write("projects/-p/\($0.own)/sub.jsonl", "now", age: 60) }
        try await expectStays(.recent, "a date ahead") { try $0.write("projects/-p/\($0.own).jsonl", "now", age: -9000) }
    }

    /// The chat's own agent wrote as it closed: not «recent». After that, or in a conversation its tab does not hold: it is.
    @Test func ownAgentJustLeftIsNotRecent() async throws {
        let w = try World(closed: 20)
        w.stopClock()
        try w.write("projects/-p/\(w.own).jsonl", "bye", age: 19)
        try w.write("projects/-p/\(w.foreign).jsonl", "bye", age: 19)
        #expect(await w.stays() == [w.foreign: .recent])
        #expect(await w.remove([w.own]) == .removed)
        try await expectStays(.recent, "after it left", closed: 60) { try $0.write("projects/-p/\($0.own).jsonl", "now", age: 10) }
    }

    @Test func row3AgentStillRuns() async throws {
        try await expectStays(.running, "never leaves") { w in
            w.app.askClaudeAgents = { [RunningClaude(pid: 4242, session: w.own)] }
            w.app.processAlive = { _ in true }
        }
        // On its way out: waited for, asked again, moved.
        let w = try World()
        var asked = 0, alive = 5
        w.app.askClaudeAgents = { asked += 1; return asked == 1 ? [RunningClaude(pid: 4242, session: w.own)] : [] }
        w.app.processAlive = { pid in
            #expect(pid == 4242)
            alive -= 1
            // Its last lines come after the first look.
            if alive == 1 { try? w.write("projects/-p/\(w.own).jsonl", "last words", age: 1801) }
            return alive > 0
        }
        #expect(await w.check().first?.items.contains { $0.bytes == 10 } == true)
        #expect(await w.stays().isEmpty && asked >= 2)
        // Another conversation running concerns nobody here.
        w.app.askClaudeAgents = { [RunningClaude(pid: 1, session: "someone")] }
        #expect(await w.remove([w.own]) == .removed)
    }

    @Test func noAnswerIsUnknown() async throws {
        try await expectStays(.unknownIfRunning, "no answer") { $0.app.askClaudeAgents = { nil } }
    }

    @Test func row4CopyUnderWay() async throws {
        let sync = Task<Void, Never> { try? await Task.sleep(for: .seconds(600)) }
        defer { sync.cancel() }
        try await expectStays(.copying, "copying") { $0.app.transcriptSyncs[UUID()] = sync }
    }

    @Test func row5Links() async throws {
        try await expectStays(.files(.symlink("projects/-l")), "project folder") {
            try FileManager.default.createSymbolicLink(atPath: $0.claude + "/projects/-l", withDestinationPath: $0.claude + "/projects/-q")
        }
    }

    @Test func row6Unreadable() async throws {
        let w = try World()
        let before = w.app.state, files = World.files(w.claude), folder = w.claude + "/projects/-q"
        chmod(folder, 0)
        #expect(await w.stays()[w.own] == .files(.unreadable("projects/-q")))
        guard case .changed = await w.remove([w.own]) else { Issue.record("removed"); return }
        chmod(folder, 0o700)
        w.expectUntouched(before, files, "unreadable")
        try await expectStays(.folderUnknown, "CLAUDE_CONFIG_DIR not known") { $0.app.findAgentDirs = { nil } }
    }

    @Test func row7NotFound() async throws {
        func gone(_ w: World) throws { for d in ["-p", "-q"] { try FileManager.default.removeItem(atPath: w.claude + "/projects/\(d)/\(w.own).jsonl") } }
        try await expectStays(.notFound, "closed lately", gone)
        // Long ago: Claude deleted it, no obstacle; what it left goes.
        let w = try World(closed: 40 * 86400)
        try gone(w)
        #expect(await w.stays().isEmpty)
        #expect(await w.remove([w.own]) == .removed)
        #expect(World.files(w.trash).keys.sorted() == ["projects/-p/\(w.own)/sub.jsonl"])
        // One that may never have been written is no news either.
        let quiet = try World()
        try FileManager.default.removeItem(atPath: quiet.claude + "/projects/-p/\(quiet.unknown).jsonl")
        #expect(await quiet.stays().isEmpty)
    }

    /// Told with its size, looked up only for that, and still not to be moved.
    @Test func whatOthersHoldHasASize() async throws {
        let w = try World()
        let size = try #require(await w.check().first?.bytes)
        #expect(size > 0)
        w.app.conversationRemovalAllowed = false
        #expect(await w.check().first?.bytes == size)
        guard case .changed = await w.remove([w.own]) else { Issue.record("moved"); return }
        w.app.conversationRemovalAllowed = true
        w.app.perform { s in
            let other = s.addTask(projectId: w.project, name: "other")
            s.recordConversation(taskId: other, ChatConversation(agent: .claude, id: w.own, origin: .resumed))
        }
        let held = try #require(await w.check().first)
        #expect(held.stays == .otherChat("other") && held.bytes == size)
        guard case .changed = await w.remove([w.own]) else { Issue.record("moved"); return }
        // Its files can't be told: the reason is still the other chat, only without a size.
        try FileManager.default.createSymbolicLink(atPath: w.claude + "/projects/-l", withDestinationPath: w.claude + "/projects/-q")
        let unsized = try #require(await w.check().first)
        #expect(unsized.stays == .otherChat("other") && unsized.items.isEmpty)
    }

    @Test func row9NotAllowed() async throws {
        try await expectStays(.notAllowed, "no lock or a debug run") { $0.app.conversationRemovalAllowed = false }
    }

    @Test func codexServerAndOddIds() async throws {
        let w = try World()
        w.app.perform { s in
            s.recordConversation(taskId: w.chat, ChatConversation(agent: .codex, id: "c", origin: nil))
            s.recordConversation(taskId: w.chat, ChatConversation(agent: .claude, id: "../../x", origin: .here))
        }
        #expect(await w.stays() == ["c": .codex, "../../x": .oddId])
        var s = WorkspaceState()
        let p = s.addRemoteProject(name: "r", host: "dev", path: "/r")
        let t = s.addTask(projectId: p, name: "r")
        s.recordConversation(taskId: t, ChatConversation(agent: .claude, id: w.own, origin: .here))
        s.archiveTask(id: t)
        let app = World.app(s, root: w.root + "/remote")
        #expect(await app.checkConversations(of: app.state.tasks[0]).map(\.stays) == [.onServer])
    }

    /// A tab's conversation that never got on the list: told about when it exists, never moved, even when named.
    @Test func lookedAtConversationStays() async throws {
        let w = try World()
        let peeked = UUID().uuidString.lowercased(), empty = UUID().uuidString.lowercased()
        w.app.perform { s in
            for id in [peeked, empty] { s.addResumeTab(taskId: w.chat, kind: .claude, cwd: "/p", sessionId: id) }
        }
        try w.write("projects/-p/\(peeked).jsonl", "someone's")
        #expect(await w.stays() == [peeked: .onlyLookedAt])
        guard case .changed = await w.remove([w.own, peeked]) else { Issue.record("moved"); return }
        #expect(w.task != nil)
        #expect(await w.remove([w.own]) == .removed)
        #expect(World.files(w.claude)["projects/-p/\(peeked).jsonl"] == "someone's")
    }

    /// One that stays was not told about, or something new came up since: nothing happens, the news come back.
    @Test func whatStaysIsToldFirst() async throws {
        let w = try World()
        let before = w.app.state, files = World.files(w.claude), shown = await w.check()
        for told in [[], Array(shown.dropLast())] {
            guard case .changed(let now) = await w.app.removeChat(w.chat, moving: [w.own], shown: told) else { Issue.record("removed"); continue }
            #expect(now.map(\.conversation.id) == [w.own, w.foreign, w.unknown])
        }
        guard case .changed = await w.app.removeChat(w.chat, moving: [w.own, "stranger"], shown: shown) else { Issue.record("removed"); return }
        w.expectUntouched(before, files, "not told")
    }

    @Test func onlyAClosedChat() async throws {
        let w = try World()
        w.app.perform { $0.restoreTask(id: w.chat) }
        #expect(await w.app.removeChat(w.chat, moving: [], shown: await w.check()) == .notClosed)
        #expect(await w.app.removeChatAutomatically(w.chat, withConversations: false, agents: ClaudeAgentsAnswer(list: [])) == .notClosed)
        #expect(await w.app.removeChat(UUID(), moving: [], shown: []) == .notClosed)
        #expect(w.task != nil)
    }

    // MARK: Automatic

    @Test func automaticMovesOnlyWhatBeganHere() async throws {
        let w = try World()
        let before = World.files(w.claude)
        w.app.askClaudeAgents = { Issue.record("a batch asks once, before it"); return nil }
        #expect(await w.app.removeChatAutomatically(w.chat, withConversations: true, agents: ClaudeAgentsAnswer(list: [])) == .removed)
        #expect(World.files(w.trash) == before.filter { $0.key.contains(w.own) } && World.files(w.claude) == before.filter { !$0.key.contains(w.own) })
        let quiet = try World()
        let all = World.files(quiet.claude)
        #expect(await quiet.app.removeChatAutomatically(quiet.chat, withConversations: false, agents: ClaudeAgentsAnswer(list: nil)) == .removed)
        #expect(quiet.task == nil && World.files(quiet.claude) == all)
    }

    @Test func automaticKeepsAConversationUsedSince() async throws {
        let w = try World(closed: 7200)
        let before = w.app.state
        guard case .postponed(let now) = await w.app.removeChatAutomatically(w.chat, withConversations: true, agents: ClaudeAgentsAnswer(list: []))
        else { Issue.record("removed"); return }
        #expect(now.first?.stays == .usedSince && w.app.state == before)
    }

    /// A chat somebody still counts on is left alone, whether its conversations go or not.
    @Test func automaticSkips() async throws {
        let cases: [(ChatSkip, @MainActor (World) -> Void)] = [
            (.pinned, { w in w.app.perform { $0.tasks[1].pinned = true } }),
            (.subChats, { w in w.app.perform { $0.tasks[2].parentTaskId = w.chat } }),
            (.busy, { w in _ = w.app.statuses.apply(.hook(.prompt, session: w.own, notificationType: nil), leaf: w.task!.tabs[0].root.leaves[0].id, agent: .claude) }),
            (.busy, { w in _ = w.app.statuses.apply(.hook(.permissionRequest, session: w.own, notificationType: nil), leaf: w.task!.tabs[0].root.leaves[0].id, agent: .claude) }),
            (.copyWaits, { w in w.waitForCopy([w.chat]) }),
        ]
        for (n, (why, arrange)) in cases.enumerated() {
            for withConversations in [false, true] {
                let w = try World()
                arrange(w)
                let before = w.app.state, files = World.files(w.claude)
                #expect(await w.app.removeChatAutomatically(w.chat, withConversations: withConversations, agents: ClaudeAgentsAnswer(list: [])) == .skipped(why), "\(n)")
                #expect(w.app.state == before && World.files(w.claude) == files, "\(n)")
            }
        }
    }

    /// The same, when it comes up while the files are being prepared.
    @Test func automaticLooksAgainBeforeTheMove() async throws {
        let w = try World(), app = w.app, chat = w.chat
        let files = World.files(w.claude)
        w.app.removalStep = { step in
            guard step == .folder else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated { app.perform { $0.tasks[2].parentTaskId = chat } } }
        }
        #expect(await app.removeChatAutomatically(chat, withConversations: true, agents: ClaudeAgentsAnswer(list: [])) == .skipped(.subChats))
        #expect(w.task != nil && World.files(w.claude) == files && !FileManager.default.fileExists(atPath: w.state + "/Removing"))
    }

    /// Its copy waits to be wiped (HD-178), alone or with another chat: that wait can't be taken out and put back.
    @Test func chatWhoseCopyWaitsIsRefused() async throws {
        for shared in [false, true] {
            let w = try World()
            w.waitForCopy(shared ? [w.chat, w.app.state.tasks[2].id] : [w.chat])
            try w.app.saveState()
            let before = w.app.state, files = World.files(w.claude)
            for ids in [[], [w.own]] { #expect(await w.remove(ids) == .skipped(.copyWaits)) }
            w.expectUntouched(before, files, "shared \(shared)")
        }
    }

    /// Just closed, its copy is still being checked: no record says so yet, and a chat gone now would leave the copy with no row at all.
    @Test func chatStillBeingArchivedIsRefused() async throws {
        let w = try World()
        w.app.archivingTasks = [w.chat]
        let before = w.app.state, files = World.files(w.claude)
        for ids in [[], [w.own]] { #expect(await w.remove(ids) == .skipped(.copyWaits)) }
        #expect(await w.app.removeChatAutomatically(w.chat, withConversations: false, agents: ClaudeAgentsAnswer(list: [])) == .skipped(.copyWaits))
        w.expectUntouched(before, files, "archiving")
        let model = DeleteChatModel(app: w.app, task: try #require(w.task)) { _ in }
        #expect(model.phase == .refused(text: L10n.deleteCopyWaits, path: nil))
        w.app.archivingTasks = []
        #expect(await w.remove([]) == .removed)
    }

    // MARK: Something changes between the look and the move

    /// Runs `change` on the main actor once the folder is prepared, before anything is moved.
    private func whenPrepared(_ w: World, _ change: @escaping @MainActor (AppState) -> Void) {
        let app = w.app
        w.app.removalStep = { step in
            if step == .folder { DispatchQueue.main.sync { MainActor.assumeIsolated { change(app) } } }
        }
    }

    @Test func anotherChatTakesItBeforeTheMove() async throws {
        let w = try World(), own = w.own
        let files = World.files(w.claude)
        whenPrepared(w) { app in app.perform { s in _ = s.addResumeTab(taskId: s.tasks[0].id, kind: .claude, cwd: "/tmp", sessionId: own) } }
        guard case .changed(let now) = await w.remove([own]) else { Issue.record("removed"); return }
        #expect(now.first { $0.conversation.id == own }?.stays == .otherChat("before"))
        #expect(w.task != nil && World.files(w.claude) == files && !FileManager.default.fileExists(atPath: w.state + "/Removing"))
    }

    @Test func chatChangesBeforeTheMove() async throws {
        for reopened in [false, true] {
            let w = try World(), chat = w.chat
            let files = World.files(w.claude)
            whenPrepared(w) { app in app.perform { s in if reopened { s.restoreTask(id: chat) } else { s.tasks[1].note = "keep" } } }
            let outcome = await w.remove([w.own])
            if reopened { #expect(outcome == .notClosed) } else if case .changed = outcome {} else { Issue.record("\(outcome)") }
            #expect(w.task != nil && World.files(w.claude) == files && !FileManager.default.fileExists(atPath: w.state + "/Removing"))
        }
    }

    /// It left, but by the second answer the conversation is open again: the first answer does not count any more.
    @Test func secondAnswerDecides() async throws {
        for second in [[RunningClaude(pid: 5, session: "?")], nil] as [[RunningClaude]?] {
            let w = try World(), own = w.own
            var asked = 0
            w.app.askClaudeAgents = {
                asked += 1
                return asked == 1 ? [RunningClaude(pid: 4, session: own)] : second.map { _ in [RunningClaude(pid: 5, session: own)] }
            }
            w.app.processAlive = { _ in false }
            #expect(await w.stays()[own] == (second == nil ? .unknownIfRunning : .running))
            #expect(asked == 2)
        }
    }

    /// While one removal is under way, the chat takes no second one and no tab opens the conversation; afterwards both are free.
    @Test func oneRemovalAtATime() async throws {
        let w = try World(), app = w.app, chat = w.chat, own = w.own
        let shown = await w.check()
        var second: ChatRemovalOutcome?
        app.askClaudeAgents = {
            if second == nil {
                second = .changed([])  // not again from inside
                second = await app.removeChat(chat, moving: [], shown: shown)
            }
            return []
        }
        nonisolated(unsafe) var refused = false
        app.removalStep = { step in
            guard step == .moved(0) else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated {
                var s = app.state
                let leaf = s.addResumeTab(taskId: s.tasks[0].id, kind: .claude, cwd: "/tmp", sessionId: own)!
                app.perform { $0 = s }
                let place = app.location(ofLeaf: leaf)!
                do { _ = try app.spec(for: app.leaf(id: leaf)!, tabId: place.tab, context: .restored) }
                catch { refused = error as? LaunchError == .conversationMoving }
                app.perform { $0.closeLeaf(taskId: place.task, tabId: place.tab, leafId: leaf) }
            } }
        }
        #expect(await app.removeChat(chat, moving: [own], shown: shown) == .removed)
        #expect(second == .notClosed && refused)
        #expect(app.movingConversations.isEmpty && app.removingChats.isEmpty)
    }

    // MARK: Failures: everything comes back

    /// An error after every step of the move, before the Trash.
    @Test func failureAtEveryStepBringsEverythingBack() async throws {
        for stop: ChatRemovalStep in [.folder, .state, .moved(0), .moved(1), .moved(2), .verified, .dated] {
            let w = try World()
            let before = w.app.state, files = World.files(w.claude), found = await w.check()
            nonisolated(unsafe) var reached = false
            w.app.removalStep = { if $0 == stop { reached = true; throw ChatFilesError.otherVolume("t") } }
            guard case .failed(_, [], nil) = await w.remove([w.own]) else { Issue.record("\(stop): not failed"); continue }
            #expect(reached, "\(stop)")
            w.expectUntouched(before, files, "\(stop)")
            #expect(await w.check() == found, "\(stop): the files' times")
            // And nothing stands in the way of another try.
            w.app.removalStep = { _ in }
            #expect(await w.remove([w.own]) == .removed, "\(stop)")
        }
    }

    @Test func unwritableStateChangesNothing() async throws {
        let w = try World()
        let before = w.app.state, files = World.files(w.claude), shown = await w.check()
        // A newer Hangar's file: every save is refused.
        let good = try Data(contentsOf: URL(fileURLWithPath: w.state + "/state.json"))
        try #"{"version": 99}"#.write(toFile: w.state + "/state.json", atomically: true, encoding: .utf8)
        guard case .failed(.state, [], nil) = await w.app.removeChat(w.chat, moving: [w.own], shown: shown) else { Issue.record("not failed"); return }
        try good.write(to: URL(fileURLWithPath: w.state + "/state.json"))
        w.expectUntouched(before, files, "state")
        chmod(w.state, 0o500)
        guard case .failed(.files(.system), [], nil) = await w.app.removeChat(w.chat, moving: [w.own], shown: shown) else { Issue.record("not failed"); return }
        chmod(w.state, 0o700)
        w.expectUntouched(before, files, "folder")
    }

    /// The Trash refuses, or says it took the folder when it did not. Never deleted past it.
    @Test func trashRefuses() async throws {
        for lies in [false, true] {
            let w = try World()
            let before = w.app.state, files = World.files(w.claude), found = await w.check()
            w.app.chatTrash = { _ in if !lies { throw Stop() } }
            guard case .failed(.trash, [], nil) = await w.remove([w.own]) else { Issue.record("not failed"); continue }
            w.expectUntouched(before, files, "trash, lies \(lies)")
            #expect(await w.check() == found)
        }
    }

    /// Claude began a new file at the old place: ours is not lost and not put over it, the chat is back.
    @Test func recreatedFileIsNotReplaced() async throws {
        let w = try World()
        let path = "projects/-p/\(w.own).jsonl", old = w.claude + "/" + path
        w.app.removalStep = { if $0 == .dated { try "new".write(toFile: old, atomically: true, encoding: .utf8) } }
        guard case .failed(.files(.occupied(path)), [path], let folder?) = await w.remove([w.own]) else { Issue.record("not failed"); return }
        #expect(World.files(w.claude)[path] == "new" && World.files(folder) == [path: w.own])
        #expect(w.task != nil && w.saved?.tasks.count == 3 && World.files(w.trash).isEmpty)
        #expect(interruptedRemovals(state: w.state) == [folder])
    }

    /// Continued from History while its files were on the way.
    @Test func anotherChatTakesItMeanwhile() async throws {
        let w = try World()
        let files = World.files(w.claude), app = w.app, own = w.own
        w.app.removalStep = { step in
            guard step == .dated else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated { app.perform { s in _ = s.addResumeTab(taskId: s.tasks[0].id, kind: .claude, cwd: "/tmp", sessionId: own) } } }
        }
        #expect(await w.remove([w.own]) == .failed(.takenBack, left: [], folder: nil))
        #expect(w.task != nil && World.files(w.claude) == files && World.files(w.trash).isEmpty)
    }

    /// A tab that starts while its conversation is on the way does not begin an empty one.
    @Test func nothingStartsOnAMovingConversation() throws {
        let w = try World()
        w.app.movingConversations = [w.own]
        var leaf = UUID()
        w.app.perform { leaf = $0.addResumeTab(taskId: $0.tasks[0].id, kind: .claude, cwd: "/tmp", sessionId: w.own)! }
        let tab = try #require(w.app.location(ofLeaf: leaf)?.tab)
        #expect(throws: LaunchError.conversationMoving) { try w.app.spec(for: w.app.leaf(id: leaf)!, tabId: tab, context: .restored) }
    }

    // MARK: Crashes

    /// The disk as it is after every step, read by a new launch: no file is lost, none moves by itself, and the row shows
    /// only for a folder with real files. Then the same with the state lost.
    @Test func crashAtEveryStepLosesNothing() async throws {
        let w = try World()
        let files = World.files(w.claude), root = w.root
        let shots = root + "-shots"
        defer { try? FileManager.default.removeItem(atPath: shots) }
        try FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
        nonisolated(unsafe) var steps: [ChatRemovalStep] = []
        w.app.removalStep = { step in
            try FileManager.default.copyItem(atPath: root, toPath: shots + "/\(steps.count)")
            steps.append(step)
        }
        #expect(await w.remove([w.own]) == .removed)
        #expect(steps == [.folder, .state, .moved(0), .moved(1), .moved(2), .verified, .dated])
        for (n, step) in steps.enumerated() {
            for lost in [false, true] {
                let shot = shots + "/\(n)"
                if lost { try "broken".write(toFile: shot + "/state/state.json", atomically: true, encoding: .utf8) }
                var state = WorkspaceState()
                if case .loaded(let s) = StateStore(directory: URL(fileURLWithPath: shot + "/state")).load() { state = s }
                let app = World.app(state, root: shot)
                app.resumeRemovals(host: nil)
                #expect(app.state.tasks.contains { $0.id == w.chat } == (step == .folder && !lost), "\(step)")
                #expect(World.files(shot) == files, "\(step): a file is lost")
                let moved = World.files(shot + "/state/Removing"), left = interruptedRemovals(state: shot + "/state")
                #expect(left.count == (moved.isEmpty ? 0 : 1), "\(step)")
                #expect(moved.isEmpty == [.folder, .state].contains(step), "\(step)")
                // The transcripts are the last to go: until then History still lists the conversation.
                if step == .moved(0) { #expect(moved.keys.allSatisfy { $0.contains("/\(w.own)/") }) }
                for folder in left { #expect(FileManager.default.fileExists(atPath: folder + "/" + L10n.removalNoteFile)) }
            }
        }
    }
}
