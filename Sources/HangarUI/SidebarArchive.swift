import SwiftUI
import Workspace

extension AppState {
    /// The project's closed chats, the last closed first.
    func archivedChats(_ projectId: UUID) -> [ClosedSessionRow] { project(projectId).map { closedSessionRows(state.tasks, projects: [$0]) } ?? [] }

    func toggleArchive(_ projectId: UUID) { archiveShown = archiveShown == projectId ? nil : projectId }

    /// A server's chat comes back only over its connection (as in History).
    func canRestore(in project: Project) -> Bool { project.host.map { remote.hosts[$0]?.state == .connected } ?? true }
}

/// «Архив» above the limits (HD-204): out of the chats' way, absent while empty. It opens upwards with the project's last closed
/// chats, so nothing above it moves under the pointer. Not in the rail: History is right below.
struct SidebarArchive: View {
    let ctx: ActionContext
    let project: Project
    let collapsed: Bool

    var body: some View {
        let app = ctx.app, chats = app.archivedChats(project.id)
        if !collapsed, !chats.isEmpty {
            let open = app.archiveShown == project.id
            VStack(spacing: 0) {
                if open {
                    ViewThatFits(in: .vertical) {
                        rows(chats, Theme.archiveRows)
                        rows(chats, 3)
                        rows(chats, 2)
                        rows(chats, 1)
                        rows(chats, 0)
                    }
                }
                HoverRow(action: { app.toggleArchive(project.id) }) { _ in
                    GutterRow(collapsed: false, textX: Theme.chatTextX, indent: Theme.chatIndent, trailing: Theme.sessionRowTrailing) {
                        IconView(icon: .archive, size: Theme.Icon.row, tint: Theme.ui.text2)
                    } expanded: {
                        HStack(spacing: Theme.rowEndGap) {
                            Text(L10n.archiveRow).foregroundStyle(Theme.ui.text2)
                            Spacer(minLength: 0)
                            Text(verbatim: "\(chats.count)").font(Theme.Typography.caption.font().monospacedDigit()).foregroundStyle(Theme.ui.text3)
                            IconView(icon: open ? .chevronDown : .chevronUp, size: Theme.Icon.inline, tint: Theme.ui.text3)
                        }
                    } rail: { EmptyView() }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .help(open ? L10n.archiveHide : L10n.archiveShow)
            }
            .padding(.vertical, Theme.Space.s1)
            .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1) }
        }
    }

    private func rows(_ chats: [ClosedSessionRow], _ count: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(chats.prefix(count)) { ArchivedChatRow(ctx: ctx, project: project, chat: $0) }
            if chats.count > count {
                SidebarLinkRow(title: L10n.archiveAll(chats.count), help: L10n.help(L10n.sessionsViewHelp, .sessions), collapsed: false) {
                    ctx.app.showSessionsView(projectId: project.id)
                }
            }
        }
    }
}

/// A closed chat: its name and when it was closed; on hover «Вернуть» takes the date's place. A click returns and opens it.
private struct ArchivedChatRow: View {
    let ctx: ActionContext
    let project: Project
    let chat: ClosedSessionRow

    var body: some View {
        let app = ctx.app, comes = app.restoring.contains(chat.id), can = app.canRestore(in: project) && !comes
        HoverRow(action: can ? { Task { await restoreArchivedTask(chat.id, ctx: ctx, reselect: true) } } : nil, forceHover: forcedHover) { hover in
            GutterRow(collapsed: false, textX: Theme.chatTextX, indent: Theme.chatIndent, trailing: Theme.sessionRowTrailing) { EmptyView() } expanded: {
                HStack(spacing: Theme.rowEndGap) {
                    Text(verbatim: chat.name).lineLimit(1).truncationMode(.tail).foregroundStyle(Theme.ui.text2)
                    Spacer(minLength: 0)
                    let back = hover && can
                    Text(verbatim: comes ? L10n.archiveReturning : back ? L10n.archiveReturn : chat.archivedAt.map { rowClock($0, now: Date()) } ?? "").lineLimit(1).fixedSize()
                        .font(Theme.Typography.caption.font().monospacedDigit())
                        .foregroundStyle(back ? Theme.ui.accentText : Theme.ui.text3)
                }
            } rail: { EmptyView() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .help(can || comes ? chat.name : chat.name + "\n" + (project.host.map(L10n.hostOffline) ?? ""))
        .popoverContextMenu { actionMenu(for: .task(chat.id), ctx: ctx) }
    }

    private var forcedHover: Bool {
        #if DEBUG
        ctx.app.debugHover == .task(chat.id)
        #else
        false
        #endif
    }
}
