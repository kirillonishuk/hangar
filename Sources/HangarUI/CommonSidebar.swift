import SwiftUI
import Workspace

/// «Общее» (§3.3, HD-185): pinned chats of every project, chats without a project (spec free-chats §4), servers.
struct CommonSidebar: View {
    let ctx: ActionContext
    let collapsed: Bool

    private var app: AppState { ctx.app }

    var body: some View {
        pinnedSection
        chatsSection
        hostsSection
    }

    /// A click goes to the chat's project tab.
    @ViewBuilder private var pinnedSection: some View {
        let pinned = app.pinnedTasks
        if !pinned.isEmpty {
            SectionHeader(title: L10n.sectionPinned, collapsed: collapsed)
            ForEach(pinned) { task in ChatRow(ctx: ctx, task: task, place: app.placeName(of: task), nests: false, collapsed: collapsed) }
        }
    }

    /// Pinned, open and recent chats, «Все чаты (N)…» when some aren't listed; empty — the header with its «+».
    @ViewBuilder private var chatsSection: some View {
        let rows = app.state.withSubSessions(app.sidebarFreeChats())
        if !rows.isEmpty || !collapsed {
            SectionHeader(title: L10n.sectionChats, collapsed: collapsed, buttonHelp: L10n.help(L10n.newFreeChat, .newFreeChat),
                          buttonAlwaysVisible: app.state.freeChats.isEmpty) { app.newFreeChat() }
            ForEach(rows, id: \.task.id) { row in ChatBlock(ctx: ctx, task: row.task, depth: row.depth, collapsed: collapsed) }
            if app.freeChatsBeyond(rows.map(\.task)) {
                SidebarLinkRow(title: L10n.allFreeChats(app.state.freeChats.count), help: L10n.help(L10n.sessionsViewHelp, .sessions), collapsed: collapsed) {
                    app.showSessionsView(scope: .chats)
                }
            }
        }
    }

    // MARK: Servers

    /// Hosts of remote projects, typed-in terminals and the ssh config (HD-064); hidden when there are none.
    /// A row: server icon, host, state `text3` (project hosts only); a waiting dot when the server needs attention.
    /// A host's terminal («<host> · терминал») sits right under its row.
    @ViewBuilder private var hostsSection: some View {
        let hosts = app.sidebarHosts
        if !hosts.isEmpty {
            SectionHeader(title: L10n.sectionSSHHosts, collapsed: collapsed, buttonHelp: L10n.connectToHost, button: ctx.connectHost)
            ForEach(hosts, id: \.self) { host in
                hostRow(host)
                if let task = app.state.hostShellTask(host: host) { ChatRow(ctx: ctx, task: task, collapsed: collapsed) }
            }
        }
    }

    private func hostRow(_ host: String) -> some View {
        let info = app.remote.hosts[host]
        let items = hostMenuItems(host, app: app, ctx: ctx)
        // Without projects the host has no master or state: a click logs in (or shows its terminal).
        let known = app.sshHosts.contains(host)
        return HoverRow(action: { if known { popUpMenu(items) } else { app.showHostShell(host) } }) { hover in
            GutterRow(collapsed: collapsed, textX: Theme.chatTextX, indent: collapsed ? 0 : Theme.chatIndent, trailing: Theme.projectRowTrailing) {
                IconView(icon: .sshHost, size: Theme.Icon.toolbar)
                    .overlay(alignment: .topTrailing) {
                        // The same corner dot as a rail monogram's: visible in both modes, nothing moves.
                        AttentionDot().opacity(info?.needsAttention == true ? 1 : 0)
                    }
            } expanded: {
                HStack(spacing: Theme.inlineGap) {
                    Text(verbatim: host).lineLimit(1).truncationMode(.middle)
                        .font(Theme.Typography.body.font())
                        .foregroundStyle(Theme.ui.text1)
                    Spacer(minLength: 0)
                    if known {
                        Text(hostStatusLabel(info)).lineLimit(1)
                            .font(Theme.Typography.caption.font())
                            .foregroundStyle(Theme.ui.text3)
                            .padding(.trailing, Theme.sessionRowTrailing - Theme.projectRowTrailing)  // in the chats' column
                            .opacity(hover ? 0 : 1)
                    }
                }
                // «⋯» takes the state's place on hover, no layout change.
                .overlay(alignment: .trailing) {
                    PopoverMenuButton { popoverEntries(items) }
                        .opacity(hover ? 1 : 0)
                        .allowsHitTesting(hover)
                }
            } rail: { EmptyView() }
        }
        .help(known ? hostHelp(host, info) : L10n.openTerminal)
        .popoverContextMenu { popoverEntries(items) }
    }

    /// Why the host is not connected (or that its server needs attention).
    private func hostHelp(_ host: String, _ info: HostInfo?) -> String {
        if info?.needsAttention == true { return L10n.serverTitle(host) + " · " + L10n.checkServer }
        guard let info, info.state != .connected else { return host }
        return host + " · " + hostFailure(host, info).text
    }
}

/// On the corner of a server's or a project's icon: something there needs the user.
struct AttentionDot: View {
    var body: some View {
        Circle().fill(Theme.ui.waiting)
            .frame(width: Theme.railDot, height: Theme.railDot)
            .background(Circle().fill(Theme.ui.bg1).padding(-Theme.railDotBorder))
            .offset(x: Theme.railDotOffset, y: -Theme.railDotOffset)
    }
}
