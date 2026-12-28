import Exec
import Foundation
import Testing
@testable import HangarUI
import TestSupport
@testable import Workspace

/// Closed chats deleted by themselves (HD-192), with the real engine over stand-in folders.
@MainActor @Suite struct ChatCleanerTests {
    typealias World = ChatRemovalTests.World

    @MainActor private final class Run {
        let w: World
        var period: CleanupPeriod?
        var saved: CleanupState?
        var asked = 0
        /// From now; the deletion itself is always at the real time, by which the files are dated.
        var ahead: TimeInterval = -30 * 3600
        var lastCall = Duration.milliseconds(20)
        private(set) var cleaner: ChatCleaner!

        /// Closed 20 days ago, its files older still, no copy.
        init(conversations: Bool = true, agreed: Bool = true) throws {
            w = try World(closed: 20 * 86400)
            w.app.perform { s in s.tasks[s.tasks.firstIndex { $0.id == w.chat }!].mode = .mainFolder }
            for id in [w.own, w.foreign, w.unknown] {
                try w.write("projects/-p/\(id)/sub.jsonl", "sub " + id, age: 21 * 86400)
                try w.write("projects/-p/\(id).jsonl", id, age: 21 * 86400)
            }
            try w.write("projects/-q/\(w.own).jsonl", "copy", age: 21 * 86400)
            w.app.clock = { [weak self] in Date().addingTimeInterval(self?.ahead ?? 0) }
            w.app.askClaudeAgents = { [weak self] in self?.asked += 1; return [] }
            relaunch(CleanupState())
            if agreed {
                period = .twoWeeks
                cleaner = make({ var c = CleanupState(); c.agree(CleanupTerms(period: .twoWeeks, withConversations: conversations), now: w.app.clock()); return c }())
            }
        }
        private func make(_ state: CleanupState) -> ChatCleaner {
            ChatCleaner(app: w.app, stored: state, period: { [weak self] in self?.period }, setPeriod: { [weak self] in self?.period = $0 }, lastCallTime: lastCall, save: { [weak self] in self?.saved = $0 })
        }
        func relaunch(_ state: CleanupState? = nil) { cleaner = make(state ?? saved ?? cleaner.stored) }

        func wake() async { await cleaner.wake()?.value }
        /// The user is back after the day: the row, its last minute, and the work.
        func comeBack() async {
            await wake()
            cleaner.announcementShown(active: true)
            _ = await waitUntil { !self.cleaner.isLastCall && !self.cleaner.running }
        }
        /// Announced, seen, and a day gone by.
        func announce() async {
            await wake()
            cleaner.announcementShown(active: true)
            ahead = 0
        }
    }

    @Test func announcedSeenAndDeletedADayLater() async throws {
        let r = try Run()
        let files = World.files(r.w.claude)
        await r.wake()
        #expect(r.cleaner.announcement?.chats == [r.w.chat] && r.w.task != nil && r.asked == 0)
        r.cleaner.announcementShown(active: false)  // in the background nobody sees it
        #expect(r.cleaner.stored.announced?.seen == nil)
        r.cleaner.announcementShown(active: true)
        #expect(r.cleaner.wake() == nil)  // its day is not over: git is not asked at every activation
        #expect(r.w.task != nil && !r.cleaner.isLastCall && r.saved == r.cleaner.stored)
        r.relaunch()
        r.ahead = 0
        await r.comeBack()
        #expect(r.w.task == nil && r.asked == 1 && r.cleaner.announcement == nil)
        let left = World.files(r.w.claude)
        #expect(left.keys.allSatisfy { !$0.contains(r.w.own) } && left.count == files.count - 3)  // only what began here
        #expect(r.cleaner.stored.report?.gone == [.init(name: "Чат/1", branch: nil, conversationsLeft: 2)])
        #expect(r.cleaner.wake() == nil)  // once a day
    }

    @Test func withoutTheCheckboxNoFileIsTouched() async throws {
        let r = try Run(conversations: false)
        let files = World.files(r.w.claude)
        await r.announce()
        await r.comeBack()
        #expect(r.w.task == nil && r.asked == 0 && World.files(r.w.claude) == files)
        #expect(r.cleaner.stored.report?.gone.first?.conversationsLeft == 3)
    }

    @Test func nothingUnlessTurnedOnHere() async throws {
        let r = try Run(agreed: false)
        #expect(r.cleaner.wake() == nil && !r.cleaner.needsConsent)
        r.period = .week  // from the config alone
        #expect(r.cleaner.wake() == nil && r.cleaner.needsConsent && r.cleaner.terms == nil)
    }

    @Test func secondHangarDoesNothing() async throws {
        let r = try Run()
        await r.announce()
        r.w.app.conversationRemovalAllowed = false
        #expect(r.cleaner.wake() == nil && r.w.task != nil)
    }

    /// Every row of «when a conversation stays»: here the whole chat stays with everything it has, and rests a week.
    @Test func everyReasonKeepsTheWholeChat() async throws {
        let sync = Task<Void, Never> { try? await Task.sleep(for: .seconds(600)) }
        defer { sync.cancel() }
        let cases: [(String, CleanupStay, (Run) throws -> Void)] = [
            ("another chat", .shared, { r in r.w.app.perform { s in
                s.recordConversation(taskId: s.tasks.first { $0.name == "after" }!.id, ChatConversation(agent: .claude, id: r.w.own, origin: .resumed))
            } }),
            ("recent", .inUse, { r in try r.w.write("projects/-p/\(r.w.own).jsonl", "x", age: 5) }),
            ("used since it was closed", .inUse, { r in try r.w.write("projects/-p/\(r.w.own).jsonl", "x", age: 86400) }),
            ("running", .inUse, { r in
                r.w.app.processAlive = { _ in true }
                r.w.app.askClaudeAgents = { [own = r.w.own] in [RunningClaude(pid: 4242, session: own)] }
            }),
            ("no answer", .unanswered, { r in r.w.app.askClaudeAgents = { nil } }),
            ("copying", .unclear, { r in r.w.app.transcriptSyncs[UUID()] = sync }),
            ("link", .unclear, { r in
                try FileManager.default.createSymbolicLink(atPath: r.w.claude + "/projects/-l", withDestinationPath: r.w.claude + "/projects/-q")
            }),
            ("folder not known", .unclear, { r in r.w.app.findAgentDirs = { nil } }),
            ("not found", .unclear, { r in
                for d in ["-p", "-q"] { try FileManager.default.removeItem(atPath: r.w.claude + "/projects/\(d)/\(r.w.own).jsonl") }
            }),
            ("a failure", .failed, { r in r.w.app.chatTrash = { _ in throw CocoaError(.fileWriteNoPermission) } }),
        ]
        for (name, why, change) in cases {
            let r = try Run()
            await r.announce()
            try change(r)
            let files = World.files(r.w.claude)
            await r.comeBack()
            #expect(r.w.task != nil && World.files(r.w.claude) == files, "\(name)")
            #expect(r.cleaner.stored.report?.stayed == [.init(chat: r.w.chat, name: "Чат/1", why: why)] && r.cleaner.stored.report?.gone == [], "\(name)")
            // No nagging: not announced again the next day.
            r.ahead = 26 * 3600
            await r.comeBack()
            if why != .shared { #expect(r.cleaner.announcement == nil, "\(name)") }
        }
    }

    @Test func whatTheUserDidMeanwhileIsNoNews() async throws {
        for change in [{ (s: inout WorkspaceState, id: UUID) in s.setPinned(taskId: id, true) }, { s, id in s.restoreTask(id: id) }] {
            let r = try Run()
            await r.announce()
            r.w.app.perform { change(&$0, r.w.chat) }
            #expect(r.cleaner.announcement == nil)
            await r.comeBack()
            #expect(r.w.task != nil && r.cleaner.stored.report == nil)
        }
    }

    @Test func keepAndOtherTerms() async throws {
        let r = try Run()
        await r.announce()
        r.cleaner.keepAnnounced()
        await r.comeBack()
        #expect(r.w.task != nil && r.cleaner.announcement == nil)
        // The period changes while the announcement is open: it goes, and a new day begins.
        let s = try Run()
        await s.announce()
        #expect(try s.cleaner.choose(.month) == nil)
        #expect(s.cleaner.announcement == nil && s.period == .month)
        await s.comeBack()
        #expect(s.w.task != nil && s.cleaner.announcement == nil)  // 20 days are not 30
        // By hand in the config, back and forth.
        let t = try Run()
        await t.announce()
        t.period = .month
        #expect(t.cleaner.announcement == nil)
        await t.comeBack()
        t.period = .twoWeeks
        #expect(t.cleaner.announcement == nil && t.w.task != nil)
    }

    /// Turned off or kept while `claude` is asked: nothing goes.
    @Test func stoppedInTheMiddle() async throws {
        for stop in [{ (c: ChatCleaner) in c.keepAnnounced() }, { c in _ = try? c.choose(nil) }] {
            let r = try Run()
            await r.announce()
            r.w.app.askClaudeAgents = { [weak r] in r.map { stop($0.cleaner) }; return [] }
            await r.comeBack()
            #expect(r.w.task != nil && r.cleaner.stored.report == nil)
        }
    }

    @Test func whatNeedsTheSheet() async throws {
        let r = try Run(agreed: false)
        #expect(try r.cleaner.choose(.month) == CleanupTerms(period: .month, withConversations: false) && r.period == nil)
        try r.cleaner.agree(CleanupTerms(period: .month, withConversations: false))
        #expect(r.period == .month && r.cleaner.terms != nil)
        #expect(try r.cleaner.choose(.week) != nil && r.period == .month)  // shorter: asked first
        #expect(r.cleaner.chooseConversations(true)?.withConversations == true && r.cleaner.terms?.withConversations == false)
        try r.cleaner.agree(CleanupTerms(period: .week, withConversations: true))
        #expect(try r.cleaner.choose(.twoWeeks) == nil && r.cleaner.terms == CleanupTerms(period: .twoWeeks, withConversations: true))
        #expect(try r.cleaner.choose(.week) != nil)
        #expect(r.cleaner.chooseConversations(false) == nil && r.cleaner.terms?.withConversations == false)
        #expect(try r.cleaner.choose(nil) == nil && r.period == nil && !r.cleaner.needsConsent)
    }

    @Test func offerCountsAndTouchesNothing() async throws {
        let r = try Run(agreed: false)
        r.ahead = 0
        r.w.app.perform { s in s.tasks[s.tasks.firstIndex { $0.id == r.w.chat }!].conversationsPartial = true }
        let state = r.w.app.state, files = World.files(r.w.claude)
        let offer = await r.cleaner.offer(CleanupTerms(period: .twoWeeks, withConversations: false))
        #expect(offer.names == ["Чат/1"] && offer.old == 1 && offer.bytes > 0 && r.asked == 0)
        #expect(await r.cleaner.offer(CleanupTerms(period: .month, withConversations: false)) == CleanupOffer(names: [], old: 0, bytes: 0))
        #expect(r.w.app.state == state && World.files(r.w.claude) == files && r.saved == nil && r.period == nil)
    }

    /// Sub-chats first, then the parent, in one go and with one question to `claude`.
    @Test func familyGoesWhole() async throws {
        let r = try Run()
        r.w.app.perform { s in
            let sub = s.addTask(projectId: r.w.project, name: "sub")
            s.tasks[s.tasks.firstIndex { $0.id == sub }!].parentTaskId = r.w.chat
            s.archiveTask(id: sub, at: Date(timeIntervalSinceNow: -20 * 86400))
        }
        await r.announce()
        await r.comeBack()
        #expect(r.cleaner.stored.report?.gone.map(\.name) == ["sub", "Чат/1"] && r.asked == 1 && r.w.task == nil)
    }

    /// A closed sub-chat of the chat with one conversation begun in it, its file as old as the others.
    private func addSub(_ r: Run, _ name: String = "sub") throws -> (chat: UUID, conversation: String) {
        let id = UUID().uuidString.lowercased()
        try r.w.write("projects/-p/\(id).jsonl", id, age: 21 * 86400)
        var sub = UUID()
        r.w.app.perform { s in
            sub = s.addTask(projectId: r.w.project, name: name)
            s.tasks[s.tasks.firstIndex { $0.id == sub }!].parentTaskId = r.w.chat
            s.recordConversation(taskId: sub, ChatConversation(agent: .claude, id: id, origin: .here))
            s.archiveTask(id: sub, at: Date(timeIntervalSinceNow: -20 * 86400))
        }
        return (sub, id)
    }

    /// Seen on Friday, back on Monday: the row first, with a minute to say «Оставить»; nothing goes at the moment of return.
    @Test func lastMinuteWhenTheUserIsBack() async throws {
        let r = try Run()
        r.lastCall = .seconds(600)
        r.relaunch()
        await r.announce()
        r.cleaner.closeAnnouncement()
        #expect(r.cleaner.announcement == nil)
        await r.wake()
        #expect(r.cleaner.isLastCall && r.cleaner.announcement?.chats == [r.w.chat] && r.w.task != nil)  // though it was closed
        r.cleaner.announcementShown(active: true)
        r.cleaner.closeAnnouncement()
        #expect(r.cleaner.announcement == nil && r.cleaner.isLastCall)
        // Quit within the minute: it is given anew.
        r.relaunch()
        await r.wake()
        #expect(r.cleaner.isLastCall && r.cleaner.announcement != nil)
        r.cleaner.announcementShown(active: true)
        r.cleaner.keepAnnounced()
        #expect(r.cleaner.announcement == nil && !r.cleaner.isLastCall && r.w.task != nil)
    }

    /// The minute begins only in the active window, and not under the sheet with the names.
    @Test func lastMinuteWaitsForTheUser() async throws {
        let r = try Run()
        await r.announce()
        await r.wake()
        r.cleaner.announcementShown(active: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(r.cleaner.isLastCall && r.w.task != nil)
        r.cleaner.listShown(true)
        r.cleaner.announcementShown(active: true)
        #expect(r.cleaner.wake() == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(r.cleaner.isLastCall && r.w.task != nil)
        r.cleaner.listShown(false)
        r.cleaner.listShown(false)  // by the view and by its window
        #expect(await waitUntil { r.w.task == nil })
    }

    /// All of them stopped fitting before the minute began: no row to start it, yet the work is not stuck.
    @Test func lastMinuteOfNothingEnds() async throws {
        let r = try Run()
        await r.announce()
        await r.wake()
        #expect(r.cleaner.isLastCall)
        r.w.app.perform { s in s.tasks[s.tasks.firstIndex { $0.id == r.w.chat }!].pinned = true }
        #expect(r.cleaner.announcement == nil)
        await r.wake()
        #expect(!r.cleaner.isLastCall && r.cleaner.stored.announced == nil && r.w.task != nil)
    }

    /// The row counts only what would go at this moment, by any of the rules.
    @Test func rowCountsWhatStillFits() async throws {
        let r = try Run()
        let other = r.w.app.state.tasks.first { $0.name == "after" }!.id
        r.w.app.perform { $0.archiveTask(id: other, at: Date(timeIntervalSinceNow: -20 * 86400)) }
        await r.wake()
        #expect(r.cleaner.announcement?.chats.count == 2)
        r.w.app.perform { $0.recordConversation(taskId: other, ChatConversation(agent: .codex, id: "x", origin: .here)) }
        #expect(r.cleaner.announcement?.chats == [r.w.chat])
        r.w.app.conversationRemovalAllowed = false
        #expect(r.cleaner.announcement == nil)  // no row in a second Hangar
    }

    /// The parent's conversation is open in Claude: its sub-chat, which could go first, stays too — and the other way round.
    @Test func oneOfAFamilyStaysAllStay() async throws {
        for parent in [true, false] {
            let r = try Run(), sub = try addSub(r)
            await r.announce()
            r.w.app.processAlive = { _ in true }
            r.w.app.askClaudeAgents = { [session = parent ? r.w.own : sub.conversation] in [RunningClaude(pid: 4242, session: session)] }
            let state = r.w.app.state, files = World.files(r.w.claude)
            await r.comeBack()
            #expect(r.w.app.state == state && World.files(r.w.claude) == files)
            let why = Dictionary(uniqueKeysWithValues: (r.cleaner.stored.report?.stayed ?? []).map { ($0.name, $0.why) })
            #expect(why == ["sub": parent ? .family : .inUse, "Чат/1": parent ? .inUse : .family] && r.cleaner.stored.report?.gone == [])
        }
    }

    /// Cut short between two removals: what went is already in the saved report.
    @Test func reportIsWrittenAsItGoes() async throws {
        let r = try Run()
        _ = try addSub(r)
        await r.announce()
        let trash = r.w.app.chatTrash
        var seen: [[String]] = []
        let look: @MainActor () -> Void = { [weak r] in seen.append(r?.saved?.report?.gone.map(\.name) ?? []) }
        r.w.app.chatTrash = { path in
            DispatchQueue.main.sync { MainActor.assumeIsolated { look() } }
            try trash(path)
        }
        await r.comeBack()
        #expect(seen == [[], ["sub"]] && r.cleaner.stored.report?.gone.map(\.name) == ["sub", "Чат/1"])
    }

    /// As by hand: a copy that waits or is kept holds the chat, one given up does not.
    @Test func copyGivenUpDoesNotHoldTheChat() async throws {
        let r = try Run()
        r.w.waitForCopy([r.w.chat])
        await r.wake()
        #expect(r.cleaner.announcement == nil)
        r.w.app.givenUpRemovals = [r.w.app.state.pendingRemovals[0].id]
        r.ahead += 25 * 3600
        await r.wake()
        #expect(r.cleaner.announcement?.chats == [r.w.chat])
    }

    @Test func copyMustBeCertainlyGone() async throws {
        let repo = try await TempRepo.offMain()
        defer { repo.cleanup() }
        try await repo.git("branch", "x", in: repo.repo)
        let copy = repo.root + "/copy"
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: repo.repo), t = s.addTask(projectId: p, name: "t", mode: .worktree(path: copy, branch: "x", base: "main"))
        s.archiveTask(id: t)
        let w = try World()
        let app = World.app(s, root: w.root + "/git")
        #expect(await app.copiesGone() == [t])
        try await repo.git("worktree", "add", "-q", copy, "x", in: repo.repo)
        #expect(await app.copiesGone().isEmpty)
        try await repo.git("worktree", "move", copy, copy + "2", in: repo.repo)
        #expect(await app.copiesGone().isEmpty)  // elsewhere
        try await repo.git("worktree", "remove", copy + "2", in: repo.repo)
        #expect(await app.copiesGone() == [t])
        try FileManager.default.removeItem(atPath: repo.repo + "/.git")
        #expect(await app.copiesGone().isEmpty)  // git can't say
        #expect(AppState.volumeMounted("/tmp/x") && !AppState.volumeMounted("/Volumes/no-such-\(UUID())/x/y"))
    }

    // MARK: In the app: its own cleaner, config.toml and state.json

    /// Agreed to in the settings, looked at when a chat is closed; written at once, and back after a relaunch.
    @Test func wiredIntoTheApp() async throws {
        let r = try Run(agreed: false), app = r.w.app
        r.ahead = 0
        let cleaner = app.chatCleaner
        let terms = try #require(try cleaner.choose(.week))
        #expect(app.config.deleteClosedChats == nil && app.state.cleanup == CleanupState())  // nothing before the sheet's «Включить»
        try cleaner.agree(terms)
        #expect(app.config.deleteClosedChats == .week && HangarConfig.load(from: app.configURL).config.deleteClosedChats == .week)
        #expect(await waitUntil { cleaner.announcement?.chats == [r.w.chat] })
        #expect(app.hasStayingRows)
        let saved = try #require(r.w.saved)
        #expect(saved.cleanup == cleaner.stored && saved.cleanup.announced != nil)
        // «Оставить», and a day later another old chat is closed: only that one is announced.
        cleaner.keepAnnounced()
        r.ahead = 8 * 86400
        let other = app.state.tasks.first { $0.name == "after" }!.id
        app.perform { $0.archiveTask(id: other, at: Date()) }
        #expect(await waitUntil { cleaner.announcement?.chats == [other] })
        _ = try cleaner.choose(nil)
        #expect(app.config.deleteClosedChats == nil && cleaner.announcement == nil && !app.hasStayingRows)
    }

    /// Seen means the row is laid out and the window is in sight of the active app, whichever comes first.
    @Test func rowCountsAsSeenOnlyOnScreen() async throws {
        let r = try Run(), app = r.w.app
        var inSight = false
        app.screenShown = { inSight }
        await r.wake()
        let made = try #require(r.cleaner.announcement).made
        r.cleaner.rowAppeared(made)
        #expect(r.cleaner.stored.announced?.seen == nil)
        inSight = true
        r.cleaner.rowDisappeared(made)
        r.cleaner.rowMayBeSeen()
        #expect(r.cleaner.stored.announced?.seen == nil)
        r.cleaner.rowAppeared(made.addingTimeInterval(-1))  // an earlier announcement's
        #expect(r.cleaner.stored.announced?.seen == nil)
        r.cleaner.rowAppeared(made)
        #expect(r.cleaner.stored.announced?.seen != nil)
    }

    @Test func noReportRowInASecondHangar() async throws {
        let r = try Run()
        await r.announce()
        await r.comeBack()
        #expect(r.cleaner.report != nil)
        r.w.app.conversationRemovalAllowed = false
        #expect(r.cleaner.report == nil && r.cleaner.stored.report != nil)
    }

    @Test func wordsInBothLanguages() {
        let saved = L10n.language
        defer { L10n.language = saved }
        func all() -> [String] { CleanupStay.allCases.map(L10n.cleanupStay) }
        L10n.language = .ru
        #expect(L10n.deleteSubChats(1) == "1 подчат останется и станет обычным чатом.")
        #expect(L10n.deleteSubChats(3).hasPrefix("3 подчата останутся") && L10n.deleteSubChats(5).hasPrefix("5 подчатов"))
        #expect(L10n.cleanupInAMinute(8) == "Через минуту удалится до 8 чатов" && L10n.cleanupInAMinute(21) == "Через минуту удалится до 21 чата")
        #expect(L10n.cleanupInAMinute(1) == "Через минуту удалится 1 чат")
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        #expect(L10n.cleanupAfter(1, date).hasPrefix("1 чат удалится после ") && L10n.cleanupAfter(21, date).hasPrefix("До 21 чата"))
        #expect(L10n.cleanupNow(1) == "Сейчас под это подходит 1 чат:" && L10n.cleanupNow(3) == "Сейчас под это подходит до 3 чатов:")
        #expect(L10n.cleanupShort(8, date).hasPrefix("До 8 чатов удалится ") && L10n.cleanupShort(21, nil) == "Через минуту — до 21 чата")
        let ru = all()
        L10n.language = .en
        #expect(L10n.deleteSubChats(1) == "1 sub-chat stays and becomes an ordinary chat." && L10n.deleteSubChats(2).hasPrefix("2 sub-chats stay"))
        #expect(L10n.cleanupNow(1) == "1 chat fits now:" && L10n.cleanupAfter(8, date).hasPrefix("Up to 8 chats will be deleted after "))
        #expect(zip(ru, all()).allSatisfy { !$0.isEmpty && !$1.isEmpty && $0 != $1 })
    }
}
