import AgentStatus
import SwiftUI
import Workspace

/// A chat's running subagents under its row (spec agent-subagents §4, HD-204), only while unfolded: 24 each, the task and how
/// long it runs. Folded, they are «3 субагента» on the row's second line, so nothing moves as they come and go. Finished ones
/// leave at once.
struct SidebarSubagents: View {
    let app: AppState
    let task: HangarTask
    let indent: CGFloat
    let open: (UUID, String) -> Void
    @State private var inSight = true

    var body: some View {
        let rows = app.shownSubagents(of: task)
        if !rows.isEmpty {
            TimelineView(MinutesWhile(active: inSight && app.windowOnScreen && rows.contains { $0.item.startKnown })) { _ in
                let now = Date()
                VStack(spacing: 0) { ForEach(rows, id: \.item.id) { row in item(row.item, leaf: row.leaf, now: now) } }
                    .padding(.bottom, Theme.subagentRowsBottom)
            }
            .background(InSight(shown: $inSight))
        }
    }

    private func item(_ s: Subagent, leaf: UUID, now: Date) -> some View {
        let elapsed = s.startKnown ? rowElapsed(since: s.started, now: now) : nil
        let asks = app.subagentAsks(leaf: leaf, s)
        let state = asks ? L10n.statusLabel(.waiting) : L10n.subagentState(s.state)
        let label = elapsed.map { L10n.subagentRow(s.title, s.type, state, $0) } ?? [s.title, s.type, state].joined(separator: " · ")
        return HoverRow(action: { open(leaf, s.id) }) { _ in
            GutterRow(collapsed: false, height: Theme.Height.rowList, textX: Theme.chatTextX, indent: indent, trailing: Theme.sessionRowTrailing) {
                // They all run: a mark only on the one that waits for the user.
                if asks { StatusDot(state: .waiting) }
            } expanded: {
                HStack(spacing: Theme.rowEndGap) {
                    Text(verbatim: s.title).lineLimit(1).truncationMode(.tail)
                        .font(Theme.Typography.secondary.font())
                        .foregroundStyle(Theme.ui.text2)
                    Spacer(minLength: 0)
                    if let elapsed {
                        Text(verbatim: elapsed).lineLimit(1).fixedSize()
                            .font(Theme.Typography.caption.font().monospacedDigit())
                            .foregroundStyle(app.isSelectedRow(task) ? Theme.ui.text2 : Theme.ui.text3)
                    }
                }
            } rail: { EmptyView() }
        }
        .help(label)
        .popoverContextMenu {
            [.item(PopoverMenuItem(title: L10n.subagentProgress) { open(leaf, s.id) }), .separator,
             .item(PopoverMenuItem(title: L10n.subagentRemove, help: L10n.subagentRemoveHelp) { app.hideSubagents([(leaf, s)]) })]
        }
    }
}

/// In the chat's menu while subagents run: «Убрать все». Each one opens from its own row.
@MainActor func subagentsMenu(app: AppState, rows: [(leaf: UUID, item: Subagent)]) -> [PopoverMenuEntry] {
    rows.isEmpty ? [] : [.item(PopoverMenuItem(title: L10n.subagentRemoveAll, help: L10n.subagentRemoveHelp) { app.hideSubagents(rows) })]
}
