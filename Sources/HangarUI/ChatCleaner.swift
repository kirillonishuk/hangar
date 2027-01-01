import Foundation
import Git
import Observation
import Workspace

/// Closed chats deleted by themselves (HD-192): the engine's guards and `ChatCleanup`'s rules put together. No timer:
/// `wake()` is called at launch, when the app becomes active and when a chat is closed, and mostly returns at once.
@MainActor @Observable final class ChatCleaner {
    /// Which holds this: a task of its own keeps `app` as long as it works.
    @ObservationIgnored private unowned let app: AppState
    /// The period of the settings (`config.toml`); what was agreed to is in `stored`.
    @ObservationIgnored private let readPeriod: @MainActor () -> CleanupPeriod?
    @ObservationIgnored private let writePeriod: @MainActor (CleanupPeriod?) throws -> Void
    @ObservationIgnored private let save: @MainActor (CleanupState) -> Void
    private(set) var stored: CleanupState { didSet { if stored != oldValue { save(stored) } } }
    private(set) var running = false
    /// The day of the announcement seen at this moment is over: its row says so and stays a minute more, in case the user
    /// has only just come back. Once an announcement, and not kept: after a relaunch the minute is given anew.
    private var lastCall: Date?
    private var lastCallHidden = false
    @ObservationIgnored private var minute: Task<Void, Never>?
    @ObservationIgnored private let lastCallTime: Duration
    /// Their sheet is open: nothing begins under it.
    @ObservationIgnored private var showing = false
    /// As git last said; before that, what was announced had no copy.
    private var copiesGone: Set<UUID>?

    init(app: AppState, stored: CleanupState, period: @escaping @MainActor () -> CleanupPeriod?,
         setPeriod: @escaping @MainActor (CleanupPeriod?) throws -> Void, lastCallTime: Duration = .seconds(60), save: @escaping @MainActor (CleanupState) -> Void) {
        (self.app, self.stored, readPeriod, writePeriod, self.lastCallTime, self.save) = (app, stored, period, setPeriod, lastCallTime, save)
    }

    // MARK: The setting

    var period: CleanupPeriod? { readPeriod() }
    var terms: CleanupTerms? { stored.terms(period) }
    /// The period came with the config from another Mac or was written by hand.
    var needsConsent: Bool { period != nil && terms == nil }

    /// What the sheet has to be shown for; nil — done, it takes nothing more than was agreed to.
    func choose(_ new: CleanupPeriod?) throws -> CleanupTerms? {
        guard let new else {
            try writePeriod(nil)
            stored.turnOff()
            return nil
        }
        if let terms, new.interval >= terms.period.interval {
            try writePeriod(new)
            stored.agree(CleanupTerms(period: new, withConversations: terms.withConversations), now: app.clock())
            return nil
        }
        return CleanupTerms(period: new, withConversations: false)
    }

    func chooseConversations(_ on: Bool) -> CleanupTerms? {
        guard let terms, terms.withConversations != on else { return nil }
        let new = CleanupTerms(period: terms.period, withConversations: on)
        if on { return new }
        stored.agree(new, now: app.clock())
        return nil
    }

    /// «Включить» in the sheet. Nothing goes yet: the first look only announces.
    func agree(_ terms: CleanupTerms) throws {
        try writePeriod(terms.period)
        stored.agree(terms, now: app.clock())
        wake()
    }

    // MARK: The rows

    /// What of the announced still fits, whatever happened to the others since.
    private var stillAnnounced: CleanupAnnouncement? {
        guard var a = stored.announcement(period) else { return nil }
        let go = Set(chats(a.terms.period, copiesGone: copiesGone ?? Set(a.chats)).go)
        a.chats = a.chats.filter(go.contains)
        return a.chats.isEmpty ? nil : a
    }
    /// The announcement's row: until it is closed, and once more for the last minute.
    var announcement: CleanupAnnouncement? {
        guard !running, app.conversationRemovalAllowed, let a = stillAnnounced, isLastCall ? !lastCallHidden : !a.closed else { return nil }
        return a
    }
    /// «Через минуту», not a date.
    var isLastCall: Bool { lastCall != nil && lastCall == stored.announcement(period)?.seen }
    var deadline: Date { stored.deadline(now: app.clock()) }
    func names(_ ids: [UUID]) -> [String] { ids.compactMap { id in app.state.tasks.first { $0.id == id }?.name } }

    /// The report's row: never in a second Hangar.
    var report: CleanupReport? { app.conversationRemovalAllowed ? stored.report : nil }

    /// The announcement whose row is laid out (`made`). A sheet over it hides nothing; another window does.
    @ObservationIgnored private var shownRow: Date?
    func rowAppeared(_ made: Date) {
        shownRow = made
        rowMayBeSeen()
    }
    func rowDisappeared(_ made: Date) { if shownRow == made { shownRow = nil } }
    /// Asked again whenever the window or the app comes into sight (`AppState.refreshSeen`).
    func rowMayBeSeen() {
        guard let shownRow, shownRow == stored.announced?.made else { return }
        announcementShown(active: app.screenShown?() == true)
    }

    /// Only on the screen of the active app does the row count as seen.
    func announcementShown(active: Bool) {
        guard active, announcement != nil else { return }
        stored.sawAnnouncement(now: app.clock())
        if isLastCall, minute == nil, !showing { startMinute() }
    }
    func closeAnnouncement() {
        if isLastCall { lastCallHidden = true } else { stored.closeAnnouncement(now: app.clock()) }
    }
    func keepAnnounced() { stored.keepAnnounced(now: app.clock()) }
    func closeReport() { stored.closeReport() }

    /// The sheet with the names: the minute waits for it and begins anew after it.
    func listShown(_ on: Bool) {
        guard showing != on else { return }  // closing is told twice
        showing = on
        minute?.cancel()
        minute = nil
        if !on, isLastCall { startMinute() }
    }

    private func startMinute() {
        // The clock that stands still while the Mac sleeps: the minute is one of a Mac in use.
        minute = Task { [weak self, lastCallTime] in
            guard (try? await Task.sleep(for: lastCallTime, clock: .suspending)) != nil, let self, !Task.isCancelled else { return }
            minute = nil
            if isLastCall { await run() }
        }
    }

    // MARK: The work

    /// Nothing is deleted here: an announcement is made, or the one whose day is over comes back for its last minute.
    @discardableResult func wake() -> Task<Void, Never>? {
        guard !running, !showing, app.conversationRemovalAllowed, terms != nil else { return nil }
        let due = stored.isDue(period, now: app.clock())
        guard due || stored.isOver(period, now: app.clock()) else { return nil }
        return Task { [app] in
            copiesGone = await app.copiesGone()  // for the row's number too
            guard due, !running, !showing, !isLastCall || stillAnnounced == nil else { return }
            if stored.isOver(period, now: app.clock()), stillAnnounced != nil {
                (lastCall, lastCallHidden) = (stored.announced?.seen, false)
            } else {
                await run()
            }
        }
    }

    private func run() async {
        guard !running, app.conversationRemovalAllowed, let terms else { return }
        running = true
        let app = app  // while it works
        await look(terms)
        withExtendedLifetime(app) {}
        (running, lastCall) = (false, nil)
    }

    /// Which chats fit at this moment; `copiesGone` was asked of git before.
    func chats(_ period: CleanupPeriod, copiesGone: Set<UUID>, cleanup: CleanupState? = nil) -> (go: [UUID], stay: [UUID: CleanupStay]) {
        var blocked: [UUID: CleanupStay] = [:]
        for t in app.state.tasks where t.archived {
            switch app.skipByItself(t) {
            case .copyWaits: blocked[t.id] = .copyWaits
            case .pinned: blocked[t.id] = .pinned
            case .busy: blocked[t.id] = .busy
            case .subChats, nil: break  // they go first, or the family stays
            }
        }
        return cleanupChats(in: app.state, period: period, cleanup: cleanup ?? stored, copiesGone: copiesGone, blocked: blocked, now: app.clock())
    }

    private func look(_ terms: CleanupTerms) async {
        let copiesGone = await app.copiesGone()
        self.copiesGone = copiesGone
        guard self.terms == terms else { return }
        let announced = stored.announced?.chats ?? [], fit = chats(terms.period, copiesGone: copiesGone)
        stored.forget(besides: Set(app.state.tasks.map(\.id)))
        guard let due = stored.look(fitting: fit.go, terms: terms, now: app.clock()) else { return }
        // Asked once for all of them.
        let agents = ClaudeAgentsAnswer(list: terms.withConversations && !due.isEmpty ? await app.askClaudeAgents() : [])
        for family in cleanupFamilies(fit.go, in: app.state) where family.contains(where: due.contains) {
            // «Оставить», other terms or «никогда» while it works: the rest stays.
            guard goesOn(terms) else { return }
            // One that fits only since today was never announced: they wait for it.
            if family.allSatisfy(due.contains) { await remove(family, terms, copiesGone, agents) }
        }
        guard goesOn(terms) else { return }
        for id in announced where !due.contains(id) { stayed(id, fit.stay[id]) }
        stored.finish()
    }

    private func goesOn(_ terms: CleanupTerms) -> Bool { self.terms == terms && stored.announced != nil }

    /// All of them or none: whose conversation has to stay is found out before the first one goes.
    private func remove(_ family: [UUID], _ terms: CleanupTerms, _ copiesGone: Set<UUID>, _ agents: ClaudeAgentsAnswer) async {
        func task(_ id: UUID) -> HangarTask? { app.state.tasks.first { $0.id == id } }
        if terms.withConversations {
            var why: [UUID: CleanupStay] = [:]
            for id in family {
                guard let task = task(id) else { continue }
                let list = await app.checkAutomatically(task, agents: agents)
                if list.contains(where: { $0.conversation.origin == .here && $0.stays != nil }) { why[id] = Self.reason(list) }
            }
            guard why.isEmpty else {
                for id in family { couldNotGo(id, why[id] ?? .family) }
                return
            }
        }
        for (n, id) in family.enumerated() {
            guard goesOn(terms) else { return }
            let now = chats(terms.period, copiesGone: copiesGone)
            guard now.go.contains(id), let task = task(id) else {
                for id in family[n...] { stayed(id, now.stay[id]) }
                return
            }
            let left = task.conversations.filter { !(terms.withConversations && $0.origin == .here) }.count
            switch await app.removeChatAutomatically(id, withConversations: terms.withConversations, agents: agents) {
            case .removed:
                stored.went(id, .init(name: task.name, branch: task.branchTip == nil ? task.branch : nil, conversationsLeft: left))
                continue
            case .notClosed: break
            case .skipped(let why): stayed(id, why == .copyWaits ? .copyWaits : why == .busy ? .busy : why == .subChats ? .family : .pinned)
            case .postponed(let list), .changed(let list): couldNotGo(id, Self.reason(list))
            case .failed(_, let left, let folder): couldNotGo(id, .failed, folder: left.isEmpty ? nil : folder)
            }
            for id in family[(n + 1)...] { couldNotGo(id, .family) }
            return
        }
    }

    private func couldNotGo(_ id: UUID, _ why: CleanupStay, folder: String? = nil) {
        guard let name = names([id]).first else { return }
        stored.rest(id, now: app.clock())
        stored.stayed(.init(chat: id, name: name, why: why, folder: folder))
    }

    /// What the user did to a chat meanwhile is no news.
    private func stayed(_ id: UUID, _ why: CleanupStay?) {
        guard let why, ![.open, .pinned, .kept, .early].contains(why), let name = names([id]).first else { return }
        stored.stayed(.init(chat: id, name: name, why: why))
    }

    private static func reason(_ list: [ConversationState]) -> CleanupStay {
        for c in list where c.conversation.origin == .here {
            switch c.stays {
            case .recent, .usedSince, .running: return .inUse
            case .unknownIfRunning: return .unanswered
            case .otherChat: return .shared
            case nil: continue
            default: return .unclear
            }
        }
        return .unclear
    }

    // MARK: Before turning on

    /// What `terms` would take if a day had passed: shown before anything is agreed to.
    func offer(_ terms: CleanupTerms) async -> CleanupOffer {
        var trial = stored
        trial.agree(terms, now: app.clock())
        let gone = await app.copiesGone()
        let go = chats(terms.period, copiesGone: gone, cleanup: trial).go
        let tasks = go.compactMap { id in app.state.tasks.first { $0.id == id } }
        var bytes: Int64 = 0
        for t in tasks {
            // Only for the size: nobody is asked whether they are open.
            let list = await app.checkConversations(of: t, agents: ClaudeAgentsAnswer(list: []))
            bytes += list.filter { $0.conversation.origin == .here && $0.stays == nil }.reduce(0) { $0 + $1.bytes }
        }
        return CleanupOffer(names: tasks.map(\.name), old: tasks.filter(\.conversationsPartial).count, bytes: bytes)
    }
}

struct CleanupOffer: Equatable {
    var names: [String]
    /// From before HD-192: Hangar does not know all their conversations.
    var old: Int
    /// Of conversations begun in Hangar.
    var bytes: Int64
}

extension AppState {
    /// Closed chats of this Mac whose copy is certainly gone: no folder, and git, asked, knows it nowhere else.
    func copiesGone() async -> Set<UUID> {
        var lists: [UUID: [WorktreeEntry]] = [:], out: Set<UUID> = []
        for t in state.tasks where t.archived {
            guard case .worktree(let path, let branch, _) = t.mode, let project = project(t.projectId), project.host == nil,
                  Self.noSuchFolder(path), Self.volumeMounted(path) else { continue }
            if lists[project.id] == nil { lists[project.id] = (try? await git(for: project).worktrees()) ?? [] }
            // No answer has not even the main checkout in it.
            guard let list = lists[project.id], !list.isEmpty,
                  worktreePlace(path: path, branch: branch, in: list, same: { realPath($0) == realPath($1) }) == .missing else { continue }
            out.insert(t.id)
        }
        return out
    }

    /// Not «can't be looked at».
    private static func noSuchFolder(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) != 0 && errno == ENOENT
    }

    /// A folder on a disk that is not connected is not a deleted one.
    static func volumeMounted(_ path: String, volumes: String = "/Volumes") -> Bool {
        let parts = path.dropFirst(volumes.count).split(separator: "/")
        guard path.hasPrefix(volumes + "/"), let name = parts.first else { return true }
        return FileManager.default.fileExists(atPath: volumes + "/" + name)
    }
}
