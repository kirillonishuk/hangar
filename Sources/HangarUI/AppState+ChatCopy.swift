import ControlServer
import Foundation
import Git
import Observation
import Workspace

/// The copy of a chat made at once (HD-205), while it is being made or once that failed. Runtime only: after a relaunch the
/// chat says its copy was not made.
@MainActor @Observable final class ChatCopy {
    struct Failure: Equatable {
        enum Reason: Equatable {
            case interrupted, needsCommit, noBase, gitRefused, gitFailed
            case noFolder(String), hostOffline(String), baseGone(String)
            case baseUnknown(FetchTrouble, String, limit: Int)
        }
        var why: Reason
        /// git's own words.
        var details: String?

        init(_ why: Reason, details: String? = nil) { (self.why, self.details) = (why, details) }

        /// Made when shown: the language may change meanwhile.
        @MainActor var reason: String {
            switch why {
            case .interrupted: L10n.copyInterrupted
            case .needsCommit: L10n.copyNeedsCommit
            case .noBase: L10n.copyNoBase
            case .gitRefused: L10n.copyGitRefused
            case .gitFailed: L10n.copyGitFailed
            case .noFolder(let path): L10n.newChatNoFolder(path)
            case .hostOffline(let host): L10n.hostOffline(host)
            case .baseGone(let branch): L10n.copyBaseGone(branch)
            case .baseUnknown(let trouble, let branch, let limit): L10n.copyBaseUnknown(trouble, branch, limit: limit)
            }
        }
    }

    @ObservationIgnored let model: NewTaskModel
    /// git answered: until then nothing is said, a folder without git gets its agent at once.
    fileprivate(set) var isRepository = false
    fileprivate(set) var fetching = false
    fileprivate(set) var failure: Failure?

    init(model: NewTaskModel) { self.model = model }
}

enum ChatCopyPhase: Equatable {
    case checking
    case fetching
    /// `entry`: being copied into it («node_modules»).
    case creating(entry: String?)
    case failed(ChatCopy.Failure)
}

/// A chat made at once gets a copy of its own: it is there and selected from the first moment, without tabs; its agent starts
/// when the copy is ready, never in the project's folder unless the user says so.
extension AppState {
    /// nil: the chat has its place.
    func copyPhase(of task: HangarTask) -> ChatCopyPhase? {
        guard task.awaitsCopy else { return nil }
        // Hangar was closed half-way, or the chat was archived then and is back.
        guard let copy = chatCopies[task.id] else { return .failed(.init(.interrupted)) }
        if let failure = copy.failure { return .failed(failure) }
        guard copy.isRepository else { return .checking }
        return copy.fetching ? .fetching : .creating(entry: copy.model.progress)
    }

    /// The copy was not made and the user decides: an error of the chat, though it has no agent yet (HD-206).
    func copyFailed(_ task: HangarTask) -> Bool {
        guard !task.archived, case .failed? = copyPhase(of: task) else { return false }
        return true
    }

    /// The «Новый чат» sheet's own model, for a copy made without the sheet.
    func copyModel(_ project: Project) -> NewTaskModel {
        NewTaskModel(project: project, git: git(for: project), taskBranches: taskBranches(project.id),
                     copyPaths: { [weak self] in self?.copyPaths(host: project.host) ?? [] }, copyQueue: copyQueue)
    }

    /// Makes the copy the chat waits for; again after a failure.
    func makeCopy(for id: UUID) {
        guard let task = state.tasks.first(where: { $0.id == id }), task.awaitsCopy, let project = project(task.projectId),
              chatCopies[id] == nil || chatCopies[id]?.failure != nil else { return }
        let copy = ChatCopy(model: copyModel(project))
        chatCopies[id] = copy
        Task {
            if let failure = await make(copy, for: id, project) {
                copy.failure = failure
                if waitsForCopy(id), selectedTask?.id != id { showToast?(L10n.copyNotMadeFor(task.name)) }
            }
            if copy.failure == nil || !waitsForCopy(id) { chatCopies[id] = nil }
        }
    }

    /// The user's choice after a failure: this chat works in the project's folder.
    func startInProjectFolder(_ id: UUID) {
        guard let task = state.tasks.first(where: { $0.id == id }), task.awaitsCopy, let project = project(task.projectId) else { return }
        guard isAvailable(project) else { showToast?(L10n.newChatNoFolder(abbreviatedHomePath(project.path))); return }
        chatCopies[id] = nil
        settle(id, in: .mainFolder)
        watchFolder(of: id, project)
    }

    /// Nothing opens in a chat without a folder yet.
    func refusesTabs(_ task: HangarTask) -> Bool {
        if task.awaitsCopy { beep() }
        return task.awaitsCopy
    }

    var noCopyYet: ControlError { ControlError(code: .busy, message: "the session has no worktree yet: it is being created, or that failed and the user decides") }

    /// nil: done, or nobody waits for it any more.
    private func make(_ copy: ChatCopy, for id: UUID, _ project: Project) async -> ChatCopy.Failure? {
        let model = copy.model, git = git(for: project), name = state.tasks.first { $0.id == id }?.name ?? project.name
        if let host = project.host, remote.hosts[host]?.state != .connected { await remote.connect(host) }
        await noteHalfCopy(id, byMaking: true)
        if project.host == nil, !folderExists(project.path) { return .init(.noFolder(abbreviatedHomePath(project.path))) }
        do {
            guard try await git.isReadableRepository() else {
                if waitsForCopy(id) { startInProjectFolder(id) }
                return nil
            }
        } catch RemoteHostError.notConnected(let host) {
            return .init(.hostOffline(host))
        } catch {
            return .init(.gitRefused, details: (error as? GitError)?.errorDescription ?? error.localizedDescription)
        }
        copy.isRepository = true
        await model.load(fetching: false)
        guard waitsForCopy(id) else { return nil }
        switch model.availability {
        case .ready: break
        case .noCommits: return .init(.needsCommit)
        case .hostOffline(let host): return .init(.hostOffline(host))
        case .unreadable(let details): return .init(.gitRefused, details: details)
        case .loading, .notRepository: return .init(.gitRefused)
        }
        // Without the server the copy starts from what is known here, and that is said (HD-205).
        var trouble: GitError?, known: Date?
        if let remote = model.remote(of: project.lastBaseBranch ?? model.base) {
            copy.fetching = true
            defer { copy.fetching = false }
            switch await copyFetches.fetch(remote, of: git, key: (project.host ?? "") + "\n" + project.path, for: id, within: copyFetchLimit) {
            case .left: return nil
            case .done: await model.rereadNames()
            case .failed(let error):
                trouble = error
                if let base = project.lastBaseBranch ?? model.base { known = await git.baseFetched(base, remote: remote) }
            }
        }
        guard waitsForCopy(id) else { return nil }
        // The sheet shows that it took another base instead of a deleted one; here nobody would see it.
        if let last = project.lastBaseBranch {
            guard model.branches.contains(where: { $0.name == last }) else {
                guard let trouble else { return .init(.baseGone(last)) }
                return .init(.baseUnknown(trouble.fetchTrouble, last, limit: copyFetchLimit), details: trouble.stderr)
            }
            model.base = last
        }
        guard let base = model.base else { return .init(.noBase) }
        model.worktree = true
        // On disk before git starts: a crash leaves a name to look for.
        model.willMake = { [weak self] path in
            self?.perform { $0.setHalfCopy(taskId: id, path) }
            self?.saveNow()
        }
        // Counted: a quit waits for it, as for the sheet's.
        return await countingCreation {
            guard let mode = await model.create(skipFetch: true) else {
                await noteHalfCopy(id, byMaking: true)  // git takes a failed copy back; not when that fails too
                return ChatCopy.Failure(.gitFailed, details: model.createError)
            }
            if waitsForCopy(id) {
                settle(id, in: mode, setup: model.setupScript, made: model.madeBranch)
                if let trouble { showToast?(L10n.copyFromKnown(trouble.fetchTrouble, base, known, limit: copyFetchLimit)) }
            } else { await discard(mode, made: model.madeBranch, of: project, chat: id, name: name) }
            return nil
        }
    }

    /// The chat is open and still without a place.
    func waitsForCopy(_ id: UUID) -> Bool { state.tasks.contains { $0.id == id && !$0.archived && $0.awaitsCopy } }

    private func settle(_ id: UUID, in mode: TaskMode, setup: String? = nil, made: MadeBranch? = nil) {
        guard let task = state.tasks.first(where: { $0.id == id }) else { return }
        var setupTab: UUID?
        // It comes when it is ready, maybe in the middle of a word typed elsewhere.
        tabKeepsKeyboardOut = typesInField()
        defer { tabKeepsKeyboardOut = false }
        perform { s in
            s.settle(taskId: id, in: mode)
            s.setMadeBranch(taskId: id, made)
            if mode != .mainFolder { s.setHalfCopy(taskId: id, nil) }
            setupTab = addFirstTabs(&s, task: id, setup: setup).setup
        }
        if let setupTab { terminals?.start(setupTab) }
        if mode != .mainFolder { checkWorktrees(projectId: task.projectId) }  // which copy it is, before an agent renames it
        if mode != .mainFolder { Task { await syncProjectStatuslines(host: project(task.projectId)?.host) } }
    }

    /// The chat was closed meanwhile: its copy goes. git refuses when something of its own is in it, then it stays with a row.
    private func discard(_ mode: TaskMode, made: MadeBranch?, of project: Project, chat: UUID, name: String) async {
        guard case .worktree(let path, _, _) = mode, let made else { return }
        do { try await git(for: project).discardNewWorktree(path: path, branch: made.name, madeAt: made.commit, base: made.base) } catch {
            uiLog.error("copy of a closed chat: \(error.localizedDescription, privacy: .public)")
            if (try? await isDirectory(path, runner: runner(for: project))) != false { keepHalfCopy(path, of: project, chat: chat, name: name) }
        }
        perform { $0.setHalfCopy(taskId: chat, nil) }
    }

    /// What a cut-short creation left is named until the user closes the row (HD-178): nobody else knows of it, and it is never
    /// deleted, somebody may have found it. A server that does not answer: asked when it connects.
    /// A copy being made right now is not one; `byMaking`: asked by the making itself.
    func noteHalfCopy(_ id: UUID, byMaking: Bool = false) async {
        func idle() -> Bool { byMaking || (chatCopies[id].map { $0.failure != nil } ?? true) }
        guard idle(), let task = state.tasks.first(where: { $0.id == id }), let path = task.halfCopy, let project = project(task.projectId),
              let there = try? await isDirectory(path, runner: runner(for: project)),
              idle(), state.tasks.first(where: { $0.id == id })?.halfCopy == path else { return }
        perform { $0.setHalfCopy(taskId: id, nil) }
        if there { keepHalfCopy(path, of: project, chat: id, name: task.name) }
    }

    private func keepHalfCopy(_ path: String, of project: Project, chat: UUID, name: String) {
        var record = PendingRemoval(id: UUID(), projectId: project.id, taskIds: [chat], name: name, host: project.host, path: path,
                                    realPath: project.host == nil ? realPath(path) : path, mainFolder: project.path, deadline: Date(), fingerprint: "", lockAgreed: false)
        record.refuse(.halfMade)
        perform { $0.pendingRemovals.append(record) }
        showKept(record.id)
    }
}
