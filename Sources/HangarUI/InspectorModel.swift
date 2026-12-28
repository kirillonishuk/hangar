import Foundation
import FileOps
import Git
import Observation

enum DiffState: Equatable {
    case none, loading, loaded(FileDiff), notChanged, failed(String)
}

struct RefreshParts: OptionSet, Sendable {
    let rawValue: Int
    /// Badges, changes and the open diff.
    static let status = RefreshParts(rawValue: 1)
    /// `ls-files` (git) or the listed directories (plain folder).
    static let tree = RefreshParts(rawValue: 2)
    /// Only the open diff, against the loaded changes.
    static let diff = RefreshParts(rawValue: 4)
    static let all: RefreshParts = [.status, .tree]
}

/// Files and Changes of the visible task (decision HD-044). One load per context (task, root, mode) at a time:
/// a refresh during a load queues exactly one rerun; only a context change cancels; stale results are dropped.
/// The open diff alone runs beside that load against the known changes (HD-167); the newest diff load started wins.
@MainActor @Observable final class InspectorModel {
    enum Segment { case files, changes, git, search }
    enum ModeChoice { case base, uncommitted }

    var segment: Segment = .files
    /// The task's folder; every path of the inspector is relative to it.
    private(set) var root: String?
    private(set) var isGit = true
    private(set) var tree = FileTree()
    /// A listing of this root has been applied (an empty tree before it means «loading», not «empty»).
    private(set) var treeLoaded = false
    var expanded: Set<String> = []
    /// The file tree's and «Изменения»' keyboard cursors (HD-161); a path no longer shown is no cursor.
    /// Setting it makes that row the whole selection; `select` keeps several.
    var cursor: String? { didSet { selection = cursor.map { [$0] } ?? []; selectionAnchor = cursor } }
    /// The chosen rows of the tree (HD-175): ⌘- and ⇧-click; what drag, delete, cut and copy take.
    private(set) var selection: Set<String> = []
    /// Where a ⇧-range starts.
    private(set) var selectionAnchor: String?
    /// Inline name field, cut items, drop target, undo of the tree's file operations (HD-175).
    let explorer = ExplorerModel()
    var changesCursor: String?
    /// Bumped by `reveal`: the tree scrolls to the cursor once its row is there (the list may appear or load after it).
    private(set) var revealRequest = 0
    /// The last one that found its row: later loads leave the scroll alone.
    @ObservationIgnored var revealServed = 0
    /// ⌥⌘1 / ⌥⌘2: that segment's list takes the keyboard (`listFocus(_:)`); the last request served.
    private(set) var listFocusRequest = 0
    private(set) var listFocusSegment = Segment.files
    @ObservationIgnored var listFocusServed = 0

    func requestListFocus(_ segment: Segment) {
        listFocusSegment = segment
        listFocusRequest += 1
    }

    /// The keyboard goes elsewhere: a request the list hasn't served yet must not take it back.
    func dropListFocus() {
        listFocusRequest += 1
        listFocusServed = listFocusRequest
    }

    /// The request as `segment`'s list sees it: 0 (none) while it is for the other list.
    func listFocus(_ segment: Segment) -> Int { listFocusSegment == segment ? listFocusRequest : 0 }
    private(set) var badges: [String: FileChange] = [:]
    private(set) var changes: ChangeSet?
    private(set) var statusTruncated = false
    private(set) var filesTruncated = false
    private(set) var error: String?
    /// A remote folder that is not a repository: no tree (the server's disk is listed only through git).
    private(set) var remoteNoGit = false
    /// The remote task's host is not connected: a calm notice; what was loaded stays until the next load.
    private(set) var offline = false
    /// The listing failed: shown in Files only (Changes still load).
    private(set) var filesError: String?
    private(set) var diff: DiffState = .none
    /// Bumped by every applied load of the open diff, even an unchanged one (a rewritten image is still `.binary`).
    private(set) var diffLoads = 0
    /// The task's base branch from the last status load (also in uncommitted mode, for the hint); nil if unknown.
    private(set) var baseName: String?
    /// Path of the open diff (relative to the root); its Changes row is selected.
    private(set) var diffPath: String?
    /// Requested; the effective one is `changes?.mode` (a missing base shows uncommitted).
    private(set) var modeChoice: ModeChoice = .base
    /// A load of the open diff was applied (the diff tab drops a selection that is gone).
    @ObservationIgnored var onDiffApplied: (() -> Void)?
    /// A load of the task's changes starts (show, refresh, mode switch): the sidebar badge reloads with it.
    @ObservationIgnored var onStatusLoad: ((UUID) -> Void)?
    /// Git-ignored entries of the last tree load (the watcher drops their events).
    @ObservationIgnored let ignored = IgnoredPaths()
    /// The running load or its queued rerun; nil when idle.
    @ObservationIgnored private var mainLoad: Task<Void, Never>?
    /// A load of the open diff alone (HD-167): it doesn't wait behind a tree or status load.
    @ObservationIgnored private var diffLoad: Task<Void, Never>?
    /// Each load that computes the open diff takes the next number; an older one's diff never replaces a newer one's.
    @ObservationIgnored private var diffSeq = 0
    @ObservationIgnored private var diffAppliedSeq = 0
    /// Any load in flight; nil when idle (tests await it).
    var loading: Task<Void, Never>? { mainLoad ?? diffLoad }

    /// Files' calm notice for a loaded, empty listing: a plain folder is empty, a repository folder lists nothing.
    var emptyFilesNotice: String? {
        guard treeLoaded, !remoteNoGit, filesError == nil, error == nil, (tree.children(of: "") ?? []).isEmpty else { return nil }
        return isGit ? L10n.noGitFiles : L10n.folderEmpty
    }

    private struct Context: Equatable {
        var taskId: UUID?
        var root: String?
        var mode: ModeChoice
    }

    @ObservationIgnored private var git: @Sendable (String) -> Git = { Git(repo: $0) }
    /// Untracked files' line counts (Changes «+N») with the size:mtime they were taken at; this context only.
    @ObservationIgnored private var untrackedCache: [String: UntrackedLines] = [:]
    @ObservationIgnored private var counting: Task<Void, Never>?
    /// Untracked files counted per refresh (one process for all; the rest stay without «+N»).
    static let untrackedCountLimit = 500
    @ObservationIgnored private var remote = false
    @ObservationIgnored private var context = Context(taskId: nil, root: nil, mode: .base)
    /// Each shown chat folder's last answer to "git?": selecting a plain folder again doesn't flash the git segments.
    @ObservationIgnored private var knownGit: [String: Bool] = [:]
    private var gitKey: String { (context.taskId?.uuidString ?? "") + "\0" + (context.root ?? "") }
    /// The task whose data is loaded (kept while the inspector is hidden, so another selected task must not use it).
    var shownTaskId: UUID? { context.taskId }
    @ObservationIgnored private var baseBranch: @Sendable () async -> String? = { nil }
    /// `baseBranch()` once asked (`.some(nil)`: there is none); asked again on every `show` and `baseChanged`.
    @ObservationIgnored private var knownBase: String??
    /// Top level and the folder's prefix under it, found by a load of this context; nil = not known to be git yet.
    @ObservationIgnored private var top: (top: String, prefix: String)?
    /// Bumped by every start and cancel: a load applies only while it is the current one.
    @ObservationIgnored private var generation = 0
    /// The latest load whose tree is shown.
    @ObservationIgnored private var treeGeneration = 0
    @ObservationIgnored private var running: RefreshParts = []
    @ObservationIgnored private var pending: RefreshParts = []

    /// How a chat's tree was left, for the way back to it (HD-175); nothing opens a folder by itself.
    struct Place {
        var root: String
        var expanded: Set<String>
        var cursor: String?
        var selection: Set<String> = []
        var anchor: String?
    }
    /// Of the chats shown before; the shown one's is what is on screen.
    @ObservationIgnored private var places: [UUID: Place] = [:]

    /// Open folders of every chat shown since launch, for state.json.
    var openFolders: [UUID: Set<String>] {
        var all = places.mapValues(\.expanded)
        if let id = context.taskId, root != nil { all[id] = expanded }
        return all
    }

    /// Archived and deleted chats leave nothing behind.
    func retainPlaces(_ live: (UUID) -> Bool) {
        if places.keys.contains(where: { !live($0) }) { places = places.filter { live($0.key) } }
    }

    /// `git`: git at a path on the task's machine; `remote`: that machine is an ssh host (no FileManager on its paths).
    /// `openFolders`: the chat's open folders as saved, for its first time here.
    func show(taskId: UUID?, root: String?, git: @escaping @Sendable (String) -> Git = { Git(repo: $0) }, remote: Bool = false, openFolders: [String] = [],
              baseBranch: @escaping @Sendable () async -> String?) {
        self.baseBranch = baseBranch
        self.git = git
        self.remote = remote
        knownBase = nil  // one `baseBranch()` per show: settings may have changed it
        let next = Context(taskId: taskId, root: root, mode: modeChoice)
        guard next != context else { refresh(.all); return }
        if let id = context.taskId, let root = self.root {
            places[id] = Place(root: root, expanded: expanded, cursor: cursor, selection: selection, anchor: selectionAnchor)
        }
        context = next
        cancel()
        self.root = root
        isGit = knownGit[gitKey] ?? true
        remoteNoGit = false
        offline = false
        top = nil
        tree = FileTree()
        treeLoaded = false
        ignored.paths = []
        let place = taskId.flatMap { places[$0] }
        expanded = place?.expanded ?? Set(openFolders)
        select(place?.selection ?? [], cursor: place?.cursor, anchor: place?.anchor)
        if cursor != nil { revealRequest += 1 }  // its row comes into view once loaded
        explorer.reset()
        changesCursor = nil
        badges = [:]
        filesTruncated = false
        baseName = nil
        filesError = nil
        resetChanges()
        diffPath = nil
        diff = .none
        if root != nil { start(.all) }
    }

    /// The project's base branch setting changed: ask `baseBranch()` again and reload the changes.
    func baseChanged() {
        knownBase = nil
        refresh(.status)
    }

    /// A same-context change: runs now, or once after the current load.
    func refresh(_ parts: RefreshParts) {
        guard context.root != nil, !parts.isEmpty else { return }
        if parts == .diff, changes != nil, top != nil { startDiff(); return }
        if mainLoad != nil { pending.formUnion(parts) } else { start(parts) }
    }

    /// ⌥B: base ↔ uncommitted; cancels the load, keeps the tree.
    func toggleMode() {
        modeChoice = modeChoice == .base ? .uncommitted : .base
        context.mode = modeChoice
        let unfinished = cancel()
        resetChanges()
        if diffPath != nil { diff = .loading }
        if context.root != nil { start(unfinished.union(.status)) }
    }

    func expand(_ dir: String) {
        expanded.insert(dir)
        if !isGit, tree.children(of: dir) == nil { refresh(.tree) }
        if isGit { findEmptyFolders([dir]) }
    }

    func collapseAll() {
        expanded = []
        // A row inside a closed folder is no cursor: its top folder's row takes over.
        if let c = cursor { cursor = visibleRows(tree, expanded: []).first { isInside(c, $0.chain.first ?? $0.id) }?.id }
    }

    /// Several rows; `cursor` is the one the keys move from.
    func select(_ rows: Set<String>, cursor: String?, anchor: String?) {
        self.cursor = cursor
        selection = rows
        selectionAnchor = anchor
    }

    /// A file operation moved these (HD-175): open folders stay open and the selection follows.
    func follow(_ moves: [FileMove], root: String) {
        guard !moves.isEmpty else { return }
        func moved(_ path: String) -> String { moves.lazy.compactMap { followed(path, $0) }.first ?? path }
        // Other chats on this folder: their trees are as they were left, under the new names.
        for (id, p) in places where p.root == root {
            places[id] = Place(root: root, expanded: Set(p.expanded.map(moved)), cursor: p.cursor.map(moved),
                               selection: Set(p.selection.map(moved)), anchor: p.anchor.map(moved))
        }
        guard self.root == root else { return }
        expanded = Set(expanded.map(moved))
        select(Set(selection.map(moved)), cursor: cursor.map(moved), anchor: selectionAnchor.map(moved))
    }

    /// Opens the folders above `paths`, so their rows are on screen.
    func openParents(of paths: [String]) {
        for path in paths {
            var dir = parentFolder(path)
            while !dir.isEmpty { expand(dir); dir = parentFolder(dir) }
        }
    }

    /// `parts` (with the tree) from a load that began after this call. Not `settled()`: an agent writing all the time
    /// starts the next load before the last one ends.
    func reload(_ parts: RefreshParts) async {
        let before = generation
        refresh(parts)
        while treeGeneration <= before, let load = mainLoad { await load.value }
    }

    /// No load is running or queued.
    func settled() async { while let load = loading { await load.value } }

    /// Empty folders of a folder just opened: a tree load looks only into those open when it started.
    private func findEmptyFolders(_ folders: Set<String>) {
        guard isGit, !remote, treeLoaded, !filesTruncated, let root = context.root, !folders.isEmpty else { return }
        let ctx = context, tree = self.tree, ignored = self.ignored.paths
        Task { [weak self] in
            let filled = await Task.detached {
                var filled = tree
                matchDisk(&filled, root: root, in: folders, ignored: ignored)
                return filled
            }.value
            guard let self, self.context == ctx, filled != tree else { return }
            // Loaded anew meanwhile: that tree is looked over again.
            if self.tree == tree { self.tree = filled } else { self.findEmptyFolders(folders) }
        }
    }

    func collapse(_ dir: String) { expanded.remove(dir) }

    /// A terminal link (HD-171): its folders open and its row takes the cursor (scrolled to); a folder opens too.
    func reveal(_ path: String, isDir: Bool) {
        var parts = path.split(separator: "/").dropLast(isDir ? 0 : 1), folders: Set<String> = []
        while !parts.isEmpty {
            folders.insert(parts.joined(separator: "/"))
            parts.removeLast()
        }
        expanded.formUnion(folders)
        findEmptyFolders(folders)  // together: an empty folder is found once its parent is
        cursor = path
        revealRequest += 1
        if !isGit { refresh(.tree) }
    }

    /// Path relative to the root; nil closes the diff.
    func loadDiff(path: String?) {
        // Another diff (⌥⌘↓ in it, closed): the row selection follows it, not the last row clicked or moved to.
        if path != diffPath { changesCursor = nil }
        diffPath = path
        guard path != nil else { diff = .none; return }
        diff = .loading
        refresh(.diff)
    }

    private func resetChanges() {
        changes = nil
        counting?.cancel()
        untrackedCache = [:]
        statusTruncated = false
        error = nil
    }

    /// Returns the parts that did not finish.
    @discardableResult private func cancel() -> RefreshParts {
        var unfinished = running.union(pending)
        if diffLoad != nil { unfinished.insert(.diff) }
        mainLoad?.cancel()
        mainLoad = nil
        diffLoad?.cancel()
        diffLoad = nil
        generation += 1
        running = []
        pending = []
        return unfinished
    }

    private func start(_ parts: RefreshParts) {
        generation += 1
        let gen = generation
        running = parts
        if parts.contains(.status), let id = context.taskId { onStatusLoad?(id) }
        diffSeq += 1
        let seq = diffSeq, input = loadInput(), git = self.git, baseBranch = self.baseBranch
        mainLoad = Task { [weak self] in
            let result = await Self.load(parts, input, git: git, baseBranch: baseBranch)
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.apply(result, parts: parts, seq: seq)
            if parts.contains(.tree) { self.treeGeneration = gen }
            let again = self.pending
            self.pending = []
            if again.isEmpty {
                self.running = []
                self.mainLoad = nil
            } else {
                self.start(again)
            }
        }
    }

    /// The open diff against the changes already loaded, beside any running load; a running status load gets a `.diff`
    /// rerun, so the diff follows the changes it brings.
    private func startDiff() {
        diffLoad?.cancel()
        if running.contains(.status) { pending.insert(.diff) }
        diffSeq += 1
        let seq = diffSeq, input = loadInput(), git = self.git, baseBranch = self.baseBranch
        diffLoad = Task { [weak self] in
            let result = await Self.load(.diff, input, git: git, baseBranch: baseBranch)
            guard let self, !Task.isCancelled else { return }  // a newer diff load or a context change cancelled it
            self.apply(result, parts: .diff, seq: seq)
            self.diffLoad = nil
        }
    }

    private func loadInput() -> LoadInput {
        LoadInput(root: context.root!, remote: remote, mode: context.mode, top: top,
                  known: changes, base: knownBase, diffPath: diffPath, expanded: expanded)
    }

    private struct LoadInput: Sendable {
        var root: String
        var remote: Bool
        var mode: ModeChoice
        /// Top level and prefix from an earlier load of this context (skips the probes).
        var top: (top: String, prefix: String)?
        var known: ChangeSet?
        var base: String??
        var diffPath: String?
        var expanded: Set<String>
    }

    private struct LoadResult: Sendable {
        var isGit = true
        var remoteNoGit = false
        var offline = false
        var top: (top: String, prefix: String)?
        var tree: FileTree?
        var filesTruncated = false
        /// Folders that were open when the load started (their empty subfolders are in `tree`).
        var expanded: Set<String> = []
        var ignored: Set<String>?
        var status: StatusResult?
        var baseName: String?
        var changes: ChangeSet?
        var filesError: String?
        var diff: DiffState?
        var diffPath: String?
        /// A diff was asked for, but there are no changes to look it up in (not a repository, or status failed).
        var diffUnavailable = false
        var error: String?
    }

    /// Off the main thread: git through the injected runner, a local plain folder through FileManager.
    private nonisolated static func load(_ parts: RefreshParts, _ input: LoadInput, git makeGit: @Sendable (String) -> Git,
                                         baseBranch: @Sendable () async -> String?) async -> LoadResult {
        var r = LoadResult()
        r.diffPath = input.diffPath
        r.expanded = input.expanded
        let git = makeGit(input.root)
        if input.top == nil, !input.remote, (try? await git.isRepository()) != true {
            r.isGit = false
            r.diffUnavailable = input.diffPath != nil && (parts.contains(.diff) || parts.contains(.status))
            guard parts.contains(.tree) else { return r }
            var tree = FileTree()
            let base = URL(fileURLWithPath: input.root)
            tree.setChildren(listDirectory(base), of: "")
            for dir in input.expanded.sorted() where tree.children(of: (dir as NSString).deletingLastPathComponent) != nil {
                tree.setChildren(listDirectory(base.appendingPathComponent(dir)), of: dir)
            }
            r.tree = tree
            return r
        }
        do {
            // A project in a subfolder (`prefix` "apps/web/"): git runs in it and covers only it (HD-044).
            let top: String, prefix: String
            if let known = input.top {
                (top, prefix) = known
            } else if input.remote {
                // One call answers both "git?" and "reachable?"; a git failure here means not a repository.
                do { (top, prefix) = try await git.location() } catch where !Self.isOffline(error) {
                    r.isGit = false
                    r.remoteNoGit = true
                    r.tree = FileTree()
                    r.diffUnavailable = input.diffPath != nil && (parts.contains(.diff) || parts.contains(.status))
                    return r
                }
            } else {
                (top, prefix) = try await git.location()
            }
            r.top = (top, prefix)
            if parts.contains(.tree) {
                // A failed listing shows in Files only; the changes still load.
                do {
                    let listing = try await git.listFiles()
                    r.tree = FileTree(paths: listing.paths, dirLinks: listing.dirLinks)
                    r.filesTruncated = listing.truncated
                    // Only the local watcher uses them (and `realPath` is this Mac's disk).
                    if !input.remote, let rel = try? await git.ignoredPaths() {
                        let base = realPath(top)
                        let ignored = Set(rel.map { base + "/" + ($0.hasSuffix("/") ? String($0.dropLast()) : $0) })
                        r.ignored = ignored
                        if !listing.truncated { matchDisk(&r.tree!, root: input.root, in: input.expanded.union([""]), ignored: ignored) }
                    }
                } catch where !(input.remote && Self.isOffline(error)) {
                    r.filesError = Self.message(error)
                }
            }
            var changes = input.known
            if parts.contains(.status) {
                let status = try await git.status(prefix: prefix)
                r.status = status
                var mode = DiffMode.uncommitted
                var missing = false
                let base: String?
                if let known = input.base { base = known } else { base = await baseBranch() }
                r.baseName = base
                if input.mode == .base {
                    if let base { mode = .base(base) } else { missing = true }
                }
                var set = try await git.changedFiles(mode, status: status)
                if missing { set.baseMissing = true }
                r.changes = set
                changes = set
            }
            if parts.contains(.status) || parts.contains(.diff), let path = input.diffPath {
                if let changes, let file = changes.files.first(where: { $0.path == path }) {
                    r.diff = .loaded(try await git.diff(file: file, from: changes.from))
                } else if changes != nil {
                    r.diff = .notChanged
                } else {
                    r.diffUnavailable = true
                }
            }
        } catch where input.remote && Self.isOffline(error) {
            r.offline = true
            r.diffUnavailable = input.diffPath != nil && (parts.contains(.diff) || parts.contains(.status))
        } catch {
            r.error = Self.message(error)
            if input.diffPath != nil, parts.contains(.diff) || parts.contains(.status) { r.diff = .failed(r.error!); r.diffUnavailable = false }
        }
        return r
    }

    /// The host, not git: not connected, or ssh's own failure (255) mid-call.
    private nonisolated static func isOffline(_ error: Error) -> Bool {
        error is RemoteHostError || (error as? GitError)?.status == 255
    }

    private nonisolated static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    private func apply(_ r: LoadResult, parts: RefreshParts, seq: Int) {
        // A diff of a path closed or replaced meanwhile is stale (its own load is running or queued), as is an older load's.
        let diffCurrent = r.diffPath == diffPath && seq > diffAppliedSeq
        error = r.error
        if parts.contains(.tree), r.error == nil { filesError = r.filesError }
        if r.diffUnavailable, diffCurrent {
            diff = .failed(L10n.diffUnavailable)
            diffAppliedSeq = seq
        }
        offline = r.offline
        if r.offline { return }
        remoteNoGit = r.remoteNoGit
        knownGit[gitKey] = r.isGit
        if !r.isGit {
            isGit = false
            if segment != .search { segment = .files }
            if let tree = r.tree { self.tree = tree; treeLoaded = true }
            return
        }
        if !isGit { isGit = true }  // a folder remembered as plain became a repository
        if let top = r.top { self.top = top }
        if let tree = r.tree {
            self.tree = tree
            treeLoaded = true
            filesTruncated = r.filesTruncated
        }
        if let paths = r.ignored { ignored.paths = paths }
        if let status = r.status {
            var b: [String: FileChange] = [:]
            for e in status.entries { b[e.path] = e.change }
            badges = b
            statusTruncated = status.truncated
            baseName = r.baseName
            knownBase = .some(r.baseName)
        }
        if let changes = r.changes {
            self.changes = withUntrackedCounts(changes)
            countUntracked()
        }
        if let diff = r.diff, diffCurrent {
            diffAppliedSeq = seq
            self.diff = diff
            diffLoads &+= 1
            onDiffApplied?()
        }
        if r.tree != nil { findEmptyFolders(expanded.subtracting(r.expanded)) }
    }

    // MARK: Untracked counts

    /// The list shows at once with what the cache knows; one process then counts the untracked files (re-reading only
    /// those whose size or mtime changed) and fills in their «+N».
    private func countUntracked() {
        guard let set = changes, let root = context.root else { return }
        let paths = Array(set.files.lazy.filter { $0.change == .untracked }.map(\.path).prefix(Self.untrackedCountLimit))
        guard !paths.isEmpty else { return }
        counting?.cancel()
        let git = self.git(root), known = untrackedCache, ctx = context
        counting = Task { [weak self] in
            let counts = await git.untrackedLines(paths, known: known)
            guard let self, !Task.isCancelled, self.context == ctx, let current = self.changes else { return }
            self.untrackedCache.merge(counts) { $1 }
            let filled = self.withUntrackedCounts(current)
            if filled != current { self.changes = filled }
        }
    }

    private func withUntrackedCounts(_ set: ChangeSet) -> ChangeSet {
        var set = set
        for i in set.files.indices where set.files[i].change == .untracked {
            set.files[i].added = untrackedCache[set.files[i].path]?.lines
        }
        return set
    }
}