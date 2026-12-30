import AgentStatus
import AppKit
import Observation
import SwiftUI
import Workspace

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
/// toggle, the project tabs; darker than what lies below, only the selected tab is of its colour (HD-200); on the right «Обновить до X» while it applies, the cup, the bell and the inspector
/// toggle. Empty space drags the window; double-click follows the system setting.
struct WindowTitleBar: View {
    let app: AppState
    let ctx: ActionContext
    let metrics: TitleBarMetrics
    let inboxAction: InboxAction
    let toggleSidebar: () -> Void
    var openSettings: (SettingsCategory) -> Void = { _ in }

    var body: some View {
        GeometryReader { geo in bar(width: geo.size.width) }
            .frame(maxWidth: .infinity, minHeight: Theme.Height.barTabs, maxHeight: Theme.Height.barTabs)
            .background(WindowDragArea())
            .background { Theme.ui.bg0.overlay(alignment: .bottom) { Rectangle().fill(Theme.ui.line).frame(height: 1) } }
            .ignoresSafeArea()
    }

    private func bar(width: CGFloat) -> some View {
        HStack(spacing: Theme.Space.s2) {
            IconButton(icon: .sidebarLeft, size: .regular,
                       help: L10n.help(app.sidebarRail ? L10n.expandSidebarHelp : L10n.collapseSidebarHelp, .toggleSidebar),
                       action: toggleSidebar)
            ProjectTabsView(app: app, ctx: ctx)
            trailing(width: width)
        }
        .padding(.leading, metrics.leading)
        .padding(.trailing, Theme.Space.s3)
        .offset(y: metrics.offsetY)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private func trailing(width: CGFloat) -> some View {
        // «Обновить до 0.9.0» (HD-086): only while there is an offer; opens the update sheet. An icon in a narrow bar.
        if let offer = app.updates.pill {
            let title = L10n.updateTo(offer.version)
            let own = ceil((title as NSString).size(withAttributes: [.font: Theme.Typography.secondary.nsFont()]).width) + 2 * Theme.Space.s2
            let named = ProjectStrip.namesUpdate(width: width, leading: metrics.leading, offer: own, icons: app.sessionsViewVisible ? 2 : 3,
                                                  fixed: app.hasServers ? 2 : 1)
            Button { app.updates.onShow?() } label: {
                Group {
                    if named { Text(verbatim: title).font(Theme.Typography.secondary.font()).lineLimit(1) } else { IconView(icon: .refresh, size: Theme.Icon.row) }
                }
                    .foregroundStyle(Theme.ui.accentText)
                    .padding(.horizontal, Theme.Space.s2)
                    .frame(height: Theme.Height.controlSmall)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(Theme.ui.accent.opacity(Theme.Opacity.fill)))
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .pointingHand()
            .help(named ? L10n.updateAvailableHelp : "\(title)\n\(L10n.updateAvailableHelp)")
        }
        KeepAwakeButton(app: app, openSettings: openSettings)
        InboxBell(app: app, act: inboxAction)
        // History covers the chat and the inspector: no toggle for what is not there (HD-160).
        if !app.sessionsViewVisible {
            IconButton(icon: .sidebarRight, size: .regular, help: L10n.help(L10n.inspectorHelp, .toggleInspector)) {
                app.toggleInspector()
            }
        }
    }
}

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
