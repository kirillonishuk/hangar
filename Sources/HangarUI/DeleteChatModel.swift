import Foundation
import History
import Observation
import Workspace

/// «Удалить навсегда» of a closed chat (HD-192): what the sheet shows and what its buttons do. Nothing is ticked at first,
/// and only what was on the screen is ever deleted.
@MainActor @Observable final class DeleteChatModel {
    enum Phase: Equatable {
        case checking, ready, deleting
        /// The chat stays: `text` says why, `path` is a folder worth opening.
        case refused(text: String, path: String?)
        case failed(text: String, path: String?)
    }

    enum End: Equatable {
        case cancelled
        case deleted(withConversations: Bool)
        /// Open again or gone meanwhile, or its copy stayed (a row of its own says why).
        case nothing
    }

    typealias Row = FoldingRows.Row

    let name: String
    private(set) var offersCopy: Bool
    private(set) var phase = Phase.checking
    /// Something was found out already: a repeated check keeps it on the screen.
    private(set) var known = false
    private(set) var removingCopy = false
    /// How long the present step takes: short ones say nothing, and Claude may think for seconds.
    private enum Waited { case not, briefly, long }
    private var waited = Waited.not
    /// The last answer differs from the one the user agreed to.
    private(set) var changed = false
    var ownTicked = false
    var otherTicked = false
    var copyTicked = false
    var unfolded = false
    private(set) var conversations: [ConversationState]
    private(set) var titles: [String: String] = [:]

    @ObservationIgnored private let app: AppState
    @ObservationIgnored private let id: UUID
    @ObservationIgnored private let delays: (brief: Duration, long: Duration)
    /// Removes the chat's copy first; false: it stayed, and so does the chat.
    @ObservationIgnored private let removeCopy: (@MainActor () async -> Bool)?
    @ObservationIgnored private var check: Task<Void, Never>?
    @ObservationIgnored private var ended = false
    @ObservationIgnored private let end: @MainActor (End) -> Void

    init(app: AppState, task: HangarTask, delays: (brief: Duration, long: Duration) = (.milliseconds(300), .seconds(3)),
         removeCopy: (@MainActor () async -> Bool)? = nil,
         end: @escaping @MainActor (End) -> Void) {
        (self.app, id, name, self.delays, self.removeCopy, self.end) = (app, task.id, task.name, delays, removeCopy, end)
        offersCopy = removeCopy != nil
        // Before the first answer: the same rows without sizes, so that the sheet does not jump.
        let remote = app.project(task.projectId)?.host != nil
        conversations = task.conversations.map { ConversationState(conversation: $0, stays: remote ? .onServer : $0.agent == .codex ? .codex : nil) }
        if let refusal = refusal() { phase = refusal }
    }

    private func refusal() -> Phase? {
        guard let chat else { return nil }
        guard let copy = app.waitingCopy(of: chat) else {
            return app.archivingTasks.contains(id) ? .refused(text: L10n.deleteCopyWaits, path: nil) : nil
        }
        // Only a refusal has its row without the server; nothing else about the copy goes on before it is connected.
        if let host = copy.host, app.remote.hosts[host]?.state != .connected {
            return copy.keptReason == nil ? .refused(text: L10n.deleteCopyAway(host), path: nil) : .refused(text: L10n.deleteCopyKeptAway(host), path: copy.folder)
        }
        return copy.isKept ? .refused(text: L10n.deleteCopyKept, path: copy.folder) : .refused(text: L10n.deleteCopyWaits, path: nil)
    }

    private var chat: HangarTask? { app.state.tasks.first { $0.id == id && $0.archived } }

    // MARK: What is shown

    var isChecking: Bool { phase == .checking }
    var isDeleting: Bool { phase == .deleting }
    var canDelete: Bool { phase == .ready }

    private func offered(own: Bool) -> [ConversationState] {
        conversations.filter { $0.stays == nil && (!known || !$0.items.isEmpty) && ($0.conversation.origin == .here) == own }
    }
    var own: [ConversationState] { offered(own: true) }
    var others: [ConversationState] { offered(own: false) }
    var ownLabel: String { L10n.deleteConversations(known ? size(own) : nil) }
    var othersLabel: String {
        L10n.deleteOthers(others.count, resumed: others.allSatisfy { $0.conversation.origin == .resumed }, known ? size(others) : nil)
    }
    /// What «начатые не здесь» are; the last one counts the rest.
    var otherTitles: [String] {
        let all = others.map { title($0.conversation) }
        let shown = all.count > Theme.deleteTitlesShown ? Theme.deleteTitlesShown - 1 : all.count
        return all.prefix(shown) + (all.count > shown ? [L10n.moreCount(all.count - shown)] : [])
    }
    var movesConversations: Bool { ownTicked || otherTicked }

    /// At most two lines, whatever is ticked: what becomes of the conversations.
    var explanation: [String] {
        if own.isEmpty, others.isEmpty { return conversations.allSatisfy { $0.stays == nil } ? [L10n.deleteTaskInfo] : [] }
        return movesConversations ? [L10n.deleteFreesSpace, L10n.deleteCloseOthers] : [L10n.deleteConversationsStay]
    }

    /// Only what applies to this very chat.
    var notes: [String] {
        guard let chat else { return [] }
        var out: [String] = []
        if chat.conversationsPartial, app.project(chat.projectId)?.host == nil { out.append(L10n.deletePartial) }
        let subs = app.state.tasks.filter { $0.parentTaskId == id }.count
        if subs > 0 { out.append(L10n.deleteSubChats(subs)) }
        if case .worktree = chat.mode, let other = app.state.worktreeSharers(of: chat, openOnly: false).first { out.append(L10n.deleteSharedCopy(other.name)) }
        return out
    }

    /// First what may still change. One row a conversation; those with no name of their own, one row a reason.
    var stays: [Row] {
        guard known else { return [] }
        var out: [Row] = [], nameless: [(reason: StayReason, count: Int)] = []
        for c in conversations.filter({ Self.passes($0.stays) }) + conversations.filter({ !Self.passes($0.stays) }) {
            guard let why = c.stays else { continue }
            if titles[c.conversation.id] == nil, let i = nameless.firstIndex(where: { $0.reason == why }) { nameless[i].count += 1; continue }
            if titles[c.conversation.id] == nil { nameless.append((why, 1)); continue }
            let text = L10n.stays(why), size = c.items.isEmpty ? "" : " · " + L10n.fileSize(c.bytes)
            out.append(Row(id: c.conversation.id, title: title(c.conversation), reason: text.short + size, detail: text.full))
        }
        return out + nameless.enumerated().map { n, group in
            let text = L10n.stays(group.reason)
            return Row(id: "\(n)", title: group.count == 1 ? L10n.oneConversation : L10n.conversationCount(group.count), reason: text.short, detail: text.full)
        }
    }

    /// It passes by itself: asking again may help.
    private static func passes(_ why: StayReason?) -> Bool {
        switch why {
        case .recent, .running, .unknownIfRunning, .copying, .folderUnknown: true
        default: false
        }
    }
    var canCheckAgain: Bool { phase == .ready && conversations.contains { Self.passes($0.stays) } }

    var progress: String? {
        guard isChecking || isDeleting && waited != .not else { return nil }
        if removingCopy { return L10n.deletingCopy }
        if isDeleting, !app.movingConversations.isEmpty { return L10n.movingConversations }
        return waited == .long ? L10n.askingClaude : L10n.checkingConversations
    }

    private func title(_ c: ChatConversation) -> String { titles[c.id] ?? L10n.oneConversation + " " + c.id.prefix(8) }
    private func size(_ list: [ConversationState]) -> String { L10n.fileSize(list.reduce(0) { $0 + $1.bytes }) }

    // MARK: What the buttons do

    /// Also «Проверить снова».
    func start() {
        if case .refused = phase { return }
        guard !ended, phase != .deleting, check == nil else { return }
        guard let chat else { return finish(.nothing) }
        phase = .checking
        changed = false
        let clock = startClock()
        check = Task { [weak self, app] in
            let now = await app.checkConversations(of: chat)
            let titles = await Self.titles(now, in: app.chatFiles.claude)
            clock.cancel()
            guard let self, !ended else { return }
            check = nil
            show(now, titles)
        }
    }

    private func startClock() -> Task<Void, Never> {
        waited = .not
        return Task { [weak self, delays] in
            try? await Task.sleep(for: delays.brief)
            if !Task.isCancelled { self?.waited = .briefly }
            try? await Task.sleep(for: delays.long - delays.brief)
            if !Task.isCancelled { self?.waited = .long }
        }
    }

    /// A tick holds only for what was shown under it.
    private func show(_ now: [ConversationState], _ titles: [String: String]) {
        func ids(_ list: [ConversationState]) -> Set<String> { Set(list.map(\.conversation.id)) }
        phase = .ready
        let before = (ids(own), ids(others))
        conversations = now
        known = true
        self.titles.merge(titles) { $1 }
        if ids(own) != before.0 { ownTicked = false }
        if ids(others) != before.1 { otherTicked = false }
    }

    func cancel() {
        guard !isDeleting else { return }
        finish(.cancelled)
    }

    func delete() async {
        guard canDelete else { return }
        let moving = Set(((ownTicked ? own : []) + (otherTicked ? others : [])).map(\.conversation.id)), shown = conversations
        phase = .deleting
        changed = false
        let clock = startClock()
        defer { clock.cancel() }
        var copyGone = false
        if copyTicked, let removeCopy {
            removingCopy = true
            guard await removeCopy() else { return finish(.nothing) }
            (removingCopy, copyGone) = (false, true)
        }
        switch await app.removeChat(id, moving: moving, shown: shown) {
        case .removed: finish(.deleted(withConversations: !moving.isEmpty))
        case .notClosed: finish(.nothing)
        case .changed(let now), .postponed(let now):
            show(now, await Self.titles(now, in: app.chatFiles.claude))
            changed = true
            if copyGone { (copyTicked, offersCopy) = (false, false) }
        case .skipped: phase = refusal() ?? .refused(text: L10n.deleteCopyWaits, path: nil)
        case .failed(let error, let left, let folder):
            var text = [L10n.removalFailed(error), left.isEmpty ? L10n.deleteAllBack : L10n.deleteSomeLeft]
            if copyGone { text.append(L10n.deleteCopyGone) }
            phase = .failed(text: text.joined(separator: " "), path: folder)
        }
    }

    private func finish(_ how: End) {
        guard !ended else { return }
        ended = true
        check?.cancel()
        end(how)
    }

    /// As History names them, from the files the check has found.
    private static func titles(_ list: [ConversationState], in claude: String) async -> [String: String] {
        let files = list.compactMap { c in
            c.items.first { ($0.path as NSString).lastPathComponent == c.conversation.id + ".jsonl" }.map { (c.conversation.id, claude + "/" + $0.path) }
        }
        return await Task.detached {
            var out: [String: String] = [:]
            for (id, path) in files { out[id] = claudeTitle(of: URL(fileURLWithPath: path)) }
            return out
        }.value
    }
}
