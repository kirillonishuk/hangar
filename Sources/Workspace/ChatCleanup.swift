import Foundation

/// How old closed chats get before they are deleted by themselves (HD-192); no value means never, the default.
public enum CleanupPeriod: Int, CaseIterable, Codable, Sendable {
    case week = 7, twoWeeks = 14, month = 30
    public var interval: TimeInterval { Double(rawValue) * 86400 }
}

public struct CleanupTerms: Codable, Equatable, Sendable {
    public var period: CleanupPeriod
    /// Conversations begun in Hangar go to the Trash too.
    public var withConversations: Bool

    public init(period: CleanupPeriod, withConversations: Bool) { (self.period, self.withConversations) = (period, withConversations) }
}

/// Why a closed chat is not deleted by itself.
public enum CleanupStay: String, Codable, CaseIterable, Sendable {
    case open, early, pinned, kept, resting
    case server, codex, shared, busy
    /// Its copy is on disk, or nobody can say that it is not; its removal is under way or waits for the user.
    case copy, copyWaits
    /// Another chat of its family has to stay.
    case family
    /// Found out by the engine: its conversation is used, `claude` did not answer, or its files can't be told.
    case inUse, unanswered, unclear, failed
}

public struct CleanupAnnouncement: Codable, Equatable, Sendable {
    public var chats: [UUID]
    public var terms: CleanupTerms
    /// When it was made: tells it from the next one.
    public var made: Date
    /// When it was first on the screen of the active window: the day's wait begins here.
    public var seen: Date?
    /// Its row was closed; the deletion stands.
    public var closed = false
}

public struct CleanupReport: Codable, Equatable, Sendable {
    public struct Gone: Codable, Equatable, Sendable {
        public var name: String
        /// Never touched.
        public var branch: String?
        public var conversationsLeft: Int
        public init(name: String, branch: String?, conversationsLeft: Int) {
            (self.name, self.branch, self.conversationsLeft) = (name, branch, conversationsLeft)
        }
    }
    public struct Stayed: Codable, Equatable, Sendable {
        public var chat: UUID
        public var name: String
        public var why: CleanupStay
        /// Files that could not go back lie here.
        public var folder: String?
        public init(chat: UUID, name: String, why: CleanupStay, folder: String? = nil) {
            (self.chat, self.name, self.why, self.folder) = (chat, name, why, folder)
        }
    }
    public var gone: [Gone] = []
    public var stayed: [Stayed] = []
    public init() {}
}

/// What the automatic deletion remembers, on this Mac only. Lost, it is simply off: nothing goes without `agreed`.
/// Every wait is a span between two moments, so time zones and calendars don't matter; a clock that went back starts it anew.
public struct CleanupState: Codable, Equatable, Sendable {
    public static let day: TimeInterval = 86400
    /// An announcement seen longer ago says nothing any more (a sleeping Mac, months without Hangar, a clock that jumped).
    public static let announcementLives: TimeInterval = 7 * 86400
    /// A chat that could not go is not announced again for this long.
    public static let rest: TimeInterval = 7 * 86400

    /// What the user agreed to in the sheet, and since when it is on.
    public private(set) var agreed: CleanupTerms?
    public private(set) var agreedAt: Date?
    public private(set) var announced: CleanupAnnouncement?
    /// «Оставить»: until the chat is opened and closed again.
    public private(set) var kept: [UUID: Date] = [:]
    public private(set) var resting: [UUID: Date] = [:]
    public private(set) var lastCheck: Date?
    /// Grows as the work goes, so that a run cut short is told of too, until the user closes it.
    public private(set) var report: CleanupReport?

    public init() {}

    /// What decides over a deletion has to be read whole, or none of it holds and it is off (`WorkspaceState`): an unread
    /// «Оставить» must not let its chat go. The report and the day of the last look are no such thing.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agreed = try c.decodeIfPresent(CleanupTerms.self, forKey: .agreed)
        agreedAt = try c.decodeIfPresent(Date.self, forKey: .agreedAt)
        announced = try c.decodeIfPresent(CleanupAnnouncement.self, forKey: .announced)
        kept = try c.decodeIfPresent([UUID: Date].self, forKey: .kept) ?? [:]
        resting = try c.decodeIfPresent([UUID: Date].self, forKey: .resting) ?? [:]
        lastCheck = try? c.decodeIfPresent(Date.self, forKey: .lastCheck)
        report = try? c.decodeIfPresent(CleanupReport.self, forKey: .report)
    }

    /// What holds now for the `period` of the settings: one written by hand shorter than agreed, or not agreed to at all, is not on.
    public func terms(_ period: CleanupPeriod?) -> CleanupTerms? {
        guard let period, let agreed, period.interval >= agreed.period.interval else { return nil }
        return CleanupTerms(period: period, withConversations: agreed.withConversations)
    }

    /// Announced under the terms that still hold.
    public func announcement(_ period: CleanupPeriod?) -> CleanupAnnouncement? {
        announced.flatMap { $0.terms == terms(period) ? $0 : nil }
    }

    public mutating func agree(_ terms: CleanupTerms, now: Date) {
        if agreed != terms { announced = nil }
        (agreed, agreedAt, lastCheck) = (terms, agreedAt ?? now, nil)
    }

    public mutating func turnOff() { (agreed, agreedAt, announced, lastCheck) = (nil, nil, nil, nil) }

    /// Whether to look at the chats now: once a day, and not while an announcement waits out its day.
    public func isDue(_ period: CleanupPeriod?, now: Date) -> Bool {
        guard terms(period) != nil else { return false }
        func within(_ date: Date?) -> Bool { date.map { (0..<Self.day).contains(now.timeIntervalSince($0)) } ?? false }
        return !within(lastCheck) && !within(announcement(period)?.seen)
    }

    /// A look at the chats, `fitting` as `cleanupChats` gives them. Returns what is to be deleted now (then `finish`): only what
    /// the user saw announced a day to a week ago under these very terms, and only if it still fits. nil: not the time, and
    /// what fits is announced.
    public mutating func look(fitting: [UUID], terms: CleanupTerms, now: Date) -> [UUID]? {
        lastCheck = now
        if let a = announced, a.terms == terms, let seen = a.seen {
            if (0..<Self.day).contains(now.timeIntervalSince(seen)) { return nil }
            if (Self.day...Self.announcementLives).contains(now.timeIntervalSince(seen)) { return fitting.filter(a.chats.contains) }
        }
        announced = fitting.isEmpty ? nil : CleanupAnnouncement(chats: fitting, terms: terms, made: now)
        return nil
    }

    /// The row was on the screen of the active window.
    public mutating func sawAnnouncement(now: Date) {
        if announced != nil, announced?.seen == nil { announced?.seen = now }
    }

    public mutating func closeAnnouncement(now: Date) {
        sawAnnouncement(now: now)
        announced?.closed = true
    }

    public mutating func keepAnnounced(now: Date) {
        for id in announced?.chats ?? [] { kept[id] = now }
        announced = nil
    }

    public mutating func went(_ chat: UUID, _ gone: CleanupReport.Gone) {
        report = report ?? CleanupReport()
        report?.stayed.removeAll { $0.chat == chat }
        report?.gone.append(gone)
    }

    public mutating func stayed(_ one: CleanupReport.Stayed) {
        report = report ?? CleanupReport()
        report?.stayed.removeAll { $0.chat == one.chat }
        report?.stayed.append(one)
    }

    /// It was tried and could not go.
    public mutating func rest(_ chat: UUID, now: Date) { resting[chat] = now }
    /// All that was announced has been dealt with.
    public mutating func finish() { announced = nil }
    public mutating func closeReport() { report = nil }

    /// When the day after `seen` is over; for one not seen yet, if it were seen now.
    public func deadline(now: Date) -> Date { (announced?.seen ?? now).addingTimeInterval(Self.day) }

    /// Its day is over, and it is not too old.
    public func isOver(_ period: CleanupPeriod?, now: Date) -> Bool {
        guard let seen = announcement(period)?.seen else { return false }
        return (Self.day...Self.announcementLives).contains(now.timeIntervalSince(seen))
    }

    /// Marks of chats that are no more.
    public mutating func forget(besides ids: Set<UUID>) {
        kept = kept.filter { ids.contains($0.key) }
        resting = resting.filter { ids.contains($0.key) }
    }
}

/// Which closed chats would be deleted at `now`, sub-chats before their parent, and why the others stay. In doubt a chat stays:
/// its copy counts as there unless it is in `copiesGone`. `blocked`: what the engine itself refuses (a copy that waits, too).
public func cleanupChats(in state: WorkspaceState, period: CleanupPeriod, cleanup: CleanupState, copiesGone: Set<UUID>,
                         blocked: [UUID: CleanupStay] = [:], now: Date) -> (go: [UUID], stay: [UUID: CleanupStay]) {
    // What `conversationHolder` says, for all chats in one pass: asked chat by chat it is quadratic, and rows read this on every change.
    struct Said: Hashable { let agent: ChatConversation.Agent, id: String }
    let conversations = state.tasks.map { t in Set((t.conversations + t.tabConversations).map { Said(agent: $0.agent, id: $0.id.lowercased()) }) }
    var holders: [Said: Int] = [:]
    for one in conversations.joined() { holders[one, default: 0] += 1 }
    let servers = Set(state.projects.filter { $0.host != nil }.map(\.id))
    func why(_ t: HangarTask, _ said: Set<Said>) -> CleanupStay? {
        guard t.archived else { return .open }
        // A closing date in the future is a clock that was wrong: it never counts as old.
        guard let since = t.archivedAt ?? cleanup.agreedAt, now.timeIntervalSince(since) >= period.interval else { return .early }
        if t.pinned { return .pinned }
        if let kept = cleanup.kept[t.id], t.archivedAt.map({ $0 <= kept }) ?? true { return .kept }
        if let tried = cleanup.resting[t.id], (0..<CleanupState.rest).contains(now.timeIntervalSince(tried)) { return .resting }
        if servers.contains(t.projectId) { return .server }
        if said.contains(where: { $0.agent == .codex }) || t.allLeaves.contains(where: { $0.kind == .codex }) { return .codex }
        if said.contains(where: { holders[$0, default: 0] > 1 }) { return .shared }
        if case .worktree = t.mode, !copiesGone.contains(t.id) { return .copy }
        return blocked[t.id]
    }
    var stay: [UUID: CleanupStay] = [:]
    for (t, said) in zip(state.tasks, conversations) { stay[t.id] = why(t, said) }
    let lines = familyLines(state)
    let stuck = Set(stay.keys.map { lines[$0]!.last! })
    for t in state.tasks where stay[t.id] == nil && stuck.contains(lines[t.id]!.last!) { stay[t.id] = .family }
    let go = state.tasks.map(\.id).filter { stay[$0] == nil }
    let deepestFirst = go.enumerated().sorted { a, b in
        let (x, y) = (lines[a.element]!.count, lines[b.element]!.count)
        return x == y ? a.offset < b.offset : x > y
    }
    return (deepestFirst.map(\.element), stay)
}

/// Every chat with its parents up to the root: a family goes whole or not at all. A loop in the file can't trap it.
private func familyLines(_ state: WorkspaceState) -> [UUID: [UUID]] {
    let parents = Dictionary(state.tasks.map { ($0.id, $0.parentTaskId) }, uniquingKeysWith: { a, _ in a })
    return Dictionary(state.tasks.map { t in
        var out = [t.id]
        while let p = parents[out.last!] ?? nil, parents[p] != nil, !out.contains(p) { out.append(p) }
        return (t.id, out)
    }, uniquingKeysWith: { a, _ in a })
}

/// `chats` by family, each in the order given.
public func cleanupFamilies(_ chats: [UUID], in state: WorkspaceState) -> [[UUID]] {
    let lines = familyLines(state)
    var roots: [UUID] = [], out: [UUID: [UUID]] = [:]
    for id in chats {
        let root = lines[id]?.last ?? id
        if out[root] == nil { roots.append(root) }
        out[root, default: []].append(id)
    }
    return roots.map { out[$0]! }
}
