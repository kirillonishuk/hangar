import AppKit

/// SIGTERM / shutdown: an attached sheet or a modal session (`runModal` of «Выбрать…») holds `terminate`
/// until someone presses Esc. Ends every sheet (innermost first) with `.abort` and aborts the modal loop.
@MainActor
public func dismissModalsForForcedQuit(windows: [NSWindow] = NSApp.windows) {
    func end(_ window: NSWindow) {
        while let sheet = window.attachedSheet {
            end(sheet)
            window.endSheet(sheet, returnCode: .abort)
            guard window.attachedSheet !== sheet else { sheet.orderOut(nil); break }  // never spin on a stuck sheet
        }
    }
    for window in windows where window.sheetParent == nil { end(window) }
    if NSApp?.modalWindow != nil { NSApp.abortModal() }
}

/// The innermost sheet open on `window`, or the window itself: a new sheet shown there is seen at once.
@MainActor
func topSheet(of window: NSWindow) -> NSWindow {
    var top = window
    while let sheet = top.attachedSheet { top = sheet }
    return top
}

/// Runs `body` after the current sheet's completion returns: `terminate` inside it leaves that sheet up and hides the next
/// question behind it. Not `DispatchQueue.main.async`: the loop nested in `terminate` would never drain the main queue (SIGTERM).
@MainActor
public func quitAfterSheet(_ body: @escaping @MainActor () -> Void) {
    RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(body) }
}
