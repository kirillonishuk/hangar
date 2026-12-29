import AppKit
import Exec
import Foundation
import Testing
@testable import HangarUI
import TestSupport
@testable import Workspace

/// The sheet of «Удалить навсегда» without its view (HD-192), over the same stand-in folders as the engine's tests.
@MainActor @Suite struct DeleteChatModelTests {
    typealias World = ChatRemovalTests.World

    private final class Ends { var list: [DeleteChatModel.End] = [] }

    private func open(_ w: World, copy: (@MainActor () async -> Bool)? = nil) -> (DeleteChatModel, Ends) {
        let ends = Ends()
        let model = DeleteChatModel(app: w.app, task: w.task!, delays: (.milliseconds(1), .milliseconds(20)), removeCopy: copy) { ends.list.append($0) }
        return (model, ends)
    }

    private func until(_ what: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<2000 where !what() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(what(), "timed out", sourceLocation: sourceLocation)
    }

    private func ready(_ w: World, copy: (@MainActor () async -> Bool)? = nil) async -> (DeleteChatModel, Ends) {
        let (model, ends) = open(w, copy: copy)
        model.start()
        await until { model.canDelete }
        return (model, ends)
    }

    /// All conversations begun here, no copy, nothing in the way.
    private func ordinary() throws -> World {
        let w = try World()
        w.app.perform { s in
            let i = s.tasks.firstIndex { $0.id == w.chat }!
            s.tasks[i].conversations = [ChatConversation(agent: .claude, id: w.own, origin: .here)]
            s.tasks[i].mode = .mainFolder
        }
        return w
    }

    @Test func ordinaryChatIsCalm() async throws {
        let w = try ordinary()
        let (m, _) = await ready(w)
        #expect(m.own.count == 1 && m.ownLabel == L10n.deleteConversations(L10n.fileSize(m.own[0].bytes)))
        #expect(m.others.isEmpty && !m.offersCopy && m.notes.isEmpty && m.stays.isEmpty && !m.canCheckAgain && !m.changed && m.progress == nil)
        #expect(m.explanation == [L10n.deleteConversationsStay])
        m.ownTicked = true
        #expect(m.explanation == [L10n.deleteFreesSpace, L10n.deleteCloseOthers])
    }

    @Test func chatWithoutConversations() async throws {
        let w = try ordinary()
        // Only its tab still knows of one, and that was never written.
        w.app.perform { s in s.tasks[s.tasks.firstIndex { $0.id == w.chat }!].conversations = [] }
        try FileManager.default.removeItem(atPath: w.claude + "/projects")
        try FileManager.default.createDirectory(atPath: w.claude + "/projects", withIntermediateDirectories: true)
        let (m, ends) = await ready(w)
        #expect(m.own.isEmpty && m.others.isEmpty && m.explanation == [L10n.deleteTaskInfo])
        await m.delete()
        #expect(ends.list == [.deleted(withConversations: false)] && w.task == nil)
    }

    @Test func nothingIsTickedAtFirst() async throws {
        let w = try World()
        let files = World.files(w.claude)
        let (m, ends) = await ready(w, copy: { Issue.record("copy"); return true })
        #expect(!m.ownTicked && !m.otherTicked && !m.copyTicked && m.offersCopy)
        #expect(m.own.map(\.conversation.id) == [w.own] && Set(m.others.map(\.conversation.id)) == [w.foreign, w.unknown])
        await m.delete()
        #expect(ends.list == [.deleted(withConversations: false)])
        #expect(World.files(w.claude) == files)
    }

    @Test func onlyWhatIsTickedGoes() async throws {
        let w = try World()
        let (m, ends) = await ready(w)
        m.otherTicked = true
        await m.delete()
        #expect(ends.list == [.deleted(withConversations: true)])
        let left = World.files(w.claude).keys
        #expect(left.contains { $0.contains(w.own) } && !left.contains { $0.contains(w.foreign) || $0.contains(w.unknown) })
    }

    @Test func everyReasonIsToldInBothLanguages() {
        let files: [ChatFilesError] = [.symlink("a/b"), .unreadable("a/b"), .changed("a/b"), .otherVolume("a/b"), .noPermission("a/b"), .occupied("a/b"),
                                       .system("a/b", code: 1), .protected("a/b")]
        let reasons: [StayReason] = [.otherChat("X"), .recent, .usedSince, .running, .unknownIfRunning, .copying, .notFound, .onlyLookedAt, .oddId,
                                     .codex, .onServer, .folderUnknown, .notAllowed] + files.map(StayReason.files)
        let errors: [ChatRemovalError] = files.map(ChatRemovalError.files) + [.state("why"), .trash("why"), .takenBack]
        let saved = L10n.language
        defer { L10n.language = saved }
        func all() -> [String] { reasons.flatMap { [L10n.stays($0).short, L10n.stays($0).full] } + errors.map(L10n.removalFailed) }
        L10n.language = .ru
        let ru = all()
        L10n.language = .en
        let en = all()
        for (a, b) in zip(ru, en) { #expect(!a.isEmpty && !b.isEmpty && a != b && !a.contains("%") && !b.contains("%")) }
        #expect(L10n.stays(.otherChat("X")).short.contains("X") && L10n.stays(.files(.symlink("a/b"))).full.contains("a/b"))
    }

    @Test func changedTakesTheTickOnlyFromWhatChanged() async throws {
        let w = try World()
        let (m, ends) = await ready(w)
        (m.ownTicked, m.otherTicked) = (true, true)
        try w.write("projects/-p/\(w.own).jsonl", "new words", age: 5)
        let files = World.files(w.claude)
        await m.delete()
        #expect(m.changed && m.canDelete && ends.list.isEmpty && w.task != nil)
        #expect(!m.ownTicked && m.otherTicked && m.own.isEmpty)
        #expect(m.stays.contains { $0.reason.hasPrefix(L10n.stays(.recent).short) })
        #expect(World.files(w.claude) == files)
        // Agreed to as it is now.
        await m.delete()
        #expect(ends.list == [.deleted(withConversations: true)])
        #expect(World.files(w.claude).keys.contains { $0.contains(w.own) })
    }

    @Test func lateAnswerAfterCancel() async throws {
        let w = try World()
        var release: CheckedContinuation<Void, Never>?
        var asked = 0
        w.app.askClaudeAgents = { asked += 1; await withCheckedContinuation { release = $0 }; return [] }
        let (m, ends) = open(w)
        m.start()
        #expect(m.isChecking && !m.canDelete && m.progress == L10n.checkingConversations)
        await until { release != nil && m.progress == L10n.askingClaude }
        await m.delete()  // not before the answer
        m.cancel()
        #expect(ends.list == [.cancelled])
        release?.resume()
        try await Task.sleep(for: .milliseconds(50))
        #expect(ends.list == [.cancelled] && !m.canDelete && w.task != nil)
        m.start()
        try await Task.sleep(for: .milliseconds(50))
        #expect(ends.list == [.cancelled] && asked == 1)  // a closed sheet asks nothing more
    }

    @Test func checkAgain() async throws {
        let w = try World()
        w.app.askClaudeAgents = { [RunningClaude(pid: 4242, session: w.own)] }
        w.app.processAlive = { _ in true }
        let (m, _) = await ready(w)
        #expect(m.own.isEmpty && m.canCheckAgain && m.stays.count == 1)
        m.otherTicked = true
        w.app.askClaudeAgents = { [] }
        m.start()
        #expect(m.isChecking && !m.stays.isEmpty)  // what is known stays on the screen meanwhile
        await until { m.canDelete }
        #expect(m.own.count == 1 && m.stays.isEmpty && !m.canCheckAgain && m.otherTicked && !m.ownTicked)
    }

    @Test func rowsOfWhatStays() async throws {
        let w = try World()
        let line = #"{"type":"user","timestamp":"2026-12-01T10:00:00Z","message":{"content":"Почини вход"}}"#
        try w.write("projects/-p/\(w.own).jsonl", line, age: 5)
        w.app.perform { s in
            for n in 0..<3 { s.recordConversation(taskId: w.chat, ChatConversation(agent: .codex, id: "c\(n)", origin: .here)) }
        }
        let (m, _) = await ready(w)
        let rows = m.stays
        #expect(rows.count == 2 && rows[0].title == "Почини вход" && rows[0].reason.hasPrefix(L10n.stays(.recent).short + " · "))
        #expect(rows[1].title == L10n.conversationCount(3) && rows[1].reason == L10n.stays(.codex).short)
    }

    @Test func namesUnderOthersAreCut() async throws {
        let w = try World()
        for n in 0..<6 {
            let id = UUID().uuidString.lowercased()
            try w.write("projects/-p/\(id).jsonl", "\(n)")
            w.app.perform { $0.recordConversation(taskId: w.chat, ChatConversation(agent: .claude, id: id, origin: .resumed)) }
        }
        let (m, _) = await ready(w)
        #expect(m.others.count == 8 && m.otherTitles.count == Theme.deleteTitlesShown && m.otherTitles.last == L10n.moreCount(4))
    }

    @Test func notesOnlyWhenTheyApply() async throws {
        let w = try World()
        w.app.perform { s in
            let sub = s.addTask(projectId: w.project, name: "sub")
            s.tasks[s.tasks.firstIndex { $0.id == sub }!].parentTaskId = w.chat
            s.addTask(projectId: w.project, name: "sharer", mode: .worktree(path: "/p.worktrees/x", branch: "x", base: "main"))
            s.tasks[s.tasks.firstIndex { $0.id == w.chat }!].conversationsPartial = true
        }
        let (m, ends) = await ready(w)
        #expect(m.notes == [L10n.deletePartial, L10n.deleteSubChats(1), L10n.deleteSharedCopy("sharer")])
        await m.delete()
        #expect(ends.list == [.deleted(withConversations: false)] && w.app.state.tasks.contains { $0.name == "sub" })
    }

    @Test func folderThatWaitsOrStays() async throws {
        let w = try World()
        w.waitForCopy([w.chat])
        var (m, ends) = open(w)
        m.start()
        #expect(m.phase == .refused(text: L10n.deleteCopyWaits, path: nil) && !m.canDelete)
        w.app.perform { $0.pendingRemovals[0].refuse(.changed) }
        (m, ends) = open(w)
        #expect(m.phase == .refused(text: L10n.deleteCopyKept, path: "/x"))
        m.cancel()
        #expect(ends.list == [.cancelled] && w.task != nil)
        // Its row is dismissed, or the folder is Hangar's own by now.
        w.app.perform { $0.pendingRemovals = [] }
        (m, ends) = await ready(w)
        // It begins to wait while the sheet is open.
        w.waitForCopy([w.chat])
        await m.delete()
        #expect(m.phase == .refused(text: L10n.deleteCopyWaits, path: nil) && w.task != nil)
    }

    /// Without the server the copy neither goes nor comes back: the server is named, not only a row.
    @Test func copyOnAServerThatIsAway() async throws {
        let w = try World()
        w.waitForCopy([w.chat], host: "dev")
        func phase() -> DeleteChatModel.Phase { open(w).0.phase }
        #expect(phase() == .refused(text: L10n.deleteCopyAway("dev"), path: nil))
        w.app.perform { $0.pendingRemovals[0].failure = "ssh" }  // its row comes with the connection only
        #expect(phase() == .refused(text: L10n.deleteCopyAway("dev"), path: nil))
        w.app.perform { $0.pendingRemovals[0].refuse(.changed) }
        #expect(phase() == .refused(text: L10n.deleteCopyKeptAway("dev"), path: "/x"))
    }

    @Test func failureSaysWhereThingsAre() async throws {
        let w = try World()
        w.app.chatTrash = { _ in throw CocoaError(.fileWriteNoPermission) }
        let files = World.files(w.claude)
        let (m, ends) = await ready(w, copy: { true })
        (m.ownTicked, m.copyTicked) = (true, true)
        await m.delete()
        guard case .failed(let text, nil) = m.phase else { Issue.record("\(m.phase)"); return }
        #expect(text.contains(L10n.deleteAllBack) && text.hasSuffix(L10n.deleteCopyGone))
        #expect(w.task != nil && World.files(w.claude) == files && ends.list.isEmpty)
        m.cancel()
        #expect(ends.list == [.cancelled])
        // Something new is at its old place: that file waits in a folder the sheet names.
        let old = w.claude + "/projects/-p/\(w.own).jsonl"
        w.app.chatTrash = { _ in
            try "new".write(toFile: old, atomically: false, encoding: .utf8)
            throw CocoaError(.fileWriteNoPermission)
        }
        let (again, _) = await ready(w)
        again.ownTicked = true
        await again.delete()
        guard case .failed(let where_, let folder?) = again.phase else { Issue.record("\(again.phase)"); return }
        #expect(where_.contains(L10n.deleteSomeLeft) && FileManager.default.fileExists(atPath: folder))
    }

    /// The copy first; when it stays, so does the chat with everything it has.
    @Test func copyComesFirst() async throws {
        let w = try World()
        let files = World.files(w.claude)
        let (m, ends) = await ready(w, copy: { false })
        (m.ownTicked, m.copyTicked) = (true, true)
        await m.delete()
        #expect(ends.list == [.nothing] && w.task != nil && World.files(w.claude) == files)
        var seen = false
        let (n, done) = await ready(w, copy: { seen = w.task != nil; return true })
        n.copyTicked = true
        await n.delete()
        #expect(seen && done.list == [.deleted(withConversations: false)] && w.task == nil)
    }

    @Test func openedAgainMeanwhile() async throws {
        let w = try World()
        let (m, ends) = await ready(w)
        w.app.perform { $0.restoreTask(id: w.chat) }
        await m.delete()
        #expect(ends.list == [.nothing] && w.task != nil)
    }

    @Test func nothingClosesTheSheetWhileItDeletes() async throws {
        let w = try World()
        let (m, ends) = await ready(w)
        m.ownTicked = true
        var release: CheckedContinuation<Void, Never>?
        w.app.askClaudeAgents = { await withCheckedContinuation { release = $0 }; return [] }
        let work = Task { await m.delete() }
        await until { release != nil && m.progress == L10n.askingClaude }
        m.cancel()
        m.start()
        #expect(m.isDeleting && ends.list.isEmpty)
        #expect(!quitWaitsForMove(moving: !w.app.movingConversations.isEmpty, forced: false, waited: 0))  // it only checks
        release?.resume()
        await work.value
        #expect(ends.list == [.deleted(withConversations: true)])
    }

    /// ⌘Q in the middle of a move, at once or after «Выйти» in the question (an open sheet has one too): quitting comes right
    /// after the move, and no other chat starts.
    @Test(arguments: [false, true]) func quitComesAfterTheMove(asked: Bool) async throws {
        let w = try World()
        let (m, ends) = await ready(w)
        m.ownTicked = true
        let question = QuitQuestion(app: w.app), app = w.app
        if asked { app.diffUnsaved = { 1 } }
        var replies: [String] = [], answer: NSApplication.TerminateReply?, questions = 0, waited = false
        func quit(forced: Bool = false) -> NSApplication.TerminateReply {
            question.shouldTerminate(creating: false, forced: forced, refuse: {}, ask: { _, then in questions += 1; then(true) },
                                     reply: { replies.append($0 ? app.movingConversations.isEmpty ? "quit" : "early" : "stay") })
        }
        let trash = app.chatTrash
        let press: @MainActor () -> Void = {
            #expect(quit(forced: true) == .terminateNow)  // SIGTERM: at once
            #expect(question.answer(reason: OSType(kAEShutDown), typed: false, creating: false) == (asked ? .ask : .waitForMove))
            answer = quit()
            // One more ⌘Q is not handed to AppKit; the Mac going down is told no and waits too.
            waited = question.route(sheetOpen: false) == .alreadyQuitting && question.answer(reason: OSType(kAEShutDown), typed: false, creating: false) == .keepQuestion
        }
        app.chatTrash = { path in
            DispatchQueue.main.sync { MainActor.assumeIsolated { press() } }
            Thread.sleep(forTimeInterval: 0.1)
            try trash(path)
        }
        await m.delete()
        await until { !replies.isEmpty }
        #expect(waited && !question.waitsForMove)
        #expect(answer == .terminateLater && replies == ["quit"] && questions == (asked ? 1 : 0))
        #expect(ends.list == [.deleted(withConversations: true)] && w.task == nil)
        let other = app.state.tasks[0].id
        app.perform { $0.archiveTask(id: other) }
        #expect(await app.removeChat(other, moving: [], shown: []) != .removed && app.state.tasks.contains { $0.id == other })
        #expect(asked || quit() == .terminateNow)  // nothing on its way: no wait
    }

    @Test func launchFindsInterruptedRemovalsForTheOwnerOfTheState() async throws {
        let w = try World()
        for name in ["a", "b"] {
            try FileManager.default.createDirectory(atPath: w.state + "/Removing/\(name)/projects", withIntermediateDirectories: true)
            try Data().write(to: URL(fileURLWithPath: w.state + "/Removing/\(name)/projects/x.jsonl"))
            await w.app.lookAfterChatsAtLaunch()
            #expect(w.app.interruptedRemoval.map(realPath) == realPath(w.state + (name == "a" ? "/Removing/a" : "/Removing")) && w.app.hasStayingRows)
        }
        w.app.interruptedRemoval = nil
        w.app.conversationRemovalAllowed = false
        await w.app.lookAfterChatsAtLaunch()
        #expect(w.app.interruptedRemoval == nil)
    }

    @Test func quitWaitsOnlyForAMove() {
        #expect(!quitWaitsForMove(moving: false, forced: false, waited: 0))
        #expect(quitWaitsForMove(moving: true, forced: false, waited: 0))
        #expect(!quitWaitsForMove(moving: true, forced: true, waited: 0))
        #expect(!quitWaitsForMove(moving: true, forced: false, waited: 10))
    }
}
