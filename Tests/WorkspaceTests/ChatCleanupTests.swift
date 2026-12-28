import Foundation
import Testing
@testable import Workspace

/// Which closed chats go by themselves, and when (HD-192): pure functions of the state and the clock.
@Suite struct ChatCleanupTests {
    private static let start = Date(timeIntervalSince1970: 1_780_000_000)
    private static let hour: TimeInterval = 3600, day: TimeInterval = 86400
    private var start: Date { Self.start }

    private struct World {
        var s = WorkspaceState()
        var c = CleanupState()
        let project: UUID, chat: UUID
        var gone: Set<UUID> = []
        var blocked: [UUID: CleanupStay] = [:]

        /// One chat closed 20 days ago; 14 days agreed to.
        init() {
            project = s.addProject(name: "p", path: "/p")
            chat = s.addTask(projectId: project, name: "old")
            s.recordConversation(taskId: chat, ChatConversation(agent: .claude, id: "a", origin: .here))
            s.archiveTask(id: chat, at: start.addingTimeInterval(-20 * day))
            c.agree(CleanupTerms(period: .twoWeeks, withConversations: true), now: start)
        }
        mutating func edit(_ id: UUID? = nil, _ change: (inout HangarTask) -> Void) { change(&s.tasks[s.tasks.firstIndex { $0.id == id ?? chat }!]) }
        func chats(_ now: Date = start) -> (go: [UUID], stay: [UUID: CleanupStay]) {
            cleanupChats(in: s, period: .twoWeeks, cleanup: c, copiesGone: gone, blocked: blocked, now: now)
        }
        mutating func add(_ name: String, parent: UUID? = nil, closed: TimeInterval? = 20) -> UUID {
            let id = s.addTask(projectId: project, name: name)
            edit(id) { $0.parentTaskId = parent }
            if let closed { s.archiveTask(id: id, at: start.addingTimeInterval(-closed * day)) }
            return id
        }
    }

    private func expect(_ why: CleanupStay, sourceLocation: SourceLocation = #_sourceLocation, _ change: (inout World) -> Void) {
        var w = World()
        #expect(w.chats().go == [w.chat], sourceLocation: sourceLocation)
        change(&w)
        let r = w.chats()
        #expect(!r.go.contains(w.chat) && r.stay[w.chat] == why, "\(String(describing: r.stay[w.chat]))", sourceLocation: sourceLocation)
    }

    // MARK: Which

    @Test func everyReasonToStay() {
        expect(.open) { $0.s.restoreTask(id: $0.chat) }
        expect(.early) { $0.edit { $0.archivedAt = start.addingTimeInterval(-13.9 * Self.day) } }
        expect(.early) { $0.edit { $0.archivedAt = start.addingTimeInterval(40 * Self.day) } }
        expect(.early) { $0.edit { $0.archivedAt = nil } }
        expect(.pinned) { $0.edit { $0.pinned = true } }
        expect(.codex) { $0.s.recordConversation(taskId: $0.chat, ChatConversation(agent: .codex, id: "x", origin: nil)) }
        expect(.codex) { w in w.s.addResumeTab(taskId: w.chat, kind: .codex, cwd: "/p", sessionId: "y") }
        expect(.shared) { w in
            let other = w.add("other", closed: nil)
            w.s.recordConversation(taskId: other, ChatConversation(agent: .claude, id: "A", origin: .resumed))
        }
        expect(.copy) { $0.edit { $0.mode = .worktree(path: "/x", branch: "x", base: "main") } }
        expect(.copyWaits) { $0.blocked = [$0.chat: .copyWaits] }
        expect(.busy) { $0.blocked = [$0.chat: .busy] }
        expect(.server) { w in
            let p = w.s.addRemoteProject(name: "r", host: "dev", path: "/r")
            w.edit { $0.projectId = p }
        }
    }

    @Test func copyKnownToBeGone() {
        var w = World()
        w.edit { $0.mode = .worktree(path: "/x", branch: "x", base: "main") }
        w.gone = [w.chat]
        #expect(w.chats().go == [w.chat])
    }

    @Test func withoutADateCountsFromTurningOn() {
        var w = World()
        w.edit { $0.archivedAt = nil }
        #expect(w.chats(start.addingTimeInterval(14 * Self.day - 1)).go.isEmpty)
        #expect(w.chats(start.addingTimeInterval(14 * Self.day)).go == [w.chat])
        w.c.agree(CleanupTerms(period: .twoWeeks, withConversations: false), now: start.addingTimeInterval(10 * Self.day))
        #expect(w.chats(start.addingTimeInterval(14 * Self.day)).go == [w.chat])  // still on since the first day
    }

    /// The parent would otherwise wait for its sub-chats for ever.
    @Test func subChatsGoBeforeTheirParent() {
        var w = World()
        let child = w.add("child", parent: w.chat), grandchild = w.add("grandchild", parent: child), other = w.add("other")
        #expect(w.chats().go == [grandchild, child, w.chat, other])
        w.edit(grandchild) { $0.pinned = true }
        let r = w.chats()
        #expect(r.go == [other] && r.stay == [grandchild: .pinned, child: .family, w.chat: .family])
        w.edit(grandchild) { $0.pinned = false; $0.archived = false }
        #expect(w.chats().go == [other])
        // A parent deleted by hand, and a loop in the file.
        w.edit(grandchild) { $0.archived = true; $0.parentTaskId = UUID() }
        #expect(Set(w.chats().go) == [grandchild, child, w.chat, other])
        w.edit { $0.parentTaskId = child }
        #expect(Set(w.chats().go) == [grandchild, child, w.chat, other])
    }

    @Test func keptUntilClosedAgain() {
        var w = World()
        _ = w.c.look(fitting: [w.chat], terms: w.c.agreed!, now: start)
        w.c.keepAnnounced(now: start)
        #expect(w.c.announced == nil && w.chats(start.addingTimeInterval(300 * Self.day)).stay[w.chat] == .kept)
        w.edit { $0.archivedAt = start.addingTimeInterval(Self.day) }
        #expect(w.chats(start.addingTimeInterval(16 * Self.day)).go == [w.chat])
    }

    @Test func whatCouldNotGoRestsAWeek() {
        var w = World()
        w.c.rest(w.chat, now: start)
        #expect(w.chats(start.addingTimeInterval(6 * Self.day)).stay[w.chat] == .resting)
        #expect(w.chats(start.addingTimeInterval(7 * Self.day)).go == [w.chat])
        #expect(w.chats(start.addingTimeInterval(-Self.hour)).go == [w.chat])  // the clock went back: no endless rest
        w.c.forget(besides: [])
        #expect(w.c.resting.isEmpty)
    }

    // MARK: When

    @Test func offUnlessAgreed() {
        var c = CleanupState()
        #expect(CleanupPeriod.allCases.map(\.rawValue) == [7, 14, 30])
        #expect(c.terms(.week) == nil && !c.isDue(.week, now: start))  // the period came with the config, or the state was lost
        c.agree(CleanupTerms(period: .twoWeeks, withConversations: true), now: start)
        #expect(c.terms(nil) == nil && !c.isDue(nil, now: start))
        #expect(c.terms(.week) == nil && !c.isDue(.week, now: start))  // shorter than agreed
        #expect(c.terms(.month) == CleanupTerms(period: .month, withConversations: true) && c.isDue(.month, now: start))
        c.turnOff()
        #expect(c.terms(.month) == nil && c == CleanupState())
    }

    private let terms = CleanupTerms(period: .twoWeeks, withConversations: true)
    private let a = UUID(), b = UUID()

    /// Announced at `start`; seen an hour later.
    private func announced(seen: Bool = true) -> CleanupState {
        var c = CleanupState()
        c.agree(terms, now: start)
        #expect(c.isDue(.twoWeeks, now: start))
        #expect(c.look(fitting: [a, b], terms: terms, now: start) == nil)
        #expect(c.announced?.chats == [a, b] && c.announced?.seen == nil)
        if seen { c.sawAnnouncement(now: start.addingTimeInterval(Self.hour)) }
        return c
    }

    @Test func goesADayAfterItWasSeen() {
        var c = announced()
        c.sawAnnouncement(now: start.addingTimeInterval(5 * Self.hour))  // seen again: the first time counts
        let almost = start.addingTimeInterval(25 * Self.hour - 1), then = start.addingTimeInterval(25 * Self.hour)
        #expect(!c.isDue(.twoWeeks, now: almost))
        var early = c
        #expect(early.look(fitting: [a, b], terms: terms, now: almost) == nil && early.announced == c.announced)
        #expect(c.isDue(.twoWeeks, now: then))
        var none = c
        #expect(none.look(fitting: [], terms: terms, now: then) == [])  // its time came, and that is to be told
        // One no longer fits, one is new: neither goes.
        #expect(c.look(fitting: [UUID(), b], terms: terms, now: then) == [b])
    }

    @Test func neverSeenNeverGoes() {
        var c = announced(seen: false)
        for n in 1...30 {
            let now = start.addingTimeInterval(Double(n) * Self.day)
            #expect(c.isDue(.twoWeeks, now: now) && c.look(fitting: [a, b], terms: terms, now: now) == nil)
        }
        #expect(c.announced?.seen == nil)
    }

    @Test func closingTheRowCountsAsSeen() {
        var c = announced(seen: false)
        c.closeAnnouncement(now: start)
        #expect(c.announced?.seen == start && c.announced?.closed == true)
        #expect(c.look(fitting: [a], terms: terms, now: start.addingTimeInterval(Self.day)) == [a])
    }

    /// A week asleep, months without Hangar, the clock moved far ahead.
    @Test func oldAnnouncementIsMadeAnew() {
        for days in [7.1, 60, 4000] {
            var c = announced()
            let now = start.addingTimeInterval(days * Self.day + Self.hour)
            #expect(c.isDue(.twoWeeks, now: now) && c.look(fitting: [a], terms: terms, now: now) == nil)
            #expect(c.announced?.chats == [a] && c.announced?.seen == nil)
        }
        var c = announced()
        #expect(c.look(fitting: [a], terms: terms, now: start.addingTimeInterval(6 * Self.day)) == [a])
    }

    @Test func clockMovedBack() {
        var c = announced()
        let past = start.addingTimeInterval(-10 * Self.day)
        #expect(c.isDue(.twoWeeks, now: past) && c.look(fitting: [a], terms: terms, now: past) == nil)
        #expect(c.announced?.seen == nil && c.lastCheck == past)
        #expect(!c.isDue(.twoWeeks, now: past.addingTimeInterval(Self.hour)))
        // Ahead by mistake, seen there, and right again.
        c.sawAnnouncement(now: start.addingTimeInterval(900 * Self.day))
        #expect(c.look(fitting: [a], terms: terms, now: start) == nil && c.announced?.seen == nil)
    }

    /// Spans, not dates: a day with 23 or 25 hours, or a flight, moves nothing.
    @Test func timeZonesDoNotMatter() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        // The night the clocks go forward: 24 hours by the calendar are 23.
        let evening = try #require(utc.date(from: DateComponents(year: 2027, month: 3, day: 27, hour: 20)))
        let next = try #require(utc.date(from: DateComponents(year: 2027, month: 3, day: 28, hour: 20)))
        #expect(next.timeIntervalSince(evening) == 23 * Self.hour)
        var c = CleanupState()
        c.agree(terms, now: evening)
        _ = c.look(fitting: [a], terms: terms, now: evening)
        c.sawAnnouncement(now: evening)
        #expect(!c.isDue(.twoWeeks, now: next) && c.look(fitting: [a], terms: terms, now: next) == nil)
        #expect(c.look(fitting: [a], terms: terms, now: next.addingTimeInterval(Self.hour)) == [a])
    }

    @Test func onceADay() {
        var c = CleanupState()
        c.agree(terms, now: start)
        #expect(c.look(fitting: [], terms: terms, now: start) == nil && c.announced == nil)
        #expect(!c.isDue(.twoWeeks, now: start) && !c.isDue(.twoWeeks, now: start.addingTimeInterval(Self.day - 1)))
        #expect(c.isDue(.twoWeeks, now: start.addingTimeInterval(Self.day)))
    }

    @Test func otherTermsDropTheAnnouncement() {
        let later = start.addingTimeInterval(30 * Self.hour)
        // By hand in the config: it is not shown, and nothing announced under the old terms goes.
        var c = announced()
        #expect(c.announcement(.twoWeeks) != nil && c.announcement(.month) == nil && c.announcement(nil) == nil && c.announcement(.week) == nil)
        #expect(c.look(fitting: [a, b], terms: c.terms(.month)!, now: later) == nil && c.announced?.seen == nil)
        // In the settings: the same, looked at again at once.
        c = announced()
        c.agree(CleanupTerms(period: .twoWeeks, withConversations: false), now: later)
        #expect(c.announced == nil && c.isDue(.twoWeeks, now: later))
        c = announced()
        c.turnOff()
        #expect(c.announced == nil && !c.isDue(.twoWeeks, now: later))
    }

    /// The report grows as the work goes and stays until it is closed; a chat is in it once.
    @Test func reportGathers() throws {
        var c = announced()
        c.stayed(.init(chat: a, name: "x", why: .copy))
        c.stayed(.init(chat: a, name: "x", why: .shared))
        c.stayed(.init(chat: b, name: "y", why: .copy))
        c.went(b, .init(name: "y", branch: "b", conversationsLeft: 1))
        #expect(c.report?.stayed.map(\.why) == [.shared] && c.report?.gone.map(\.name) == ["y"])
        c.finish()
        #expect(try JSONDecoder().decode(CleanupState.self, from: JSONEncoder().encode(c)) == c)
        #expect(c.announced == nil && c.report?.gone.count == 1)
        c.closeReport()
        #expect(c.report == nil)
    }

    @Test func dayOfTheAnnouncement() {
        let c = announced(), seen = start.addingTimeInterval(Self.hour)
        #expect(c.deadline(now: start) == seen.addingTimeInterval(Self.day) && announced(seen: false).deadline(now: start) == start.addingTimeInterval(Self.day))
        #expect(!c.isOver(.twoWeeks, now: seen.addingTimeInterval(Self.day - 1)) && c.isOver(.twoWeeks, now: seen.addingTimeInterval(Self.day)))
        #expect(!c.isOver(.month, now: seen.addingTimeInterval(Self.day)) && !c.isOver(.twoWeeks, now: seen.addingTimeInterval(7.1 * Self.day)))
        #expect(!announced(seen: false).isOver(.twoWeeks, now: start.addingTimeInterval(3 * Self.day)))
    }

    @Test func families() {
        var w = World()
        let child = w.add("child", parent: w.chat), other = w.add("other")
        #expect(cleanupFamilies(w.chats().go, in: w.s) == [[child, w.chat], [other]])
    }

    /// Something of a newer version in it never breaks the state. Where it decides over a deletion, all of it is off; an unread
    /// report is only a report less. A state from before HD-192, or written over by an older version: off.
    @Test func readFromTheState() throws {
        var c = announced()
        c.keepAnnounced(now: start)
        c.stayed(.init(chat: a, name: "x", why: .copy))
        var w = WorkspaceState()
        w.addProject(name: "p", path: "/p")
        w.cleanup = c
        func reread(_ change: (inout [String: Any]) -> Void) throws -> WorkspaceState {
            var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(w)) as? [String: Any])
            var cleanup = try #require(json["cleanup"] as? [String: Any])
            change(&cleanup)
            json["cleanup"] = cleanup.isEmpty ? nil : cleanup
            return try JSONDecoder().decode(WorkspaceState.self, from: JSONSerialization.data(withJSONObject: json))
        }
        #expect(try reread { _ in } == w)
        #expect(try reread { $0 = [:] }.cleanup == CleanupState())
        let noReport = try reread { $0["report"] = ["gone": [], "stayed": [["chat": UUID().uuidString, "name": "x", "why": "tired"]]] }
        #expect(noReport.cleanup.report == nil && noReport.cleanup.agreed == c.agreed && noReport.cleanup.kept == c.kept)
        for broken: (inout [String: Any]) -> Void in [
            { $0["kept"] = "all" }, { $0["agreed"] = ["period": 3, "withConversations": true] }, { $0["announced"] = ["chats": "?"] },
        ] {
            let read = try reread(broken)
            #expect(read.cleanup == CleanupState() && read.projects == w.projects)
        }
    }

    /// Who stays and why, asked of every chat about every other one: slow with hundreds of them, plain to read.
    private func oneByOne(_ w: World, now: Date) -> [UUID: CleanupStay] {
        func why(_ t: HangarTask) -> CleanupStay? {
            guard t.archived else { return .open }
            guard let since = t.archivedAt ?? w.c.agreedAt, now.timeIntervalSince(since) >= CleanupPeriod.twoWeeks.interval else { return .early }
            if t.pinned { return .pinned }
            if let kept = w.c.kept[t.id], t.archivedAt.map({ $0 <= kept }) ?? true { return .kept }
            if w.s.projects.first(where: { $0.id == t.projectId })?.host != nil { return .server }
            let all = t.conversations + t.tabConversations
            if all.contains(where: { $0.agent == .codex }) || t.allLeaves.contains(where: { $0.kind == .codex }) { return .codex }
            if all.contains(where: { w.s.conversationHolder($0.agent, $0.id, besides: t.id) != nil }) { return .shared }
            if case .worktree = t.mode, !w.gone.contains(t.id) { return .copy }
            return w.blocked[t.id]
        }
        func root(_ id: UUID) -> UUID {
            var id = id
            while let p = w.s.tasks.first(where: { $0.id == id })?.parentTaskId, w.s.tasks.contains(where: { $0.id == p }) { id = p }
            return id
        }
        let own = Dictionary(uniqueKeysWithValues: w.s.tasks.map { ($0.id, why($0)) })
        let stuck = Set(own.filter { $0.value != nil }.keys.map(root))
        return Dictionary(uniqueKeysWithValues: w.s.tasks.compactMap { t in (own[t.id]! ?? (stuck.contains(root(t.id)) ? .family : nil)).map { (t.id, $0) } })
    }

    /// `count` chats of every kind: families, conversations in two chats (by the list or a tab, in either case), pinned, open, Codex, a server, copies.
    private func mixed(_ count: Int, _ random: inout some RandomNumberGenerator) -> World {
        var w = World()
        let server = w.s.addRemoteProject(name: "r", host: "dev", path: "/r")
        var ids = [w.chat]
        for n in 0..<count {
            func one(in k: Int) -> Bool { Int.random(in: 0..<k, using: &random) == 0 }
            let id = w.add("\(n)", parent: one(in: 4) ? ids.randomElement(using: &random) : nil, closed: one(in: 12) ? nil : one(in: 10) ? 3 : 20)
            for k in 0..<2 {
                let said = one(in: 30) ? "ID\(Int.random(in: 0..<count, using: &random))-0" : "id\(n)-\(k)"
                w.s.recordConversation(taskId: id, ChatConversation(agent: one(in: 40) ? .codex : .claude, id: said, origin: .here))
            }
            if one(in: 15) { w.s.addResumeTab(taskId: id, kind: .claude, cwd: "/p", sessionId: "id\(Int.random(in: 0..<count, using: &random))-1") }
            if one(in: 15) { w.edit(id) { $0.pinned = true } }
            if one(in: 15) { w.edit(id) { $0.mode = .worktree(path: "/x\(n)", branch: "x", base: "main") } }
            if one(in: 30) { w.edit(id) { $0.projectId = server } }
            if one(in: 2) { w.gone.insert(id) }
            if one(in: 20) { w.blocked[id] = .busy }
            ids.append(id)
        }
        return w
    }

    @Test func manyAtOnceDecidedAsOneByOne() {
        var random = Seeded(state: 192)
        var seen: Set<CleanupStay> = [], goes = 0
        for _ in 0..<30 {
            let w = mixed(60, &random), r = w.chats(), expected = oneByOne(w, now: start)
            #expect(r.stay == expected)
            #expect(Set(r.go) == Set(w.s.tasks.map(\.id)).subtracting(expected.keys))
            seen.formUnion(expected.values)
            goes += r.go.count
        }
        #expect(seen.isSuperset(of: [.open, .early, .pinned, .server, .codex, .shared, .copy, .busy, .family]) && goes > 0)
    }

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state ^ (state >> 31)
        }
    }
}
