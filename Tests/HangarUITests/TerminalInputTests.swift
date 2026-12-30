import AgentStatus
import AppKit
import Carbon.HIToolbox
import ControlServer
@testable import Exec
import Foundation
@testable import GhosttyBridge
@testable import HangarUI
import Testing
import Workspace

/// Input in a terminal takes «Разрешить» away (HD-181): it presses ↩ in whatever dialog is there.
@MainActor @Suite struct TerminalInputTests {
    // MARK: Every way in reaches onInput (no Ghostty here: the view has no surface)

    private func counted(_ act: (TerminalSurfaceView) -> Void) -> Int {
        let view = TerminalSurfaceView(spec: LaunchSpec(command: "/bin/true", cwd: "/tmp", env: [:]))
        var n = 0
        view.onInput = { n += 1 }
        act(view)
        return n
    }

    private func key(_ code: Int, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: "м", charactersIgnoringModifiers: "м", isARepeat: false, keyCode: UInt16(code)))
    }

    private func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func pasteIsInput() throws {
        let paste = try key(kVK_ANSI_V, .command)
        #expect(counted { $0.focused = true; _ = $0.performKeyEquivalent(with: paste) } == 1)
        #expect(counted { $0.focused = false; _ = $0.performKeyEquivalent(with: paste) } == 0)
        #expect(counted { $0.paste(nil) } == 1)
        // Handled by Hangar (an image for the agent): it lands in the terminal just the same.
        #expect(counted { $0.onPaste = { true }; $0.paste(nil) } == 1)
        // Copying is not input.
        let copy = try key(kVK_ANSI_C, .command)
        #expect(counted { $0.focused = true; _ = $0.performKeyEquivalent(with: copy); $0.copy(nil); $0.selectAll(nil) } == 0)
    }

    @Test func mousePressesAndWheelAreInput() throws {
        let left = try mouse(.leftMouseDown), right = try mouse(.rightMouseDown), other = try mouse(.otherMouseDown)
        #expect(counted { $0.mouseDown(with: left) } == 1)
        #expect(counted { $0.rightMouseDown(with: right) } == 1)
        #expect(counted { $0.otherMouseDown(with: other) } == 1)
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)
            .flatMap(NSEvent.init(cgEvent:)))
        #expect(counted { $0.scrollWheel(with: wheel) } == 1)
        let moved = try mouse(.mouseMoved), up = try mouse(.leftMouseUp)
        #expect(counted { $0.mouseMoved(with: moved); $0.mouseUp(with: up) } == 0)
        // A click is nothing typed: a login that failed at once is still retried (HD-124).
        let view = TerminalSurfaceView(spec: LaunchSpec(command: "/bin/true", cwd: "/tmp", env: [:]))
        var typed = 0
        view.onTyped = { typed += 1 }
        view.mouseDown(with: left)
        view.scrollWheel(with: wheel)
        #expect(!view.hadInput && typed == 0)
        view.paste(nil)
        #expect(view.hadInput && typed == 1)
    }

    // MARK: …and from there the status, on both surfaces

    private func make() -> (app: AppState, area: TerminalArea, tab: Leaf, drawer: Leaf, tabId: UUID) {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/tmp")
        let t = s.addTask(projectId: p, name: "t")
        let tab = s.addTab(taskId: t, kind: .claude)
        s.toggleDrawer(taskId: t)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-input-\(UUID())")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(),
                           configURL: dir.appendingPathComponent("c.toml"), socketPath: "/tmp/hg-test/hangar.sock")
        app.keepAwake = .inert()
        app.codexRead = nil
        let task = app.state.tasks[0]
        return (app, TerminalArea(app: app), task.tabs[0].root.leaves[0], task.drawer.leaf!, tab)
    }

    /// Codex asked by a bell and still waits: a click, the wheel or a reconnected ssh answer nothing (HD-200).
    @Test func onlyTypingEndsABellsQuestion() throws {
        let f = make()
        var codex = UUID()
        f.app.perform { codex = $0.addTab(taskId: $0.tasks[0].id, kind: .codex) }
        f.area.startHidden(tabId: codex)
        let leaf = try #require(f.app.state.tasks[0].tabs.last).root.leaves[0].id
        let view = try #require(f.area.leafViews[leaf])
        for act in [{ view.onInput?() }, { view.onRelaunch?(true) }] {
            view.onBell?()
            act()
            #expect(f.app.state(ofLeaf: leaf) == .waiting && f.app.attentionItems.map(\.leafId) == [leaf])
        }
        view.onTyped?()
        #expect(f.app.state(ofLeaf: leaf) == .idle && f.app.attentionItems.isEmpty)
    }

    private func asks(_ app: AppState, _ leaf: UUID, _ tab: UUID) -> UUID? {
        var m = EventMessage(tab: tab, leaf: leaf, kind: .permissionRequest)
        (m.tool, m.command, m.fingerprint) = ("Bash", "make", "0123456789abcdef")
        app.handle(.event(m))
        let key = app.statuses.status(leaf).attention?.requestKey
        #expect(app.statuses.status(leaf).canAllow(key))
        return key
    }

    @Test func inputAndReattachTakeAllowAwayInATab() throws {
        let f = make()
        f.area.startHidden(tabId: f.tabId)
        let view = try #require(f.area.leafViews[f.tab.id])
        for act in [{ view.onInput?() }, { view.onRelaunch?(true) }] {
            let key = asks(f.app, f.tab.id, f.tabId)
            act()
            #expect(!f.app.statuses.status(f.tab.id).canAllow(key) && f.app.state(ofLeaf: f.tab.id) == .waiting)
            f.app.signal(.relaunched, leaf: f.tab.id)
        }
    }

    @Test func inputAndReattachTakeAllowAwayInTheDrawer() throws {
        let f = make()
        f.area.drawer.startHidden(leafId: f.drawer.id)
        let view = try #require(f.area.drawer.leaves.first)
        for act in [{ view.onInput?() }, { view.onRelaunch?(true) }] {
            let key = asks(f.app, f.drawer.id, f.drawer.id)
            act()
            #expect(!f.app.statuses.status(f.drawer.id).canAllow(key) && f.app.state(ofLeaf: f.drawer.id) == .waiting)
            f.app.signal(.relaunched, leaf: f.drawer.id)
        }
    }
}
