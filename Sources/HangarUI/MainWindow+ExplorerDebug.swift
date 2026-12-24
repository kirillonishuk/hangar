#if DEBUG
import AppKit

/// Debug channel for the «Файлы» tree's file operations (HD-175). `tree …`:
/// `focus` · `ownPasteboard` leaves the owner's clipboard alone · `type <text>` in the inline field (keys: `post`) ·
/// `menu <path>|-` · `drag <x> <y> [opt] [drop] own|out <absolute path>…` a drag over the window point (top-left), into the
/// real view, without a mouse · `dump <file>`.
extension MainWindowController {
    func explorerDebug(_ arg: String) {
        let f = arg.split(separator: " ", maxSplits: 1).map(String.init), rest = f.count > 1 ? f[1] : ""
        let model = app.inspector
        switch f.first ?? "" {
        case "focus": model.requestListFocus(.files)
        case "ownPasteboard": app.pasteboard = NSPasteboard(name: .init("hangar-debug-clip"))
        case "type": (window?.firstResponder as? NSTextView).map { $0.insertText(rest, replacementRange: $0.selectedRange()) }
        case "menu":
            guard let frame = window?.frame else { return }
            let row = visibleRows(model.tree, expanded: model.expanded).first { $0.id == rest }
            if let row, !model.selection.contains(row.id) { model.cursor = row.id }
            PopoverMenu.show(explorerMenu(app: app, row: row), at: NSPoint(x: frame.maxX - 300, y: frame.maxY - 120))
        case "drag":
            let a = rest.split(separator: " ").map(String.init)
            guard a.count > 3, let x = Double(a[0]), let y = Double(a[1]), let window, let content = window.contentView,
                  let from = a.firstIndex(where: { $0 == "own" || $0 == "out" }) else { return }
            let point = NSPoint(x: x, y: content.frame.height - y), urls = a[(from + 1)...].map { URL(fileURLWithPath: $0) }
            FileDragSource.debugDragged = a[from] == "own" ? urls : nil
            let drag = DebugDrag(urls, at: point, window: window)
            // The deepest view under the point that takes files, as AppKit finds it (a hit test skips SwiftUI's drop views).
            func target(_ v: NSView) -> NSView? {
                guard !v.isHiddenOrHasHiddenAncestor, v.convert(v.bounds, to: nil).contains(point) else { return nil }
                return v.subviews.reversed().lazy.compactMap(target).first ?? (v.registeredDraggedTypes.isEmpty ? nil : v)
            }
            let view = target(content)
            guard let view else { uiLog.info("tree drag: no destination"); return }
            let entered = view.draggingEntered(drag), updated = view.draggingUpdated(drag)
            uiLog.info("tree drag on \(String(describing: type(of: view)), privacy: .public): \(entered.rawValue) \(updated.rawValue) target=\(model.explorer.dropTarget ?? "-", privacy: .public)")
            if a.contains("drop") {
                let ok = view.prepareForDragOperation(drag) && view.performDragOperation(drag)
                view.concludeDragOperation(drag)
                FileDragSource.debugDragged = nil
                uiLog.info("tree drop: \(ok)")
            }
        case "dump":
            let field = window?.firstResponder as? NSTextView
            let lines = ["rows=\(visibleRows(model.tree, expanded: model.expanded).map(\.name))",
                         "selection=\(model.selection.sorted()) cursor=\(model.cursor ?? "-") edit=\(model.explorer.edit.map { "\($0)" } ?? "-") cut=\(model.explorer.cut?.paths.sorted() ?? []) drop=\(model.explorer.dropTarget ?? "-")",
                         "field=\(field?.string ?? "-") selected=\(field.map { "\($0.selectedRange())" } ?? "-") responder=\(window?.firstResponder.map { String(describing: type(of: $0)) } ?? "-")",
                         "toast=\(column.archiveUndo.message ?? "-") sheet=\(window?.attachedSheet != nil)",
                         "tabs=\(app.selectedTask.map { t in t.tabs.map { "\(app.tabHelpTitle($0, taskId: t.id))\($0.preview ? " preview" : "")" } } ?? [])"]
            try? lines.joined(separator: "\n").write(toFile: rest, atomically: true, encoding: .utf8)
        default: break
        }
    }
}

/// A drag that no mouse makes: what a destination asks of `NSDraggingInfo`.
@MainActor private final class DebugDrag: NSObject, @MainActor NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: .init("hangar-debug-drag"))
    let draggingLocation: NSPoint
    let draggingDestinationWindow: NSWindow?
    let draggingSourceOperationMask: NSDragOperation = [.copy, .move]
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    let draggingSequenceNumber = Int.random(in: 1...Int(Int32.max))
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(_ urls: [URL], at point: NSPoint, window: NSWindow) {
        draggingLocation = point
        draggingDestinationWindow = window
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects(urls.map { $0 as NSURL })
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
#endif
