import AppKit
import SwiftUI
import Testing
import TestSupport
@testable import HangarUI
@testable import Workspace

/// The rows and the toast under the chat (§3.15), laid out in the column itself.
@MainActor @Suite struct ToastLayoutTests {
    private func window(_ c: NSViewController, width: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = c
        window.setContentSize(NSSize(width: width, height: 600))
        return window
    }

    /// The part of `view` that is `size` big and centred, as drawn.
    private func pixels(_ view: some View, _ size: NSSize, extra: CGFloat) throws -> Data {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: size.width + extra, height: size.height)
        host.layoutSubtreeIfNeeded()
        let part = NSRect(x: extra / 2, y: 0, width: size.width, height: size.height)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: part))
        host.cacheDisplay(in: part, to: rep)
        return try #require(rep.tiffRepresentation)
    }

    /// At the size it asks for itself every row is drawn as with room to spare: no button and no text is cut.
    @Test func rowsAskForAsMuchAsTheyNeed() throws {
        defer { L10n.language = .system }
        let w = try ChatRemovalTests.World(), id = UUID()
        func toast(_ set: (ArchiveUndo) -> Void) -> AnyView {
            let undo = ArchiveUndo(schedule: { _, _ in })
            set(undo)
            return AnyView(UndoToastView(app: w.app, undo: undo) { _ in })
        }
        func row(_ failure: String?, _ retry: Bool) -> AnyView {
            let item = WorktreeRemovals.Item(id: id, name: "Каталог", path: "/x", local: true, failure: failure, canRetry: retry, shown: true)
            return AnyView(WorktreeRemovalToast(item: item, removals: w.app.worktreeRemovals))
        }
        for language in [Language.ru, .en] {
            L10n.language = language
            let views: [(String, AnyView)] = [
                ("one", toast { $0.show(ArchivedChats(ids: [id])) }),
                ("many", toast { $0.show(ArchivedChats(ids: [id, UUID(), UUID()])) }),
                ("message", toast { $0.show(message: "Файл a.txt возвращён") {} }),
                ("retry", row("ssh", true)), ("kept", row("«a.txt»", false)),
                ("report", AnyView(CleanupReportRow(cleaner: w.app.chatCleaner, report: CleanupReport()) {})),
            ]
            for (name, view) in views {
                let size = NSHostingView(rootView: view).fittingSize
                #expect(try pixels(view, size, extra: 0) == pixels(view, size, extra: 40), "\(name) \(language)")
            }
        }
    }

    /// Rows that stay get a strip of their own: the terminals and History end above it.
    @Test func historyEndsAboveTheStayingRows() async throws {
        let w = try ChatRemovalTests.World(), c = TaskColumnController(app: w.app)
        let window = window(c, width: 700)
        c.sessions.isHidden = false
        w.app.interruptedRemoval = "/x/Removing"
        w.app.worktreeRemovals.keep(UUID(), name: "a", path: "/a", local: true, reason: "r", retry: nil) {}
        c.archiveUndo.show(ArchivedChats(ids: [w.chat]))
        let toast = try #require(c.view.subviews.last)
        func rowsTop() -> CGFloat { window.layoutIfNeeded(); return toast.frame.maxY - Theme.toastShadow.radius }
        #expect(await waitUntil { rowsTop() > 3 * Theme.Height.rowLarge && c.sessions.frame.minY >= rowsTop() })
        #expect(c.sessions.frame.minY == c.terminalArea.frame.minY && c.sessions.frame.height > 300)
    }
}
