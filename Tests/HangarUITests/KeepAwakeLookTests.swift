import Foundation
import Power
import Testing
import Workspace
@testable import HangarUI

@MainActor @Suite struct KeepAwakeLookTests {
    @Test func threeStatesThreeIcons() {
        #expect(KeepAwakeLook(screenOn: false, held: false) == .idle)
        #expect(KeepAwakeLook(screenOn: false, held: true) == .agents)
        #expect(KeepAwakeLook(screenOn: true, held: false) == .screen)
        #expect(KeepAwakeLook(screenOn: true, held: true) == .screen)
        #expect(Set([KeepAwakeLook.idle, .agents, .screen].map(\.icon)).count == 3)
    }

    @Test func toggleBeepsWhenTheSystemRefuses() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("keep-screen-\(UUID().uuidString)")
        let app = AppState(state: WorkspaceState(), store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("config.toml"))
        var beeps = 0
        app.beep = { beeps += 1 }
        app.keepAwake = .inert()
        app.toggleKeepScreenOn()
        #expect(app.keepAwake.screenOn && beeps == 0)
        #expect(shortcutMenuState(.keepScreenOn, app: app) == .on && shortcutMenuState(.chatOnly, app: app) == .off)
        app.toggleKeepScreenOn()
        #expect(!app.keepAwake.screenOn && beeps == 0)
        #expect(shortcutMenuState(.keepScreenOn, app: app) == .off)
        app.keepAwake = KeepAwake(assertions: PowerAssertions(create: { _, _ in nil }, rename: { _, _ in true }, release: { _ in }))
        app.toggleKeepScreenOn()
        #expect(!app.keepAwake.screenOn && beeps == 1)
    }
}
