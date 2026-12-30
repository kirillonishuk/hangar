import AgentStatus
import SwiftUI
import Workspace

/// Rail label: parts split on `-`, `_`, `.`, whitespace and lower→Upper (camelCase) boundaries;
/// first letters of the first two parts, uppercased ("acme-web" → "AW", "shopApi" → "SA", "refactor" → "R").
func monogram(_ name: String) -> String {
    var parts: [String] = []
    var current = ""
    var previousLower = false
    for ch in name {
        if ch.isWhitespace || "-_.".contains(ch) {
            if !current.isEmpty { parts.append(current); current = "" }
            previousLower = false
            continue
        }
        if ch.isUppercase, previousLower, !current.isEmpty { parts.append(current); current = "" }
        current.append(ch)
        previousLower = ch.isLowercase
    }
    if !current.isEmpty { parts.append(current) }
    let letters = parts.prefix(2).compactMap(\.first).map { String($0).uppercased() }
    return letters.isEmpty ? "?" : letters.joined()
}

/// Index among the other items (the list without the dragged one) where the dragged item's center lands.
func dropIndex(heights: [CGFloat], from: Int, dy: CGFloat) -> Int {
    var top: CGFloat = 0
    var centers: [CGFloat] = []
    for h in heights { centers.append(top + h / 2); top += h }
    let dragged = centers[from] + dy
    return centers.indices.filter { $0 != from && centers[$0] < dragged }.count
}

/// The left panel: what the selected tab holds (HD-185) — «Чаты», «Серверы» or a project's chats — or, while «Все, кто ждёт» is on,
/// everyone who needs an answer, whatever the tab.
struct SidebarView: View {
    let app: AppState
    let ctx: ActionContext

    private var collapsed: Bool { app.sidebarRail }

    var body: some View {
        GeometryReader { geo in
            // While collapsed or animating, lay out at the expanded width and clip, so text never reflows.
            let width = collapsed || app.sidebarAnimating ? max(geo.size.width, CGFloat(app.state.sidebarWidth)) : geo.size.width
            // Row highlights keep their inset from the visible edges, also while laid out wider than shown.
            // The rail highlights a square around the tile, the expanded sidebar the whole row.
            let inset = collapsed ? (Theme.sidebarRailWidth - Theme.railHighlight) / 2 : Theme.rowInset
            SidebarColumn {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 0) {
                            if app.state.attentionOnly {
                                WaitingList(ctx: ctx, collapsed: collapsed)
                            } else if let project = app.selectedProject {
                                ProjectSidebar(ctx: ctx, project: project, collapsed: collapsed)
                            } else if app.state.selectedTab == .servers {
                                ServersSidebar(ctx: ctx, collapsed: collapsed)
                            } else {
                                ChatsSidebar(ctx: ctx, collapsed: collapsed)
                            }
                        }
                        .padding(.top, app.state.attentionOnly || app.selectedProject == nil ? 0 : Theme.sectionHeaderTop)
                        .padding(.bottom, hasNewChatRow ? 0 : Theme.sectionGap)
                    }
                    .scrollIndicators(collapsed ? .never : .automatic)
                    // Another tab is another list: it starts from its top.
                    .id(app.state.attentionOnly ? nil : app.state.selectedTab)
                    // Picked by a key, in the palette or in the block below: its row comes into sight.
                    .onChange(of: app.state.selectedTaskId) { _, id in if let id { proxy.scrollTo(id) } }
                }
                VStack(spacing: 0) { if hasNewChatRow { newChatRow.padding(.bottom, Theme.sectionGap) } }
                VStack(spacing: 0) { if !app.state.attentionOnly { WaitingElsewhere(ctx: ctx, collapsed: collapsed) } }
                bottomBar
            }
            .environment(\.rowHighlight, RowHighlight(leading: inset, trailing: width - geo.size.width + inset, radius: Theme.rowRadius))
            .environment(\.rowOwnsDoubleClick, true)
            .frame(width: width, alignment: .leading)
            .frame(width: geo.size.width, alignment: .leading)
            .clipped()
        }
        .font(Theme.Typography.body.font())
        .background(Theme.ui.bg1)
        .ignoresSafeArea()
    }

    private var hasNewChatRow: Bool { !app.state.attentionOnly && app.state.selectedTab != .servers }

    /// Under the last chat, in the rail its icon alone.
    @ViewBuilder private var newChatRow: some View {
        if let project = app.selectedProject {
            let available = app.isAvailable(project)
            SidebarLinkRow(icon: .add, title: L10n.newTask,
                           help: available ? L10n.help(L10n.newTaskHelp, .newTask) : project.host.map(L10n.hostOffline) ?? L10n.folderMissing(project.path),
                           collapsed: collapsed, inRail: true, action: available ? { app.newChat(in: project.id) } : nil)
        } else {
            SidebarLinkRow(icon: .add, title: L10n.newTask, help: L10n.help(L10n.newFreeChat, .newFreeChat), collapsed: collapsed, inRail: true) { app.newFreeChat() }
        }
    }

    // MARK: Footer

    /// What is wrong with the project, its archive, the limits (when any agent has data), then the footer
    /// 44 (§3.3): «История» (lit while shown) and «Настройки» as icons, their names and keys in the tooltips; stacked in the rail.
    private var bottomBar: some View {
        VStack(spacing: 0) {
            if let project = app.selectedProject {
                ProjectProblemRow(ctx: ctx, project: project, collapsed: collapsed)
                if !app.state.attentionOnly { SidebarArchive(ctx: ctx, project: project, collapsed: collapsed) }
            }
            if !app.limitRows.isEmpty {
                Group { if collapsed { LimitsRailTile(app: app) } else { LimitsBlock(app: app) } }
                    .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1) }
            }
            Group {
                if collapsed {
                    VStack(spacing: Theme.Space.s1) { footerButtons(spacer: false) }
                        .padding(.vertical, Theme.Space.s2)
                        .frame(width: Theme.sidebarRailWidth)
                } else {
                    HStack(spacing: Theme.Space.s1) { footerButtons(spacer: true) }
                        .padding(.horizontal, Theme.Space.s3)
                        .frame(height: Theme.sidebarFooterHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1) }
        }
        .background(Theme.ui.bg1)
    }

    @ViewBuilder private func footerButtons(spacer: Bool) -> some View {
        IconButton(icon: .history, size: .regular, on: app.sessionsViewVisible, help: L10n.help(L10n.sessionsViewHelp, .sessions)) {
            app.showSessionsView()
        }
        if spacer { Spacer(minLength: 0) }
        IconButton(icon: .settings, size: .regular, help: L10n.help(L10n.settingsHelp, .settings), action: ctx.openSettings)
    }
}
