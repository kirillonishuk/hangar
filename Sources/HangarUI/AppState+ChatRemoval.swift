import Exec
import Foundation
import Integration
import Workspace

/// Why a conversation stays when its chat is deleted.
enum StayReason: Equatable {
    /// Another chat has it too (its name).
    case otherChat(String)
    /// Written to within `recentWrite`, and not by this chat's own agent on its way out.
    case recent
    /// Automatic removal: written to well after the chat was closed, so it is used elsewhere.
    case usedSince
    case running
    /// `claude agents` gave no answer: nobody knows whether it is open somewhere.
    case unknownIfRunning
    /// Its copy for a moved worktree is being made (HD-122).
    case copying
    case files(ChatFilesError)
    /// No record on disk though the chat was closed lately: maybe `CLAUDE_CONFIG_DIR` changed.
    case notFound
    /// In a tab, but nothing was said in it here: not the chat's.
    case onlyLookedAt
    /// Not a full UUID: its files can't be told for sure.
    case oddId
    case codex, onServer
    /// `CLAUDE_CONFIG_DIR` is not known yet.
    case folderUnknown
    /// Another Hangar may own the state, or a DEBUG run without its own Claude folder.
    case notAllowed
}

/// One of a chat's conversations as a deletion would find it now.
struct ConversationState: Equatable {
    var conversation: ChatConversation
    var items: [ChatItem] = []
    /// nil — it can be moved; without `items` there is nothing left of it on disk.
    var stays: StayReason?
    var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
}

/// `claude agents` asked once, for one chat or a whole batch; nil — no answer.
struct ClaudeAgentsAnswer { var list: [RunningClaude]? }

enum ChatRemovalError: Error, Equatable {
    case files(ChatFilesError)
    case state(String), trash(String)
    /// Another chat took the conversation while it was being moved.
    case takenBack
}

/// Why a chat is left alone whatever its conversations are.
enum ChatSkip: Equatable {
    /// Its copy waits to be wiped (HD-178): the wait belongs to the chat and would go with it.
    case copyWaits
    /// Automatic only.
    case pinned, busy, subChats
}

enum ChatRemovalOutcome: Equatable {
    case removed
    /// Nothing is done, and asking again won't help until this changes.
    case skipped(ChatSkip)
    /// Nothing is done: it is not as the user was told. Ask again with this.
    case changed([ConversationState])
    /// Automatic: nothing is done, a conversation that should go can't now.
    case postponed([ConversationState])
    /// The chat is back as it was. `left`: what could not return to its place, still in `folder` with the note.
    case failed(ChatRemovalError, left: [String], folder: String?)
    /// No such closed chat, or its removal is under way.
    case notClosed
}

/// A chat's deletion with its Claude conversations (HD-192): to the Trash only, the whole or nothing, and when in doubt they stay.
extension AppState {
    static let recentWrite: TimeInterval = 120
    /// An agent closed with its chat may write its last lines for this long.
    static let ownAgentGrace: TimeInterval = 5
    static let usedSinceMargin: TimeInterval = 600
    /// Claude's own `cleanupPeriodDays`, by default.
    static let claudeKeeps: TimeInterval = 30 * 86400

    // MARK: What would go, what stays

    /// Every conversation known of the chat: its list, and a tab's one that never got on it. Shown before the deletion;
    /// `removeChat` moves only what of it the caller names. `agents`: a batch's shared answer.
    func checkConversations(of task: HangarTask, agents: ClaudeAgentsAnswer? = nil) async -> [ConversationState] {
        guard !task.conversations.isEmpty || !task.tabConversations.isEmpty else { return [] }  // the shell is not asked for nothing
        let remote = project(task.projectId)?.host != nil
        if !remote { await learnClaudeFolder() }
        var out = task.conversations.map { ConversationState(conversation: $0) }
        let looked = task.tabConversations.filter { $0.agent == .claude && task.conversation(.claude, $0.id) == nil }
        for i in out.indices {
            let c = out[i].conversation
            out[i].stays = remote ? .onServer : c.agent == .codex ? .codex
                : UUID(uuidString: c.id) == nil ? .oddId
                : !conversationRemovalAllowed ? .notAllowed
                : !claudeFolderKnown ? .folderUnknown
                : !transcriptSyncs.isEmpty ? .copying
                : state.conversationHolder(.claude, c.id, besides: task.id).map { .otherChat($0.name) }
        }
        guard !remote, claudeFolderKnown else { return out }
        // Those another chat or another Hangar holds are looked up too, only for their size.
        let sized = out.indices.filter { i in
            switch out[i].stays { case .otherChat, .notAllowed: true; default: false }
        }
        let ids = Set((out.filter { $0.stays == nil }.map(\.conversation) + sized.map { out[$0].conversation } + looked).map(\.id).filter { UUID(uuidString: $0) != nil })
        guard !ids.isEmpty else { return out }
        let files = chatFiles
        let found = await Task.detached { files.find(ids) }.value
        for i in sized { if case .success(let items)? = found[out[i].conversation.id] { out[i].items = items } }
        let now = clock()
        for i in out.indices where out[i].stays == nil {
            let c = out[i].conversation
            switch found[c.id] {
            case .success(let items):
                out[i].items = items
                let gone = !items.contains { ($0.path as NSString).lastPathComponent == c.id + ".jsonl" }
                // Claude deletes old ones itself; lately closed, it should have been there. An unknown one may never have been.
                if gone, c.origin != nil, task.archivedAt.map({ now.timeIntervalSince($0) < Self.claudeKeeps }) ?? true {
                    out[i].stays = .notFound
                } else if let newest = items.map(\.newest).max(), now.timeIntervalSince(newest) < Self.recentWrite,
                          !ownAgentLeft(c.id, at: newest, task) {
                    out[i].stays = .recent
                }
            case .failure(let error): out[i].stays = .files(error)
            case nil: out[i].stays = .files(.unreadable(files.claude))
            }
        }
        for c in looked {
            // Without files nothing was ever said there: nothing to tell.
            if case .success(let items)? = found[c.id] {
                if !items.isEmpty { out.append(ConversationState(conversation: c, items: items, stays: .onlyLookedAt)) }
            } else {
                out.append(ConversationState(conversation: c, stays: .onlyLookedAt))
            }
        }
        let candidates = out.indices.filter { out[$0].stays == nil && !out[$0].items.isEmpty }
        guard !candidates.isEmpty else { return out }
        let answer: ClaudeAgentsAnswer
        if let agents { answer = agents } else {
            answer = ClaudeAgentsAnswer(list: await askClaudeAgents())
            let candidateIds = Set(candidates.map { out[$0].conversation.id })
            let pids = (answer.list ?? []).filter { candidateIds.contains($0.session) }.map(\.pid)
            // The chat's own agent may still be on its way out: it gets a moment, then all is looked at anew with its last lines.
            if !pids.isEmpty, await agentsLeave(pids) {
                return await checkConversations(of: task, agents: ClaudeAgentsAnswer(list: await askClaudeAgents()))
            }
        }
        for i in candidates {
            guard let running = answer.list else { out[i].stays = .unknownIfRunning; continue }
            if running.contains(where: { $0.session.lowercased() == out[i].conversation.id.lowercased() }) { out[i].stays = .running }
        }
        return out
    }

    /// The tab's own agent wrote it while the chat was still open or as it closed.
    private func ownAgentLeft(_ id: String, at written: Date, _ task: HangarTask) -> Bool {
        guard let closed = task.archivedAt, task.tabConversations.contains(where: { $0.agent == .claude && $0.id == id }) else { return false }
        return written <= closed.addingTimeInterval(Self.ownAgentGrace)
    }

    /// Bounded, and only inside a deletion the user asked for: no polling in idle.
    private func agentsLeave(_ pids: [Int32]) async -> Bool {
        for _ in 0..<30 {
            if !pids.contains(where: processAlive) { return true }
            try? await Task.sleep(for: agentLeavePoll)
        }
        return !pids.contains(where: processAlive)
    }

    /// The real question; nil on no claude, an error, a timeout or an answer that doesn't parse.
    func queryClaudeAgents() async -> [RunningClaude]? {
        guard let cli = await agentCLIPath(.claude) else { return nil }
        let argv = loginShellArgv([cli, "agents", "--json"], shell: userShell)
        guard let r = try? await withSessionsTimeout(.seconds(10), { try await Runner.local.run(argv, NSHomeDirectory()) }),
              !r.timedOut, let answer = r.value, answer.status == 0 else { return nil }
        let list = runningClaudes(answer.stdout)
        if list == nil { uiLog.error("claude agents: an answer Hangar can't read") }
        return list
    }

    /// Once, before anything could be on its way.
    public func lookAfterChatsAtLaunch() async {
        await findInterruptedRemovals()
        chatCleaner.wake()
    }

    /// Hangar only shows the folders, it moves nothing by itself.
    private func findInterruptedRemovals() async {
        guard conversationRemovalAllowed else { return }
        let folder = stateFolder
        let found = await Task.detached { interruptedRemovals(state: folder) }.value
        interruptedRemoval = found.count > 1 ? (found[0] as NSString).deletingLastPathComponent : found.first
    }

    var chatFiles: ChatFiles { ChatFiles(claude: claudeConfigDir.path) }
    private var stateFolder: String { (state.chatsFolder as NSString).deletingLastPathComponent }

    // MARK: Deleting

    /// Deletes the closed chat; conversations `moving` go to the Trash, the others stay on disk. `shown`: what the caller was
    /// told by `checkConversations`; one more that stays, or one it was not told of, and nothing is done.
    func removeChat(_ id: UUID, moving: Set<String>, shown: [ConversationState]) async -> ChatRemovalOutcome {
        guard let task = closedChat(id), !removingChats.contains(id) else { return .notClosed }
        if let why = skip(task, automatic: false) { return .skipped(why) }
        removingChats.insert(id)
        defer { removingChats.remove(id) }
        let now = await checkConversations(of: task)
        let asShown = now.allSatisfy { c in
            moves(c, moving) ? c.stays == nil : shown.contains { $0.conversation == c.conversation }
        } && moving.allSatisfy { id in now.contains { $0.conversation.agent == .claude && $0.conversation.id == id } }
        guard asShown else { return .changed(now) }
        return await remove(task, items: now.filter { moves($0, moving) }.flatMap(\.items), ids: moving, automatic: false)
    }

    /// The automatic removal of one closed chat. `withConversations`: those begun here go to the Trash — all of them, or the
    /// chat stays; any other one stays on disk. Without it nothing on disk is touched.
    func removeChatAutomatically(_ id: UUID, withConversations: Bool, agents: ClaudeAgentsAnswer) async -> ChatRemovalOutcome {
        guard let task = closedChat(id), !removingChats.contains(id) else { return .notClosed }
        if let why = skip(task, automatic: true) { return .skipped(why) }
        removingChats.insert(id)
        defer { removingChats.remove(id) }
        guard withConversations else { return await remove(task, items: [], ids: [], automatic: true) }
        let now = await checkAutomatically(task, agents: agents), own = now.filter { $0.conversation.origin == .here }
        guard own.allSatisfy({ $0.stays == nil }) else { return .postponed(now) }
        return await remove(task, items: own.flatMap(\.items), ids: Set(own.map(\.conversation.id)), automatic: true)
    }

    /// `checkConversations` by the stricter rules of a removal nobody asked for.
    func checkAutomatically(_ task: HangarTask, agents: ClaudeAgentsAnswer) async -> [ConversationState] {
        var now = await checkConversations(of: task, agents: agents)
        for i in now.indices where now[i].conversation.origin == .here && now[i].stays == nil {
            guard let newest = now[i].items.map(\.newest).max() else { continue }
            if task.archivedAt.map({ newest > $0.addingTimeInterval(Self.usedSinceMargin) }) ?? true { now[i].stays = .usedSince }
        }
        return now
    }

    /// Also what the choice of chats to announce goes by.
    func automaticSkip(_ task: HangarTask) -> ChatSkip? { skip(task, automatic: true) }

    private func skip(_ task: HangarTask, automatic: Bool) -> ChatSkip? {
        let own = skipByItself(task)
        guard automatic else { return own == .copyWaits ? own : nil }
        return own ?? (state.tasks.contains { $0.parentTaskId == task.id } ? .subChats : nil)
    }

    /// `automaticSkip` without its sub-chats: they are of the same family, which goes or stays whole.
    func skipByItself(_ task: HangarTask) -> ChatSkip? {
        // Just archived, its copy still being checked (HD-178): no record of it yet, and without the chat there would never be one.
        if waitingCopy(of: task) != nil || archivingTasks.contains(task.id) { return .copyWaits }
        if task.pinned { return .pinned }
        return [.working, .waiting, .unknown].contains(state(of: task)) ? .busy : nil
    }

    func waitingCopy(of task: HangarTask) -> PendingRemoval? {
        state.pendingRemovals.first { $0.taskIds.contains(task.id) && isPromise($0) }
    }

    private func moves(_ c: ConversationState, _ moving: Set<String>) -> Bool {
        c.conversation.agent == .claude && moving.contains(c.conversation.id)
    }

    private func closedChat(_ id: UUID) -> HangarTask? { state.tasks.first { $0.id == id && $0.archived } }

    private func remove(_ task: HangarTask, items: [ChatItem], ids: Set<String>, automatic: Bool) async -> ChatRemovalOutcome {
        let files = chatFiles, step = removalStep
        var move: ChatMove?
        if !items.isEmpty {
            let folder = stateFolder, date = clock()
            let title = removalTitle(L10n.removalFolder(removalTitle(task.name), date))
            let note = (name: L10n.removalNoteFile, text: removalNote(task.name, items: items, claude: files.claude, date))
            do {
                move = try await Task.detached {
                    let move = try files.prepare(items, state: folder, title: title, note: note)
                    do { try step(.folder) } catch { move.discard(); throw error }
                    return move
                }.value
            } catch { return .failed(removalError(error), left: [], folder: nil) }
        }
        // No await from here to the save: the chat is still the one that was checked, and nobody else has its conversations.
        guard !quitting, let current = closedChat(task.id) else { move?.discard(); return .notClosed }
        if let why = skip(current, automatic: automatic) { move?.discard(); return .skipped(why) }
        guard current == task, transcriptSyncs.isEmpty || items.isEmpty,
              !ids.contains(where: { state.conversationHolder(.claude, $0, besides: task.id) != nil }) else {
            move?.discard()
            let now = await checkConversations(of: current)
            return automatic ? .postponed(now) : .changed(now)
        }
        movingConversations.formUnion(ids)
        defer { movingConversations.subtract(ids) }
        var out: DeletedChat?
        perform { out = $0.takeOutChat(task.id) }
        guard let out else { move?.discard(); return .notClosed }
        do {
            try saveState()
            try step(.state)
        } catch {
            putBack(out)
            move?.discard()
            return .failed(.state(error.localizedDescription), left: [], folder: nil)
        }
        guard let move else { return .removed }
        let trash = chatTrash
        do {
            try await Task.detached { try move.run(step: step) }.value
            guard !ids.contains(where: { state.conversationHolder(.claude, $0, besides: task.id) != nil }) else { throw ChatRemovalError.takenBack }
            try await Task.detached {
                try move.checkUnused()
                do { try trash(move.folder) } catch { throw ChatRemovalError.trash(error.localizedDescription) }
                var st = stat()
                guard lstat(move.folder, &st) != 0 else { throw ChatRemovalError.trash(move.folder) }
                rmdir((move.folder as NSString).deletingLastPathComponent)
            }.value
        } catch {
            let left = await Task.detached { move.putBack() }.value
            putBack(out)
            uiLog.error("chat removal undone: \(String(describing: error), privacy: .public), left \(left.count)")
            return .failed(removalError(error), left: left, folder: left.isEmpty ? nil : move.folder)
        }
        return .removed
    }

    /// The chat returns from memory with its name, tabs and list.
    private func putBack(_ chat: DeletedChat) {
        perform { $0.putBackChat(chat) }
        do { try saveState() } catch { uiLog.error("state after an undone removal: \(String(describing: error), privacy: .public)") }
    }

    private func removalError(_ error: Error) -> ChatRemovalError {
        (error as? ChatRemovalError) ?? (error as? ChatFilesError).map(ChatRemovalError.files) ?? .state(error.localizedDescription)
    }

    /// Where each file was, and when it was last written to: its time is about to change.
    private func removalNote(_ name: String, items: [ChatItem], claude: String, _ date: Date) -> String {
        let format = Date.ISO8601FormatStyle(dateTimeSeparator: .space, timeZone: .current)
        let list = items.map { "\($0.path)\n    → \(claude)/\($0.path)\n    \($0.newest.formatted(format))" }.joined(separator: "\n")
        return L10n.removalNoteText(removalTitle(name), date.formatted(format), list)
    }
}
