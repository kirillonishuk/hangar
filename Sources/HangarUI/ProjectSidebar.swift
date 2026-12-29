import SwiftUI
import Workspace

/// The selected project's chats (§3.3, HD-185): pinned ones first, a line, the rest in their order, «Архив · N» last. The
/// project itself is the tab above; its menu, «+» and order live there.
struct ProjectSidebar: View {
    let ctx: ActionContext
    let project: Project
    let collapsed: Bool
    /// The chat being reordered and its vertical translation.
    @State private var drag: (chat: UUID, dy: CGFloat)?

    private var app: AppState { ctx.app }

    var body: some View {
        let rows = app.projectRows(project.id)
        ForEach(rows.pinned, id: \.task.id) { row in ChatBlock(ctx: ctx, task: row.task, depth: row.depth, collapsed: collapsed) }
        if !rows.pinned.isEmpty, !rows.rest.isEmpty {
            Rectangle().fill(Theme.ui.line)
                .frame(height: Theme.railHeaderLineWidth)
                .padding(.horizontal, collapsed ? (Theme.sidebarRailWidth - Theme.railHeaderLine) / 2 : Theme.sectionHeaderX)
                .frame(maxWidth: collapsed ? Theme.sidebarRailWidth : .infinity)
                .padding(.vertical, Theme.Space.s1)
        }
        ForEach(rows.rest, id: \.task.id) { row in
            let chat = row.task.id
            VStack(spacing: 0) {
                ChatBlock(ctx: ctx, task: row.task, depth: row.depth, collapsed: collapsed,
                          onDrag: row.depth > 0 ? nil : { drag = (chat, $0) }, onDragEnd: { drop(chat, dy: $0) })
            }
            .modifier(DragLook(dy: drag?.chat == chat ? drag?.dy ?? 0 : 0, line: dropSlot?.row == chat ? dropSlot?.edge : nil))
        }
        ForEach(app.projectEndRows(project.id), id: \.self) { end in
            switch end {
            case .newChat:
                let available = app.isAvailable(project)
                SidebarLinkRow(icon: .add, tint: Theme.ui.accentText, title: L10n.newTask, help: available ? L10n.help(L10n.newTaskHelp, .newTask) : reason,
                               collapsed: collapsed, action: available ? { app.newChat(in: project.id) } : nil)
            case .archive(let count):
                SidebarLinkRow(icon: .archive, title: L10n.projectArchive(count), help: L10n.help(L10n.sessionsViewHelp, .sessions),
                               collapsed: collapsed, action: { app.showSessionsView(projectId: project.id) })
            }
        }
        // Its worktree list (nested copies for settings and search, HD-134): asked once when first shown, then with its chats' checks.
        Color.clear.frame(height: 0).onAppear {
            app.loadWorktrees(projectId: project.id)
        }
    }

    private var reason: String { project.host.map(L10n.hostOffline) ?? L10n.folderMissing(project.path) }

    // MARK: Reorder

    /// Where the dragged chat would land: index among the others, plus the row the insertion line is drawn on.
    private var dropSlot: (index: Int, row: UUID, edge: VerticalEdge)? {
        guard let drag else { return nil }
        // A parent moves with its sub-chats: one slot per top-level row, as tall as the rows under it.
        var ids: [UUID] = [], heights: [CGFloat] = []
        for row in app.projectRows(project.id).rest {
            let h = Theme.Height.rowSidebar * CGFloat(1 + (collapsed ? 0 : app.backgroundLines(of: row.task)))
            if row.depth == 0 { ids.append(row.task.id); heights.append(h) } else if !heights.isEmpty { heights[heights.count - 1] += h }
        }
        guard let from = ids.firstIndex(of: drag.chat) else { return nil }
        let to = dropIndex(heights: heights, from: from, dy: drag.dy)
        let others = ids.filter { $0 != drag.chat }
        guard to != from, let last = others.last else { return nil }
        return to < others.count ? (to, others[to], .top) : (to, last, .bottom)
    }

    private func drop(_ chat: UUID, dy: CGFloat) {
        drag = (chat, dy)
        let slot = dropSlot
        drag = nil
        if let slot { app.moveTask(chat, toGroupIndex: slot.index) }
    }
}

/// `word` — the server's state; `check` — it is connected, but something there needs a look.
struct ProjectProblem: Equatable {
    var text: String
    var word: String?
    var check = false
    var help: String
}

extension AppState {
    /// What the row above the limits says of the project; nil — nothing is wrong.
    func projectProblem(_ project: Project) -> ProjectProblem? {
        guard let host = project.host else {
            return isAvailable(project) ? nil : ProjectProblem(text: L10n.folderMissing, help: L10n.folderMissing(project.path))
        }
        return serverProblem(host, remote.hosts[host])
    }
}

@MainActor func serverProblem(_ host: String, _ info: HostInfo?) -> ProjectProblem? {
    guard let info, info.hasProblem else { return nil }
    let check = info.needsAttention
    return ProjectProblem(text: host, word: check ? L10n.checkServer : hostStatusLabel(info), check: check,
                          help: host + " · " + (check ? L10n.checkServer : hostFailure(host, info).text))
}

/// Why nothing can be started in the selected project: its folder is gone or its server is not connected; or the connected
/// server has a problem of its own (no statuses arrive, something is missing there). Above the limits,
/// so the chats don't move when it comes and goes; a click opens what can be done about it.
struct ProjectProblemRow: View {
    let ctx: ActionContext
    let project: Project
    let collapsed: Bool

    var body: some View {
        let app = ctx.app
        if let problem = app.projectProblem(project) {
            HoverRow(action: { popUp() }) { _ in
                GutterRow(collapsed: collapsed, textX: Theme.chatTextX, indent: collapsed ? 0 : Theme.chatIndent, trailing: Theme.sessionRowTrailing) {
                    // Without words the icon alone says nothing: the server row's corner dot says that something is wrong.
                    IconView(icon: project.host == nil ? .project : .sshHost, size: collapsed ? Theme.Icon.toolbar : Theme.Icon.row, tint: Theme.ui.text3)
                        .overlay(alignment: .topTrailing) { if collapsed { AttentionDot() } }
                } expanded: {
                    HStack(spacing: Theme.rowEndGap) {
                        Text(verbatim: problem.text).lineLimit(1).truncationMode(.middle).foregroundStyle(Theme.ui.text2)
                        Spacer(minLength: 0)
                        if let word = problem.word {
                            Text(word).font(Theme.Typography.caption.font())
                                .foregroundStyle(problem.check ? Theme.ui.waiting : Theme.ui.text3).lineLimit(1).fixedSize()
                        }
                    }
                } rail: { EmptyView() }
            }
            .help(problem.help)
            .padding(.vertical, Theme.Space.s1)
            .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1) }
        }
    }

    private func popUp() {
        if let host = project.host { popUpMenu(hostMenuItems(host, app: ctx.app, ctx: ctx)) } else {
            PopoverMenu.show(actionMenu(for: .project(project.id), ctx: ctx), at: NSEvent.mouseLocation)
        }
    }
}

/// Dragged row follows the pointer; the drop target gets a 2 pt `accent` line on the insertion edge.
private struct DragLook: ViewModifier {
    let dy: CGFloat
    let line: VerticalEdge?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: line == .bottom ? .bottom : .top) {
                if line != nil { Rectangle().fill(Theme.ui.accent).frame(height: Theme.dropLineWidth) }
            }
            .offset(y: dy)
            .zIndex(dy == 0 ? 0 : 1)
    }
}
