import Foundation
import Git
import Testing
import Workspace
@testable import HangarUI

@MainActor @Suite struct InspectorLayoutTests {
    /// Up to half the window (HD-162), never under the minimum.
    @Test func widthClamped() {
        #expect(clampInspectorWidth(1000, window: 1200) == 600)
        #expect(clampInspectorWidth(1000, window: 1441) == 720)
        #expect(clampInspectorWidth(100, window: 1200) == 280)
        #expect(clampInspectorWidth(320, window: 1200) == 320)
        #expect(clampInspectorWidth(400, window: 640) == 320)
        #expect(clampInspectorWidth(400, window: 400) == 280)
    }

    private func layout(_ window: CGFloat, inspector: Bool = true, rail: Bool = false, chatOnly: Bool = false,
                        keepInspector: Bool = false, keepSidebar: Bool = false) -> PanelLayout {
        panelLayout(window: window, sidebar: 256, inspector: 320, wantsInspector: inspector, wantsRail: rail, chatOnly: chatOnly,
                    keepInspector: keepInspector, keepSidebar: keepSidebar)
    }

    /// Chat ≥ 420: the inspector goes first, then the sidebar shrinks to its rail; widening brings them back (HD-162).
    @Test func adaptivePanels() {
        // 256 + 1 + 420 + 1 + 320 = 998
        #expect(layout(1440) == PanelLayout(inspector: true, sidebarRail: false))
        #expect(layout(998) == PanelLayout(inspector: true, sidebarRail: false))
        #expect(layout(997) == PanelLayout(inspector: false, sidebarRail: false))
        // 256 + 1 + 420 = 677
        #expect(layout(677) == PanelLayout(inspector: false, sidebarRail: false))
        #expect(layout(676) == PanelLayout(inspector: false, sidebarRail: true))
        #expect(layout(640) == PanelLayout(inspector: false, sidebarRail: true))
        // What the user hid stays hidden; a rail stays a rail at any width.
        #expect(layout(1440, inspector: false) == PanelLayout(inspector: false, sidebarRail: false))
        #expect(layout(1440, rail: true) == PanelLayout(inspector: true, sidebarRail: true))
        // With the sidebar on its rail the inspector fits sooner: 44 + 1 + 420 + 1 + 320 = 786.
        #expect(layout(786, rail: true) == PanelLayout(inspector: true, sidebarRail: true))
        #expect(layout(785, rail: true) == PanelLayout(inspector: false, sidebarRail: true))
    }

    @Test func chatOnlyAndKeptPanels() {
        #expect(layout(1440, chatOnly: true) == PanelLayout(inspector: false, sidebarRail: true))
        // Shown by the user in a narrow window: the inspector stays, the sidebar gives way.
        #expect(layout(760, keepInspector: true) == PanelLayout(inspector: true, sidebarRail: true))
        #expect(layout(640, keepSidebar: true) == PanelLayout(inspector: false, sidebarRail: false))
    }

    /// Shown and hidden again in a window too narrow for it: the user's own choice for a wide window is the same as before (HD-162).
    @Test func aPeekInANarrowWindowIsNoChoice() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-peek-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        for chosen in [false, true] {
            var s = WorkspaceState()
            s.sidebarCollapsed = chosen
            s.inspectorVisible = !chosen
            let app = AppState(state: s, store: StateStore(directory: dir), config: .init(), configURL: dir.appendingPathComponent("c.toml"), socketPath: "/tmp/hg-test/hangar.sock")
            var width: CGFloat = 640
            func fit() {  // the window's part
                let free = layout(width, inspector: app.state.inspectorVisible, rail: app.state.sidebarCollapsed)
                if free.inspector || !app.state.inspectorVisible { app.keepsInspector = false }
                if !free.sidebarRail || app.state.sidebarCollapsed { app.keepsSidebar = false }
                let shown = layout(width, inspector: app.state.inspectorVisible, rail: app.state.sidebarCollapsed, keepInspector: app.keepsInspector, keepSidebar: app.keepsSidebar)
                app.autoHidesInspector = app.state.inspectorVisible && !shown.inspector
                app.autoRailsSidebar = !app.state.sidebarCollapsed && shown.sidebarRail
            }
            app.didChange = fit
            fit()
            #expect(app.sidebarRail && !app.inspectorShown)
            app.toggleSidebar()
            #expect(!app.sidebarRail)
            app.toggleSidebar()
            #expect(app.sidebarRail && app.state.sidebarCollapsed == chosen)
            app.toggleInspector()
            #expect(app.inspectorShown)
            app.toggleInspector()
            #expect(!app.inspectorShown && app.state.inspectorVisible == !chosen)
            width = 1440
            fit()
            #expect(app.sidebarRail == chosen && app.inspectorShown == !chosen)
            // One panel pushes the other out, both ways round, also through «Только чат»; then each is hidden by hand.
            let sidebar = app.toggleSidebar, inspector = app.toggleInspector, chatOnly = app.toggleChatOnly
            for keys in [[inspector, sidebar, sidebar, inspector, inspector], [sidebar, inspector, inspector, sidebar, sidebar],
                         [inspector, sidebar], [sidebar, inspector], [inspector, chatOnly, chatOnly], [sidebar, chatOnly, chatOnly]] {
                width = 640
                fit()
                for key in keys { key() }
                if app.inspectorShown { app.toggleInspector() }
                if !app.sidebarRail { app.toggleSidebar() }
                #expect(app.state.sidebarCollapsed == chosen && app.state.inspectorVisible == !chosen)
                width = 1440
                fit()
                #expect(app.sidebarRail == chosen && app.inspectorShown == !chosen)
            }
            // With room for it the same key is a choice.
            if !chosen { app.toggleSidebar(); #expect(app.state.sidebarCollapsed) }
        }
    }

    @Test func diffNarrowBreakpoint() {
        #expect(diffIsNarrow(width: 899))
        #expect(!diffIsNarrow(width: 900))
        #expect(!diffIsNarrow(width: 0))  // not laid out yet
    }

    @Test func inspectorStrings() {
        defer { L10n.language = .system }
        L10n.language = .ru
        #expect(L10n.segmentChanges(3) == "Изменения 3")
        #expect(L10n.segmentChangesTitle == "Изменения")
        #expect(L10n.changesHintUncommitted == "Не в коммите")
        // The mode chips' tooltips: «Действие — клавиша».
        #expect(L10n.changesHintToBase("main") == "Сравнить с main — ⌥B")
        #expect(L10n.changesHintToUncommitted == "Только не в коммите — ⌥B")
        #expect(L10n.baseMissing("dev") == "Базовая ветка dev не найдена — показано то, что не в коммите")
        #expect(L10n.baseMissingUnknown == "Базовая ветка не найдена — показано то, что не в коммите")
        #expect(L10n.statusTruncated(50) == "Показаны первые 50 изменений")
        L10n.language = .en
        #expect(L10n.changesHintToUncommitted == "Not committed only — ⌥B")
        #expect(L10n.filesTruncated(200_000) == "Not all files shown (over 200,000)")
        #expect(L10n.gitFailed("boom") == "git: boom")
        #expect(L10n.baseMissingUnknown == "Base branch not found — showing what's not committed")
        #expect(L10n.filesTruncated(FileListing.limit) == "Not all files shown (over 200,000)")
    }
}
