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
        public var name: String
        public var why: CleanupStay
        /// Files that could not go back lie here.
        public var folder: String?
        public init(name: String, why: CleanupStay, folder: String? = nil) { (self.name, self.why, self.folder) = (name, why, folder) }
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
    public var report: CleanupReport?

    public init() {}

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
            let waited = now.timeIntervalSince(seen)
            if (0..<Self.day).contains(waited) { return nil }
            if waited >= Self.day, waited <= Self.announcementLives { return fitting.filter(a.chats.contains) }
        }
        announced = fitting.isEmpty ? nil : CleanupAnnouncement(chats: fitting, terms: terms)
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

    public mutating func finish(couldNotGo: [UUID], report: CleanupReport, now: Date) {
        announced = nil
        for id in couldNotGo { resting[id] = now }
        if !report.gone.isEmpty || !report.stayed.isEmpty { self.report = report }
    }

    /// Marks of chats that are no more.
    public mutating func forget(besides ids: Set<UUID>) {
        kept = kept.filter { ids.contains($0.key) }
        resting = resting.filter { ids.contains($0.key) }
    }
}

/// Which closed chats would be deleted at `now`, sub-chats before their parent, and why the others stay. In doubt a chat stays:
/// its copy counts as there unless it is in `copiesGone`. `blocked`: what the engine itself refuses.
public func cleanupChats(in state: WorkspaceState, period: CleanupPeriod, cleanup: CleanupState, copiesGone: Set<UUID>,
                         blocked: [UUID: CleanupStay] = [:], now: Date) -> (go: [UUID], stay: [UUID: CleanupStay]) {
    func why(_ t: HangarTask) -> CleanupStay? {
        guard t.archived else { return .open }
        // A closing date in the future is a clock that was wrong: it never counts as old.
        guard let since = t.archivedAt ?? cleanup.agreedAt, now.timeIntervalSince(since) >= period.interval else { return .early }
        if t.pinned { return .pinned }
        if let kept = cleanup.kept[t.id], t.archivedAt.map({ $0 <= kept }) ?? true { return .kept }
        if let tried = cleanup.resting[t.id], (0..<CleanupState.rest).contains(now.timeIntervalSince(tried)) { return .resting }
        if state.projects.first(where: { $0.id == t.projectId })?.host != nil { return .server }
        let all = t.conversations + t.tabConversations
        if all.contains(where: { $0.agent == .codex }) || t.allLeaves.contains(where: { $0.kind == .codex }) { return .codex }
        if all.contains(where: { state.conversationHolder($0.agent, $0.id, besides: t.id) != nil }) { return .shared }
        if state.pendingRemovals.contains(where: { $0.taskIds.contains(t.id) }) { return .copyWaits }
        if case .worktree = t.mode, !copiesGone.contains(t.id) { return .copy }
        return blocked[t.id]
    }
    var stay: [UUID: CleanupStay] = [:]
    for t in state.tasks { stay[t.id] = why(t) }
    // A family goes whole or not at all. Everyone's root, by a walk that a loop in the file can't trap.
    let parents = Dictionary(state.tasks.map { ($0.id, $0.parentTaskId) }, uniquingKeysWith: { a, _ in a })
    func line(_ id: UUID) -> [UUID] {
        var out = [id]
        while let p = parents[out.last!] ?? nil, parents[p] != nil, !out.contains(p) { out.append(p) }
        return out
    }
    let lines = Dictionary(state.tasks.map { ($0.id, line($0.id)) }, uniquingKeysWith: { a, _ in a })
    let stuck = Set(stay.keys.map { lines[$0]!.last! })
    for t in state.tasks where stay[t.id] == nil && stuck.contains(lines[t.id]!.last!) { stay[t.id] = .family }
    let go = state.tasks.map(\.id).filter { stay[$0] == nil }
    let deepestFirst = go.enumerated().sorted { a, b in
        let (x, y) = (lines[a.element]!.count, lines[b.element]!.count)
        return x == y ? a.offset < b.offset : x > y
    }
    return (deepestFirst.map(\.element), stay)
}
