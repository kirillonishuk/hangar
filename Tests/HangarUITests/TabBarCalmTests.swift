#if DEBUG
import AppKit
import SwiftUI
import Testing
import TestSupport
@testable import HangarUI
import Workspace

/// The chat's tab row on screen (HD-203): what moves by itself and what only by the user.
@MainActor @Suite struct TabBarCalmTests {
    @MainActor private final class Row {
        let app: AppState, chat: UUID, window: NSWindow
        private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-row-\(UUID())")

        /// `count` shells, the first one active.
        init(tabs count: Int, width: CGFloat) async throws {
            var s = WorkspaceState()
            chat = s.addTask(projectId: s.addProject(name: "p", path: "/tmp"), name: "t")
            for _ in 0..<count { _ = s.addTab(taskId: chat, kind: .shell) }
            s.select(taskId: chat)
            app = AppState(state: s, store: StateStore(directory: dir), config: .init(), configURL: dir.appendingPathComponent("c.toml"), socketPath: "/tmp/hg-test/hangar.sock")
            app.keepAwake = .inert()
            let first = app.state.tasks[0].tabs[0].id
            app.activate(tabId: first)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: TabBarView(app: app, ctx: ActionContext(app: app)))
            for (i, t) in tabs.enumerated() { app.setTitle("terminal number \(i)", leafId: t.root.leaves[0].id) }
            await settle()
            try #require(app.tabFrames.count == count)
        }

        var tabs: [Workspace.Tab] { app.state.tasks[0].tabs }
        func frame(_ t: UUID) -> CGRect { app.tabFrames[t] ?? .zero }
        func shows(_ t: UUID, in width: CGFloat) -> Bool { frame(t).width > 0 && frame(t).minX >= 0 && frame(t).maxX <= width }
        func title(_ i: Int, _ text: String) { app.setTitle(text, leafId: tabs[i].root.leaves[0].id) }

        /// Until the tabs stand where they stood for a while.
        func settle() async {
            var last: [UUID: CGRect] = [:], same = 0
            for _ in 0..<200 where same < 6 {
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(15))
                same = app.tabFrames == last && !last.isEmpty ? same + 1 : 0
                last = app.tabFrames
            }
        }

        func close() {
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// The user looked away from the active tab: a longer title in another tab, a closed tab or a wider window don't
    /// bring the row back to it, or the next «×» would close a tab that has just come under the pointer.
    @Test(arguments: [false, true]) func theRowStaysWhereTheUserLeftIt(pointer: Bool) async throws {
        let row = try await Row(tabs: 15, width: 800)
        defer { row.close() }
        for _ in 0..<200 { row.app.tabBarAutoScroll?(790) }
        await row.settle()
        row.app.debugHoverTabs = pointer
        await row.settle()
        let ids = row.tabs.map(\.id), seen = row.frame(ids[13])
        try #require(row.frame(ids[0]).maxX <= 0 && seen.minX > 0 && seen.maxX < 800)
        row.title(2, "a much longer title of a background terminal")
        await row.settle()
        #expect(row.frame(ids[13]) == seen)
        row.app.perform { $0.closeTab(taskId: row.chat, tabId: ids[3]) }
        await row.settle()
        #expect(row.frame(ids[0]).maxX <= 0 && row.frame(ids[13]) == seen)
        row.app.debugHoverTabs = false
        await row.settle()
        #expect(row.frame(ids[0]).maxX <= 0)
        row.window.setContentSize(NSSize(width: 840, height: 60))
        await row.settle()
        #expect(row.frame(ids[0]).maxX <= 0)
        // Choosing a tab shows it, and from then on the row follows it.
        row.app.activate(tabId: ids[1])
        await row.settle()
        #expect(row.frame(ids[1]).minX >= 0)
    }

    /// One long command must not squeeze the others for the rest of the day: only a row with room for all keeps its width.
    @Test func aPassingTitleLeavesNothingInACrowdedRow() async throws {
        let row = try await Row(tabs: 4, width: 900)
        defer { row.close() }
        let before = row.app.tabFrames
        row.title(1, "find . -name '*.swift' -not -path './.build/*' -print0 | xargs -0 grep -n something")
        await row.settle()
        #expect(row.app.tabFrames != before)
        row.title(1, "terminal number 1")
        await row.settle()
        #expect(row.app.tabFrames == before)

        let roomy = try await Row(tabs: 2, width: 1200)
        defer { roomy.close() }
        roomy.title(1, "swift build --build-tests")
        await roomy.settle()
        let wide = roomy.app.tabFrames
        roomy.title(1, "zsh")
        await roomy.settle()
        #expect(roomy.app.tabFrames == wide)
    }

    /// The keys act while the pointer rests on the row: the tab they choose comes into view, in another chat too.
    @Test func theKeysChooseATabUnderThePointer() async throws {
        let row = try await Row(tabs: 15, width: 800)
        defer { row.close() }
        var other = UUID()
        row.app.perform { s in
            other = s.addTask(projectId: s.projects[0].id, name: "other")
            for _ in 0..<15 { _ = s.addTab(taskId: other, kind: .shell) }
            s.select(taskId: row.chat)
        }
        await row.settle()
        for _ in 0..<200 { row.app.tabBarAutoScroll?(790) }
        await row.settle()
        row.app.debugHoverTabs = true
        await row.settle()
        row.app.perform { $0.select(taskId: other) }
        await row.settle()
        let task = try #require(row.app.state.tasks.first { $0.id == other })
        try #require(task.activeTabId == task.tabs[14].id)
        #expect(row.shows(task.tabs[14].id, in: 800))
        #expect(!row.shows(task.tabs[0].id, in: 800))

        // One tab a page: the active one is closed, the next active one is seen.
        let small = try await Row(tabs: 5, width: 250)
        defer { small.close() }
        small.app.activate(tabId: small.tabs[3].id)
        await small.settle()
        small.app.debugHoverTabs = true
        await small.settle()
        for _ in 0..<3 {
            let active = try #require(small.app.state.tasks[0].activeTabId)
            small.app.perform { $0.closeTab(taskId: small.chat, tabId: active) }
            await small.settle()
            let next = try #require(small.app.state.tasks[0].activeTabId)
            #expect(small.shows(next, in: 250))
        }
    }

    /// A drag in a scrolled row: the tab stays under the pointer while the row scrolls, and lands where it is dropped.
    @Test func aTabIsDraggedInAScrolledRow() async throws {
        let row = try await Row(tabs: 15, width: 800)
        defer { row.close() }
        for _ in 0..<200 { row.app.tabBarAutoScroll?(790) }
        await row.settle()
        let ids = row.tabs.map(\.id), middle = CGPoint(x: 400, y: 50)
        // Over the next tab's middle: they change places.
        let near = row.frame(ids[12]), step = row.frame(ids[13]).width * 0.6 + Theme.tabGap
        row.app.debugTabDrag?(ids[12], step, middle)
        await row.settle()
        #expect(abs(row.frame(ids[12]).minX - near.minX - step) < 0.5)
        row.app.debugTabDrag?(ids[12], step, nil)
        await row.settle()
        #expect(row.tabs.map(\.id) == Array(ids[..<12]) + [ids[13], ids[12], ids[14]])

        // Held at the left edge: the row scrolls to its start under the tab.
        let from = row.frame(ids[14]).minX, dx = 210 - from
        for _ in 0..<200 { row.app.debugTabDrag?(ids[14], dx, CGPoint(x: 10, y: 50)) }
        await row.settle()
        #expect(row.shows(ids[0], in: 800))
        #expect(abs(row.frame(ids[14]).minX - 210) < 0.5)
        row.app.debugTabDrag?(ids[14], dx, nil)
        await row.settle()
        let landed = try #require(row.tabs.firstIndex { $0.id == ids[14] })
        #expect((1...3).contains(landed), "\(landed)")
        #expect(row.tabs.map(\.id).filter { $0 != ids[14] } == Array(ids[..<12]) + [ids[13], ids[12]])
    }

    /// Something else in the bar changed under the pointer: the row is shared once and holds again.
    @Test func theHoldOutlivesTheRestOfTheBar() async throws {
        let row = try await Row(tabs: 7, width: 900)
        defer { row.close() }
        row.app.perform { $0.sidebarCollapsed = true }
        row.app.debugHoverTabs = true
        await row.settle()
        row.app.perform { $0.renameTask(id: row.chat, name: "a chat with another name") }
        await row.settle()
        let ids = row.tabs.map(\.id), before = row.frame(ids[1])
        for i in [4, 5, 6] { row.app.perform { $0.closeTab(taskId: row.chat, tabId: ids[i]) } }
        await row.settle()
        #expect(row.frame(ids[1]) == before)
        row.app.debugHoverTabs = false
        await row.settle()
        #expect(row.frame(ids[1]).width > before.width)
    }
}
#endif
