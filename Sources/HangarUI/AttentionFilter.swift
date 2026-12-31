import AgentStatus
import SwiftUI
import Workspace

/// Chats of one tab that need the user.
struct AttentionGroup: Equatable, Identifiable {
    var tab: WindowTab
    var title: String
    var tasks: [HangarTask]
    var id: WindowTab { tab }
}

/// «Все, кто ждёт» (HD-067): per tab in their order, closed ones too, its open chats that wait, failed or hit the limit;
/// groups left empty are dropped.
@MainActor func attentionGroups(_ state: WorkspaceState, status: (HangarTask) -> AgentState) -> [AttentionGroup] {
    let all = [AttentionGroup(tab: .chats, title: L10n.sectionChats, tasks: state.freeChatTasks.filter { !$0.archived }),
               AttentionGroup(tab: .servers, title: L10n.sectionSSHHosts, tasks: state.hostShells.flatMap { state.tasks(in: $0.id) })]
        + state.projects.map { AttentionGroup(tab: .project($0.id), title: $0.name, tasks: state.tasks(in: $0.id)) }
    return all.compactMap { group in
        var group = group
        group.tasks.removeAll { !needsAction(status($0)) }
        return group.tasks.isEmpty ? nil : group
    }
}

/// «Ждут в других вкладках» (HD-185): everyone of `groups` whose row is not on the selected tab. «Чаты» list the pinned
/// chats of every project themselves. `hidden`: chats of the selected tab whose rows are scrolled out of sight (HD-204).
func waitingElsewhere(_ groups: [AttentionGroup], selected: WindowTab, hidden: Set<UUID> = []) -> [HangarTask] {
    groups.flatMap { group in
        group.tasks.filter { !(group.tab == selected || selected == .chats && group.tab != .servers && $0.pinned) || hidden.contains($0.id) }
    }
}

extension AppState {
    func attentionGroups() -> [AttentionGroup] { HangarUI.attentionGroups(state) { callingState(of: $0) } }

    /// The chat's state if an agent of its own waits, failed or stopped on the limit, else idle: the account's limit is one
    /// thing for all, a list of every chat would hide who stopped (HD-196).
    func callingState(of task: HangarTask) -> AgentState {
        let own = ownState(of: task)
        return needsAction(own) ? own : .idle
    }

    /// `row`: that one drawn row. A pinned chat has a row on two tabs, and the one that goes away speaks after the one that came.
    func setOutOfSight(_ chat: UUID, _ out: Bool, row: UUID) {
        let now = out ? chat : nil
        if outOfSight[row] != now { outOfSight[row] = now }
    }

    /// Whose row is out of sight; a folded sub-chat's is its parent's.
    private var hiddenCallers: Set<UUID> {
        guard !outOfSight.isEmpty else { return [] }
        let hidden = Set(outOfSight.values)
        return Set(state.tasks.filter { task in
            var row = task, at = task, steps = 0
            while !at.pinned, let up = at.parentTaskId.flatMap({ id in state.tasks.first { $0.id == id } }), steps < Theme.subChatMaxDepth {
                if up.subsCollapsed { row = up }
                (at, steps) = (up, steps + 1)
            }
            return hidden.contains(row.id)
        }.map(\.id))
    }

    /// «Ждут в других вкладках», or «Ждут» while a chat of this tab is among them.
    func waitingTitle(_ waiting: [HangarTask]) -> String {
        !hiddenCallers.isDisjoint(with: waiting.map(\.id)) ? L10n.waitingHere : L10n.waitingElsewhere
    }

    /// Who waits first, then who stopped on the limit, then who failed; in each the longest wait first: «Ещё N» hides a
    /// waiting chat only behind other waiting ones.
    func waitingElsewhere() -> [HangarTask] {
        let tasks = HangarUI.waitingElsewhere(attentionGroups(), selected: state.selectedTab, hidden: hiddenCallers)
        func key(_ i: Int) -> (Int, Date, Int) {
            let urgency = [AgentState.waiting, .limit, .failed].firstIndex(of: callingState(of: tasks[i])) ?? 0
            return (urgency, callingSince(tasks[i]) ?? .distantFuture, i)
        }
        return tasks.indices.map(key).sorted(by: <).map { tasks[$0.2] }
    }
}

/// Above the limits, only while somebody waits: up to three rows, fewer when the list has no room, the rest a number. It
/// grows upwards, so the chats above don't move under the pointer. A click opens the chat and its tab. In the rail: the first one's icon and how many; a
/// click opens that first one, and then the next.
struct WaitingElsewhere: View {
    let ctx: ActionContext
    let collapsed: Bool

    var body: some View {
        let app = ctx.app
        let waiting = app.waitingElsewhere()
        if collapsed, let first = waiting.first {
            let state = app.displayState(of: first)
            HoverRow(action: { app.select(taskId: first.id) }) { _ in
                HStack(spacing: Theme.Space.s1) {
                    StatusDot(state: state)
                    Text(verbatim: "\(waiting.count)").monospacedDigit()
                        .font(Theme.Typography.caption.font(.semibold))
                        .foregroundStyle(state == .failed ? Theme.ui.failedText : Theme.ui.waiting)
                }
                .fixedSize()
                .frame(width: Theme.sidebarRailWidth, height: Theme.Height.rowSidebar)
            }
            .help(railHelp(waiting))
            .padding(.vertical, Theme.Space.s1)
            .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1) }
        } else if !waiting.isEmpty {
            // The list above needs the room: fewer rows, more in «Ещё N».
            ViewThatFits(in: .vertical) {
                block(waiting, rows: Theme.waitingElsewhereRows)
                block(waiting, rows: 2)
                block(waiting, rows: 1)
            }
        }
    }

    private func block(_ waiting: [HangarTask], rows: Int) -> some View {
        let app = ctx.app
        let all = { app.perform { $0.attentionOnly = true } }
        let help = L10n.help(L10n.allWaiting, .attentionFilter)
        return VStack(spacing: 0) {
            SectionHeader(title: app.waitingTitle(waiting), collapsed: false, top: 0, buttonIcon: .chevronUp, buttonHelp: help, buttonAlwaysVisible: true, button: all)
            ForEach(waiting.prefix(rows)) { task in
                let place = app.state.tab(of: task) == app.state.selectedTab ? "" : app.placeName(of: task)  // a server's terminal has none
                ChatRow(ctx: ctx, task: task, place: place.isEmpty ? nil : place, nests: false, reports: false, collapsed: false)
            }
            if waiting.count > rows {
                SidebarLinkRow(title: L10n.waitingMore(waiting.count - rows), help: help, collapsed: false, action: all)
            }
        }
        .padding(.vertical, Theme.Space.s1)
        .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1) }
    }

    /// The block's rows as text: the rail has no room for names.
    private func railHelp(_ waiting: [HangarTask]) -> String {
        let app = ctx.app, shown = waiting.prefix(Theme.waitingElsewhereRows)
        let rows = shown.map { task in
            [app.placeName(of: task), task.name].filter { !$0.isEmpty }.joined(separator: " › ") + " · " + L10n.rowStatus(app.displayState(of: task))
        }
        return ([app.waitingTitle(waiting)] + rows + (waiting.count > shown.count ? [L10n.waitingMore(waiting.count - shown.count)] : [])).joined(separator: "\n")
    }
}

/// The sidebar while ⌥⌘F is on: everyone who waits, whatever the tab. A click opens the chat and its tab, the list stays;
/// ×, ⌥⌘F or a tab brings the tab's own list back.
struct WaitingList: View {
    let ctx: ActionContext
    let collapsed: Bool

    var body: some View {
        let groups = ctx.app.attentionGroups()
        SectionHeader(title: L10n.allWaiting, collapsed: collapsed, buttonIcon: .close, buttonHelp: L10n.help(L10n.allWaitingClose, .attentionFilter),
                      buttonAlwaysVisible: true) { ctx.app.perform { $0.attentionOnly = false } }
        if groups.isEmpty, !collapsed {
            Text(L10n.nobodyWaiting)
                .foregroundStyle(Theme.ui.text3)
                .lineLimit(1)
                .padding(.leading, Theme.sectionHeaderX)
                .frame(maxWidth: .infinity, minHeight: Theme.Height.rowSidebar, alignment: .leading)
        }
        ForEach(groups) { group in
            SectionHeader(title: group.title, collapsed: collapsed)
            ForEach(group.tasks) { task in ChatRow(ctx: ctx, task: task, nests: false, reports: false, collapsed: collapsed) }
        }
    }
}
