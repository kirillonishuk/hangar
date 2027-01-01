import AgentStatus
import AppKit
import SwiftUI
import Workspace

/// Projects as tabs of the window bar (design system §3.1, HD-184, HD-201): «Чаты» and «Серверы» as icons, always in sight, then the
/// projects in their order, «+» and «⌄» with all of them, a line between the groups. Tabs keep their width; what doesn't fit scrolls, only whole tabs are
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
    /// The icons as the pointer found them: until it leaves, no width changes under it (HD-203). Another room ends it.
    @State private var held: Held?

    private struct Held { let room: CGFloat, two: Bool, icons: [UUID: [AgentState?]] }

    @State private var moreAnchor = MenuAnchor()
    @State private var addAnchor = MenuAnchor()

    /// What moves the strip: its layout, and the choice of a tab (selected or renamed).
    private struct ScrollKey: Equatable { let laid: ProjectStrip.Laid, tab: UUID?, renamed: UUID?, choice: Int }

    private func scrollKey(_ shown: [Project], _ widths: [CGFloat], room: CGFloat) -> ScrollKey {
        var renamed: UUID?
        if case .project(let id)? = app.renaming { renamed = id }
        return ScrollKey(laid: .init(ids: shown.map(\.id), widths: widths, room: room),
                         tab: app.state.selectedProjectId, renamed: renamed, choice: app.projectChoice)
    }

    var body: some View {
        GeometryReader { geo in
            let shown = app.shownProjects
            let width = ProjectStrip.room(width: geo.size.width, fixed: app.hasServers ? 2 : 1)
            let icons = self.icons(shown, room: width), w = widths(shown, icons, room: width)
            HStack(spacing: 0) {
                BarLine().padding(.trailing, Theme.Space.s1)
                IconTab(app: app, tab: .chats)
                if app.hasServers { IconTab(app: app, tab: .servers) }
                BarLine().padding(.horizontal, Theme.Space.s1)
                if !shown.isEmpty { strip(shown, icons, w, room: width) }
                IconButton(icon: .add, size: .regular, help: L10n.help(L10n.addProject, .addProject), action: showAdd)
                    .background(MenuAnchorView(anchor: addAnchor))
                    .background(alignment: .leading) { if endsWithLine(shown, w, room: width) { BarLine().offset(x: -Theme.ProjectTabs.lineOffset) } }
                    .padding(.leading, shown.isEmpty ? 0 : Theme.tabGap)
                if !app.state.projects.isEmpty { moreButton(shown, w, room: width) }
            }
            .frame(maxHeight: .infinity)
            .onChange(of: scrollKey(shown, w, room: width), initial: true) { old, new in
                room = new.laid.room
                if let held, held.room != room { hold(true) }
                guard room > 0 else { return }
                // The first call has the same key twice.
                let chosen = old == new || new.tab != old.tab || new.choice != old.choice || (new.renamed != nil && new.renamed != old.renamed)
                scroll = ProjectStrip.scroll(scroll, from: old.laid, to: new.laid, tab: new.renamed ?? new.tab, chosen: chosen)
            }
        }
        // The bar's whole place, its gaps and the empty end too: between two tabs the pointer has not left it.
        .background(WindowDragArea())
        .onHover(perform: hold)
        .onAppear {
            app.showProjectsMenu = showAll
            app.showAddProjectMenu = showAdd
            #if DEBUG
            app.debugProjectScroll = { offset in
                if let offset { scroll = offset }
                return scroll
            }
            app.debugProjectHover = { hold($0) }
            app.debugProjectDrag = { id, dx in
                let shown = app.shownProjects
                let w = widths(shown, icons(shown, room: room), room: room)
                if let dx { dragged(id, dx: dx, x: nil, viewport: viewport(w, room: room), content: TabStrip.content(w), minX: 0) } else { endDrag(id, shown: shown) }
            }
            #endif
        }
    }

    // MARK: Layout

    private func natural(_ project: Project, icons: Int) -> CGFloat {
        app.renaming == .project(project.id) ? Theme.ProjectTabs.maxWidth : ProjectStrip.natural(name: project.name, server: project.host != nil, icons: icons)
    }

    private func crowded(_ shown: [Project], _ states: [[AgentState]], room: CGFloat) -> Bool {
        ProjectStrip.crowded(full: zip(shown, states).map { natural($0, icons: ProjectStrip.icons($1, two: false).count) }, room: room)
    }

    /// The places of each tab's icons.
    private func icons(_ shown: [Project], room: CGFloat) -> [[AgentState?]] {
        let states = shown.map { app.tabStates(.project($0.id)) }, held = self.held?.room == room ? self.held : nil
        let two = held?.two ?? crowded(shown, states, room: room)
        return zip(shown, states).map { project, states in
            let now = ProjectStrip.icons(states, two: two)
            return held?.icons[project.id].map { ProjectStrip.held(now, as: $0) } ?? now
        }
    }

    private func hold(_ inside: Bool) {
        guard inside, room > 0 else { return held = nil }
        let shown = app.shownProjects
        let two = crowded(shown, shown.map { app.tabStates(.project($0.id)) }, room: room)
        held = Held(room: room, two: two, icons: Dictionary(uniqueKeysWithValues: zip(shown.map(\.id), icons(shown, room: room))))
    }

    private func widths(_ shown: [Project], _ icons: [[AgentState?]], room: CGFloat) -> [CGFloat] {
        ProjectStrip.widths(natural: zip(shown, icons).map { natural($0, icons: $1.count) }, room: room)
    }
    private func viewport(_ widths: [CGFloat], room: CGFloat) -> CGFloat { min(TabStrip.content(widths), room) }

    private func whole(_ widths: [CGFloat], room: CGFloat) -> [Bool] {
        let port = viewport(widths, room: room)
        return TabStrip.whole(widths: widths, offset: TabStrip.clamp(scroll, viewport: port, content: TabStrip.content(widths)), viewport: port)
    }

    /// The line between two tabs; none beside the selected or the dragged one, whose own edges part it.
    private func parted(_ i: Int, _ shown: [Project], seen: [Bool]) -> Bool {
        i > 0 && [i - 1, i].allSatisfy { seen[$0] && shown[$0].id != app.state.selectedProjectId && shown[$0].id != drag?.project }
    }

    /// The line between the tabs and «+»: not beside the selected tab.
    private func endsWithLine(_ shown: [Project], _ w: [CGFloat], room: CGFloat) -> Bool {
        guard let last = shown.last else { return false }
        return last.id != app.state.selectedProjectId || whole(w, room: room).last == false
    }

    // MARK: Strip

    @ViewBuilder private func strip(_ shown: [Project], _ icons: [[AgentState?]], _ w: [CGFloat], room: CGFloat) -> some View {
        let port = viewport(w, room: room), content = TabStrip.content(w)
        let offset = TabStrip.clamp(scroll, viewport: port, content: content)
        let seen = whole(w, room: room)
        let from = drag.flatMap { d in shown.firstIndex { $0.id == d.project } }
        let dx = drag.map { $0.dx + offset - $0.from } ?? 0
        HStack(spacing: Theme.tabGap) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, project in
                let dragging = i == from
                ProjectTabItem(ctx: ctx, project: project, number: i < 8 ? i + 1 : i == shown.count - 1 ? 9 : 0,
                               selected: project.id == app.state.selectedProjectId, marks: icons[i], width: w[i], lifted: dragging,
                               onDrag: { dx, x, minX in dragged(project.id, dx: dx, x: x, viewport: port, content: content, minX: minX) },
                               onDragEnd: { endDrag(project.id, shown: shown) },
                               onDragCancel: { if drag?.project == project.id { finishDrag() } else { dragStopped = false } })
                    .offset(x: dragging ? dx : 0)
                    .background(alignment: .leading) { if parted(i, shown, seen: seen) { BarLine().offset(x: -Theme.ProjectTabs.lineOffset) } }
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
        // The bar's full height: the selected tab reaches its bottom.
        .frame(width: port, height: Theme.Height.barTabs, alignment: .leading)
        .clipped()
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
        let w = widths(shown, icons(shown, room: room), room: room)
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

    /// «⌄»: always there, a button like «+»; the number, of projects out of sight that need an answer, widens it.
    private func moreButton(_ shown: [Project], _ w: [CGFloat], room: CGFloat) -> some View {
        let visible = Set(zip(shown, whole(w, room: room)).filter(\.1).map(\.0.id))
        let unseen = app.unseenProjects(visible: visible)
        #if DEBUG
        let lit = app.debugHoverMore  // snapshots can't hover
        #else
        let lit = false
        #endif
        return Button(action: showAll) {
            HStack(spacing: Theme.Space.s1) {
                IconView(icon: .chevronDown, size: Theme.Icon.toolbar)
                if let unseen {
                    Text(verbatim: "\(unseen.count)")
                        .font(Theme.Typography.caption.font(.semibold).monospacedDigit())
                        .foregroundStyle(unseen.state == .failed ? Theme.ui.onAccent : Theme.ui.bg0)
                        .padding(.horizontal, Theme.Space.s1)
                        .frame(minWidth: Theme.Inbox.badge, minHeight: Theme.Inbox.badge, maxHeight: Theme.Inbox.badge)
                        .background(Capsule().fill(unseen.state == .failed ? Theme.ui.failed : Theme.ui.waiting))
                }
            }
        }
        .buttonStyle(IconButtonStyle(size: .regular, grows: unseen != nil, lit: lit))
        .background(MenuAnchorView(anchor: moreAnchor))
        .help(L10n.help(L10n.allProjects, .allProjects) + (unseen.map { "\n" + L10n.projectsUnseen($0.count) } ?? ""))
        // Its room is kept with and without the number: the tabs' room must not depend on it.
        .frame(width: Theme.ProjectTabs.moreWidth, alignment: .leading)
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

/// The line between the groups of the bar and between its tabs.
private struct BarLine: View {
    var body: some View { Rectangle().fill(Theme.ui.line2).frame(width: 1, height: Theme.ProjectTabs.lineHeight) }
}

/// The selected tab's outline: rounded at the top, open at the bottom, where the tab goes over into what lies below the bar.
private struct TabOutline: Shape {
    /// Half the stroke, so it stays inside the tab.
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let l = rect.minX + inset, r = rect.maxX - inset, t = rect.minY + inset, radius = Theme.Radius.control
        var p = Path()
        p.move(to: CGPoint(x: l, y: rect.maxY))
        p.addArc(tangent1End: CGPoint(x: l, y: t), tangent2End: CGPoint(x: r, y: t), radius: radius)
        p.addArc(tangent1End: CGPoint(x: r, y: t), tangent2End: CGPoint(x: r, y: rect.maxY), radius: radius)
        p.addLine(to: CGPoint(x: r, y: rect.maxY))
        return p
    }
}

/// A state on a project's tab: 12 to the strokes' edges, left of the name. Only who waits is a filled disc.
private struct TabMark: View {
    let state: AgentState
    /// The only icon takes its drawn width, so the sides are equal to the eye; among others each has the same place.
    let alone: Bool

    var body: some View {
        let glyph = StatusMark.icon(state)?.fitted(Theme.Icon.inline)
        ZStack {
            if state == .waiting {
                Circle().fill(Theme.ui.waiting)
                IconView(icon: .questionMark, size: Theme.ProjectTabs.askGlyph, tint: Theme.ui.bg0)
            } else if let icon = StatusMark.icon(state), let glyph {
                if icon == .spinner {
                    Spinner(color: NSColor(Theme.ui.status(state))).frame(width: glyph.size, height: glyph.size)
                } else {
                    IconView(icon: icon, size: glyph.size, tint: Theme.ui.status(state)).offset(glyph.shift)
                }
            }
        }
        .frame(width: state == .waiting || !alone ? Theme.Icon.inline : glyph?.width, height: Theme.Icon.inline)
    }
}

/// The state's line, at one height on every tab, chosen or not; it never moves (HD-206).
private struct StateLine: View {
    let state: AgentState

    var body: some View {
        Capsule().fill(Theme.ui.status(state))
            .frame(height: Theme.ProjectTabs.stateLine)
            .padding(.horizontal, Theme.ProjectTabs.stateLineInset)
            .padding(.top, Theme.ProjectTabs.top)
            .frame(height: Theme.Height.barTabs, alignment: .top)
            .allowsHitTesting(false)
    }
}

/// The look of a tab on the `bg0` bar: selected — `bg1` with a `line2` edge down to the bar's bottom, over its line, so it
/// opens into the sidebar and the chat's tabs (HD-201); hover — a `hover` box; lifted by a drag — the outline in `bg2`.
private struct ProjectTabBox: ViewModifier {
    let selected: Bool
    let hover: Bool
    var lifted = false
    /// Of the hover box; nil — the tab's.
    var boxWidth: CGFloat?

    func body(content: Content) -> some View {
        content
            .frame(height: Theme.Height.barTabs)
            .background {
                if selected || lifted {
                    TabOutline().fill(Self.fill(selected: selected, hover: hover, lifted: lifted))
                        .overlay(TabOutline(inset: 0.5).stroke(Theme.ui.line2, lineWidth: 1))
                        .padding(.top, Theme.ProjectTabs.top)
                } else if hover {
                    RoundedRectangle(cornerRadius: Theme.Radius.control).fill(Theme.ui.hover).frame(width: boxWidth, height: Theme.ProjectTabs.height)
                }
            }
    }

    static func fill(selected: Bool, hover: Bool, lifted: Bool = false) -> Color {
        lifted ? Theme.ui.bg2 : selected ? Theme.ui.bg1 : hover ? Theme.ui.hover : Theme.ui.bg0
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
        let fill = ProjectTabBox.fill(selected: selected, hover: hover), mark = app.tabStates(tab).first
        IconView(icon: tab == .servers ? .sshHost : .chats, active: selected || hover, size: Theme.Icon.toolbar)
            .overlay(alignment: .bottomTrailing) {
                // The line tells of work; the corner is for what calls.
                if let mark, needsAction(mark) || mark == .done {
                    StatusDot(state: mark, size: Theme.Icon.statusBadge, border: fill, borderWidth: Theme.railDotBorder)
                        .offset(Theme.ProjectTabs.statusOffset)
                }
            }
            // Selected, the server's own row has the dot.
            .overlay(alignment: .topTrailing) { if tab == .servers, !selected, app.serversHaveProblem { AttentionDot(border: fill) } }
            .frame(width: Theme.ProjectTabs.iconWidth)
            .modifier(ProjectTabBox(selected: selected, hover: hover, boxWidth: Theme.Height.controlRegular))
            .overlay { if let mark, ProjectStrip.hasLine(mark) { StateLine(state: mark) } }
            // As the bar's buttons: what lights up is what a click hits.
            .contentShape(Rectangle().size(width: Theme.Height.controlRegular, height: Theme.Height.controlRegular)
                .offset(x: (Theme.ProjectTabs.iconWidth - Theme.Height.controlRegular) / 2, y: (Theme.Height.barTabs - Theme.Height.controlRegular) / 2))
            .onTapGesture { app.selectTab(tab) }
            .onHover { hover = $0 }
            .pointingHand()
            .help((tab == .servers ? L10n.serversTabHelp : L10n.help(L10n.chatsTabHelp, .chatsTab)) + app.tabStatusLine(tab))
    }
}

private struct ProjectTabItem: View {
    nonisolated static let strip = "projectTabs"
    let ctx: ActionContext
    let project: Project
    /// Its ⌃⌘ number for the tooltip: 1…8 by position, 9 for the last tab, 0 for none.
    let number: Int
    let selected: Bool
    /// The places of its icons, the leading state first; nil — kept empty under the pointer (`ProjectStrip.held`).
    let marks: [AgentState?]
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
        let lit = selected || hover || lifted
        let first = marks.first ?? nil
        let closes = ProjectStrip.closes(hover: hover, lifted: lifted)
        let server = project.host == nil ? nil : Icon.sshHost.fitted(Theme.Icon.inline)
        HStack(spacing: Theme.Space.iconGap) {
            if renaming {
                RenameField(app: app, target: target).padding(.horizontal, Theme.ProjectTabs.side)
            } else {
                let name = ProjectStrip.label(project.name, max: width - ProjectStrip.chrome(server: server != nil, icons: marks.count))
                if !marks.isEmpty {
                    HStack(spacing: Theme.ProjectTabs.iconsGap) {
                        ForEach(Array(marks.enumerated()), id: \.offset) { i, state in
                            Group {
                                if let state { TabMark(state: state, alone: marks.count == 1) } else { Color.clear.frame(width: Theme.Icon.inline, height: Theme.Icon.inline) }
                            }
                            .opacity(i == 0 && closes ? 0 : 1)
                            .overlay { if i == 0, closes { closeButton(lit: lit) } }
                        }
                    }
                }
                Text(verbatim: name.text).fixedSize().offset(x: -name.left).frame(width: name.width, alignment: .leading)
                if let server { IconView(icon: .sshHost, size: server.size).offset(server.shift).frame(width: server.width, height: Theme.Icon.inline) }
            }
        }
        .font(Theme.Typography.body.font())
        .foregroundStyle(lit ? Theme.ui.text0 : Theme.ui.text2)
        .frame(width: width)
        .overlay(alignment: .leading) {
            if closes, marks.isEmpty, !renaming { closeButton(lit: lit).frame(width: Theme.ProjectTabs.side) }
        }
        .modifier(ProjectTabBox(selected: selected, hover: hover, lifted: lifted))
        .overlay { if let first, ProjectStrip.hasLine(first) { StateLine(state: first) } }
        // What lights up is what a click hits; the bar's edge above it moves the window.
        .contentShape(Rectangle().size(width: width, height: selected || lifted ? Theme.Height.barTabs - Theme.ProjectTabs.top : Theme.ProjectTabs.height)
            .offset(y: Theme.ProjectTabs.top))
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

    /// Wider than the icon it stands for; its overlay takes no place, so the name never moves.
    private func closeButton(lit: Bool) -> some View {
        Button { Action.closeProjectTab.perform(target, ctx) } label: {
            IconView(icon: .close, active: lit, size: Theme.Icon.inline).frame(width: Theme.ProjectTabs.closeBox, height: Theme.ProjectTabs.closeBox)
        }
        .buttonStyle(HoverButtonStyle(radius: Theme.Radius.control))
        .environment(\.hoverPalette, .raised)
        .fixedSize()
        .help(L10n.closeProjectTabHelp)
    }

    private var help: String {
        L10n.help(project.name, (1...9).contains(number) ? .projectTab(number) : nil) + "\n" + app.projectPlace(project)
            + app.tabStatusLine(.project(project.id))
    }
}
