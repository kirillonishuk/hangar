import AgentStatus
import SwiftUI
import Workspace

/// One chat of the sidebar, 40 (§3.3, HD-204): status icon, name and one time at the end; below, in words, what its agent waits
/// for, does or answered. The height never depends on them. On hover pin and «⋯» cover the time and the name's tail: nothing
/// moves (HD-160). Chats of projects, chats without one and a server's terminal are all this row; the terminal on its own tab
/// has nothing to tell and keeps one line.
struct ChatRow: View {
    let ctx: ActionContext
    let task: HangarTask
    var depth = 0
    /// The project's name: the row stands outside its own tab, and a click goes there. First on the second line.
    var place: String?
    /// In its own list: its sub-chats fold here, its subagents unfold here.
    var nests = true
    /// The row of the chat in the tab's list tells when it is out of sight. The block of waiting ones shows the same chat again: that copy says nothing.
    var reports = true
    /// Part of a `ChatBlock`, which draws the card.
    var inBlock = false
    let collapsed: Bool
    /// Reordering: live translation, then the final one.
    var onDrag: ((CGFloat) -> Void)?
    var onDragEnd: ((CGFloat) -> Void)?
    /// Scrolled into sight: only then the minutes run.
    @State private var inSight = true
    /// In sight enough to be noticed.
    @State private var noticed = true
    @State private var rowId = UUID()

    private var app: AppState { ctx.app }
    private var target: ActionTarget { .task(task.id) }
    private var host: String? { app.state.hostShell(ofTask: task.id)?.host }
    /// Only a chat without a project is listed while archived: it sleeps, a click wakes it.
    private var asleep: Bool { task.archived }

    var body: some View {
        let ticks = !collapsed && app.rowTicks(task)
        // The block below says who waits out of sight.
        let calls = reports && needsAction(nests ? app.railState(of: task) : app.shownState(of: task))
        let selected = app.isSelectedRow(task)
        // The clock at drawing time: the schedule only says when to redraw.
        TimelineView(MinutesWhile(active: ticks && inSight && app.windowOnScreen)) { _ in row(now: Date()) }
            .background { if ticks { InSight(shown: $inSight) } }
            .background { if calls { InSight(shown: $noticed, margin: Theme.rowNoticedMargin) } }
            .onChange(of: calls && !noticed, initial: true) { _, out in if reports { app.setOutOfSight(task.id, out, row: rowId) } }
            .onDisappear { if reports { app.setOutOfSight(task.id, false, row: rowId) } }
            .modifier(OwnCard(card: inBlock ? nil : ChatCard(outline: collapsed ? nil : app.outline(of: task, nests: nests), selected: selected)))
    }

    private func row(now: Date) -> some View {
        let selected = app.isSelectedRow(task)
        let dot = app.shownState(of: task), seen = app.doneSeen(task)
        // An answer nobody has read stays bold while the subagents behind it run (HD-206).
        let unread = app.displayState(of: task) == .done && !seen && !asleep
        let outline = app.outline(of: task, nests: nests)
        let name = host.map(L10n.hostTerminal) ?? task.name
        let line = app.chatLine(of: task, nests: nests, now: now)
        // Nothing to say (an empty chat, a server's terminal on its tab): the name alone, in the middle.
        let oneLine = (host != nil && nests) || (line.plain.isEmpty && place == nil)
        // As a project whose folder is missing: the host was given up on.
        return HoverRow(selected: selected, action: open, doubleAction: host == nil ? { Action.rename.perform(target, ctx) } : nil,
                        onDrag: onDrag, onDragEnd: onDragEnd, forceHover: forcedHover) { hover in
            let showActions = hover && app.renaming != target
            GutterRow(collapsed: collapsed, height: (host != nil && nests) || collapsed ? Theme.Height.rowSidebar : Theme.Height.cardRow, textX: Theme.chatTextX,
                      indent: Theme.chatIndent + Self.indent(depth), trailing: Theme.sessionRowTrailing, railReplacesMarker: true,
                      markerDY: oneLine ? 0 : Theme.chatMarkerDY) {
                ZStack {
                    // A seen answer is no news: no mark (HD-204).
                    if let mark = railMark(dot, seen: seen) { StatusDot(state: mark) }
                    if nests {
                        subsChevron
                        subagentsChevron.offset(y: Theme.chatSecondLineDY)
                    }
                }
            } expanded: {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: Theme.rowEndGap) {
                        if app.renaming == target {
                            RenameField(app: app, target: target)
                        } else {
                            Text(verbatim: name).lineLimit(1).truncationMode(.tail)
                                .font(Theme.Typography.body.font(unread ? .semibold : .regular))
                                .foregroundStyle(selected || unread ? Theme.ui.text0 : asleep ? Theme.ui.text2 : Theme.ui.text1)
                                .layoutPriority(1)
                        }
                        Spacer(minLength: 0)
                        if let slot = line.slot, !oneLine {
                            Text(verbatim: slot).lineLimit(1).fixedSize()
                                .font(Theme.Typography.caption.font().monospacedDigit())
                                .foregroundStyle(selected || outline == .waiting ? Theme.ui.text2 : Theme.ui.text3)
                                .opacity(showActions ? 0 : 1)
                        }
                    }
                    .frame(height: Theme.Typography.body.lineHeight)
                    .overlay(alignment: .trailing) {
                        actions(shown: showActions, selected: selected, palette: .card(outline)).offset(x: Theme.rowActionsOverhang)
                    }
                    if !oneLine {
                        Group {
                            if line.prefix.isEmpty, place == nil, !line.suffix.isEmpty {
                                // A long task is cut, «1 субагент в фоне» stays whole; in a narrow sidebar the task goes first.
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 0) {
                                        words(line, .task, selected: selected).frame(idealWidth: Theme.rowTailMin, alignment: .leading)
                                        words(line, .suffix, selected: selected).fixedSize()
                                    }
                                    words(line, .all, selected: selected)
                                }
                            } else if line.prefix.isEmpty || place != nil {
                                words(line, .all, selected: selected)
                            } else {
                                // «3 субагента» whole and a readable piece of the rest, else «3 субагента» alone: never «… · З…».
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 0) {
                                        words(line, .before, selected: selected).fixedSize()
                                        words(line, .after, selected: selected)
                                            .frame(minWidth: 0, idealWidth: Theme.rowTailMin, maxWidth: .infinity, alignment: .leading)
                                    }
                                    words(line, .prefix, selected: selected)
                                }
                            }
                        }
                        .frame(height: Theme.Typography.caption.lineHeight, alignment: .leading)
                    }
                }
            } rail: {
                let mark = railMark(dot, seen: seen)
                // No words here to be bold: an unread answer keeps its check, as on a project's tab.
                RailTile(text: monogram(host ?? task.name), state: unread && mark == .working ? .done : mark, selected: selected, hover: hover,
                         style: asleep && !selected ? RailTileStyle(fill: Theme.ui.hover2, border: .clear, text: Theme.ui.text3) : nil)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(app.rowAccessibility(name, task: task, state: dot, now: now))
        .help(help(name, line, state: dot, now: now))
        .popoverContextMenu { menu }
    }

    private func railMark(_ dot: AgentState, seen: Bool) -> AgentState? {
        let state = nests ? app.railState(of: task) : dot
        return asleep || state == .done && seen ? nil : state
    }

    private func open() {
        if host == nil { app.chromeClicked(target) }
        if app.isFreeChatTask(task.id) { app.wakeFreeChat(task.id) } else { app.select(taskId: task.id) }
    }

    /// Debug snapshots: the row drawn as hovered (`debug hover …`).
    private var forcedHover: Bool {
        #if DEBUG
        app.debugHover == target
        #else
        false
        #endif
    }

    static func indent(_ depth: Int) -> CGFloat { CGFloat(min(depth, Theme.subChatMaxDepth)) * Theme.subChatIndent }

    // MARK: The second line

    private enum Part { case all, before, prefix, after, task, suffix }

    /// Behind a project's name there is no room for «Ждёт разрешения»: what it is about says it in that colour (the icon has the state).
    private func words(_ line: ChatLine, _ part: Part, selected: Bool) -> some View {
        let quiet = selected ? Theme.ui.text2 : Theme.ui.text3
        let base = line.dim ? quiet : Theme.ui.text2
        let lead = line.tone == .failed ? Theme.ui.failedText : Theme.ui.waiting
        let brief = place != nil && !line.lead.isEmpty && !line.text.isEmpty
        let before = line.prefix.joined(separator: " · ") + (line.prefix.isEmpty || (line.lead + line.text).isEmpty ? "" : " · ")
        let from = place.map { Self.short($0) + (line.plain.isEmpty ? "" : " · ") } ?? ""
        let prefix = Text(verbatim: part == .prefix ? line.prefix.joined(separator: " · ") : before).foregroundStyle(base)
        let said = Text("\(Text(verbatim: brief ? line.text : line.lead).foregroundStyle(lead))\(Text(verbatim: brief ? "" : line.rest).foregroundStyle(base))")
        let suffix = Text(verbatim: line.suffix.isEmpty ? "" : " · " + line.suffix).foregroundStyle(base)
        let text = switch part {
        case .all: Text("\(Text(verbatim: from).foregroundStyle(quiet))\(prefix)\(said)\(suffix)")
        case .before, .prefix: prefix
        case .after: Text("\(said)\(suffix)")
        case .task: said
        case .suffix: suffix
        }
        return text
            .font(Theme.Typography.caption.font())
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// What the chat asks for matters more than the end of a long project name; the tooltip has it whole.
    static func short(_ place: String) -> String {
        place.count > Theme.rowPlaceMax ? place.prefix(Theme.rowPlaceMax - 1).trimmingCharacters(in: .whitespaces) + "…" : place
    }

    /// A folded sub-chat's need takes the line when it is worse than the chat's own: who waits is never behind an error (HD-204).
    static func subChatSpeaks(_ folded: AgentState, own: AgentState) -> Bool { taskState([folded, own]) == folded && folded != own }

    // MARK: Tooltip, menu

    private func help(_ name: String, _ line: ChatLine, state: AgentState, now: Date) -> String {
        if host != nil, nests { return collapsed ? name : L10n.plainSSHHint }
        // Waiting and unknown have more to say than the line: who asks, since when, what was last known.
        let status = [.waiting, .unknown].contains(state) ? app.sessionStatus(of: task, now: now).text : line.plain
        let answer = state == .working && app.displayState(of: task) == .done ? task.activity?.text : nil
        let more = [answer, line.suffix.isEmpty || !app.backgroundWork(of: task).isEmpty ? app.backgroundLine(of: task) : nil, nests ? app.foldedSubChats(of: task)?.text : nil].compactMap { $0 }
            .filter { !status.localizedCaseInsensitiveContains($0) }
        let from = place ?? (collapsed ? app.placeName(of: task) : "")
        return Self.help(name: from.isEmpty ? name : "\(from) › \(name)", status: ([status] + more).joined(separator: "\n"), note: task.note == status ? nil : task.note)
    }

    /// The full name (the row may cut it), then the status, then the agent's note.
    static func help(name: String, status: String, note: String?) -> String {
        ([name, status] + [note].compactMap { $0 }).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var menu: [PopoverMenuEntry] {
        guard let host else {
            let subagents = subagentsMenu(app: app, rows: app.subagentRows(of: task))
            return actionMenu(for: target, ctx: ctx) + (subagents.isEmpty ? [] : [.separator] + subagents)
        }
        return popoverEntries([MenuEntry(title: L10n.openTerminal, icon: .shell) { app.openHostShell(host) },
                               MenuEntry(title: L10n.closeTerminal, icon: .close) { app.closeHostShell(host) }])
    }

    /// Pin and «⋯» (shown on hover, no animation); the pin is white while pinned. They cover the time and the name's tail on the
    /// row's own colour, so the name keeps the full width when not hovered (HD-160).
    private func actions(shown: Bool, selected: Bool, palette: HoverPalette) -> some View {
        HStack(spacing: 0) {
            if host == nil {
                IconButton(icon: .pin, tint: task.pinned ? Theme.ui.text0 : nil, help: task.pinned ? L10n.unpin : L10n.pin) {
                    app.setPinned(task.id, !task.pinned)
                }
            }
            PopoverMenuButton { menu }
        }
        .padding(.leading, Theme.rowEndGap)
        .background(palette.background(selected: selected, hover: true, base: Theme.ui.bg1))
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
    }

    /// The disclosure triangle left of a parent's status (HD-128); nothing for a chat without open sub-chats.
    @ViewBuilder private var subsChevron: some View {
        if !app.state.subSessions(of: task.id).isEmpty {
            chevron(open: !task.subsCollapsed, help: task.subsCollapsed ? L10n.subChatsShow : L10n.subChatsHide) { app.toggleSubsCollapsed(task.id) }
                .offset(x: Theme.subChatChevronDX)
        }
    }

    /// The triangle under the status, beside «3 субагента»: unfolds them under the row; nothing while none runs.
    @ViewBuilder private var subagentsChevron: some View {
        if !app.subagentRows(of: task).isEmpty {
            chevron(open: task.subagentsShown, help: task.subagentsShown ? L10n.subagentsHide : L10n.subagentsShow) { app.toggleSubagents(task.id) }
        }
    }

    private func chevron(open: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            IconView(icon: open ? .chevronDown : .chevronRight, size: Theme.Icon.inline, tint: Theme.ui.text3)
                .frame(width: Theme.Icon.toolbar, height: Theme.Icon.toolbar)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A row outside its own list is a card by itself.
private struct OwnCard: ViewModifier {
    let card: ChatCard?

    func body(content: Content) -> some View {
        if let card { content.modifier(card) } else { content }
    }
}

/// Whether this view is inside its scroll view's visible part (always, outside one). A scroll changes only the answer.
struct InSight: View {
    @Binding var shown: Bool
    /// The share of the height at the top and at the bottom that does not count; 0: any visible part does.
    var margin: CGFloat = 0

    static func isVisible(_ size: CGSize, in bounds: CGRect, margin: CGFloat) -> Bool {
        bounds.intersects(CGRect(origin: .zero, size: size).insetBy(dx: 0, dy: size.height * margin))
    }

    var body: some View {
        GeometryReader { geo in
            let visible = geo.bounds(of: .scrollView).map { Self.isVisible(geo.size, in: $0, margin: margin) } ?? true
            Color.clear.onChange(of: visible, initial: true) { _, now in if shown != now { shown = now } }
        }
    }
}

/// A chat in its own list and, unfolded, its running subagents (spec agent-subagents §4): one card, selected as a whole (HD-204).
struct ChatBlock: View {
    let ctx: ActionContext
    let task: HangarTask
    let depth: Int
    let collapsed: Bool
    var onDrag: ((CGFloat) -> Void)?
    var onDragEnd: ((CGFloat) -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            ChatRow(ctx: ctx, task: task, depth: depth, inBlock: true, collapsed: collapsed, onDrag: onDrag, onDragEnd: onDragEnd)
            if !collapsed {
                SidebarSubagents(app: ctx.app, task: task, indent: Theme.chatIndent + ChatRow.indent(depth), open: { leaf, id in ctx.openSubagent(leaf, id) })
            }
        }
        .modifier(ChatCard(outline: collapsed ? nil : ctx.app.outline(of: task, nests: true), selected: ctx.app.isSelectedRow(task)))
    }
}

extension AppState {
    /// History is the selected row while shown.
    func isSelectedRow(_ task: HangarTask) -> Bool { !sessionsViewVisible && task.id == state.selectedTaskId }

    /// What the card's outline says: the same as the icon, so a folded sub-chat that calls speaks here too.
    func outline(of task: HangarTask, nests: Bool) -> StateOutline? {
        task.archived ? nil : StateOutline(nests ? railState(of: task) : shownState(of: task), seen: doneSeen(task))
    }
}

/// A plain row in the chats' columns: «+ Новый чат», «Все чаты (N)…», «Ещё N». In the rail only with `inRail`, as its icon.
struct SidebarLinkRow: View {
    var icon: Icon?
    let title: String
    let help: String
    let collapsed: Bool
    var inRail = false
    /// nil: dimmed, nothing to click.
    let action: (() -> Void)?

    var body: some View {
        if !collapsed || inRail {
            HoverRow(action: action) { _ in
                GutterRow(collapsed: collapsed, textX: Theme.chatTextX, indent: collapsed ? 0 : Theme.chatIndent, trailing: Theme.sessionRowTrailing) {
                    if let icon { IconView(icon: icon, size: collapsed ? Theme.Icon.toolbar : Theme.Icon.row, tint: Theme.ui.text2) }
                } expanded: {
                    Text(verbatim: title).font(Theme.Typography.body.font()).foregroundStyle(Theme.ui.text2).lineLimit(1)
                } rail: { EmptyView() }
                .opacity(action == nil ? Theme.Opacity.inactive : 1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .disabled(action == nil)
            .help(help)
        }
    }
}
