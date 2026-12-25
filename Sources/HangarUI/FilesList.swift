import AppKit
import FileOps
import Git
import SwiftUI
import UniformTypeIdentifiers

/// «Файлы» (HD-044) with file operations on this Mac (HD-175): buttons, several rows, inline names, drag and drop.
struct FilesList: View {
    let app: AppState
    let model: InspectorModel

    private var explorer: ExplorerModel { model.explorer }
    private var local: Bool { app.explorerRoot != nil }

    var body: some View {
        VStack(spacing: 0) {
            if local { buttons }
            if model.offline, let host = remoteHost(app) {
                notice(L10n.hostOffline(host))
            } else if model.remoteNoGit {
                notice(L10n.remoteNoGit)
            } else if let error = model.filesError ?? model.error {
                notice(L10n.gitFailed(error))
            }
            if model.filesTruncated { notice(L10n.filesTruncated(FileListing.limit)) }
            if let empty = model.emptyFilesNotice, explorer.edit == nil { EmptyNote(text: empty) }
            GeometryReader { area in
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        rows
                            .padding(.vertical, Theme.fileRowPaddingV)
                            .frame(minHeight: area.size.height, alignment: .top)
                            .background { emptyArea }
                    }
                    .listKeys(focusRequest: model.listFocus(.files), served: Bindable(model).listFocusServed, editing: explorer.edit != nil, onKey: key, onEscape: { app.focusTerminal?() })
                    .onChange(of: model.cursor) { if let c = model.cursor { proxy.scrollTo(c) } }
                    // A terminal link's reveal (HD-171): the list may only now appear, or its rows load after the cursor was set.
                    .onAppear { if let c = model.cursor { proxy.scrollTo(c) } }
                    .onChange(of: model.revealRequest) { showCursor(proxy) }
                    .onChange(of: model.tree.count) { if model.revealRequest != model.revealServed { showCursor(proxy) } }
                    .onChange(of: explorer.edit) { if case .create = explorer.edit { proxy.scrollTo(ExplorerItem.fieldId) } }
                }
            }
            .overlay { DropRing(shown: explorer.dropTarget == "") }
            .onDrop(of: [.fileURL], delegate: TreeDrop(app: app, id: "", folder: "", closed: nil))
        }
    }

    private func showCursor(_ proxy: ScrollViewProxy) {
        guard let c = model.cursor else { return }
        proxy.scrollTo(c)
        if visibleRows(model.tree, expanded: model.expanded).contains(where: { $0.id == c }) { model.revealServed = model.revealRequest }
    }

    /// Above the tree, as VS Code's: new file, new folder, collapse all.
    private var buttons: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            IconButton(icon: .newFile, help: L10n.explorerNewFile) { app.beginCreate(isDir: false) }
            IconButton(icon: .newFolder, help: L10n.explorerNewFolder) { app.beginCreate(isDir: true) }
            IconButton(icon: .collapseAll, help: L10n.explorerCollapseAll) { model.collapseAll() }
        }
        .padding(.horizontal, Theme.Space.s2)
        .frame(height: Theme.Height.barPane)
    }

    private var rows: some View {
        let rows = visibleRows(model.tree, expanded: model.expanded)
        return LazyVStack(spacing: 0) {
            ForEach(explorerItems(rows, edit: explorer.edit)) { item in
                switch item {
                case .field(let depth, let isDir):
                    if let edit = explorer.edit {
                        FileRowLabel(depth: depth, icon: (isDir ? "" : "new", isDir), expanded: isDir ? false : nil) { ExplorerNameField(app: app, edit: edit, name: "", isDir: isDir).id(explorer.edits) }
                    }
                case .row(let row):
                    if let edit = explorer.edit, edit == .rename(row.id) {
                        FileRowLabel(row: row) {
                            HStack(spacing: 0) {
                                if row.chain.count > 1 { Text(row.name.dropLast(row.entry.name.count)).foregroundStyle(Theme.ui.text2) }
                                ExplorerNameField(app: app, edit: edit, name: row.entry.name, isDir: row.entry.isDir).id(explorer.edits)
                            }
                        }
                    } else {
                        FileRow(row: row, change: model.badges[row.entry.path], selected: model.selection.contains(row.id),
                                cut: explorer.isCut(row.id, root: model.root), dropTarget: explorer.dropTarget.map { !$0.isEmpty && (row.id == $0 || row.chain.contains($0)) } == true,
                                action: { click(row, rows.map(\.id)) }, dragFiles: dragFiles(app, app.explorerTargets(row.id)))
                            .popoverContextMenu { menu(row) }
                            .onDrop(of: [.fileURL], delegate: TreeDrop(app: app, id: row.id, folder: row.entry.isDir ? row.id : parentFolder(row.id),
                                                                       closed: row.entry.isDir && !row.expanded ? row : nil))
                    }
                }
            }
        }
    }

    /// Below the rows: a click chooses nothing (new items go to the root), a right click is the root's menu.
    private var emptyArea: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { model.cursor = nil; model.requestListFocus(.files) }
            .popoverContextMenu {
                model.cursor = nil
                return local ? explorerMenu(app: app, row: nil) : []
            }
    }

    private func menu(_ row: TreeRow) -> [PopoverMenuEntry] {
        guard local else { return fileMenu(app: app, relative: row.entry.path, opens: !row.entry.isDir && row.entry.opensInEditor) }
        if !model.selection.contains(row.id) { model.cursor = row.id }
        return explorerMenu(app: app, row: row)
    }

    /// ↑↓ move the cursor, ←→ fold / unfold, ↩ opens the file (kept, not a preview) or folds the folder.
    private func key(_ key: ListKey) {
        let rows = visibleRows(model.tree, expanded: model.expanded)
        switch listNav(treeNavRows(rows), cursor: model.cursor, key: key) {
        case .select(let path): model.cursor = path
        // The row's own click toggle (it knows how a row folds), so ←→ fold exactly what a click would.
        case .expand(let path), .collapse(let path): if let row = rows.first(where: { $0.id == path }) { toggle(row) }
        case .open(let path):
            guard let root = model.root, rows.first(where: { $0.id == path })?.entry.opensInEditor == true else { return }
            app.openInEditor(path: root + "/" + path, line: nil, preview: false)
        case .none: break
        }
    }

    /// A compact row opens and closes all of its folders.
    private func toggle(_ row: TreeRow) {
        model.cursor = row.id
        row.expanded ? row.chain.forEach(model.collapse) : row.chain.forEach(model.expand)
    }

    /// ⌘ and ⇧ only choose; plain: directories toggle, files open in the task's editor, a directory symlink is just chosen.
    private func click(_ row: TreeRow, _ rows: [String]) {
        let event = NSApp.currentEvent, mods = event?.modifierFlags ?? []
        if mods.contains(.command) || mods.contains(.shift) {
            app.clickRow(row.id, command: mods.contains(.command), shift: mods.contains(.shift), rows: rows)
            model.requestListFocus(.files)
            return
        }
        if row.entry.isDir { toggle(row); model.requestListFocus(.files); return }
        guard row.entry.opensInEditor else { model.cursor = row.id; model.requestListFocus(.files); return }
        app.openTreeFile(row.id, double: (event?.clickCount ?? 1) >= 2)
    }
}

/// The row's menu, or the root's (`row` nil), in VS Code's order. The chosen rows go together when `row` is one of them.
@MainActor func explorerMenu(app: AppState, row: TreeRow?) -> [PopoverMenuEntry] {
    let targets = row.map { app.explorerTargets($0.id) } ?? []
    let folder = row.map { $0.entry.isDir ? $0.id : parentFolder($0.id) } ?? "", one = targets.count == 1 ? targets[0] : nil
    func item(_ title: String, _ icon: Icon?, _ key: ExplorerKey? = nil, enabled: Bool = true, destructive: Bool = false, _ action: @escaping () -> Void) -> PopoverMenuEntry {
        .item(PopoverMenuItem(title: title, icon: icon, shortcut: key?.key.label, destructive: destructive, enabled: enabled, action: action))
    }
    var out = [item(L10n.explorerNewFile, .newFile) { app.beginCreate(isDir: false, in: folder) },
               item(L10n.explorerNewFolder, .newFolder) { app.beginCreate(isDir: true, in: folder) },
               item(L10n.explorerTerminal, .shell) { app.openTerminal(in: folder) }]
    if let row, one != nil {
        // Open, Finder, copy paths, path into the chat: as in the other lists.
        out += [.separator] + fileMenu(app: app, relative: row.id, opens: !row.entry.isDir && row.entry.opensInEditor)
    } else if row == nil, let root = app.inspector.root {
        out.append(item(L10n.revealInFinder, .finder) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root)]) })
    }
    out.append(.separator)
    if row != nil {
        out += [item(L10n.s(.editorMenuCut), nil, .cut) { app.copyToPasteboard(targets, cut: true) },
                item(L10n.s(.editorMenuCopy), nil, .copy) { app.copyToPasteboard(targets, cut: false) }]
    }
    out.append(item(L10n.s(.editorMenuPaste), nil, .paste, enabled: !app.filePasteboard.isEmpty) { app.pasteFiles(into: folder) })
    guard row != nil else { return out }
    out.append(item(L10n.explorerDuplicate, nil) { app.duplicateFiles(targets) })
    out.append(.separator)
    if let one { out.append(item(L10n.s(.rename), .rename, .rename) { app.beginRename(one) }) }
    out.append(item(L10n.explorerDelete, .trash, .delete, destructive: true) { app.requestDelete(targets) })
    return out
}

/// Chevron, icon and what stands for the name: the text or the inline field.
private struct FileRowLabel<Name: View>: View {
    let depth: Int
    let icon: (name: String, isDir: Bool)
    /// nil — a file: it keeps the chevron's slot, so names of one level line up.
    let expanded: Bool?
    @ViewBuilder var name: Name

    init(depth: Int, icon: (String, Bool), expanded: Bool?, @ViewBuilder name: () -> Name) {
        self.depth = depth
        self.icon = icon
        self.expanded = expanded
        self.name = name()
    }

    init(row: TreeRow, @ViewBuilder name: () -> Name) {
        self.init(depth: row.depth, icon: (row.entry.name, row.entry.isDir || row.entry.isDirLink), expanded: row.entry.isDir ? row.expanded : nil, name: name)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.railInset) {
            Group {
                if let expanded {
                    IconView(icon: expanded ? .chevronDown : .chevronRight, size: Theme.Icon.inline)
                } else {
                    Color.clear.frame(width: Theme.Icon.inline)
                }
                FileIconView(name: icon.name, isDir: icon.isDir, expanded: expanded == true)
            }
            .frame(height: Theme.Icon.toolbar)
            name.font(Theme.Typography.body.font())
        }
        .padding(.leading, Theme.rowPaddingH + CGFloat(depth) * Theme.treeIndent)
        .padding(.trailing, Theme.rowPaddingH)
        .padding(.vertical, Theme.fileRowPaddingV)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct FileRow: View {
    let row: TreeRow
    let change: FileChange?
    let selected: Bool
    let cut: Bool
    let dropTarget: Bool
    let action: () -> Void
    let dragFiles: [URL]

    var body: some View {
        HoverRow(selected: selected, action: action, dragFiles: dragFiles) { _ in
            FileRowLabel(row: row) {
                HStack(spacing: Theme.railInset) {
                    Text(row.name)
                        .foregroundStyle(Theme.ui.text1)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: Theme.railInset)
                    changeBadge(change)
                }
            }
            .opacity(cut ? Theme.Opacity.inactive : 1)
        }
        .background(dropTarget ? Theme.ui.accent.opacity(Theme.Opacity.fill) : .clear)
        .help(row.entry.path)
    }
}

/// The inline name (F2, a new item): ↩ or leaving the field saves, Esc cancels; an unusable name says why under the
/// field and ↩ keeps it open. F2 selects the name without its extension.
private struct ExplorerNameField: View {
    let app: AppState
    let edit: ExplorerModel.Edit
    let name: String
    let isDir: Bool
    @State private var text: String
    @State private var done = false
    @State private var stemSelected = false
    @State private var anchor = MenuAnchor()
    @FocusState private var focused: Bool

    init(app: AppState, edit: ExplorerModel.Edit, name: String, isDir: Bool) {
        self.app = app
        self.edit = edit
        self.name = name
        self.isDir = isDir
        _text = State(initialValue: name)
    }

    private var problem: String? { done || text.isEmpty || text == name ? nil : app.nameProblem(edit, text) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s1) {
            TextField("", text: $text)
                .focused($focused)
                .onSubmit { if problem == nil { finish(save: true) } else { focused = true } }
                .onExitCommand { finish(save: false) }
                // The box can't grow over the icon beside it, so the usual side padding of a field is made up inside.
                .padding(.horizontal, Theme.Input.paddingH - Theme.Input.inlinePaddingH)
                .modifier(InputField(focused: true, invalid: problem != nil, inline: true))
                .background(MenuAnchorView(anchor: anchor))
            if let problem {
                Text(verbatim: problem)
                    .font(Theme.Typography.caption.font())
                    .foregroundStyle(Theme.ui.failedText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            // A turn later: the list may still be giving the keyboard away.
            DispatchQueue.main.async { focused = true }
        }
        // SwiftUI hands the keyboard over when it likes (after a menu — a turn later than after F2), and AppKit then
        // selects the whole text: that moment narrows it to the name, once per time the field gets the keyboard, so ⌘A still
        // selects everything.
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
            guard !stemSelected, !name.isEmpty, let editor = note.object as? NSTextView, editor.isFieldEditor, editor.window === anchor.view?.window,
                  editor.string == name, editor.selectedRange().length == (name as NSString).length else { return }
            stemSelected = true
            DispatchQueue.main.async {
                guard editor.string == name, editor.selectedRange().length == (name as NSString).length else { return }  // typed meanwhile
                editor.setSelectedRange(NSRange(location: 0, length: renameSelection(name, isDir: isDir)))
            }
        }
        // SwiftUI may ask for the keyboard twice: AppKit then ends the editing and selects the whole text again.
        .onReceive(NotificationCenter.default.publisher(for: NSText.didEndEditingNotification)) { note in
            guard let editor = note.object as? NSTextView, editor.isFieldEditor, editor.window === anchor.view?.window, editor.string == name else { return }
            stemSelected = false
        }
        .onChange(of: focused) { _, isFocused in if !isFocused { DispatchQueue.main.async { if !focused { finish(save: problem == nil, left: true) } } } }
        // Scrolled away or the tree went: nothing is done to the disk unasked.
        .onDisappear { finish(save: false) }
    }

    private func finish(save: Bool, left: Bool = false) {
        guard !done else { return }
        done = true
        if save, !text.trimmingCharacters(in: .whitespaces).isEmpty, text != name { app.commitEdit(edit, text, left: left) } else { app.cancelEdit(edit, left: left) }
    }
}

/// The focus ring around the whole tree: the drop lands in its root.
private struct DropRing: View {
    let shown: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.control)
            .strokeBorder(Theme.ui.accent, lineWidth: 1)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.control)
                .strokeBorder(Theme.ui.accent.opacity(Theme.Opacity.ring), lineWidth: Theme.focusRing))
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(false)
    }
}

/// A drag over a row or the empty area: this tree's rows move (⌥ copies), files from outside are copied.
private struct TreeDrop: DropDelegate {
    let app: AppState
    /// The row, "" — the empty area.
    let id: String
    let folder: String
    /// A closed folder: opens when the drag stays on it.
    let closed: TreeRow?

    private var explorer: ExplorerModel { app.inspector.explorer }

    /// The dragged rows of this tree; nil — from outside.
    private var own: [String]? {
        guard let dragged = FileDragSource.dragged, let root = app.inspector.root, dragged.allSatisfy({ $0.path.hasPrefix(root + "/") }) else { return nil }
        return dragged.map { String($0.path.dropFirst(root.count + 1)) }
    }

    private var action: DropAction? { dropAction(own, into: folder, option: NSEvent.modifierFlags.contains(.option)) }

    func validateDrop(info: DropInfo) -> Bool { app.explorerRoot != nil && info.hasItemsConforming(to: [.fileURL]) }

    func dropEntered(info: DropInfo) { over() }
    func dropExited(info: DropInfo) { explorer.dragLeft(id) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        over()
        let operation: DropOperation = switch action {
        case .move: .move
        case .copy: .copy
        case nil: .forbidden
        }
        return DropProposal(operation: operation)
    }

    private func over() {
        explorer.dragOver(id, folder: action == nil ? nil : folder, open: closed.map { row in { row.chain.forEach(app.inspector.expand) } })
    }

    func performDrop(info: DropInfo) -> Bool {
        let action = action, own = own
        explorer.dragLeft(id)
        guard let action, app.explorerRoot != nil else { return false }
        if let own {
            action == .move ? app.moveFiles(own, to: folder) : app.copyFiles(app.absolute(own), to: folder)
            return true
        }
        let providers = info.itemProviders(for: [.fileURL]), root = app.explorerRoot
        Task { @MainActor in
            var urls: [URL] = []
            for p in providers {
                let url: URL? = await withCheckedContinuation { c in
                    _ = p.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url) }
                }
                if let url { urls.append(url) }
            }
            guard app.explorerRoot == root else { return }
            app.dropFromOutside(urls, into: folder)
        }
        return true
    }
}
