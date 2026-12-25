import AppKit
import FileOps
import Observation

/// State of the tree's file operations (HD-175): the inline name field, cut items, the drop target, undo.
@MainActor @Observable final class ExplorerModel {
    enum Edit: Equatable {
        case create(folder: String, isDir: Bool)
        case rename(String)
    }

    /// The row being named; stays until the tree shows the result (no flash of the old name).
    var edit: Edit? {
        didSet { if edit != nil, edit != oldValue { edits += 1 } }
    }
    /// The name field's identity, one per edit: on macOS 26 the lazy list gives a row's next field the state of its last one
    /// (finished: ↩ and Esc did nothing).
    private(set) var edits = 0
    /// Cut rows (dimmed); a paste moves them while the pasteboard still holds what the cut put there.
    private(set) var cut: (root: String, paths: Set<String>, change: Int)?
    /// The folder a drag would land in ("" — the root), and the row that said so (a late exit of another row is ignored).
    private(set) var dropTarget: String?
    @ObservationIgnored private var dropRow: String?
    @ObservationIgnored private var openLater: DispatchWorkItem?

    struct Undo: Identifiable {
        let id = UUID()
        var steps: [FileOpStep]
    }

    /// Per root, in memory: the latest last.
    @ObservationIgnored private var undos: [String: [Undo]] = [:]
    static let undoLimit = 50
    /// Operations run one after another.
    @ObservationIgnored var running: Task<Void, Never>?
    /// Operations started and not finished on disk yet: ⌘Z waits for them to end, or it would take back the one before.
    @ObservationIgnored var inFlight = 0

    /// Another chat or folder is shown.
    func reset() {
        edit = nil
        dragLeft(dropRow)
    }

    func setCut(_ paths: [String], root: String, change: Int) { cut = (root, Set(paths), change) }
    func clearCut() { cut = nil }

    func isCut(_ path: String, root: String?) -> Bool {
        guard let cut, cut.root == root else { return false }
        return cut.paths.contains { isInside(path, $0) }
    }

    // MARK: Undo

    @discardableResult func remember(_ steps: [FileOpStep], root: String) -> UUID {
        let entry = Undo(steps: steps)
        undos[root, default: []].append(entry)
        if undos[root]!.count > Self.undoLimit { undos[root]!.removeFirst() }
        return entry.id
    }

    func hasUndo(root: String) -> Bool { undos[root]?.isEmpty == false }

    /// The last operation, or the one a toast is about.
    func undoEntry(_ id: UUID?, root: String) -> Undo? {
        id == nil ? undos[root]?.last : undos[root]?.first { $0.id == id }
    }

    /// Entry `id` was taken back; `left`: its steps that were not — they stay for the next ⌘Z.
    func tookBack(_ id: UUID, root: String, left: [FileOpStep]) {
        guard let i = undos[root]?.firstIndex(where: { $0.id == id }) else { return }
        if left.isEmpty { undos[root]!.remove(at: i) } else { undos[root]![i].steps = left }
    }

    // MARK: Drag over the tree

    /// The drag is over `row` and would land in `folder` (nil: refused there). `open` runs if it stays a while.
    func dragOver(_ row: String, folder: String?, open: (() -> Void)?) {
        if dropTarget != folder { dropTarget = folder }
        guard dropRow != row else { return }
        dropRow = row
        openLater?.cancel()
        openLater = open.map { DispatchWorkItem(block: $0) }
        if let openLater { DispatchQueue.main.asyncAfter(deadline: .now() + Theme.dropOpensFolderDelay, execute: openLater) }
    }

    func dragLeft(_ row: String?) {
        guard row == dropRow else { return }
        dropRow = nil
        dropTarget = nil
        openLater?.cancel()
        openLater = nil
    }
}

/// Keys of the tree while it has the keyboard, by keyCode (any layout), with the labels its menu shows.
enum ExplorerKey: CaseIterable {
    case rename, delete, cut, copy, paste, undo, extendUp, extendDown

    var key: (mods: NSEvent.ModifierFlags, code: UInt16, label: String) {
        switch self {
        case .rename: ([], 120, "F2")
        case .delete: (.command, 51, "⌘⌫")
        case .cut: (.command, 7, "⌘X")
        case .copy: (.command, 8, "⌘C")
        case .paste: (.command, 9, "⌘V")
        case .undo: (.command, 6, "⌘Z")
        case .extendUp: (.shift, 126, "⇧↑")
        case .extendDown: (.shift, 125, "⇧↓")
        }
    }
}

func explorerKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> ExplorerKey? {
    let mods = modifiers.intersection([.command, .shift, .option, .control])
    return ExplorerKey.allCases.first { $0.key.mods == mods && $0.key.code == keyCode }
}

struct TreeSelection: Equatable {
    var rows: Set<String>
    var cursor: String?
    var anchor: String?
}

/// A click on row `id` as in VS Code: plain — it alone, ⌘ — in or out, ⇧ — the range from the anchor (`rows`: ids on screen order).
func treeClick(_ id: String, command: Bool, shift: Bool, rows: [String], now: TreeSelection) -> TreeSelection {
    if shift, let from = now.anchor.flatMap(rows.firstIndex(of:)), let to = rows.firstIndex(of: id) {
        return TreeSelection(rows: Set(rows[min(from, to)...max(from, to)]), cursor: id, anchor: now.anchor)
    }
    guard command else { return TreeSelection(rows: [id], cursor: id, anchor: id) }
    var chosen = now.rows
    if chosen.remove(id) == nil { chosen.insert(id) }
    return TreeSelection(rows: chosen, cursor: id, anchor: id)
}

/// What the tree lists: rows, and the field of a new item first in its folder.
enum ExplorerItem: Identifiable, Equatable {
    case row(TreeRow)
    case field(depth: Int, isDir: Bool)

    static let fieldId = "\0new"
    var id: String {
        switch self {
        case .row(let row): row.id
        case .field: Self.fieldId
        }
    }
}

func explorerItems(_ rows: [TreeRow], edit: ExplorerModel.Edit?) -> [ExplorerItem] {
    var items = rows.map(ExplorerItem.row)
    guard case .create(let folder, let isDir) = edit else { return items }
    if folder.isEmpty {
        items.insert(.field(depth: 0, isDir: isDir), at: 0)
    } else if let i = rows.firstIndex(where: { $0.id == folder }) {
        items.insert(.field(depth: rows[i].depth + 1, isDir: isDir), at: i + 1)
    }
    return items
}

enum DropAction: Equatable { case move, copy }

/// What dropping `sources` (relative paths; nil — from outside this tree) into `folder` does; nil — refused.
func dropAction(_ sources: [String]?, into folder: String, option: Bool) -> DropAction? {
    guard let sources else { return .copy }
    guard !sources.isEmpty, !sources.contains(where: { isInside(folder, $0) }) else { return nil }
    if option { return .copy }
    return sources.contains { parentFolder($0) != folder } ? .move : nil
}
