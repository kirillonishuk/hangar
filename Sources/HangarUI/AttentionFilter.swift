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
/// chats of every project themselves.
func waitingElsewhere(_ groups: [AttentionGroup], selected: WindowTab) -> [HangarTask] {
    groups.filter { $0.tab != selected }.flatMap { group in
        group.tasks.filter { selected != .chats || group.tab == .servers || !$0.pinned }
    }
}

/// Another chat of the sidebar's rows has the same name.
func hasNamesake(_ task: HangarTask, in list: [HangarTask]) -> Bool { list.contains { $0.id != task.id && $0.name == task.name } }

/// The chats the selected tab lists itself: «Чаты» have the pinned ones of every project and the sleeping ones too.
func selectedTabChats(_ state: WorkspaceState) -> [HangarTask] {
    let chats = state.selectedTab == .chats
    return state.tasks.filter { state.tab(of: $0) == state.selectedTab ? chats || !$0.archived : chats && $0.pinned && !$0.archived }
}

extension AppState {
    func attentionGroups() -> [AttentionGroup] { HangarUI.attentionGroups(state) { callingState(of: $0) } }

    /// The chat's state if an agent of its own waits, failed or stopped on the limit, else idle: the account's limit is one
    /// thing for all, a list of every chat would hide who stopped (HD-196).
    func callingState(of task: HangarTask) -> AgentState {
        let own = ownState(of: task)
        return needsAction(own) ? own : .idle
    }

    /// Who waits first, then who stopped on the limit, then who failed; in each the longest wait first: «Ещё N» hides a
    /// waiting chat only behind other waiting ones.
    func waitingElsewhere() -> [HangarTask] {
        let tasks = HangarUI.waitingElsewhere(attentionGroups(), selected: state.selectedTab)
        func key(_ i: Int) -> (Int, Date, Int) {
            let urgency = [AgentState.waiting, .limit, .failed].firstIndex(of: callingState(of: tasks[i])) ?? 0
            return (urgency, callingSince(tasks[i]) ?? .distantFuture, i)
        }
        return tasks.indices.map(key).sorted(by: <).map { tasks[$0.2] }
    }
}

/// Above the limits, only while somebody waits: up to three rows, the rest a number. It grows upwards, so the chats above
/// don't move under the pointer. A click opens the chat and its tab. In the rail: the first one's icon and how many; a
/// click opens that first one, and then the next.
struct WaitingElsewhere: View {
    let ctx: ActionContext
    let collapsed: Bool

    var body: some View {
        let app = ctx.app
        let waiting = app.waitingElsewhere(), listed = waiting + selectedTabChats(app.state)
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
            let all = { app.perform { $0.attentionOnly = true } }
            let help = L10n.help(L10n.allWaiting, .attentionFilter)
            VStack(spacing: 0) {
                SectionHeader(title: L10n.waitingElsewhere, collapsed: false, top: 0, buttonIcon: .chevronUp, buttonHelp: help, buttonAlwaysVisible: true, button: all)
                ForEach(waiting.prefix(Theme.waitingElsewhereRows)) { task in
                    let place = app.placeName(of: task)  // a server's terminal has none: no room kept for it
                    ChatRow(ctx: ctx, task: task, place: place.isEmpty ? nil : place, namesake: hasNamesake(task, in: listed), nests: false, collapsed: false)
                }
                if waiting.count > Theme.waitingElsewhereRows {
                    SidebarLinkRow(title: L10n.waitingMore(waiting.count - Theme.waitingElsewhereRows), help: help, collapsed: false, action: all)
                }
            }
            .padding(.vertical, Theme.Space.s1)
            .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1) }
        }
    }

    /// The block's rows as text: the rail has no room for names.
    private func railHelp(_ waiting: [HangarTask]) -> String {
        let app = ctx.app, shown = waiting.prefix(Theme.waitingElsewhereRows)
        let rows = shown.map { task in
            [app.placeName(of: task), task.name].filter { !$0.isEmpty }.joined(separator: " › ") + " · " + L10n.rowStatus(app.displayState(of: task))
        }
        return ([L10n.waitingElsewhere] + rows + (waiting.count > shown.count ? [L10n.waitingMore(waiting.count - shown.count)] : [])).joined(separator: "\n")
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
            ForEach(group.tasks) { task in ChatRow(ctx: ctx, task: task, nests: false, collapsed: collapsed) }
        }
    }
}
