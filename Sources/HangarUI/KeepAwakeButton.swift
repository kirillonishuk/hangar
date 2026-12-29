import Power
import SwiftUI

/// What the cup shows; the user's own switch wins over the agents.
enum KeepAwakeLook: Equatable {
    case idle, agents, screen

    init(screenOn: Bool, held: Bool) { self = screenOn ? .screen : held ? .agents : .idle }

    /// Told apart by shape: an empty cup, a steaming one, a full steaming one (on a pressed plate).
    var icon: Icon {
        switch self {
        case .idle: .cupEmpty
        case .agents: .keepAwake
        case .screen: .cupFull
        }
    }
}

/// The window bar's cup (HD-189), always there: a click keeps the screen on or lets it go; the right click also has
/// the automatic «не засыпать, пока агенты работают» (HD-160).
struct KeepAwakeButton: View {
    let app: AppState
    let openSettings: (SettingsCategory) -> Void

    var body: some View {
        let keep = app.keepAwake
        let look = KeepAwakeLook(screenOn: keep.screenOn, held: keep.held)
        IconButton(icon: look.icon, size: .regular, on: look == .screen, help: L10n.keepAwakeHelp(look, working: keep.working)) {
            app.toggleKeepScreenOn()
        }
        .popoverContextMenu(width: Theme.menuWidthWide) { keepAwakeMenu(app: app, openSettings: openSettings) }
    }
}

@MainActor func keepAwakeMenu(app: AppState, openSettings: @escaping (SettingsCategory) -> Void) -> [PopoverMenuEntry] {
    [
        .item(PopoverMenuItem(title: L10n.keepScreenOn, checked: app.keepAwake.screenOn) { app.toggleKeepScreenOn() }),
        .item(PopoverMenuItem(title: L10n.keepAwakeTitle, checked: app.config.keepAwake) {
            let on = !app.config.keepAwake
            do { try app.setConfig("keep_awake", flag: on) { $0.keepAwake = on } } catch { app.beep() }
        }),
        .separator,
        .item(PopoverMenuItem(title: L10n.settingsEllipsis) { openSettings(.general) }),
    ]
}
