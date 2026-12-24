import AppKit
import FileOps
import Workspace

/// File operations of the «Файлы» tree (HD-175): asks where needed, runs `FileOps` off the main thread one after another,
/// then open tabs, the tree's selection and undo follow. Only a folder on this Mac.
extension AppState {
    /// The shown tree's root when its files can be changed; nil for a server's project or while nothing is shown.
    var explorerRoot: String? {
        guard let task = selectedTask, inspector.shownTaskId == task.id, project(task.projectId)?.host == nil, !isHostShellTask(task.id),
              inspectorNotice == nil else { return nil }
        return inspector.root
    }

    private var explorer: ExplorerModel { inspector.explorer }

    private func fileOps(_ root: String) -> FileOps { FileOps(root: root, trash: fileTrash) }

    // MARK: Targets

    /// Where a new or pasted item goes: the folder under the cursor, a file's folder, else the root.
    var explorerFolder: String {
        guard let cursor = inspector.cursor else { return "" }
        return inspector.tree.children(of: cursor) != nil || entry(cursor)?.isDir == true ? cursor : parentFolder(cursor)
    }

    private func entry(_ path: String) -> FileTree.Entry? {
        inspector.tree.children(of: parentFolder(path))?.first { $0.path == path }
    }

    /// What a menu on `row` or a drag of it takes: the whole selection when the row is in it.
    func explorerTargets(_ row: String) -> [String] {
        inspector.selection.contains(row) ? topmost(inspector.selection) : [row]
    }

    // MARK: Inline name

    func beginCreate(isDir: Bool, in folder: String? = nil) {
        guard explorerRoot != nil else { return }
        let folder = folder ?? explorerFolder
        if !folder.isEmpty {
            inspector.expand(folder)
            inspector.openParents(of: [folder])
        }
        explorer.edit = .create(folder: folder, isDir: isDir)
    }

    func beginRename(_ path: String? = nil) {
        guard explorerRoot != nil, let path = path ?? inspector.cursor, entry(path) != nil else { return }
        inspector.cursor = path
        explorer.edit = .rename(path)
    }

    /// The field's text can't be used: why (shown under it).
    func nameProblem(_ edit: ExplorerModel.Edit, _ text: String) -> String? {
        guard let root = explorerRoot else { return nil }
        let error = switch edit {
        case .create(let folder, _): fileOps(root).problem(text, in: folder)
        case .rename(let path): fileOps(root).problem(text, in: parentFolder(path), renaming: path)
        }
        return error.map(fileErrorText)
    }

    /// `left`: the field lost the keyboard to something else, which keeps it.
    func cancelEdit(_ edit: ExplorerModel.Edit, left: Bool = false) {
        guard explorer.edit == edit else { return }
        explorer.edit = nil
        if !left { inspector.requestListFocus(.files) }
    }

    func commitEdit(_ edit: ExplorerModel.Edit, _ text: String, left: Bool = false) {
        guard explorer.edit == edit, let root = explorerRoot else { explorer.edit = nil; return }
        switch edit {
        case .create(let folder, let isDir):
            run(root, touching: [], fromTree: !left) { try $0.create(text, in: folder, isDir: isDir) } done: { [self] r in
                // At its first line: a new HTML file is written first, not shown as an empty page (HD-176).
                if !isDir, let path = r.paths.first, inspector.root == root { openInEditor(path: root + "/" + path, line: 1, focus: !left) }
            }
        case .rename(let path):
            guard !refusedByDiff([path], root) else { cancelEdit(edit, left: left); return }
            run(root, touching: [path], fromTree: !left) { try $0.rename(path, to: text) }
        }
    }

    // MARK: Move, copy, delete

    /// A drop or a pasted cut. Taken names ask first; the replaced items go to the Trash.
    func moveFiles(_ paths: [String], to folder: String, done: @escaping (FileOpDone) -> Void = { _ in }) {
        guard let root = explorerRoot else { return }
        let taken: [String]
        do { taken = try fileOps(root).conflicts(moving: paths, to: folder) } catch { showToast?(fileErrorText(error)); return }
        let replaced = taken.map { joined(folder, $0) }
        guard !refusedByDiff(paths + replaced, root) else { return }
        let move = { [self] in
            run(root, touching: paths + replaced) { try $0.move(paths, to: folder, replacing: Set(taken)) } done: { done($0) }
        }
        guard !taken.isEmpty else { move(); return }
        confirmDestructive?(taken.count == 1 ? L10n.explorerReplaceTitle(shortName(taken[0])) : L10n.explorerReplaceManyTitle(L10n.explorerItems(taken.count)),
                            withUnsaved(L10n.explorerReplaceInfo(nameList(taken)), replaced, root), L10n.explorerReplaceButton, move)
    }

    /// Absolute paths from this tree, Finder or another project; a taken name gets a free one.
    func copyFiles(_ sources: [String], to folder: String) {
        guard let root = explorerRoot else { return }
        run(root, touching: []) { try $0.copy(sources, to: folder) }
    }

    func absolute(_ paths: [String]) -> [String] {
        guard let root = explorerRoot else { return [] }
        return paths.map { root + "/" + $0 }
    }

    /// Files from Finder: copied. Into the root of a chat without a project they are also mentioned to its agent.
    func dropFromOutside(_ urls: [URL], into folder: String) {
        if folder.isEmpty, selectedTask.map(state.isFreeChatTask) == true { dropIntoChats(urls) } else { copyFiles(urls.map(\.path), to: folder) }
    }

    func duplicateFiles(_ paths: [String]) {
        guard let root = explorerRoot else { return }
        run(root, touching: []) { try $0.duplicate(paths) }
    }

    func requestDelete(_ paths: [String]) {
        let paths = topmost(paths)
        guard let root = explorerRoot, !paths.isEmpty, !refusedByDiff(paths, root) else { return }
        let names = paths.map(lastName)
        let info = paths.count == 1 ? L10n.explorerDeleteInfo : nameList(names) + "\n" + L10n.explorerDeleteInfo
        confirmDestructive?(paths.count == 1 ? L10n.explorerDeleteTitle(shortName(names[0])) : L10n.explorerDeleteManyTitle(L10n.explorerItems(paths.count)),
                            withUnsaved(info, paths, root), L10n.explorerDeleteButton) { [self] in
            run(root, touching: paths) { try $0.trash(paths) } done: { [self] r in
                guard r.error == nil, let id = r.undo else { return }
                let what = paths.count == 1 ? shortName(names[0]) : L10n.explorerItems(paths.count)
                undoToast?(L10n.explorerDeleted(what)) { [self] in undoFiles(id, root: root) }
            }
        }
    }

    // MARK: Pasteboard

    /// Files on the pasteboard, as Finder reads and writes them.
    var filePasteboard: [String] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.map(\.path)
    }

    func copyToPasteboard(_ paths: [String], cut: Bool) {
        guard let root = explorerRoot, !paths.isEmpty else { return }
        let paths = topmost(paths)
        pasteboard.clearContents()
        pasteboard.writeObjects(paths.map { URL(fileURLWithPath: root + "/" + $0) as NSURL })
        if cut { explorer.setCut(paths, root: root, change: pasteboard.changeCount) } else { explorer.clearCut() }
    }

    /// Cut rows of this folder move, everything else is copied (also what was cut in another project). A folder pasted
    /// while it is itself chosen goes beside it, as in VS Code.
    func pasteFiles(into folder: String? = nil) {
        guard let root = explorerRoot else { return }
        var folder = folder ?? explorerFolder
        let sources = filePasteboard
        guard !sources.isEmpty else { return }
        if sources.contains(root + "/" + folder) { folder = parentFolder(folder) }
        if let cut = explorer.cut, cut.root == root, cut.change == pasteboard.changeCount {
            moveFiles(cut.paths.sorted(), to: folder) { [self] r in
                guard !r.moves.isEmpty, explorer.cut?.change == cut.change else { return }
                // Stopped half-way: the rest is still cut. Otherwise the old paths go, unless something was copied since.
                if r.error != nil { return explorer.setCut(cut.paths.filter { path in !r.moves.contains { $0.from == path } }, root: root, change: cut.change) }
                explorer.clearCut()
                if pasteboard.changeCount == cut.change { pasteboard.clearContents() }
            }
        } else {
            copyFiles(sources, to: folder)
        }
    }

    // MARK: Undo

    /// ⌘Z in the tree, or a toast's «Вернуть» (`id`). An undo that may work later
    /// (`mayClear`, unsaved text) stays the next one. While an operation
    /// runs, ⌘Z does nothing (the last entry isn't the one just started); «Вернуть» knows its own and waits.
    func undoFiles(_ id: UUID? = nil, root: String? = nil) {
        guard let root = root ?? explorerRoot else { return }
        guard explorer.inFlight == 0 else {
            if id != nil { Task { while explorer.inFlight > 0 { await explorer.running?.value }; undoFiles(id, root: root) } }
            return
        }
        guard let entry = explorer.undoEntry(id, root: root) else { return }
        var made: [String] = [], moved: [String] = []
        for step in entry.steps {
            switch step {
            case .made(let path, _), .madeFolder(let path): made.append(path)
            case .moved(let m, _): moved.append(m.to)
            case .trashed: break
            }
        }
        // Typed into the new file but not saved yet: as good as written.
        if let path = unsavedPaths(made, root).first { showToast?(L10n.explorerErrChanged(shortName(lastName(path)))); return }
        guard !refusedByDiff(made + moved, root) else { return }
        run(root, touching: made + moved, undoing: entry.id, fromTree: id == nil) { try $0.undo(entry.steps) }
    }

    // MARK: Terminal

    /// A shell tab of the chat in `folder`.
    func openTerminal(in folder: String) {
        guard let root = explorerRoot, let task = selectedTask else { return }
        deactivateDiff()
        perform { $0.addTab(taskId: task.id, kind: .shell, cwd: folder.isEmpty ? root : root + "/" + folder) }
    }

    // MARK: Keys

    /// false: the key isn't the tree's now (nothing to paste or undo).
    func perform(_ key: ExplorerKey, repeated: Bool) -> Bool {
        guard explorerRoot != nil else { return false }
        if repeated, key != .extendUp, key != .extendDown { return true }
        switch key {
        case .rename: beginRename()
        case .delete: requestDelete(Array(inspector.selection))
        case .cut, .copy: copyToPasteboard(Array(inspector.selection), cut: key == .cut)
        case .paste:
            guard !filePasteboard.isEmpty else { return false }
            pasteFiles()
        case .undo:
            guard let root = explorerRoot, explorer.inFlight > 0 || explorer.hasUndo(root: root) else { return false }
            undoFiles()
        case .extendUp, .extendDown:
            let rows = visibleRows(inspector.tree, expanded: inspector.expanded).map(\.id)
            guard let at = inspector.cursor.flatMap(rows.firstIndex(of:)) else { return true }
            let next = key == .extendUp ? at - 1 : at + 1
            if rows.indices.contains(next) { clickRow(rows[next], command: false, shift: true, rows: rows) }
        }
        return true
    }

    /// One click previews (one reused tab), a double click keeps the tab (as in VS Code, HD-083); the first leaves the
    /// keyboard in the tree, the second hands it to the editor.
    func openTreeFile(_ path: String, double: Bool) {
        guard let root = inspector.root else { return }
        inspector.cursor = path
        if !double { inspector.requestListFocus(.files) }
        openInEditor(path: root + "/" + path, line: nil, preview: !double, focus: double)
    }

    func clickRow(_ id: String, command: Bool, shift: Bool, rows: [String]) {
        let now = TreeSelection(rows: inspector.selection, cursor: inspector.cursor, anchor: inspector.selectionAnchor)
        let next = treeClick(id, command: command, shift: shift, rows: rows, now: now)
        inspector.select(next.rows, cursor: next.cursor, anchor: next.anchor)
    }

    // MARK: Running

    struct FileOpDone {
        var paths: [String]
        var moves: [FileMove]
        var error: FileOpError?
        /// Its undo entry; nil when nothing was done or it was an undo itself.
        var undo: UUID?
    }

    /// `touching`: what moves or goes away — its open editors save nothing until the tabs have followed. `undoing`: the
    /// entry `op` takes back. `fromTree`: a key, menu or drop in the tree, which has the keyboard from here on.
    private func run(_ root: String, touching: [String], undoing: UUID? = nil, fromTree: Bool = true,
                     _ op: @escaping @Sendable (FileOps) throws -> FileOpResult, done: @escaping (FileOpDone) -> Void = { _ in }) {
        let ops = fileOps(root), before = explorer.running, edit = explorer.edit
        explorer.inFlight += 1
        if fromTree { inspector.requestListFocus(.files) }
        explorer.running = Task {
            await before?.value
            let panes = editorLeaves(touching, root).compactMap { editorPane?($0.id) }
            for pane in panes { await pane.holdSaves() }
            // Afterwards the old names are gone, or another file's.
            let onDisk = Dictionary((localEditors.flatMap(\.editorFileList).map(\.path) + touching.map { root + "/" + $0 }).map { ($0, diskPath($0)) }) { a, _ in a }
            let disk = { onDisk[$0] ?? $0 }
            let result = await Task.detached(priority: .userInitiated) { () -> Result<FileOpResult, FileOpError> in
                do { return .success(try op(ops)) } catch { return .failure(error as? FileOpError ?? .system(error.localizedDescription)) }
            }.value
            switch result {
            case .failure(let error):
                if let undoing, !mayClear(error) { explorer.tookBack(undoing, root: root, left: []) }
                explorer.inFlight -= 1
                panes.forEach { $0.releaseSaves() }
                showToast?(fileErrorText(error))
                if explorer.edit == edit { explorer.edit = nil }
            case .success(let r):
                // Asked now, not at the start: the user may have gone to a terminal meanwhile.
                for leaf in editorLeaves(r.removed, root, disk) { closeLeaf(leaf.id, keepKeyboard: editorPane?(leaf.id)?.hasKeyboard != true) }
                await followEditors(r.moves, root, disk)  // before saves go on: a late ⌘S would write the old path anew
                panes.forEach { $0.releaseSaves() }
                let id = r.steps.isEmpty ? nil : explorer.remember(r.steps, root: root)
                if let undoing { explorer.tookBack(undoing, root: root, left: r.error.map(mayClear) == false ? [] : r.left) }
                explorer.inFlight -= 1
                await show(r, root)
                if explorer.edit == edit { explorer.edit = nil }
                if let error = r.error { showToast?(fileErrorText(error)) }
                done(FileOpDone(paths: r.paths, moves: r.moves, error: r.error, undo: id))
            }
        }
    }

    /// An undo refused for this can work later: the taken name gets free. Any other refusal (changed since, gone, still in
    /// the Trash) stays, and keeping its entry would shut ⌘Z off for everything before it.
    private func mayClear(_ error: FileOpError) -> Bool {
        if case .exists = error { true } else { false }
    }

    /// The tree after an operation: reloaded at once (FSEvents would take a moment), the results open and chosen.
    private func show(_ r: FileOpResult, _ root: String) async {
        inspector.follow(r.moves, root: root)
        guard inspector.root == root, !(r.steps.isEmpty && r.moves.isEmpty && r.paths.isEmpty && r.removed.isEmpty) else { return }
        if let cursor = inspector.cursor, r.removed.contains(where: { isInside(cursor, $0) }) {
            // The next row takes the cursor (at the end — the one before), so ⌘⌫ and ↓ go on from here.
            let rows = visibleRows(inspector.tree, expanded: inspector.expanded).map(\.id), at = rows.firstIndex(of: cursor) ?? 0
            let left = { (id: String) in !r.removed.contains { isInside(id, $0) } }
            inspector.cursor = rows.dropFirst(at).first(where: left) ?? rows.prefix(at).last(where: left)
        }
        inspector.openParents(of: r.paths)
        await inspector.reload(.all)
        guard inspector.root == root, !r.paths.isEmpty else { return }
        inspector.select(Set(r.paths), cursor: r.paths.last, anchor: r.paths.last)
        // Git's ignore rules hide it from the tree: say so, or it looks as if nothing happened.
        if inspector.isGit, !inspector.filesTruncated, inspector.filesError == nil, inspector.error == nil,
           let hidden = r.paths.first(where: { entry($0) == nil }) {
            showToast?(L10n.explorerHidden(shortName(lastName(hidden))))
        }
    }

    // MARK: Open editors

    /// Every spelling a tab may hold: as the project's path, resolved (a terminal link, a language server), as on the disk.
    private func fullPaths(_ path: String, _ root: String, _ disk: (String) -> String) -> Set<String> {
        [root + "/" + path, realPath(root) + "/" + path, disk(root + "/" + path)]
    }

    /// `file` is one of `places` or inside it, also under another spelling (`readme.md` for `README.md`).
    private func isAt(_ file: String, _ places: Set<String>, _ disk: (String) -> String) -> Bool {
        places.contains { isInside(file, $0) } || { file in places.contains { isInside(file, $0) } }(disk(file))
    }

    private var localEditors: [Leaf] {
        state.tasks.filter { project($0.projectId)?.host == nil }.flatMap(\.tabs).flatMap(\.root.leaves).filter { $0.kind == .editor }
    }

    /// Editor leaves of this Mac's chats whose file is one of `paths` or inside it. `disk`: how the disk spells a path.
    private func editorLeaves(_ paths: [String], _ root: String, _ disk: (String) -> String = diskPath) -> [Leaf] {
        let places = Set(paths.flatMap { fullPaths($0, root, disk) })
        guard !places.isEmpty else { return [] }
        return localEditors.filter { leaf in leaf.openFile.map { isAt($0, places, disk) } == true }
    }

    private func unsavedPaths(_ paths: [String], _ root: String) -> [String] {
        editorLeaves(paths, root).flatMap { editorUnsaved?($0.id) ?? [] }
    }

    private func followEditors(_ moves: [FileMove], _ root: String, _ disk: @escaping (String) -> String) async {
        guard !moves.isEmpty else { return }
        let real = realPath(root)
        let full = moves.flatMap { m in Set([root, real]).map { FileMove(from: $0 + "/" + m.from, to: $0 + "/" + m.to) } }
        let onDisk = moves.map { FileMove(from: disk(root + "/" + $0.from), to: real + "/" + $0.to) }
        var leaves: [UUID] = []
        perform { s in leaves = s.moveFiles { path in full.lazy.compactMap { followed(path, $0) }.first ?? onDisk.lazy.compactMap { followed(disk(path), $0) }.first } }
        for id in leaves { await editorPane?(id)?.fileMoved() }
    }

    /// The diff tab's page can't be handed another path: its unsaved edits are saved or dropped first (as for a revert, HD-156).
    private func refusedByDiff(_ paths: [String], _ root: String) -> Bool {
        let places = Set(paths.flatMap { fullPaths($0, root, diskPath) })
        guard let path = (diffUnsavedPaths?() ?? []).first(where: { isAt($0, places, diskPath) }) else { return false }
        showToast?(L10n.explorerDiffUnsaved(shortName(lastName(path))))
        return true
    }

    // MARK: Texts

    private func withUnsaved(_ info: String, _ paths: [String], _ root: String) -> String {
        let unsaved = Set(unsavedPaths(paths, root).map(lastName)).sorted()
        return unsaved.isEmpty ? info : info + "\n" + L10n.explorerDeleteUnsaved(nameList(unsaved))
    }

    /// Up to five names, then «…».
    private func nameList(_ names: [String]) -> String {
        names.prefix(5).map(shortName).joined(separator: ", ") + (names.count > 5 ? "…" : "")
    }

    private func shortName(_ name: String) -> String {
        name.count <= 40 ? name : name.prefix(20) + "…" + name.suffix(18)
    }

    private func fileErrorText(_ error: FileOpError) -> String {
        switch error {
        case .emptyName: L10n.explorerErrEmpty
        case .badName(let n): L10n.explorerErrName(shortName(n))
        case .outsideRoot(let n): L10n.explorerErrOutside(shortName(n))
        case .protected(let n): L10n.explorerErrProtected(shortName(n))
        case .missing(let n): L10n.explorerErrMissing(shortName(n))
        case .notFolder(let n): L10n.explorerErrNotFolder(shortName(n))
        case .exists(let names): L10n.explorerErrExists(nameList(names))
        case .sameNames(let n): L10n.explorerErrSameNames(shortName(n))
        case .intoItself(let n): L10n.explorerErrIntoItself(shortName(n))
        case .containsMoved(let n): L10n.explorerErrContains(shortName(n))
        case .changedSince(let n): L10n.explorerErrChanged(shortName(n))
        case .stillInTrash(let n): L10n.explorerErrStillInTrash(shortName(n))
        case .system(let text): L10n.explorerErrSystem(text)
        }
    }
}
