import AgentStatus
import AppKit
import Observation
import SwiftUI
import Workspace

/// The selected chat's name for the window bar; nil when none is selected. History shown over it: «История» (HD-160),
/// a host's terminal — «devbox · терминал».
@MainActor func windowTitle(_ s: WorkspaceState, history: Bool = false) -> String? {
    if history { return L10n.sessionsTitle }
    guard let id = s.selectedTaskId, let task = s.tasks.first(where: { $0.id == id && !$0.archived }) else { return nil }
    return s.hostShell(ofTask: id).map { L10n.hostTerminal($0.host) } ?? task.name
}

/// The traffic lights, read from the real buttons: the bar's content starts after them, on their centre line.
@MainActor @Observable final class TitleBarMetrics {
    /// Centre of the traffic lights, down from the top of the window, and their right edge; nil while they are hidden
    /// (full screen).
    var lightsCenterY: CGFloat?
    var lightsMaxX: CGFloat = 0

    /// Shift from the bar's own middle to the traffic lights' centre line (0 when there are none).
    var offsetY: CGFloat { titlebarOffset(lightsCenterY: lightsCenterY, barHeight: Theme.Height.barTabs) }
    /// Where the bar's content starts: 12 after the lights, 8 from the window's edge without them.
    var leading: CGFloat { lightsCenterY == nil ? Theme.Space.s2 : lightsMaxX + Theme.Space.s3 }

    func update(from window: NSWindow?) {
        guard let window, !window.styleMask.contains(.fullScreen), let close = window.standardWindowButton(.closeButton),
              let zoom = window.standardWindowButton(.zoomButton), !close.isHidden, let content = window.contentView else {
            lightsCenterY = nil
            return
        }
        let r = content.convert(close.convert(close.bounds, to: nil), from: nil)
        let c = content.isFlipped ? r.midY : content.bounds.height - r.midY
        let maxX = content.convert(zoom.convert(zoom.bounds, to: nil), from: nil).maxX
        if lightsCenterY != c { lightsCenterY = c }
        if lightsMaxX != maxX { lightsMaxX = maxX }
    }
}

func titlebarOffset(lightsCenterY: CGFloat?, barHeight: CGFloat) -> CGFloat {
    lightsCenterY.map { $0 - barHeight / 2 } ?? 0
}

/// The window bar (design system §3.1): 36 across the whole window, over the sidebar too — the traffic lights, the sidebar
/// toggle, the chat's name; on the right «Обновить до X» and «не спать» while they apply, the bell and the inspector
/// toggle. Empty space drags the window; double-click follows the system setting.
struct WindowTitleBar: View {
    let app: AppState
    let metrics: TitleBarMetrics
    let inboxAction: InboxAction
    let toggleSidebar: () -> Void
    var openSettings: (SettingsCategory) -> Void = { _ in }
    @State private var keepAwakeAnchor = MenuAnchor()

    var body: some View {
        HStack(spacing: Theme.Space.s2) {
            IconButton(icon: .sidebarLeft, size: .regular,
                       help: L10n.help(app.sidebarRail ? L10n.expandSidebarHelp : L10n.collapseSidebarHelp, .toggleSidebar),
                       action: toggleSidebar)
            title
            Spacer(minLength: 0)
            trailing
        }
        .padding(.leading, metrics.leading)
        .padding(.trailing, Theme.Space.s3)
        .offset(y: metrics.offsetY)
        .frame(maxWidth: .infinity, minHeight: Theme.Height.barTabs, maxHeight: Theme.Height.barTabs)
        .background(WindowDragArea())
        .background { Theme.ui.bg1.overlay(alignment: .bottom) { Rectangle().fill(Theme.ui.line).frame(height: 1) } }
        .ignoresSafeArea()
    }

    @ViewBuilder private var title: some View {
        let history = app.sessionsViewVisible
        if let t = windowTitle(app.state, history: history) {
            Text(verbatim: t)
                .font(Theme.Typography.body.font(.semibold))
                .foregroundStyle(Theme.ui.text0)
                .lineLimit(1)
                .truncationMode(.tail)
                .allowsHitTesting(false)
                // The text lets clicks through to a drag area of its own: it still drags the window, shows the full name
                // and renames on a double-click, as F2 (HD-160).
                .background(titleDragArea(t, history: history))
        }
    }

    private func titleDragArea(_ title: String, history: Bool) -> WindowDragArea {
        history ? WindowDragArea() : WindowDragArea(toolTip: title, onDoubleClick: { renameSelected() })
    }

    /// Double-click on the title: rename the chat like F2; false — nothing to rename (the window zooms as elsewhere).
    private func renameSelected() -> Bool {
        guard let task = app.selectedTask, Action.rename.isEnabled(for: .task(task.id), app: app) else { return false }
        Action.rename.perform(.task(task.id), ActionContext(app: app))
        return true
    }

    private func keepAwakeMenu() {
        PopoverMenu.show([
            .item(PopoverMenuItem(title: L10n.keepAwakeShort, checked: app.config.keepAwake) {
                let on = !app.config.keepAwake
                do { try app.setConfig("keep_awake", flag: on) { $0.keepAwake = on } } catch { app.beep() }
            }),
            .separator,
            .item(PopoverMenuItem(title: L10n.settingsEllipsis) { openSettings(.general) }),
        ], below: keepAwakeAnchor.view)
    }

    @ViewBuilder private var trailing: some View {
        // «Обновить до 0.9.0» (HD-086): only while there is an offer; opens the update sheet.
        if let offer = app.updates.pill {
            Button { app.updates.onShow?() } label: {
                Text(verbatim: L10n.updateTo(offer.version))
                    .font(Theme.Typography.secondary.font())
                    .foregroundStyle(Theme.ui.accentText)
                    .lineLimit(1)
                    .padding(.horizontal, Theme.Space.s2)
                    .frame(height: Theme.Height.controlSmall)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(Theme.ui.accent.opacity(Theme.Opacity.fill)))
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .pointingHand()
            .help(L10n.updateAvailableHelp)
        }
        // «Не спать» only while sleep is held; a click: turn it off or open its setting (Settings → Общие, HD-160).
        // Its place is always kept: agents starting and stopping must not move the bar.
        let keep = app.keepAwake
        if !showsKeepAwake(enabled: app.config.keepAwake, held: keep.held) {
            Color.clear.frame(width: Theme.Height.controlRegular, height: Theme.Height.controlRegular).allowsHitTesting(false)
        } else {
            IconButton(icon: .keepAwake, size: .regular, help: L10n.keepAwakeHelp(enabled: true, held: true, working: keep.working),
                       action: keepAwakeMenu)
                .background(MenuAnchorView(anchor: keepAwakeAnchor))
                #if DEBUG
                .onAppear { debugKeepAwakeOpen = keepAwakeMenu }
                #endif
        }
        InboxBell(app: app, act: inboxAction)
        // History covers the chat and the inspector: no toggle for what is not there (HD-160).
        if !app.sessionsViewVisible {
            IconButton(icon: .sidebarRight, size: .regular, help: L10n.help(L10n.inspectorHelp, .toggleInspector)) {
                app.toggleInspector()
            }
        }
    }
}

/// The bar's «не спать»: only while the sleep assertion is actually held for working agents.
func showsKeepAwake(enabled: Bool, held: Bool) -> Bool { enabled && held }

#if DEBUG
/// Debug channel `keepAwakeMenu`: as a click on the bar's «не спать».
@MainActor var debugKeepAwakeOpen: (() -> Void)?
#endif

/// The bell (§3.1, §3.16): 16 in a 28 box; the count of what waits (permission, question, error — the Dock's number)
/// is a red 14 badge on its corner. Opens the inbox.
struct InboxBell: View {
    let app: AppState
    let act: InboxAction

    var body: some View {
        let count = attentionCount(app.attentionItems)
        Button { app.inboxClicked() } label: {
            IconView(icon: .bell, size: Theme.Icon.toolbar)
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text(verbatim: count > 99 ? "99+" : "\(count)")
                            .font(Theme.Typography.caption.font(.semibold).monospacedDigit())
                            .foregroundStyle(Theme.ui.onAccent)
                            .padding(.horizontal, Theme.Space.s1)
                            .frame(minWidth: Theme.Inbox.badge, minHeight: Theme.Inbox.badge, maxHeight: Theme.Inbox.badge)
                            .background(Capsule().fill(Theme.ui.failed))
                            .fixedSize()
                            .offset(x: Theme.Space.iconGap, y: -Theme.Space.s1)
                    }
                }
        }
        .buttonStyle(IconButtonStyle(size: .regular))
        .help(L10n.inbox)
        .accessibilityLabel(count > 0 ? "\(L10n.inbox), \(count)" : L10n.inbox)
        .popover(isPresented: Binding(get: { app.inboxShown }, set: { app.setInboxShown($0) }), arrowEdge: .bottom) {
            InboxPopover(app: app, act: act)
        }
    }
}
