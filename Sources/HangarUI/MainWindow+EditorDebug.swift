#if DEBUG
import AppKit
import WebKit

/// Debug hooks of the Monaco editor and diff (HD-080): snapshots (the window with the page drawn in), page scripts, state.
extension MainWindowController {
    /// true when `command` was an editor one.
    func debugEditor(_ command: String, _ arg: String) -> Bool {
        let page = column.terminalArea.debugMonaco
        switch command {
        case "edjs": page?.run(arg)  // edjs <script>: run in the shown page (type, find, …)
        // The page on screen (HD-176): pagejs <script>, pageback, pagefocus, pagestate <file>.
        case "pagejs": shownPage?.debugWebView.evaluateJavaScript(arg)
        case "pageback": shownPage?.goBack()
        case "pagefocus": if let view = shownPage?.keyView { window?.makeFirstResponder(view) }
        case "pagestate":
            let all = app.pages.values.compactMap { $0.view?.debugState }.sorted().joined(separator: "\n")
            try? "\(all)\nchat=\(app.selectedTask?.name ?? "") tabs=\(app.state.tasks.map { "\($0.name):\($0.tabs.count)" })".write(toFile: arg, atomically: true, encoding: .utf8)
        case "edfind":
            // edfind <text>: the find widget open with that text.
            let q = (try? JSONSerialization.data(withJSONObject: [arg])).map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
            page?.run("""
            (function(){ const e = monaco.editor.getEditors().find(x => !x.getOption(monaco.editor.EditorOption.readOnly)) || monaco.editor.getEditors()[0];
              e.focus(); const f = e.getContribution('editor.contrib.findController');
              f.start({ forceRevealReplace: false, seedSearchStringFromSelection: 'none', shouldFocus: 1, shouldAnimate: false, updateSearchScope: false, loop: true });
              f.getState().change({ searchString: \(q)[0] }, true); })()
            """)
        case "edtype":
            // edtype <text>: typed at the cursor of the editable editor (makes it dirty).
            let t = (try? JSONSerialization.data(withJSONObject: [arg])).map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
            page?.run("""
            (function(){ const e = monaco.editor.getEditors().find(x => !x.getOption(monaco.editor.EditorOption.readOnly));
              if (e) { e.focus(); e.trigger('debug', 'type', { text: \(t)[0] }); } })()
            """)
        case "eddiff": app.openDiff(path: arg)  // eddiff <path from the session folder>: as a Changes click
        case "edinline": app.perform { $0.diffInline = arg == "on" }; column.terminalArea.shownDiffEditor?.sendOptions()
        case "edwrap": app.perform { $0.diffWrap = arg == "on" }; column.terminalArea.shownDiffEditor?.sendOptions()
        case "edviewed": app.toggleDiffViewed()  // as ⌥V / the «Просмотрено» chip (HD-151)
        case "edpreview": app.perform { $0.renderPreview = arg == "on" }  // edpreview on|off: «Код · Просмотр»
        case "edfocus": if let page { window?.makeFirstResponder(page.webView) }
        case "edsnap": snapEditor(to: arg)
        case "edstate":
            // edstate <file>: each editor leaf's files (active *, dirty, conflict) and the diff mode.
            let lines = column.terminalArea.debugEditors() + ["diffChanges=\(column.terminalArea.shownDiffEditor.map { "\($0.changes.index)/\($0.changes.count.map(String.init) ?? "?")" } ?? "-") diffInline=\(app.state.diffInline) diffWrap=\(app.state.diffWrap) oneSided=\(column.terminalArea.shownDiffEditor?.oneSided == true) minimap=\(app.state.editorMinimap) render=\(app.state.renderPreview)/\(app.editorRendered.count) responder=\(window?.firstResponder.map { String(describing: type(of: $0)) } ?? "-")"]
            try? lines.joined(separator: "\n").write(toFile: arg, atomically: true, encoding: .utf8)
        default: return false
        }
        return true
    }

    /// The window as `snap` draws it, with each WKWebView on screen (both editor pages of a split) painted over its
    /// frame from its own snapshot (web content is drawn out of process, `cacheDisplay` leaves it blank).
    private func snapEditor(to path: String) {
        guard let content = window?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        // Plus the rendered «Просмотр» pages (HD-151), which live inside the SwiftUI diff tab.
        func pages(_ v: NSView) -> [WKWebView] { (v as? WKWebView).map { [$0] } ?? v.subviews.flatMap(pages) }
        let known = column.terminalArea.debugWebViews
        let views = (known + pages(content).filter { !known.contains($0) })
            .filter { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 0 }
        guard !views.isEmpty else { return }
        content.cacheDisplay(in: content.bounds, to: rep)
        // Drawn in view order once all are taken (snapshots finish in any order; a page over Monaco must stay on top).
        var images = [NSImage?](repeating: nil, count: views.count)
        var left = views.count
        for (i, view) in views.enumerated() {
            view.takeSnapshot(with: nil) { image, error in
                MainActor.assumeIsolated {
                    if image == nil { uiLog.error("edsnap: \(String(describing: error), privacy: .public)") }
                    images[i] = image
                    left -= 1
                    guard left == 0 else { return }
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                    for (view, image) in zip(views, images) {
                        guard let image else { continue }
                        let frame = view.convert(view.bounds, to: content)
                        let y = content.isFlipped ? content.bounds.height - frame.maxY : frame.minY
                        image.draw(in: NSRect(x: frame.minX, y: y, width: frame.width, height: frame.height))
                    }
                    NSGraphicsContext.restoreGraphicsState()
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    uiLog.info("edsnap \(path, privacy: .public)")
                }
            }
        }
    }

    private var shownPage: BrowserView? { app.pages.values.compactMap(\.view).first { $0.window != nil && $0.debugWebView.superview != nil } }
}
#endif
