import AgentStatus
import AppKit
import SwiftUI
import Workspace

/// Projects as tabs of the window bar (design system §3.1, HD-184): «Чаты» and «Серверы» as icons, always in sight, then the projects
/// in their order, «⌄» with all of them and «+». Tabs keep their width; what doesn't fit scrolls, only whole tabs are
/// drawn, the selected one is always whole.
struct ProjectTabsView: View {
    let app: AppState
    let ctx: ActionContext
    /// Scroll offset of the tabs (clamped on use); the dragged tab with its translation and the offset at drag start.
    @State private var scroll: CGFloat = 0
    @State private var drag: (project: UUID, dx: CGFloat, from: CGFloat)?
    /// Esc ended the drag: the rest of the same press moves nothing.
    @State private var dragStopped = false
    @State private var room: CGFloat = 0
    @State private var moreAnchor = MenuAnchor()
    @State private var addAnchor = MenuAnchor()

    /// What moves the strip: its layout, and the choice of a tab (selected or renamed).
    private struct ScrollKey: Equatable { let laid: ProjectStrip.Laid, tab: UUID?, renamed: UUID?, choice: Int }

    private func scrollKey(_ shown: [Project], room: CGFloat) -> ScrollKey {
        var renamed: UUID?
        if case .project(let id)? = app.renaming { renamed = id }
        return ScrollKey(laid: .init(ids: shown.map(\.id), widths: widths(shown, room: room), room: room),
                         tab: app.state.selectedProjectId, renamed: renamed, choice: app.projectChoice)
    }

    var body: some View {
        GeometryReader { geo in
            let shown = app.shownProjects
            let width = ProjectStrip.room(width: geo.size.width, fixed: app.hasServers ? 2 : 1)
            HStack(spacing: Theme.tabGap) {
                IconTab(app: app, tab: .chats)
                if app.hasServers { IconTab(app: app, tab: .servers) }
                if !shown.isEmpty { strip(shown, room: width) }
                if !app.state.projects.isEmpty { moreButton(shown, room: width) }
                IconButton(icon: .add, size: .regular, help: L10n.help(L10n.addProject, .addProject), action: showAdd)
                    .background(MenuAnchorView(anchor: addAnchor))
            }
            .frame(maxHeight: .infinity)
            .onChange(of: scrollKey(shown, room: width), initial: true) { old, new in
                room = new.laid.room
                guard room > 0 else { return }
                // The first call has the same key twice.
                let chosen = old == new || new.tab != old.tab || new.choice != old.choice || (new.renamed != nil && new.renamed != old.renamed)
                scroll = ProjectStrip.scroll(scroll, from: old.laid, to: new.laid, tab: new.renamed ?? new.tab, chosen: chosen)
            }
        }
        .onAppear {
            app.showProjectsMenu = showAll
            app.showAddProjectMenu = showAdd
            #if DEBUG
            app.debugProjectScroll = { offset in
                if let offset { scroll = offset }
                return scroll
            }
            app.debugProjectDrag = { id, dx in
                let shown = app.shownProjects
                let w = widths(shown, room: room)
                if let dx { dragged(id, dx: dx, x: nil, viewport: viewport(w, room: room), content: TabStrip.content(w), minX: 0) } else { endDrag(id, shown: shown) }
            }
            #endif
        }
    }

    // MARK: Layout

    /// The name's room is that of its bold face, so selecting a tab doesn't move the others.
    private func natural(_ project: Project) -> CGFloat {
        if app.renaming == .project(project.id) { return Theme.ProjectTabs.maxWidth }
        let name = (project.name as NSString).size(withAttributes: [.font: Theme.Typography.body.nsFont(.semibold)]).width
        let server = project.host == nil ? 0 : Theme.Space.s1 + Theme.Icon.inline
        return ceil(name) + server + Theme.Space.s2 + Theme.Icon.toolbar + Theme.Space.s2 + Theme.Space.s1 + Theme.ProjectTabs.closeBox + Theme.Space.s1
    }

    private func widths(_ shown: [Project], room: CGFloat) -> [CGFloat] { ProjectStrip.widths(natural: shown.map(natural), room: room) }
    private func viewport(_ widths: [CGFloat], room: CGFloat) -> CGFloat { min(TabStrip.content(widths), room) }

    private func whole(_ widths: [CGFloat], room: CGFloat) -> [Bool] {
        let port = viewport(widths, room: room)
        return TabStrip.whole(widths: widths, offset: TabStrip.clamp(scroll, viewport: port, content: TabStrip.content(widths)), viewport: port)
    }

    // MARK: Strip

    @ViewBuilder private func strip(_ shown: [Project], room: CGFloat) -> some View {
        let w = widths(shown, room: room), port = viewport(w, room: room), content = TabStrip.content(w)
        let offset = TabStrip.clamp(scroll, viewport: port, content: content)
        let seen = whole(w, room: room)
        let from = drag.flatMap { d in shown.firstIndex { $0.id == d.project } }
        let dx = drag.map { $0.dx + offset - $0.from } ?? 0
        HStack(spacing: Theme.tabGap) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, project in
                let dragging = i == from
                ProjectTabItem(ctx: ctx, project: project, number: i < 8 ? i + 1 : i == shown.count - 1 ? 9 : 0,
                               selected: project.id == app.state.selectedProjectId, width: w[i], lifted: dragging,
                               onDrag: { dx, x, minX in dragged(project.id, dx: dx, x: x, viewport: port, content: content, minX: minX) },
                               onDragEnd: { endDrag(project.id, shown: shown) },
                               onDragCancel: { if drag?.project == project.id { finishDrag() } else { dragStopped = false } })
                    .offset(x: dragging ? dx : 0)
                    .opacity(seen[i] || dragging ? 1 : 0)
                    .allowsHitTesting(seen[i] || dragging)
                    .zIndex(dragging ? 1 : 0)
            }
        }
        .overlay(alignment: .leading) {
            if let from, let slot = dropSlot(widths: w, from: from, dx: dx) {
                // The line of the sidebar's reordering: in the gap where the tab will land.
                Rectangle().fill(Theme.ui.accent)
                    .frame(width: Theme.ProjectTabs.insertionLine, height: Theme.ProjectTabs.height)
                    .offset(x: lineX(widths: w, from: from, slot: slot))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .offset(x: -offset)
        // The bar's full height: a waiting icon's halo reaches past the tab.
        .frame(width: port, height: Theme.Height.barTabs, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
        .background(WheelCatcher(enabled: content > port) { delta in
            scroll = TabStrip.clamp(TabStrip.clamp(scroll, viewport: port, content: content) - delta, viewport: port, content: content)
        })
        .coordinateSpace(.named(ProjectTabItem.strip))
    }

    /// The middle of the gap before the tab at `slot` among the others; past the last one after it.
    private func lineX(widths: [CGFloat], from: Int, slot: Int) -> CGFloat {
        let before = slot > from ? slot + 1 : slot
        let x = widths.prefix(before).reduce(0) { $0 + $1 + Theme.tabGap }
        return min(max(x - (Theme.tabGap + Theme.ProjectTabs.insertionLine) / 2, 0), TabStrip.content(widths) - Theme.ProjectTabs.insertionLine)
    }

    private func dropSlot(widths: [CGFloat], from: Int, dx: CGFloat) -> Int? {
        let to = TabStrip.reorderIndex(widths: widths, from: from, dx: dx)
        return to == from ? nil : to
    }

    /// Near an edge each move scrolls the bar a step, as the terminal's tabs do.
    private func dragged(_ id: UUID, dx: CGFloat, x: CGFloat?, viewport: CGFloat, content: CGFloat, minX: CGFloat) {
        guard !dragStopped else { return }
        let offset = TabStrip.clamp(scroll, viewport: viewport, content: content)
        drag = (id, dx, drag?.from ?? offset)
        app.cancelProjectDrag = {
            finishDrag()
            dragStopped = true
        }
        guard let x, content > viewport else { return }
        let step = x < minX + Theme.tabDragScrollEdge ? -Theme.tabDragScrollStep : x > minX + viewport - Theme.tabDragScrollEdge ? Theme.tabDragScrollStep : 0
        if step != 0 { scroll = TabStrip.clamp(offset + step, viewport: viewport, content: content) }
    }

    private func finishDrag() {
        drag = nil
        dragStopped = false
        app.cancelProjectDrag = nil
    }

    private func endDrag(_ id: UUID, shown: [Project]) {
        guard let d = drag, d.project == id, let from = shown.firstIndex(where: { $0.id == id }) else { return finishDrag() }
        let w = widths(shown, room: room)
        let offset = TabStrip.clamp(scroll, viewport: viewport(w, room: room), content: TabStrip.content(w))
        let slot = dropSlot(widths: w, from: from, dx: d.dx + offset - d.from)
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            finishDrag()
            if let slot { app.moveProjectTab(id, to: slot) }
            // The drag's own scrolling may have left it out of sight.
            if id == app.state.selectedProjectId { app.projectChoice += 1 }
        }
    }

    // MARK: Controls

    /// «⌄»: always there; the number is of projects out of sight that need an answer.
    private func moreButton(_ shown: [Project], room: CGFloat) -> some View {
        let w = widths(shown, room: room)
        let visible = Set(zip(shown, whole(w, room: room)).filter(\.1).map(\.0.id))
        let unseen = app.unseenProjects(visible: visible)
        return Button(action: showAll) {
            HStack(spacing: Theme.Space.s1) {
                IconView(icon: .chevronDown, size: Theme.Icon.row)
                if let unseen {
                    StatusDot(state: unseen.state, size: Theme.Icon.inline)
                    Text(verbatim: "\(unseen.count)").monospacedDigit().foregroundStyle(unseen.state == .failed ? Theme.ui.failedText : Theme.ui.waiting)
                }
            }
            .font(Theme.Typography.caption.font(.semibold))
            .foregroundStyle(Theme.ui.text2)
            .frame(width: Theme.ProjectTabs.moreWidth, height: Theme.ProjectTabs.height)
        }
        .buttonStyle(HoverButtonStyle(radius: Theme.Radius.control))
        .background(MenuAnchorView(anchor: moreAnchor))
        .help(L10n.help(L10n.allProjects, .allProjects) + (unseen.map { "\n" + L10n.projectsUnseen($0.count) } ?? ""))
    }

    private func showAll() {
        guard !app.state.projects.isEmpty else { return app.beep() }
        var menu = PopoverMenuContent(search: .init(placeholder: L10n.findProject, highlightFirst: true), width: Theme.menuWidthWide) { [weak app] query in
            app?.projectMenu(query) ?? []
        }
        menu.insideWindow = true
        PopoverMenu.show(menu, below: moreAnchor.view)
    }

    private func showAdd() {
        var menu = PopoverMenuContent(addProjectMenu(ctx))
        menu.insideWindow = true
        PopoverMenu.show(menu, below: addAnchor.view)
    }
}

/// The look of a tab: selected — `bg0` with a `line2` edge (the chat area's colour), hover — `hover`, lifted by a drag — `bg2`.
private struct ProjectTabBox: ViewModifier {
    let fill: Color
    let edge: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control)
        content
            .frame(height: Theme.ProjectTabs.height)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(edge ? Theme.ui.line2 : .clear, lineWidth: 1))
            .contentShape(Rectangle())
    }

    static func fill(selected: Bool, hover: Bool, lifted: Bool = false) -> Color {
        lifted ? Theme.ui.bg2 : selected ? Theme.ui.bg0 : hover ? Theme.ui.hover : Theme.ui.bg1
    }
}

/// The tab's icon with the tab's most urgent status on its corner: a shape of its own per state (HD-144).
private struct ProjectTabIcon: View {
    let icon: Icon
    let active: Bool
    let badge: ProjectBadge?
    var problem = false
    var statusOffset = Theme.ProjectTabs.statusOffset
    let fill: Color

    var body: some View {
        IconView(icon: icon, active: active, size: Theme.Icon.toolbar)
            .overlay(alignment: .bottomTrailing) {
                if let badge {
                    StatusDot(state: badge.state, seen: badge.seen, size: Theme.Icon.statusBadge, border: fill, borderWidth: Theme.railDotBorder)
                        .offset(x: statusOffset, y: Theme.ProjectTabs.statusOffset)
                }
            }
            .overlay(alignment: .topTrailing) { if problem { AttentionDot(border: fill) } }
    }
}

/// «Чаты» and «Серверы»: an icon, no word — it would move the project tabs on every choice; the sidebar names the tab.
/// Can't be closed or moved.
private struct IconTab: View {
    let app: AppState
    let tab: WindowTab
    @State private var hover = false

    var body: some View {
        let selected = app.state.selectedTab == tab
        let fill = ProjectTabBox.fill(selected: selected, hover: hover)
        ProjectTabIcon(icon: tab == .servers ? .sshHost : .chats, active: selected || hover, badge: app.tabBadge(tab),
                       problem: tab == .servers && app.serversHaveProblem, statusOffset: Theme.ProjectTabs.iconStatusOffset, fill: fill)
            .padding(.trailing, Theme.Space.s1)
            .frame(width: Theme.ProjectTabs.iconWidth)
            .modifier(ProjectTabBox(fill: fill, edge: selected))
            .onTapGesture { app.selectTab(tab) }
            .onHover { hover = $0 }
            .pointingHand()
            .help(tab == .servers ? L10n.serversTabHelp : L10n.help(L10n.chatsTabHelp, .chatsTab))
    }
}

private struct ProjectTabItem: View {
    nonisolated static let strip = "projectTabs"
    let ctx: ActionContext
    let project: Project
    /// Its ⌃⌘ number for the tooltip: 1…8 by position, 9 for the last tab, 0 for none.
    let number: Int
    let selected: Bool
    let width: CGFloat
    let lifted: Bool
    /// Translation, the pointer's x and the strip's left edge (window points).
    let onDrag: (CGFloat, CGFloat, CGFloat) -> Void
    let onDragEnd: () -> Void
    /// The gesture went away without `onEnded` (SwiftUI drops it on deactivation, a sheet, window close).
    let onDragCancel: () -> Void
    @State private var hovered = false
    @State private var dragging = false
    @State private var stripMinX: CGFloat = 0
    /// True while the gesture lives; its reset without `onEnded` is a cancel.
    @GestureState private var pressed = false

    private var app: AppState { ctx.app }
    private var target: ActionTarget { .project(project.id) }
    private var hover: Bool {
        #if DEBUG
        if app.debugHover == target { return true }
        #endif
        return hovered
    }

    var body: some View {
        let renaming = app.renaming == target
        let fill = ProjectTabBox.fill(selected: selected, hover: hover, lifted: lifted)
        let lit = selected || hover || lifted
        HStack(spacing: 0) {
            ProjectTabIcon(icon: selected ? .projectOpen : .project, active: lit, badge: app.tabBadge(.project(project.id)), fill: fill)
                .padding(.trailing, Theme.Space.s2)
            if renaming {
                RenameField(app: app, target: target)
            } else {
                Text(verbatim: project.name).font(Theme.Typography.body.font(selected ? .semibold : .regular)).lineLimit(1).truncationMode(.tail)
                    .layoutPriority(-1)
                if project.host != nil { IconView(icon: .sshHost, size: Theme.Icon.inline).padding(.leading, Theme.Space.s1) }
                Spacer(minLength: Theme.Space.s1)
                Button { Action.closeProjectTab.perform(target, ctx) } label: {
                    IconView(icon: .close, active: lit, size: Theme.Icon.inline).frame(width: Theme.ProjectTabs.closeBox, height: Theme.ProjectTabs.closeBox)
                }
                .buttonStyle(HoverButtonStyle(radius: Theme.Radius.control))
                .environment(\.hoverPalette, .raised)
                .opacity(hover && !lifted ? 1 : 0)
                .help(L10n.closeProjectTabHelp)
            }
        }
        .font(Theme.Typography.body.font())
        .foregroundStyle(lit ? Theme.ui.text0 : Theme.ui.text2)
        .padding(.leading, Theme.Space.s2)
        .padding(.trailing, Theme.Space.s1)
        .frame(width: width)
        .modifier(ProjectTabBox(fill: fill, edge: selected || lifted))
        // One tap handler: a separate count-2 gesture would delay every single click.
        .onTapGesture {
            app.chromeClicked(target)
            app.selectProject(project.id)
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { Action.rename.perform(target, ctx) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX - $0.frame(in: .named(Self.strip)).minX } action: { stripMinX = $0 }
        // Global space: the dragged tab is offset while dragging, local translations would feed back.
        .simultaneousGesture(DragGesture(minimumDistance: Theme.dragThreshold, coordinateSpace: .global)
            .updating($pressed) { _, pressed, _ in pressed = true }
            .onChanged { value in
                guard app.renaming != target else { return }
                dragging = true
                onDrag(value.translation.width, value.location.x, stripMinX)
            }
            .onEnded { _ in
                guard dragging else { return }
                dragging = false
                onDragEnd()
            })
        .onChange(of: pressed) { _, live in
            // Next turn: a normal end has run `onEnded` by then (whatever order SwiftUI resets the state in).
            guard !live else { return }
            DispatchQueue.main.async {
                guard dragging else { return }
                dragging = false
                onDragCancel()
            }
        }
        .popoverContextMenu { actionMenu(for: target, ctx: ctx) }
        .help(help)
        .pointingHand(!renaming)
        .onHover { hovered = $0 }
    }

    private var help: String {
        L10n.help(project.name, (1...9).contains(number) ? .projectTab(number) : nil) + "\n" + app.projectPlace(project)
    }
}
