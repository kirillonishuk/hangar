import AgentStatus
import SwiftUI
import Workspace

/// Chats of one tab that need the user; «Общее» has two: chats without a project and servers' terminals.
struct AttentionGroup: Equatable, Identifiable {
    /// nil: «Общее».
    var project: UUID?
    var title: String
    var tasks: [HangarTask]
    var id: String { project?.uuidString ?? title }
}

/// «Все, кто ждёт» (HD-067): per tab in their order, closed ones too, its open chats that wait, failed or hit the limit;
/// groups left empty are dropped.
@MainActor func attentionGroups(_ state: WorkspaceState, status: (HangarTask) -> AgentState) -> [AttentionGroup] {
    let all = [AttentionGroup(project: nil, title: L10n.sectionChats, tasks: state.freeChatTasks.filter { !$0.archived }),
               AttentionGroup(project: nil, title: L10n.sectionSSHHosts, tasks: state.hostShells.flatMap { state.tasks(in: $0.id) })]
        + state.projects.map { AttentionGroup(project: $0.id, title: $0.name, tasks: state.tasks(in: $0.id)) }
    return all.compactMap { group in
        var group = group
        group.tasks.removeAll { !needsAction(status($0)) }
        return group.tasks.isEmpty ? nil : group
    }
}

/// «Ждут в других проектах» (HD-185): everyone of `groups` whose row is not on the selected tab. «Общее» lists the pinned
/// chats of every project itself.
func waitingElsewhere(_ groups: [AttentionGroup], selected: UUID?) -> [HangarTask] {
    groups.filter { $0.project != selected }.flatMap(\.tasks).filter { selected != nil || !$0.pinned }
}

extension AppState {
    func attentionGroups() -> [AttentionGroup] { HangarUI.attentionGroups(state) { callingState(of: $0) } }

    /// The chat's shown state if an agent of its own waits, failed or stopped on the limit, else idle: with the account at
    /// its limit every chat's row says «на лимите», and a list of all of them would hide who stopped.
    func callingState(of task: HangarTask) -> AgentState {
        let leaves = task.tabs.flatMap(\.root.leaves) + [task.drawer.leaf].compactMap { $0 }
        return leaves.contains { needsAction(state(ofLeaf: $0.id)) } ? displayState(of: task) : .idle
    }


    /// Who waits first, then who failed, then who stopped on the limit; in each the longest first, so «Ещё N» never hides it.
    func waitingElsewhere() -> [HangarTask] {
        let tasks = HangarUI.waitingElsewhere(attentionGroups(), selected: state.selectedProjectId)
        let since = Dictionary(attentionItems.filter { $0.attention.reason != .done }.map { ($0.taskId, $0.attention.since) }, uniquingKeysWith: min)
        func key(_ i: Int) -> (Int, Date, Int) {
            let urgency = [AgentState.waiting, .failed, .limit].firstIndex(of: displayState(of: tasks[i])) ?? 0
            return (urgency, since[tasks[i].id] ?? .distantFuture, i)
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
            let all = { app.perform { $0.attentionOnly = true } }
            let help = L10n.help(L10n.allWaiting, .attentionFilter)
            VStack(spacing: 0) {
                SectionHeader(title: L10n.waitingElsewhere, collapsed: false, top: 0, buttonIcon: .chevronUp, buttonHelp: help, buttonAlwaysVisible: true, button: all)
                ForEach(waiting.prefix(Theme.waitingElsewhereRows)) { task in
                    ChatRow(ctx: ctx, task: task, place: app.placeName(of: task), nests: false, collapsed: false)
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
