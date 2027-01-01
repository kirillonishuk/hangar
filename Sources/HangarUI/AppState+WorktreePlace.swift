import AgentStatus
import Exec
import Foundation
import Git
import Workspace

/// A worktree chat whose copy was moved (`git worktree move`) or deleted: its old folder may sit inside the main
/// checkout, where git answers as the main checkout. Branch, files and changes come only from a checked copy.
extension AppState {
    /// The folder git runs in for this chat: nil while a local copy is unchecked or when it is not in place.
    /// shortcut: a remote copy is used unchecked until its first check answers (no ssh round trip before each load); check first if moved remote copies show up.
    func gitFolder(of id: UUID) -> String? {
        guard let task = state.tasks.first(where: { $0.id == id }), let path = path(of: .task(id)) else { return nil }
        guard case .worktree = task.mode else { return path }
        switch worktreePlaces[id] {
        case .inPlace: return path
        case .moved, .missing: return nil
        case nil:
            checkWorktrees(projectId: task.projectId)
            return project(task.projectId)?.host == nil ? nil : path
        }
    }

    /// The selected chat's copy is not where the chat thinks: what the notice shows.
    var selectedWorktreeProblem: (task: HangarTask, place: WorktreePlace)? {
        guard let task = selectedTask, case .worktree = task.mode, let place = worktreePlaces[task.id], place != .inPlace else { return nil }
        return (task, place)
    }

    /// Checks again (selection, agent done, window focus); the last answer stays shown until the new one. Main-folder
    /// chats too: the list also tells where their agents work (HD-134).
    func recheckWorktree(of id: UUID) {
        guard let task = state.tasks.first(where: { $0.id == id }), !isFreeChatTask(id) else { return }
        checkWorktrees(projectId: task.projectId)
    }

    /// The project's worktree list if it was not asked for yet: its sidebar and its settings show what needs it (HD-134).
    func loadWorktrees(projectId: UUID) {
        if worktreeLists[projectId] == nil { checkWorktrees(projectId: projectId) }
    }

    /// One `git worktree list` for all worktree chats of the project (a path that doesn't match is resolved on its
    /// machine once, so a symlinked stored path is not taken for a moved copy). A failed check (host offline, folder
    /// gone) keeps the last answer, and an unchecked chat falls back to its stored folder as before. Asked again while
    /// it runs, it runs once more after.
    func checkWorktrees(projectId: UUID) {
        guard worktreeChecks[projectId] == nil else { worktreeRechecks.insert(projectId); return }
        guard let project = project(projectId), isAvailable(project) else { return }
        let git = git(for: project)
        let local = project.host == nil
        let chats = state.tasks.compactMap { t -> CheckedCopy? in
            guard t.projectId == projectId, !t.archived, case .worktree(let path, let branch, _) = t.mode else { return nil }
            return CheckedCopy(id: t.id, path: path, branch: branch, key: t.copyKey)
        }
        worktreeChecks[projectId] = Task { [weak self] in
            let list = try? await git.worktrees()
            var places: [UUID: FoundCopy] = [:]
            if let list {
                // After the list: a folder moved in between is in one of them only, and then nothing is certain.
                let copies = chats.isEmpty ? [:] : (try? await git.copyPlaces()) ?? [:]
                for chat in chats {
                    // Local: realpath(3) gives the on-disk case too (a stored path typed in another case is the same folder);
                    // `pwd -P` keeps the typed case, so it is only for a server's paths.
                    let resolve: @Sendable (String) async -> String? = { local ? realPath($0) : await git.resolvedPath($0) }
                    let (place, certain) = await copyPlace(path: chat.path, branch: chat.branch, key: chat.key, in: list, copies: copies, resolve: resolve)
                    var key = certain ? chat.key : nil
                    if !certain, place == .inPlace, !copies.isEmpty {
                        let real = await resolve(chat.path) ?? chat.path
                        key = copies.first { $0.value == real }?.key
                    }
                    places[chat.id] = FoundCopy(place: place, certain: certain, key: key)
                }
            }
            guard let self else { return }
            self.worktreeChecks[projectId] = nil
            self.apply(places, checked: chats, failed: list == nil)
            self.took(list, projectId: projectId)
            if self.worktreeRechecks.remove(projectId) != nil { self.checkWorktrees(projectId: projectId) }
        }
    }

    private struct CheckedCopy { var id: UUID, path: String, branch: String, key: String? }
    /// `key`: which copy is there; nil — not known.
    private struct FoundCopy { var place: WorktreePlace, certain: Bool, key: String? }

    private func apply(_ places: [UUID: FoundCopy], checked chats: [CheckedCopy], failed: Bool) {
        var changed: [UUID] = []
        for chat in chats {
            // Relinked or archived meanwhile: this answer is about the old folder.
            guard let task = state.tasks.first(where: { $0.id == chat.id }), !task.archived,
                  case .worktree(chat.path, _, _) = task.mode else { continue }
            let place: WorktreePlace
            if let known = places[chat.id] {
                if case .moved(let path) = known.place, known.certain, task.copyKey == known.key, mayFollow(task) {
                    follow(chat.id, to: path, key: known.key)
                    showToast?(L10n.copyFollowed((path as NSString).lastPathComponent))
                    continue
                }
                place = known.place
                if place == .inPlace, let key = known.key, key != task.copyKey { perform { $0.setCopyKey(taskId: chat.id, key) } }
            } else {
                guard failed, worktreePlaces[chat.id] == nil else { continue }
                place = .inPlace
            }
            if worktreePlaces[chat.id] != place {
                worktreePlaces[chat.id] = place
                changed.append(chat.id)
            }
        }
        guard !changed.isEmpty else { return }
        for id in changed {
            // The main checkout's HEAD may have been loaded through the old folder: not this chat's branch.
            if worktreePlaces[id] != .inPlace { branchModel.forget(id) }
            refreshHead(taskId: id)
        }
        didChange?()
    }

    /// Tests: waits until no worktree check runs.
    func worktreeChecksIdle() async {
        while let check = worktreeChecks.values.first { await check.value }
    }

    /// «Обновить путь»: the chat follows its moved copy (decision HD-122). Its claude tabs remember where their
    /// conversations were recorded; each is copied over when the tab next launches (`syncRelinkedTranscript`).
    func relinkWorktree(_ id: UUID) {
        guard case .moved(let path) = worktreePlaces[id] else { return }
        follow(id, to: path, key: nil)
    }

    /// Its own copy for sure (HD-207) and nothing under way that holds the old folder: no question then. An unsaved diff can't be
    /// handed another path, so the line waits with the button until it is saved.
    private func mayFollow(_ task: HangarTask) -> Bool {
        guard !archivingTasks.contains(task.id), !restoring.contains(task.id), !task.awaitsCopy, case .worktree(let path, _, _) = task.mode else { return false }
        let folders = [path, realPath(path)]
        return !(diffUnsavedPaths?() ?? []).contains { file in folders.contains { pathIsInside(file, folder: $0) } }
    }

    private func follow(_ id: UUID, to path: String, key: String?) {
        perform { $0.relinkWorktree(taskId: id, to: path, key: key) }
        editorsFollow(id)
        worktreePlaces[id] = .inPlace
        refreshHead(taskId: id)
        didChange?()
    }

    /// The chat's folder is another one: its open editors reopen their files there, unsaved text included.
    func editorsFollow(_ id: UUID) {
        let leaves = state.tasks.first { $0.id == id }?.tabs.flatMap(\.root.leaves).filter { $0.kind == .editor }.map(\.id) ?? []
        Task { for leaf in leaves { await editorPane?(leaf)?.fileMoved() } }
    }
}

extension AppState {
    /// Probes the project's repository for the sheets; a remote project keeps a definite answer for next time.
    func probeRepository(_ project: Project) async -> NewTaskModel.Probe? {
        let answer = await NewTaskModel.probe(git(for: project))
        if project.host != nil, let answer {
            switch answer.availability {
            case .notRepository, .noCommits, .ready: repoProbes[project.id] = answer
            default: break
            }
        }
        return answer
    }
}

/// Resumes its continuation once: with the work's answer or, at the timeout, nil.
@MainActor private final class AnswerOnce<T: Sendable> {
    var continuation: CheckedContinuation<T?, Never>?
    func finish(_ value: T?) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// `work`'s answer if it comes within `timeout`, else nil at the timeout (the work goes on, its answer is dropped).
@MainActor func answer<T: Sendable>(within timeout: Duration, _ work: @escaping @MainActor () async -> T?) async -> T? {
    let once = AnswerOnce<T>()
    return await withCheckedContinuation { c in
        once.continuation = c
        Task { @MainActor in once.finish(await work()) }
        Task { @MainActor in
            try? await Task.sleep(for: timeout)
            once.finish(nil)
        }
    }
}

extension AppState {
    /// A relinked claude tab launches to resume (HD-122): its conversation is copied to where claude looks from the new
    /// folder — with every turn said in the old folder up to now — on a background thread. true: the launch waits for
    /// it (`onTranscriptSynced` starts it again). Done once, then the mark goes. A launch that won't resume writes
    /// nothing and drops the mark; a failed copy keeps the mark and this launch goes on without it (a new conversation
    /// with the note, HD-119).
    /// shortcut: a remote tab's conversation lives on the server and is not copied (the mark just goes); copy over ssh if asked.
    func prepareRelinkedTranscript(_ leaf: Leaf, restoring: Bool) -> Bool {
        guard let from = leaf.relinkedFrom else { return false }
        if transcriptSyncs[leaf.id] != nil { return true }
        if transcriptSyncFailed.remove(leaf.id) != nil { return false }
        guard restoring, leaf.kind == .claude, remoteLeafHost(leaf.id) == nil, let id = validSessionId(leaf.agentSessionId) else {
            clearRelinkedFromQuietly(leaf.id)
            return false
        }
        let (leafId, cwd, configDir) = (leaf.id, leaf.cwd, claudeConfigDir)
        transcriptSyncs[leafId] = Task { [weak self] in
            let result = await Task.detached { Result { try syncClaudeTranscript(id: id, recordedIn: from, cwd: cwd, configDir: configDir) } }.value
            guard let self else { return }
            self.transcriptSyncs[leafId] = nil
            switch result {
            case .success(let r):
                uiLog.info("relinked transcript \(id, privacy: .public): \(String(describing: r), privacy: .public)")
                // Relinked again meanwhile: the next launch copies to the newer place.
                if self.leaf(id: leafId)?.cwd == cwd { self.clearRelinkedFromQuietly(leafId) }
            case .failure(let error):
                uiLog.error("relinked transcript \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                // Consumed by the leaf's next launch; a closed leaf has none.
                if self.leaf(id: leafId) != nil { self.transcriptSyncFailed.insert(leafId) }
            }
            self.onTranscriptSynced?(leafId)
        }
        return true
    }

    /// Tests: waits until no conversation copy runs.
    func transcriptSyncsIdle() async {
        while let sync = transcriptSyncs.values.first { await sync.value }
    }
}
