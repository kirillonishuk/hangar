import Exec
import Foundation
import Git
import Observation
import Workspace

/// Logic of the «Новый чат» sheet: name, where to work (project folder / separate copy), base branch, background fetch, branch validation, worktree creation.
/// git runs only on open (`load`), on ↻ (`refresh`) and before create; no timers.
@MainActor @Observable final class NewTaskModel {
    enum Availability: Equatable { case loading, notRepository, noCommits, ready, hostOffline(String)
        /// git did not answer: what it or ssh said.
        case unreadable(String)
    }
    enum FetchState: Equatable { case idle, running, done, failed(String), cancelled, noRemote }

    var name = ""
    /// The first message for the agent; names the chat while «Название» is empty.
    var message = ""
    /// Lost with the sheet.
    var hasTypedText: Bool { !(name + message).allSatisfy(\.isWhitespace) }
    /// «Задание для …» unfolded; the sheet opens as it was left last time (HD-164).
    var promptOpen = false
    /// Who gets the chat's first tab (HD-164; the settings' default agent until chosen).
    var agent = LeafKind.claude
    /// What the chat will be called (decision HD-116); «Чат N» against the project's chats now (another window may add one).
    var chatName: String { HangarUI.chatName(name: name, message: message, existing: chatNames()) }
    /// The chat gets «Чат N» and waits for its agent's first prompt for a name (HD-116).
    var chatNameIsAuto: Bool { isNumberedChatName(name: name, message: message) }
    /// The project folder's HEAD, for «В папке проекта»; nil until loaded or outside git.
    private(set) var head: Head?
    /// `suggestedBranch` until the user types another; cleared, the copy gets the suggested one again (HD-182).
    var branch = "" {
        // The field writes its unchanged text back when it gets focus: that is not an edit (the suggestion keeps following).
        didSet { if !suggesting, branch != oldValue { branchEdited = !branch.isEmpty; if !branchEdited { clearBranchError() } } }
    }
    /// `worktree-N` with the next free number, also the copy's folder; empty until the repository is loaded.
    private(set) var suggestedBranch = ""
    /// Not typed or picked by the user.
    var branchIsSuggested: Bool { !branchEdited }
    var worktree: Bool
    var base: String?
    private(set) var branches: [Branch] = []
    private(set) var defaultBase: String?
    private(set) var availability = Availability.loading
    private(set) var fetch = FetchState.idle
    private(set) var lastFetch: Date?
    private(set) var branchError: String?
    /// Branch → folder of every worktree that has one checked out (the project folder too): such a branch can't get a copy.
    private(set) var checkedOut: [String: String] = [:]
    /// What «Ветка копии» names: a new branch from `base`, or an existing one checked out as itself (HD-169).
    var copyBranch: CopyBranch { classifyCopyBranch(branch, branches: branches, remotes: remotes, checkedOut: checkedOut) }
    /// git's stderr of a failed `worktree add`.
    private(set) var createError: String?
    private(set) var creating = false
    /// The entry being copied into the new worktree («Копирую node_modules…»).
    private(set) var progress: String?
    /// For the new worktree's shell tab after a create: failed copies, then the setup command if `runSetup`; nil = no tab.
    private(set) var setupScript: String?
    /// The «После создания» row: the project's saved command, else (no own one) the lockfile's suggestion; nil = no row content.
    private(set) var setupCommand: String?
    /// Only a saved command runs by default; a suggestion runs (and is saved to the project) once the user turns it on.
    var runSetup: Bool
    /// `setupCommand` is the lockfile's suggestion, not the project's own.
    var setupSuggested: Bool { project.setupCommand == nil && setupCommand != nil }
    /// After a create that ran a suggestion: save it to the project (the user's opt-in).
    private(set) var commandToSave: String?
    /// After a create that made a new branch under a name of Hangar's own: one the user typed never goes by itself (HD-205).
    private(set) var madeBranch: MadeBranch?
    let taskBranches: Set<String>

    @ObservationIgnored private let chatNames: @MainActor () -> [String]
    /// The project's open chat in a folder, for «Ветка открыта в чате …».
    @ObservationIgnored private let branchHolder: @MainActor (_ branch: String, _ path: String) -> String?
    /// Every copy the app knows of on the project's machine: all its projects' chats, archived ones too (HD-182).
    @ObservationIgnored private let copyPaths: @MainActor () -> [String]
    @ObservationIgnored private let copyQueue: CopyQueue
    /// The folder git is about to make; called again when another number is tried.
    @ObservationIgnored var willMake: (String) -> Void = { _ in }
    /// What was in the copies folder when it was last read (load, fetch, create).
    @ObservationIgnored private var folderNames: [String] = []
    @ObservationIgnored private let project: Project
    @ObservationIgnored private let git: Git
    @ObservationIgnored private var remotes: [String] = []
    @ObservationIgnored private var branchEdited = false
    @ObservationIgnored private var registeredNames: [String] = []
    @ObservationIgnored private var suggesting = false
    /// A fetch finished `.done` since the sheet opened: create doesn't fetch again.
    @ObservationIgnored private var fetchedThisOpen = false
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    /// Identifies the current fetch; a cancelled one finishing later is ignored.
    @ObservationIgnored private var fetchId: UUID?
    @ObservationIgnored private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    /// What the sheet knows before it opens (HD-122): no block that appears and then goes away, no folder line that grows.
    struct Probe: Equatable {
        var availability: Availability
        var head: Head?
        /// A remote project's last answer, not checked now: shown, but it doesn't turn the copy off.
        var cached = false
    }

    /// `known`: what `probe` answered, so the sheet's first frame already shows or leaves out «Где работать» and the
    /// folder's branch.
    init(project: Project, git: Git, taskBranches: Set<String>, known: Probe? = nil,
         chatNames: @escaping @MainActor () -> [String] = { [] }, branchHolder: @escaping @MainActor (String, String) -> String? = { _, _ in nil },
         copyPaths: @escaping @MainActor () -> [String] = { [] }, copyQueue: CopyQueue = CopyQueue()) {
        self.project = project
        self.chatNames = chatNames
        self.branchHolder = branchHolder
        self.copyPaths = copyPaths
        self.copyQueue = copyQueue
        self.git = git
        self.taskBranches = taskBranches
        worktree = project.newChatsInCopy
        // A repository loads its branches as before (`.loading`); the rest is final until `load` says otherwise.
        head = known?.head
        if let known, known.availability != .ready, known.availability != .loading {
            availability = known.availability
            if !known.cached { worktree = false }
        }
        let saved = project.setupCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        setupCommand = saved.isEmpty ? nil : saved
        runSetup = !saved.isEmpty
    }

    var canCreate: Bool {
        guard !creating else { return false }
        return !worktree || (availability == .ready && base != nil && branchError == nil)
    }

    /// Why «Создать чат» is off, next to it (a bad branch says so under its field; a failed load turns the copy off).
    var createBlocked: CreateBlocked? {
        guard !creating, worktree else { return nil }
        if availability == .loading { return .loading }
        return availability == .ready && base == nil ? .noBase : nil
    }
    enum CreateBlocked: Equatable { case loading, noBase }

    /// The quick part of `load`: not a repository, no commits, host offline, or `.ready` (a repository with commits);
    /// with the folder's HEAD. nil when git couldn't answer (the sheet loads as before).
    static func probe(_ git: Git) async -> Probe? {
        do {
            guard try await git.isRepository() else { return Probe(availability: .notRepository) }
        } catch RemoteHostError.notConnected(let host) {
            return Probe(availability: .hostOffline(host))
        } catch {
            return nil
        }
        let head = try? await git.head()
        guard let commits = try? await git.commitsExist() else { return nil }
        return Probe(availability: commits ? .ready : .noCommits, head: head)
    }

    /// `fetching: false`: the branches as they are here.
    func load(fetching: Bool = true) async {
        do {
            guard try await git.isRepository() else {
                availability = .notRepository
                worktree = false
                return
            }
            head = try? await git.head()
            guard try await git.commitsExist() else {
                availability = .noCommits
                worktree = false
                return
            }
            branches = try await git.listBranches()
        } catch {
            availability = if case RemoteHostError.notConnected(let host) = error { .hostOffline(host) } else {
                .unreadable((error as? GitError)?.errorDescription ?? error.localizedDescription)
            }
            worktree = false
            return
        }
        defaultBase = try? await git.defaultBranch()
        remotes = (try? await git.remotes()) ?? []
        await readWorktrees()
        folderNames = await git.namesInCopiesFolder(copiesRoot)
        lastFetch = await git.lastFetch()
        if let last = project.lastBaseBranch, branches.contains(where: { $0.name == last }) {
            base = last
        } else {
            base = defaultBase
        }
        if project.setupCommand == nil { setupCommand = WorktreeDefaults(lockfiles: (try? await git.lockfiles()) ?? []).command }
        availability = .ready
        suggestBranch()
        // The sheet closed while loading: its fetch would outlive it (`runFetch`'s task doesn't inherit cancellation).
        guard fetching, !Task.isCancelled else { return }
        await refresh()
    }

    /// Fetches the base's remote, then rereads branches. Returns at once if a fetch is already running or create is
    /// in progress (create fetches on its own).
    func refresh() async {
        guard !creating else { return }
        await runFetch()
    }

    private func runFetch() async {
        guard availability == .ready, fetch != .running else { return }
        guard let remote = remote(of: base) else {
            fetch = .noRemote
            return
        }
        fetch = .running
        let id = UUID()
        fetchId = id
        fetchTask = Task { [git] in
            var failure: String?
            do { try await git.fetch(remote: remote) } catch {
                failure = (error as? GitError)?.errorDescription ?? error.localizedDescription
            }
            await self.fetchFinished(id, failure: failure)
        }
        await fetchSettled()
    }

    /// Releases waiters at once; the cancelled git (its whole process group) is killed by Runner.
    func cancelFetch() {
        guard fetch == .running else { return }
        fetchTask?.cancel()
        fetchTask = nil
        fetchId = nil
        fetch = .cancelled
        resumeFetchWaiters()
    }

    func validateBranch() async {
        let checked = branch
        let problem = await branchProblem(checked)
        guard branch == checked else { return }  // edited meanwhile: a newer validation owns the result
        branchError = problem
    }

    /// The field was cleared (the suggested branch again): nothing to complain about.
    private func clearBranchError() { branchError = nil }

    /// nil keeps the sheet open: fetch failed/cancelled (offer «Create without fetch»), bad branch, or git error.
    func create(skipFetch: Bool) async -> TaskMode? {
        guard canCreate else { return nil }
        guard worktree else { return .mainFolder }
        creating = true
        defer { creating = false }
        createError = nil
        setupScript = nil
        commandToSave = nil
        madeBranch = nil
        if !skipFetch, !fetchedThisOpen {
            if fetch == .running { await fetchSettled() } else { await runFetch() }
            switch fetch {
            case .failed, .cancelled: return nil
            default: break
            }
        }
        guard let base else { return nil }
        // Captured once: the fields stay editable while git runs.
        let typed = branchEdited ? branch : nil
        guard let (path, branch) = await copyQueue.run(host: project.host, folder: copiesRoot, { await addCopy(typed: typed, base: base) }) else { return nil }
        // A project without its own list gets its package manager's (from the lockfiles at the top).
        var copy = project.worktreeCopy
        if copy == nil { copy = WorktreeDefaults(lockfiles: (try? await git.lockfiles()) ?? []).copy }
        let failures = await copyIgnored(copy ?? [], into: path)
        let command = runSetup ? setupCommand : nil
        setupScript = worktreeSetupScript(failures: failures, command: command)
        if project.setupCommand == nil { commandToSave = command }
        return .worktree(path: path, branch: branch, base: base)
    }

    /// The copy's folder and branch, both `worktree-N` unless the user named the branch. Only a taken number is tried
    /// again with the next one; any other failure is shown, and a typed branch is never replaced.
    private func addCopy(typed: String?, base: String) async -> (path: String, branch: String)? {
        for attempt in 1... {
            // Another chat, window or program may have taken the branch or the number since the sheet opened.
            await rereadNames()
            let number = nextCopyNumber(taken: takenNumbers)
            let target = typed.map { classifyCopyBranch($0, branches: branches, remotes: remotes, checkedOut: checkedOut) }
                ?? .new(copyName(number))
            if let typed {
                branchError = await branchProblem(typed)
                guard branchError == nil else { return nil }
            }
            let path = copyPath(in: copiesRoot, name: copyName(number)), branch = target.name
            willMake(path)
            do {
                switch target {
                case .new:
                    let commit = try await git.addWorktree(path: path, newBranch: branch, base: base)
                    if typed == nil { madeBranch = MadeBranch(name: branch, commit: commit, base: base) }
                case .local: try await git.addWorktree(path: path, existingBranch: branch, undoing: true)
                case .remote(_, let upstream): try await git.addWorktree(path: path, newBranch: branch, base: upstream, track: true)
                case .checkedOut: return nil
                }
                return (path, branch)
            } catch {
                if typed == nil, attempt < 5, (error as? GitError)?.args.first == "branch" {
                    await rereadNames()
                    if takenNumbers.contains(number) { continue }
                }
                createError = (error as? GitError)?.errorDescription ?? error.localizedDescription
                return nil
            }
        }
        return nil
    }

    /// Where branches are checked out, and the names git has registered in the copies folder: it refuses such a path even
    /// after the folder was deleted by hand.
    private func readWorktrees() async {
        guard let list = try? await git.worktrees() else { return }
        checkedOut = Dictionary(list.compactMap { e in e.branch.map { ($0, e.path) } }, uniquingKeysWith: { $1 })
        let folders = Set([copiesRoot, await git.realCopiesFolder(copiesRoot) ?? copiesRoot].map(worktreeKey))
        registeredNames = list.map { $0.path as NSString }.filter { folders.contains(worktreeKey($0.deletingLastPathComponent)) }
            .map(\.lastPathComponent)
    }

    func rereadNames() async {
        branches = (try? await git.listBranches()) ?? branches
        await readWorktrees()
        folderNames = await git.namesInCopiesFolder(copiesRoot)
        suggestBranch()
    }

    /// Copies the ignored items `patterns` select from the main checkout's top into the new worktree (a whole
    /// checkout, so the same relative place); a failure never undoes the worktree, it is reported.
    private func copyIgnored(_ patterns: [String], into path: String) async -> [String] {
        guard !patterns.isEmpty else { return [] }
        defer { progress = nil }
        var failures: [String] = []
        do {
            let top = try await git.toplevel()
            for entry in matchIgnored(patterns, try await git.ignoredEntries()) {
                progress = entry
                do { try await git.copyIgnored(entry, from: top, into: path) } catch {
                    failures.append(entry + ": " + ((error as? GitError)?.errorDescription ?? error.localizedDescription))
                }
            }
        } catch {
            failures.append((error as? GitError)?.errorDescription ?? error.localizedDescription)
        }
        return failures
    }

    // MARK: Private

    private func fetchFinished(_ id: UUID, failure: String?) async {
        guard fetchId == id else { return }
        if let failure {
            fetch = .failed(failure)
        } else {
            await rereadNames()
            lastFetch = await git.lastFetch()
            guard fetchId == id else { return }
            fetchedThisOpen = true
            fetch = .done
        }
        fetchTask = nil
        fetchId = nil
        resumeFetchWaiters()
    }

    private func fetchSettled() async {
        guard fetch == .running else { return }
        await withCheckedContinuation { fetchWaiters.append($0) }
    }

    private func resumeFetchWaiters() {
        let waiters = fetchWaiters
        fetchWaiters = []
        for w in waiters { w.resume() }
    }

    /// `origin/x` → `origin`; a local base → `origin` if the repo has it; otherwise nil (nothing to fetch).
    /// shortcut: an existing branch on another remote than the base's isn't fetched separately; change if projects with two remotes ask for it.
    func remote(of base: String?) -> String? {
        guard let base else { return nil }
        if let r = remotes.first(where: { base.hasPrefix($0 + "/") }) { return r }
        return remotes.contains("origin") ? "origin" : nil
    }

    /// An existing branch is fine unless some folder has it checked out (HD-169); a new name must be a valid one.
    private func branchProblem(_ branch: String) async -> String? {
        switch classifyCopyBranch(branch, branches: branches, remotes: remotes, checkedOut: checkedOut) {
        case .local, .remote: return nil
        case .checkedOut(let name, let path):
            return branchHolder(name, path) ?? L10n.branchCheckedOutAt(name, path)
        case .new:
            if branch.isEmpty { return nil }  // the suggested one
            return await git.isValidBranchName(branch) ? nil : L10n.branchInvalid
        }
    }

    /// A branch picked from the ▾ list: `origin/x` is written as `x` when that names the same branch (the copy's own name).
    func pickBranch(_ name: String) {
        let picked = classifyCopyBranch(name, branches: branches, remotes: remotes, checkedOut: checkedOut)
        let short = classifyCopyBranch(picked.name, branches: branches, remotes: remotes, checkedOut: checkedOut)
        nameBranch(short == picked ? picked.name : name)
    }

    /// A name somebody chose, even if it equals the suggested one: used as it is or refused, never replaced.
    func nameBranch(_ name: String) {
        branch = name
        branchEdited = true
    }

    private var copiesRoot: String { copiesFolder(projectPath: project.path, root: project.worktreeRoot) }

    /// Numbers taken by the app's copies in this folder (an archived chat's folder may be gone, its number isn't free), by
    /// what is on disk there or registered in git, and by the repository's branches: `x` on a remote too, a new `x` would shadow it (HD-169).
    private var takenNumbers: Set<Int> {
        let key = worktreeKey(copiesRoot)
        let ours = copyPaths().map { $0 as NSString }.filter { worktreeKey($0.deletingLastPathComponent) == key }.map(\.lastPathComponent)
        let names = branches.map { b in
            guard b.isRemote, let r = remotes.first(where: { b.name.hasPrefix($0 + "/") }) else { return b.name }
            return String(b.name.dropFirst(r.count + 1))
        }
        return Set((ours + folderNames + registeredNames + names).compactMap(copyNumber))
    }

    private func suggestBranch() {
        suggestedBranch = copyName(nextCopyNumber(taken: takenNumbers))
        guard !branchEdited else { return }
        suggesting = true
        branch = suggestedBranch
        suggesting = false
        branchError = nil
    }
}

/// One copy at a time per copies folder: the sheet, CLI/MCP and sub-chats pick their numbers one after another.
@MainActor final class CopyQueue {
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    func run<T>(host: String?, folder: String, _ work: () async -> T) async -> T {
        let key = (host ?? "") + "\n" + worktreeKey(folder)
        if waiting[key] == nil { waiting[key] = [] } else { await withCheckedContinuation { waiting[key]?.append($0) } }
        defer {
            // Handed over, not released: nobody can slip in between.
            if waiting[key]?.isEmpty == false { waiting[key]?.removeFirst().resume() } else { waiting[key] = nil }
        }
        return await work()
    }
}

/// What the new worktree's shell tab runs first: each failed copy printed to stderr, then the setup command.
/// nil = nothing to run (no tab). Newlines, not `;`: a command ending in a `#` comment would swallow what follows.
@MainActor func worktreeSetupScript(failures: [String], command: String?) -> String? {
    let command = command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    // A failed copy keeps the tab open (non-zero exit, HD-127); `exit 1` reads the same in sh, zsh and fish.
    let lines = failures.map { "printf '%s\\n' " + shellQuote(L10n.copyFailed($0)) + " >&2" } + (command.isEmpty ? [] : [command])
        + (failures.isEmpty ? [] : ["exit 1"])
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
}
