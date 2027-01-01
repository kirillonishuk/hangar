import AgentStatus
import AppKit
import Workspace

/// The tabs of the window bar (HD-184): what they show and what a click or a key does.
extension AppState {
    var shownProjects: [Project] { state.projects.filter { !$0.tabHidden } }

    /// Open chats of a tab.
    func tabChats(_ tab: WindowTab) -> [HangarTask] { state.tasks.filter { !$0.archived && state.tab(of: $0) == tab } }

    /// The states inside a tab, each once, the most important first; a seen answer is none. Its chats' own: the account's limit
    /// marks no tab, the meter shows it once (HD-196). Subagents behind an answer are work, beside «done» while it is unseen (HD-206).
    func tabStates(_ tab: WindowTab) -> [AgentState] {
        let states = tabChats(tab).flatMap { chat -> [AgentState] in
            let shown = shownState(of: chat)
            if ownState(of: chat) == .done, !doneSeen(chat) { return [.done, shown] }
            return shown == .done ? [] : [shown]
        }
        return tabOrder.filter(states.contains)
    }

    /// The leading state, or a seen answer.
    func tabBadge(_ tab: WindowTab) -> ProjectBadge? {
        tabStates(tab).first.map { ProjectBadge(state: $0) } ?? (tabChats(tab).contains { ownState(of: $0) == .done } ? ProjectBadge(state: .done, seen: true) : nil)
    }

    /// The last line of a tab's tooltip: all its states in words, those without room for an icon too.
    func tabStatusLine(_ tab: WindowTab) -> String {
        let states = tabStates(tab)
        if states.isEmpty { return tabBadge(tab).map { "\n" + L10n.statusLabel($0.state, seen: $0.seen) } ?? "" }
        return "\n" + states.map { L10n.statusLabel($0, seen: false) }.joined(separator: " · ")
    }

    /// The dot of «Серверы»: some server's row has it.
    var serversHaveProblem: Bool { sidebarHosts.contains { remote.hosts[$0]?.hasProblem == true } }

    /// The tabs of the bar in order: «Чаты», «Серверы» while there is one, the projects.
    var windowTabs: [WindowTab] { [.chats] + (hasServers ? [.servers] : []) + shownProjects.map { .project($0.id) } }

    /// A click on a tab, also on the selected one: History and «Все, кто ждёт» close. «Серверы» show the last terminal only while
    /// it runs or stays on screen: showing another would log in to its server, which only its own row does.
    func selectTab(_ tab: WindowTab) {
        sessionsViewVisible = false
        projectChoice += 1
        perform { s in
            s.attentionOnly = false
            let shown = s.selectedTaskId
            s.select(tab: tab)
            if tab == .servers, let last = s.tasks.first(where: { $0.id == s.selectedTaskId }), last.id != shown, !isRunning(last) { s.select(taskId: nil) }
        }
    }

    func selectProject(_ id: UUID) { selectTab(.project(id)) }

    /// «Добавьте папку проекта, чтобы начать» in place of the chat.
    var showsFirstStart: Bool { state.selectedTab != .servers && state.projects.isEmpty && state.hostShells.isEmpty && state.freeChats.isEmpty }

    /// The button of the empty area without a chat: «Подключиться к серверу…» on «Серверы», else a new chat.
    func emptyAreaButton(connect: () -> Void) {
        if state.selectedTab == .servers { connect() } else { newChat() }
    }

    /// ⌃⌘1…8: the n-th shown tab; ⌃⌘9: the last one.
    func selectProject(number n: Int) {
        let shown = shownProjects
        if let i = tabIndex(number: n, count: shown.count) { selectProject(shown[i].id) }
    }

    /// ⌃⌘[ and ⌃⌘]: the neighbour tab, «Чаты» and «Серверы» included, wrapping around.
    func cycleProject(_ offset: Int) {
        let tabs = windowTabs
        let i = tabs.firstIndex(of: state.selectedTab) ?? 0
        selectTab(tabs[(i + offset + tabs.count) % tabs.count])
    }

    func moveProjectTab(_ id: UUID, to slot: Int) {
        moveProject(id, to: ProjectStrip.modelIndex(of: id, slot: slot, shown: shownProjects.map(\.id), all: state.projects.map(\.id)))
    }

    /// The word of a project in the «⌄» menu: «ждёт 12 м» of its longest wait, «ошибка», «на лимите»; nil when nobody needs an answer.
    func projectWord(_ project: UUID, now: Date = Date()) -> (text: String, tone: PopoverMenuNote.Tone)? {
        guard let badge = tabBadge(.project(project)), needsAction(badge.state) else { return nil }
        if badge.state == .waiting {
            let since = tabChats(.project(project)).compactMap { longestWait(of: $0)?.attention.since }.min()
            return (rowWaitingWord(since: since, now: now), .waiting)
        }
        return (L10n.rowStatus(badge.state), badge.state == .failed ? .failed : .waiting)
    }

    /// «⌄» and ⌃⌘P: every project by name; those whose chats need an answer first, closed tabs in a group of their own.
    func projectMenu(_ query: String, now: Date = Date()) -> [PopoverMenuEntry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let found = state.projects.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) }
        guard !found.isEmpty else { return q.isEmpty ? [] : [.header(L10n.shortcutsNothing)] }
        let urgent = found.filter { projectWord($0.id, now: now) != nil }
        let quiet = found.filter { p in !urgent.contains { $0.id == p.id } }
        let groups = [(L10n.projectsUrgent, urgent), (L10n.projectsRest, quiet.filter { !$0.tabHidden }), (L10n.projectsClosed, quiet.filter(\.tabHidden))]
        return groups.filter { !$0.1.isEmpty }.flatMap { title, projects in [.header(title)] + projects.map { .item(projectItem($0, now: now)) } }
    }

    func projectItem(_ project: Project, now: Date = Date()) -> PopoverMenuItem {
        let badge = tabBadge(.project(project.id)), word = projectWord(project.id, now: now)
        var item = PopoverMenuItem(title: project.name, note: word?.text ?? (project.id == state.selectedProjectId ? L10n.projectIsOpen : nil),
                                   help: projectPlace(project)) { [weak self] in self?.selectProject(project.id) }
        item.status = badge ?? ProjectBadge(state: .idle)
        item.moreStatuses = Array(ProjectStrip.icons(tabStates(.project(project.id)), two: false).dropFirst())
        item.noteTone = word?.tone ?? .plain
        item.mark = project.host == nil ? nil : .sshHost
        return item
    }

    func projectPlace(_ project: Project) -> String { project.host.map { "\($0):\(project.path)" } ?? project.path }

    /// The number on «⌄»: projects out of sight — past the edge or with a closed tab — whose chats need an answer.
    /// The state is the most urgent of them, in the tabs' own order.
    func unseenProjects(visible: Set<UUID>) -> (count: Int, state: AgentState)? {
        let states = state.projects.filter { !visible.contains($0.id) || $0.tabHidden }.compactMap { tabBadge(.project($0.id))?.state }.filter(needsAction)
        return projectBadge(states.map { ($0, false) }).map { (states.count, $0.state) }
    }
}

/// «⌘O» and «+»: where the project's folder is, a server's plain terminal, then the closed tabs.
@MainActor func addProjectMenu(_ ctx: ActionContext) -> [PopoverMenuEntry] {
    let closed = ctx.app.state.projects.filter(\.tabHidden)
    return [.item(PopoverMenuItem(title: L10n.addLocalProject, icon: .project) { ctx.addLocalProject() }),
            .item(PopoverMenuItem(title: L10n.addRemoteProject, icon: .sshHost) { ctx.addRemoteProject() }),
            .item(PopoverMenuItem(title: L10n.connectToHost, icon: .shell) { ctx.connectHost() })]
        + (closed.isEmpty ? [] : [.separator, .header(L10n.projectsClosed)] + closed.map { .item(ctx.app.projectItem($0)) })
}

/// Geometry of the project tabs; scrolling and reordering are `TabStrip`'s.
enum ProjectStrip {
    /// The name between two equal sides: one icon and «×» fit into them, each further icon widens the tab (HD-206).
    static func natural(name: String, server: Bool, icons: Int = 0) -> CGFloat {
        label(name, max: .greatestFiniteMagnitude).width + chrome(server: server, icons: icons)
    }

    /// What of a tab's width is not its name.
    static func chrome(server: Bool, icons: Int) -> CGFloat {
        2 * Theme.ProjectTabs.side + (server ? serverMark : 0) + CGFloat(max(icons - 1, 0)) * (Theme.Icon.inline + Theme.ProjectTabs.iconsGap)
    }

    /// The icons before a name. Whoever waits and whoever is on the limit have one colour role: «?» speaks for both. `two`: no room
    /// for all — the leading one and «works», else the next.
    static func icons(_ states: [AgentState], two: Bool) -> [AgentState] {
        let drawn = states.contains(.waiting) ? states.filter { $0 != .limit } : states
        guard two, drawn.count > 2 else { return drawn }
        return [drawn[0], drawn.contains(.working) ? .working : drawn[1]]
    }

    /// Two icons at most: the tabs, each with all its icons (`full`), don't fit. Asked of the full widths, never of those drawn:
    /// the bar would flip between the two.
    static func crowded(full: [CGFloat], room: CGFloat) -> Bool {
        TabStrip.content(full.map { min($0, Theme.ProjectTabs.maxWidth) }) > room
    }

    /// The places of a tab's icons under the pointer (HD-203): the first tells the state at once, the others and the width stay as
    /// the pointer found them. nil — an empty place: the first icon is the same one, or there is no state any more.
    static func held(_ now: [AgentState], as drawn: [AgentState?]) -> [AgentState?] {
        guard drawn.count > 1 else { return Array(now.prefix(1)) }
        return [now.first] + drawn.dropFirst().map { $0 == now.first ? nil : $0 }
    }

    /// The server's mark after the name, with its gap.
    static let serverMark: CGFloat = Theme.Space.iconGap + Theme.Icon.inline

    /// A name as a tab draws it: `width` of its letters as seen, starting `left` in the text's own box. The font's box would
    /// make the sides unequal to the eye.
    struct Label: Equatable { var text: String, width: CGFloat, left: CGFloat }

    /// Cut at the end, with «…», when wider than `max`.
    static func label(_ name: String, max: CGFloat) -> Label {
        let font = Theme.Typography.body.nsFont()
        func measured(_ text: String) -> Label {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds), full = CTLineGetTypographicBounds(line, nil, nil, nil)
            // An emoji is a picture without an outline: no letter leaves that much at its side, so the font's box counts.
            let left = ink.isNull || ink.minX > Theme.Space.s1 ? 0 : ink.minX
            let right = ink.isNull || full - ink.maxX > Theme.Space.s1 ? full : ink.maxX
            return Label(text: text, width: ceil(Swift.max(right - left, 0) * 2) / 2, left: left)
        }
        let whole = measured(name)
        guard whole.width > max else { return whole }
        let letters = Array(name)
        func cut(_ n: Int) -> Label { measured(String(letters.prefix(n)).trimmingCharacters(in: .whitespaces) + "…") }
        var (fits, over) = (0, letters.count)
        while over - fits > 1 {
            let n = (fits + over) / 2
            if cut(n).width <= max { fits = n } else { over = n }
        }
        return cut(fits)
    }

    /// The line along a tab's top: who waits, stopped on the limit (the same colour role), failed, answered unseen, works. A lost
    /// sight has only its icon.
    static func hasLine(_ state: AgentState?) -> Bool { state.map { $0 != .unknown } ?? false }

    /// «×» under the pointer: in the place of the first icon, the line still tells the state (HD-206).
    static func closes(hover: Bool, lifted: Bool) -> Bool { hover && !lifted }

    /// What is left for the tabs in a bar of `width` after the `fixed` icon tabs («Чаты», «Серверы»), «+» and «⌄». The empty place to drag the window by is
    /// kept too, unless a single narrow tab needs it.
    static func room(width: CGFloat, fixed: Int) -> CGFloat {
        let rest = width - controls(fixed)
        return max(rest - Theme.ProjectTabs.dragGap, min(rest, Theme.ProjectTabs.minWidth), 0)
    }

    /// The icon tabs, «+» and «⌄» with the lines and the gaps around the tabs.
    static func controls(_ fixed: Int) -> CGFloat {
        let lines = 2 + 3 * Theme.Space.s1
        return lines + CGFloat(fixed) * Theme.ProjectTabs.iconWidth + Theme.tabGap + Theme.Height.controlRegular + Theme.ProjectTabs.moreWidth
    }

    /// Whether «Обновить до X» (`offer` wide) keeps its words in a window bar of `width`, its content starting at
    /// `leading`, with `icons` buttons at the right: they go before the selected tab gets narrower than its least and
    /// before the place to drag the window by.
    static func namesUpdate(width: CGFloat, leading: CGFloat, offer: CGFloat, icons: Int, fixed: Int) -> Bool {
        let button = Theme.Height.controlRegular + Theme.Space.s2
        let strip = width - leading - Theme.Space.s3 - button * CGFloat(1 + icons) - offer - Theme.Space.s2
        return strip - controls(fixed) - Theme.ProjectTabs.dragGap >= Theme.ProjectTabs.minWidth
    }

    /// Tabs don't shrink as the terminal's do; one alone wider than the room does, so the selected tab always shows whole.
    static func widths(natural: [CGFloat], room: CGFloat) -> [CGFloat] {
        natural.map { min($0, Theme.ProjectTabs.maxWidth, max(room, Theme.ProjectTabs.iconWidth)) }
    }

    /// The strip as laid out: its tabs in order and the room it was given.
    struct Laid: Equatable {
        var ids: [UUID], widths: [CGFloat], room: CGFloat
        var content: CGFloat { TabStrip.content(widths) }
        var viewport: CGFloat { min(content, room) }
        func clamp(_ offset: CGFloat) -> CGFloat { TabStrip.clamp(offset, viewport: viewport, content: content) }
        func shows(_ id: UUID, at offset: CGFloat) -> Bool {
            zip(ids, TabStrip.whole(widths: widths, offset: clamp(offset), viewport: viewport)).contains { $0 == id && $1 }
        }
    }

    /// The scroll once `old` became `new`. A tab just chosen comes into sight; otherwise it only stays in sight if it was
    /// there: renames and other tabs' «×» must not push it out, nor throw back a bar scrolled away from it.
    static func scroll(_ offset: CGFloat, from old: Laid, to new: Laid, tab: UUID?, chosen: Bool) -> CGFloat {
        guard let tab, let i = new.ids.firstIndex(of: tab), chosen || old.room <= 0 || old.shows(tab, at: offset) else { return new.clamp(offset) }
        return TabStrip.reveal(index: i, widths: new.widths, offset: new.clamp(offset), viewport: new.viewport)
    }

    /// Where a tab dropped at `slot` (among the other shown tabs) goes in the whole list, closed tabs included.
    static func modelIndex(of id: UUID, slot: Int, shown: [UUID], all: [UUID]) -> Int {
        let rest = all.filter { $0 != id }, others = shown.filter { $0 != id }
        if others.indices.contains(slot), let i = rest.firstIndex(of: others[slot]) { return i }
        return others.last.flatMap { rest.firstIndex(of: $0) }.map { $0 + 1 } ?? rest.count
    }
}
