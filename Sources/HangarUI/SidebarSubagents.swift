import AgentStatus
import SwiftUI
import Workspace

/// What runs under a chat's row (spec agent-subagents §4, HD-149, HD-190): one folded line — «2 субагента работают» while the
/// agent works, «в фоне: 2 субагента, 1 команда» once it answered. A disclosure triangle in the dot column unfolds the
/// subagents, one row each (icon, task, elapsed); commands alone have nothing to unfold. Finished ones leave at once; nothing
/// in the rail, nothing while none runs. Times are recomputed on redraw (minutes), no timer.
struct SidebarSubagents: View {
    let app: AppState
    let task: HangarTask
    /// The chat row's own: its marker offset and where its name starts.
    let indent: CGFloat
    let textX: CGFloat
    let collapsed: Bool
    let open: (UUID, String) -> Void

    var body: some View {
        if !collapsed, let line = app.backgroundLine(of: task) {
            let rows = app.subagentRows(of: task)
            let expanded = !rows.isEmpty && app.subagentsExpanded.contains(task.id)
            let help = rows.isEmpty ? L10n.backgroundHelp : expanded ? L10n.subagentsHide : L10n.subagentsShow
            HoverRow(action: rows.isEmpty ? nil : { app.toggleSubagents(task.id) }) { _ in
                GutterRow(collapsed: false, textX: textX, indent: indent + Theme.subChatIndent, trailing: Theme.sessionRowTrailing) {
                    if !rows.isEmpty { IconView(icon: expanded ? .chevronDown : .chevronRight, size: Theme.Icon.inline, tint: Theme.ui.text3) }
                } expanded: {
                    BackgroundLabel(line: line, subagents: rows.count, work: app.backgroundWork(of: task))
                } rail: { EmptyView() }
            }
            .help("\(line)\n\(help)")  // a narrow sidebar cuts the line
            .popoverContextMenu { subagentsMenu(app: app, rows: app.subagentRows(of: task), open: open) }
            if expanded {
                let now = Date()
                ForEach(rows, id: \.item.id) { row in item(row.item, leaf: row.leaf, now: now) }
            }
        }
    }

    private func item(_ s: Subagent, leaf: UUID, now: Date) -> some View {
        let elapsed = s.elapsed(now: now).map(L10n.subagentElapsed)
        let state = L10n.subagentState(s.state)
        let label = elapsed.map { L10n.subagentRow(s.title, s.type, state, $0) } ?? [s.title, s.type, state].joined(separator: " · ")
        return HoverRow(action: { open(leaf, s.id) }) { _ in
            GutterRow(collapsed: false, textX: textX, indent: indent + Theme.subChatIndent, trailing: Theme.sessionRowTrailing) {
                StatusDot(state: s.dotState, seen: s.dotSeen)
            } expanded: {
                HStack(spacing: Theme.rowEndGap) {
                    Text(verbatim: s.title).lineLimit(1).truncationMode(.tail).foregroundStyle(Theme.ui.text1)
                    Spacer(minLength: 0)
                    Text(verbatim: elapsed ?? "")
                        .font(Theme.Typography.caption.font())
                        .foregroundStyle(Theme.ui.text3)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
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

/// The line in words while they fit; else every count still shows, commands (and processes) and schedules as icons (HD-197).
struct BackgroundLabel: View {
    let line: String
    let subagents: Int
    let work: BackgroundWork

    var body: some View {
        Group {
            if work.isEmpty { words } else { ViewThatFits(in: .horizontal) { words; short } }
        }
        .font(Theme.Typography.secondary.font())
        .foregroundStyle(Theme.ui.text2)
        .lineLimit(1)
    }

    private var words: some View { Text(verbatim: line) }

    var short: some View {
        HStack(spacing: Theme.Space.s2) {
            Text(verbatim: subagents > 0 ? L10n.subagentCount(subagents) : L10n.backgroundShort)
            count(.shell, work.commands + work.others)
            count(.schedule, work.scheduled)
        }
    }

    @ViewBuilder private func count(_ icon: Icon, _ n: Int) -> some View {
        if n > 0 {
            HStack(spacing: Theme.Space.s1) {
                IconView(icon: icon, size: Theme.Icon.inline)
                Text(verbatim: "\(n)").monospacedDigit()
            }
            .fixedSize()
        }
    }
}

/// The folded line's menu: each running subagent opens its progress; «Убрать все». Commands alone have no menu.
@MainActor func subagentsMenu(app: AppState, rows: [(leaf: UUID, item: Subagent)], open: @escaping (UUID, String) -> Void) -> [PopoverMenuEntry] {
    guard !rows.isEmpty else { return [] }
    return rows.map { row in
        .item(PopoverMenuItem(title: row.item.title, help: L10n.subagentProgress) { open(row.leaf, row.item.id) })
    } + [.separator, .item(PopoverMenuItem(title: L10n.subagentRemoveAll, help: L10n.subagentRemoveHelp) { app.hideSubagents(rows) })]
}
