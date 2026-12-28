import AgentStatus
import SwiftUI
import Workspace

/// Chats of one tab that need the user.
struct AttentionGroup: Equatable {
    /// nil: «Общее».
    var project: UUID?
    var title: String
    var tasks: [HangarTask]
}

/// «Все, кто ждёт» (HD-067): per tab in their order, closed ones too, its open chats whose agent waits or failed; tabs left
/// empty are dropped.
@MainActor func attentionGroups(_ state: WorkspaceState, status: (HangarTask) -> AgentState) -> [AttentionGroup] {
    func waiting(_ tasks: [HangarTask]) -> [HangarTask] { tasks.filter { [.waiting, .failed].contains(status($0)) } }
    let free = waiting(state.freeChatTasks.filter { !$0.archived })
    let projects = state.projects.map { AttentionGroup(project: $0.id, title: $0.name, tasks: waiting(state.tasks(in: $0.id))) }
    return ([AttentionGroup(project: nil, title: L10n.sectionChats, tasks: free)] + projects).filter { !$0.tasks.isEmpty }
}

extension AppState {
    func attentionGroups() -> [AttentionGroup] { HangarUI.attentionGroups(state) { displayState(of: $0) } }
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
        ForEach(groups, id: \.project) { group in
            SectionHeader(title: group.title, collapsed: collapsed)
            ForEach(group.tasks) { task in ChatRow(ctx: ctx, task: task, nests: false, collapsed: collapsed) }
        }
    }
}
