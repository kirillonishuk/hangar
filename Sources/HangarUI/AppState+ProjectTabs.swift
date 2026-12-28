import AgentStatus
import Foundation
import Workspace

/// The project tabs of the window bar (HD-184): what they show and what a click or a key does. nil is «Общее».
extension AppState {
    var shownProjects: [Project] { state.projects.filter { !$0.tabHidden } }

    /// Open chats of a tab; «Общее»: chats without a project and servers' terminals.
    func tabChats(_ project: UUID?) -> [HangarTask] {
        if let project { return state.tasks(in: project) }
        return state.tasks.filter { t in !t.archived && !state.projects.contains { $0.id == t.projectId } }
    }

    func tabBadge(_ project: UUID?) -> ProjectBadge? {
        projectBadge(tabChats(project).map { (displayState(of: $0), doneSeen($0)) })
    }

    /// A click on a tab, also on the selected one: History and «Все, кто ждёт» close.
    func selectProject(_ id: UUID?) {
        sessionsViewVisible = false
        projectChoice += 1
        perform { s in
            s.attentionOnly = false
            s.selectProject(id)
        }
    }

    /// ⌃⌘1…8: the n-th shown tab; ⌃⌘9: the last one.
    func selectProject(number n: Int) {
        let shown = shownProjects
        if let i = tabIndex(number: n, count: shown.count) { selectProject(shown[i].id) }
    }

    /// ⌃⌘[ and ⌃⌘]: the neighbour tab, «Общее» included, wrapping around.
    func cycleProject(_ offset: Int) {
        let tabs: [UUID?] = [nil] + shownProjects.map(\.id)
        let i = tabs.firstIndex(of: state.selectedProjectId) ?? 0
        selectProject(tabs[(i + offset + tabs.count) % tabs.count])
    }

    func moveProjectTab(_ id: UUID, to slot: Int) {
        moveProject(id, to: ProjectStrip.modelIndex(of: id, slot: slot, shown: shownProjects.map(\.id), all: state.projects.map(\.id)))
    }

    /// The word of a project in the «⌄» menu: «ждёт 12 м» of its longest wait, «ошибка», «на лимите»; nil when nobody needs an answer.
    func projectWord(_ project: UUID, now: Date = Date()) -> (text: String, tone: PopoverMenuNote.Tone)? {
        guard let badge = tabBadge(project), needsAction(badge.state) else { return nil }
        if badge.state == .waiting {
            let since = tabChats(project).compactMap { longestWait(of: $0)?.attention.since }.min()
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
        let badge = tabBadge(project.id), word = projectWord(project.id, now: now)
        var item = PopoverMenuItem(title: project.name, note: word?.text ?? (project.id == state.selectedProjectId ? L10n.projectIsOpen : nil),
                                   help: projectPlace(project)) { [weak self] in self?.selectProject(project.id) }
        item.status = badge ?? ProjectBadge(state: .idle)
        item.noteTone = word?.tone ?? .plain
        item.mark = project.host == nil ? nil : .sshHost
        return item
    }

    func projectPlace(_ project: Project) -> String { project.host.map { "\($0):\(project.path)" } ?? project.path }

    /// The number on «⌄»: projects out of sight — past the edge or with a closed tab — whose chats need an answer.
    /// The state is the most urgent of them, in the tabs' own order.
    func unseenProjects(visible: Set<UUID>) -> (count: Int, state: AgentState)? {
        let states = state.projects.filter { !visible.contains($0.id) || $0.tabHidden }.compactMap { tabBadge($0.id)?.state }.filter(needsAction)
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
    /// What is left for the tabs in a bar of `width` after «Общее», «⌄» and «+». The empty place to drag the window by is
    /// kept too, unless a single narrow tab needs it.
    static func room(width: CGFloat) -> CGFloat {
        let rest = width - controls
        return max(rest - Theme.ProjectTabs.dragGap, min(rest, Theme.ProjectTabs.minWidth), 0)
    }

    /// «Общее», «⌄» and «+» with the gaps around the tabs.
    private static let controls = Theme.ProjectTabs.commonWidth + Theme.ProjectTabs.moreWidth + Theme.Height.controlRegular + 3 * Theme.tabGap

    /// Whether «Обновить до X» (`offer` wide) keeps its words in a window bar of `width`, its content starting at
    /// `leading`, with `icons` buttons at the right: they go before the selected tab gets narrower than its least and
    /// before the place to drag the window by.
    static func namesUpdate(width: CGFloat, leading: CGFloat, offer: CGFloat, icons: Int) -> Bool {
        let button = Theme.Height.controlRegular + Theme.Space.s2
        let strip = width - leading - Theme.Space.s3 - button * CGFloat(1 + icons) - offer - Theme.Space.s2
        return strip - controls - Theme.ProjectTabs.dragGap >= Theme.ProjectTabs.minWidth
    }

    /// Tabs don't shrink as the terminal's do; one alone wider than the room does, so the selected tab always shows whole.
    static func widths(natural: [CGFloat], room: CGFloat) -> [CGFloat] {
        natural.map { min($0, Theme.ProjectTabs.maxWidth, max(room, Theme.ProjectTabs.commonWidth)) }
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
        return TabStrip.reveal(index: i, widths: new.widths, offset: new.clamp(offset), viewport: new.viewport, margin: 0)
    }

    /// Where a tab dropped at `slot` (among the other shown tabs) goes in the whole list, closed tabs included.
    static func modelIndex(of id: UUID, slot: Int, shown: [UUID], all: [UUID]) -> Int {
        let rest = all.filter { $0 != id }, others = shown.filter { $0 != id }
        if others.indices.contains(slot), let i = rest.firstIndex(of: others[slot]) { return i }
        return others.last.flatMap { rest.firstIndex(of: $0) }.map { $0 + 1 } ?? rest.count
    }
}
