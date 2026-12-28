import AgentStatus
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import HangarUI
import Workspace

/// The window bar (design system §3.1): the chat's title, where its parts go; the editor header's language.
@MainActor @Suite struct WindowChromeTests {
    private func state() -> (WorkspaceState, project: UUID, task: UUID) {
        var s = WorkspaceState()
        let p = s.addProject(name: "acme-web", path: "/f")
        let t = s.addTask(projectId: p, name: "redesign-v1", mode: .worktree(path: "/f/.wt/r", branch: "feat/redesign-v1", base: "main"))
        s.select(taskId: t)
        return (s, p, t)
    }

    // MARK: Title

    @Test func titleIsTheChatHistoryOrHost() {
        defer { L10n.language = .system }
        L10n.language = .en
        var (s, _, _) = state()
        #expect(windowTitle(s) == "redesign-v1")
        #expect(windowTitle(s, history: true) == L10n.sessionsTitle)
        s.select(taskId: s.openHostShell(host: "devbox").task)
        #expect(windowTitle(s) == "devbox · terminal")
        s.select(taskId: nil)
        #expect(windowTitle(s) == nil)
    }

    // MARK: Layout

    /// The bar's content starts 12 after the traffic lights, 8 from the edge in full screen, and sits on their centre line.
    @Test func barStartsAfterTheLights() {
        let m = TitleBarMetrics()
        #expect(m.leading == 8 && m.offsetY == 0)
        m.lightsMaxX = 79
        m.lightsCenterY = 18
        #expect(m.leading == 91 && m.offsetY == 0)
        m.lightsCenterY = 16
        #expect(m.offsetY == -2)
    }

    /// The bar on top, everything else under it: nothing of the split lies beneath the bar.
    @Test func barIsAboveTheSplit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-chrome-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(state: WorkspaceState(), store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        let split = NSSplitViewController()
        split.addSplitViewItem(NSSplitViewItem(viewController: NSHostingController(rootView: EmptyView())))
        let root = WindowRootController(app: app, split: split)
        root.view.frame = NSRect(x: 0, y: 0, width: 640, height: 500)
        root.view.layoutSubtreeIfNeeded()
        #expect(root.titleBar.frame == NSRect(x: 0, y: 464, width: 640, height: 36))
        #expect(split.view.frame == NSRect(x: 0, y: 0, width: 640, height: 464))
    }

    @Test func fileCountPlurals() {
        defer { L10n.language = .system }
        L10n.language = .ru
        let ru = [1: "1 файл", 2: "2 файла", 4: "4 файла", 5: "5 файлов", 11: "11 файлов", 12: "12 файлов",
                  21: "21 файл", 22: "22 файла", 111: "111 файлов"]
        for (n, text) in ru { #expect(L10n.fileCount(n) == text) }
        L10n.language = .en
        #expect(L10n.fileCount(1) == "1 file")
        #expect(L10n.fileCount(3) == "3 files")
    }

    @Test func nextWorkingWrapsAfterTheCurrent() {
        let a = UUID(), b = UUID(), c = UUID()
        #expect(nextWorking([a, b, c], working: [a, c], after: a) == c)
        #expect(nextWorking([a, b, c], working: [a, c], after: c) == a)
        #expect(nextWorking([a, b, c], working: [b], after: nil) == b)
        #expect(nextWorking([a, b, c], working: [], after: a) == nil)
    }

    /// The editor header's language when no language server reports: TS/JS and the LSP languages, else nothing.
    @Test func editorProcessLabel() {
        defer { L10n.language = .system }
        L10n.language = .ru
        func leaf(_ file: String?) -> Leaf { Leaf(kind: .editor, cwd: "/w", openFile: file) }
        #expect(editorStatusLabel(leaf("/w/src/a.ts")) == "TypeScript")
        #expect(editorStatusLabel(leaf("/w/src/App.tsx")) == "TypeScript")
        #expect(editorStatusLabel(leaf("/w/src/a.mjs")) == "JavaScript")
        #expect(editorStatusLabel(leaf("/w/README.md")) == nil)
        #expect(editorStatusLabel(leaf(nil)) == nil)
    }
}
