import Foundation
import Git
import Observation
import Workspace

/// Closed chats deleted by themselves (HD-192): the engine's guards and `ChatCleanup`'s rules put together. No timer:
/// `wake()` is called at launch, when the app becomes active and when a chat is closed, and mostly returns at once.
@MainActor @Observable final class ChatCleaner {
    @ObservationIgnored private let app: AppState
    /// The period of the settings (`config.toml`); what was agreed to is in `stored`.
    @ObservationIgnored private let readPeriod: @MainActor () -> CleanupPeriod?
    @ObservationIgnored private let writePeriod: @MainActor (CleanupPeriod?) throws -> Void
    @ObservationIgnored private let save: @MainActor (CleanupState) -> Void
    private(set) var stored: CleanupState { didSet { if stored != oldValue { save(stored) } } }
    private(set) var running = false

    init(app: AppState, stored: CleanupState, period: @escaping @MainActor () -> CleanupPeriod?,
         setPeriod: @escaping @MainActor (CleanupPeriod?) throws -> Void, save: @escaping @MainActor (CleanupState) -> Void) {
        (self.app, self.stored, readPeriod, writePeriod, self.save) = (app, stored, period, setPeriod, save)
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

    /// Shown until closed; chats opened, pinned or deleted since are not counted.
    var announcement: CleanupAnnouncement? {
        guard !running, var a = stored.announcement(period), !a.closed else { return nil }
        a.chats = a.chats.filter { id in app.state.tasks.contains { $0.id == id && $0.archived && !$0.pinned } }
        return a.chats.isEmpty ? nil : a
    }
    func names(_ ids: [UUID]) -> [String] { ids.compactMap { id in app.state.tasks.first { $0.id == id }?.name } }

    /// The row is on the screen; only in the active window does it count as seen.
    func announcementShown(active: Bool) { if active, announcement != nil { stored.sawAnnouncement(now: app.clock()) } }
    func closeAnnouncement() { stored.closeAnnouncement(now: app.clock()) }
    func keepAnnounced() { stored.keepAnnounced(now: app.clock()) }
    func closeReport() { stored.report = nil }

    // MARK: The work

    @discardableResult func wake() -> Task<Void, Never>? {
        guard !running, app.conversationRemovalAllowed, let terms, stored.isDue(period, now: app.clock()) else { return nil }
        running = true
        return Task {
            await look(terms)
            running = false
        }
    }

    /// Which chats fit at this moment; `copiesGone` was asked of git before.
    func chats(_ period: CleanupPeriod, copiesGone: Set<UUID>) -> (go: [UUID], stay: [UUID: CleanupStay]) {
        var blocked: [UUID: CleanupStay] = [:]
        for t in app.state.tasks where t.archived {
            switch app.automaticSkip(t) {
            case .copyWaits: blocked[t.id] = .copyWaits
            case .pinned: blocked[t.id] = .pinned
            case .busy: blocked[t.id] = .busy
            case .subChats, nil: break  // they go first, or the family stays
            }
        }
        return cleanupChats(in: app.state, period: period, cleanup: stored, copiesGone: copiesGone, blocked: blocked, now: app.clock())
    }

    private func look(_ terms: CleanupTerms) async {
        let copiesGone = await app.copiesGone()
        guard self.terms == terms else { return }
        let announced = stored.announced?.chats ?? [], now = chats(terms.period, copiesGone: copiesGone)
        stored.forget(besides: Set(app.state.tasks.map(\.id)))
        guard let due = stored.look(fitting: now.go, terms: terms, now: app.clock()) else { return }
        // Asked once for all of them.
        let agents = ClaudeAgentsAnswer(list: terms.withConversations && !due.isEmpty ? await app.askClaudeAgents() : [])
        var report = CleanupReport(), tried: [UUID] = []
        /// What the user did to a chat meanwhile is no news.
        func stayed(_ id: UUID, _ why: CleanupStay?) {
            guard let why, ![.open, .pinned, .kept, .early].contains(why), let name = names([id]).first else { return }
            report.stayed.append(.init(name: name, why: why))
        }
        for id in due {
            // «Оставить», other terms or «никогда» while it works: the rest stays.
            guard self.terms == terms, stored.announced?.chats.contains(id) == true else { break }
            let now = chats(terms.period, copiesGone: copiesGone)
            guard now.go.contains(id), let task = app.state.tasks.first(where: { $0.id == id }) else { stayed(id, now.stay[id]); continue }
            let left = task.conversations.filter { !(terms.withConversations && $0.origin == .here) }.count
            switch await app.removeChatAutomatically(id, withConversations: terms.withConversations, agents: agents) {
            case .removed: report.gone.append(.init(name: task.name, branch: task.branch, conversationsLeft: left))
            case .notClosed: break
            case .skipped(let why):
                stayed(id, why == .copyWaits ? .copyWaits : why == .busy ? .busy : why == .subChats ? .family : .pinned)
            case .postponed(let list), .changed(let list):
                tried.append(id)
                stayed(id, Self.reason(list))
            case .failed(_, let left, let folder):
                tried.append(id)
                report.stayed.append(.init(name: task.name, why: .failed, folder: left.isEmpty ? nil : folder))
            }
        }
        if self.terms == terms { for id in announced where !due.contains(id) { stayed(id, now.stay[id]) } }
        stored.finish(couldNotGo: tried, report: report, now: app.clock())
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
        let go = cleanupChats(in: app.state, period: terms.period, cleanup: trial, copiesGone: gone, now: app.clock()).go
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
