import AgentStatus
import SwiftUI
import Workspace

/// One chat of the sidebar, 28 (§3.3): status icon, name, and at the end what needs action — «ждёт», «ошибка», «на лимите» —
/// else the folded sub-chats, the time of a chat without a project or the pin; mostly nothing (HD-141). On hover pin and
/// «⋯» cover the end and the name's tail: nothing moves (HD-160). Chats of projects, chats without one and a server's
/// terminal are all this row.
struct ChatRow: View {
    let ctx: ActionContext
    let task: HangarTask
    var depth = 0
    /// The project's name after the chat's: the row stands outside its own tab, and a click goes there.
    var place: String?
    /// Another chat of the sidebar has the same name: only the place tells them apart, so it stays (HD-197).
    var namesake = false
    /// In its own list: its sub-chats fold here.
    var nests = true
    let collapsed: Bool
    /// Reordering: live translation, then the final one.
    var onDrag: ((CGFloat) -> Void)?
    var onDragEnd: ((CGFloat) -> Void)?

    private var app: AppState { ctx.app }
    private var target: ActionTarget { .task(task.id) }
    private var free: Bool { app.isFreeChatTask(task.id) }
    private var host: String? { app.state.hostShell(ofTask: task.id)?.host }
    /// Only a chat without a project is listed while archived: it sleeps, a click wakes it.
    private var asleep: Bool { task.archived }

    var body: some View {
        // The clock at drawing time: the schedule only says when to redraw.
        TimelineView(MinutesWhile(active: !asleep && app.displayState(of: task) == .waiting)) { _ in row(now: Date()) }
    }

    private func row(now: Date) -> some View {
        let selected = !app.sessionsViewVisible && task.id == app.state.selectedTaskId  // History is the selected row while shown
        let dot = app.displayState(of: task), seen = app.doneSeen(task)
        let name = host.map(L10n.hostTerminal) ?? task.name
        // As a project whose folder is missing: the host was given up on.
        let offline = app.project(task.projectId).map { $0.host != nil && !app.isAvailable($0) } ?? false
        return HoverRow(selected: selected, action: open, doubleAction: host == nil ? { Action.rename.perform(target, ctx) } : nil,
                        onDrag: onDrag, onDragEnd: onDragEnd, forceHover: forcedHover) { hover in
            let showActions = hover && app.renaming != target
            GutterRow(collapsed: collapsed, textX: Theme.chatTextX, indent: Theme.chatIndent + Self.indent(depth), trailing: Theme.sessionRowTrailing,
                      railReplacesMarker: true) {
                ZStack {
                    if !asleep { StatusDot(state: dot, seen: seen) }
                    if nests { subsChevron }
                }
            } expanded: {
                HStack(spacing: Theme.rowEndGap) {
                    if app.renaming == target {
                        RenameField(app: app, target: target)
                    } else {
                        label(name, selected: selected).layoutPriority(1)
                    }
                    Spacer(minLength: 0)
                    end(dot, selected: selected, now: now).opacity(showActions ? 0 : 1)
                }
                .overlay(alignment: .trailing) {
                    actions(shown: showActions, selected: selected).offset(x: Theme.rowActionsOverhang)
                }
            } rail: {
                RailTile(text: monogram(host ?? task.name), state: asleep ? nil : nests ? app.railState(of: task) : dot, seen: seen, selected: selected, hover: hover,
                         style: asleep && !selected ? RailTileStyle(fill: Theme.ui.hover2, border: .clear, text: Theme.ui.text3) : nil)
            }
            .font(Theme.Typography.body.font())
            .foregroundStyle(selected ? Theme.ui.onAccent : Theme.ui.text1)
            // Dimmed text on the selection is unreadable; the row at the bottom says why nothing runs.
            .opacity(offline && !selected ? Theme.Opacity.inactive : 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(app.rowAccessibility(name, task: task, state: dot, now: now))
        .help(help(name, now: now))
        .popoverContextMenu { menu }
    }

    private func open() {
        if host == nil { app.chromeClicked(target) }
        if free { app.wakeFreeChat(task.id) } else { app.select(taskId: task.id) }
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

    // MARK: Name and place

    /// The name gets the room first: the place is cut, then goes; it is in the tooltip. Between namesakes it is the name that is cut.
    @ViewBuilder private func label(_ name: String, selected: Bool) -> some View {
        let title = Text(verbatim: name).lineLimit(1).truncationMode(.tail)
            .foregroundStyle(selected ? Theme.ui.onAccent : asleep ? Theme.ui.text2 : Theme.ui.text1)
        if let place {
            let origin = Text(verbatim: place).lineLimit(1).truncationMode(.middle)
                .font(Theme.Typography.secondary.font())
                .foregroundStyle(selected ? Theme.ui.onAccent : Theme.ui.text3)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.rowEndGap) { title; origin }
                if namesake {
                    HStack(spacing: Theme.rowEndGap) {
                        title.frame(minWidth: Theme.rowPlaceMin, alignment: .leading)
                        origin.layoutPriority(1)
                    }
                } else {
                    HStack(spacing: Theme.rowEndGap) {
                        title.fixedSize()
                        origin.frame(minWidth: Theme.rowPlaceMin, idealWidth: Theme.rowPlaceMin, maxWidth: .infinity, alignment: .leading)
                    }
                    title
                }
            }
        } else {
            title
        }
    }

    // MARK: The row's end

    @ViewBuilder private func end(_ state: AgentState, selected: Bool, now: Date) -> some View {
        let folded = nests ? app.foldedSubChats(of: task) : nil
        if !asleep, Self.showsOwnWord(state, own: app.ownState(of: task), folded: folded?.state) {
            // «ждёт» (with its time after 5 minutes), «ошибка», «на лимите».
            word(state == .waiting ? rowWaitingWord(since: app.longestWait(of: task)?.attention.since, now: now) : L10n.rowStatus(state),
                 color: color(state), selected: selected)
        } else if state == .unknown, folded?.state == nil {
            word(L10n.rowStatus(state), color: Theme.ui.text3, selected: selected)
        } else if let folded {
            word(folded.text, color: folded.state.map(color) ?? Theme.ui.text3, selected: selected)
        } else if free, let used = app.state.freeChat(ofTask: task.id)?.lastUsedAt {
            word(freeChatTime(used, now: now), color: Theme.ui.text3, selected: selected)  // recomputed on redraw, no timer
        } else if task.pinned, place == nil {
            IconView(icon: .pin, size: Theme.Icon.inline, tint: selected ? Theme.ui.onAccent : Theme.ui.text3)
        }
    }

    /// The account's limit alone gives way to what a folded sub-chat needs (HD-196).
    static func showsOwnWord(_ state: AgentState, own: AgentState, folded: AgentState?) -> Bool {
        needsAction(state) && (folded == nil || needsAction(own))
    }

    private func word(_ text: String, color: Color, selected: Bool) -> some View {
        Text(verbatim: text)
            .font(Theme.Typography.caption.font())
            .foregroundStyle(selected ? Theme.ui.onAccent : color)
            .lineLimit(1)
            .fixedSize()
    }

    private func color(_ state: AgentState) -> Color { state == .failed ? Theme.ui.failedText : Theme.ui.waiting }

    // MARK: Tooltip, menu

    private func help(_ name: String, now: Date) -> String {
        if collapsed {
            guard host == nil else { return name }
            return Self.help(name: "\(app.placeName(of: task)) › \(name)", status: nests ? app.foldedSubChats(of: task)?.text ?? "" : "", note: nil)
        }
        if host != nil { return L10n.plainSSHHint }
        // The row's end has room for one word: its own comes first, a sub-chat's is here too.
        let status = [app.sessionStatus(of: task, now: now).text, nests ? app.foldedSubChats(of: task)?.text : nil].compactMap { $0 }.joined(separator: "\n")
        return Self.help(name: place.map { "\($0) › \(name)" } ?? name, status: status, note: task.note)
    }

    /// The full name (the row may cut it), then the status, then the agent's note.
    static func help(name: String, status: String, note: String?) -> String {
        ([name, status] + [note].compactMap { $0 }).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var menu: [PopoverMenuEntry] {
        guard let host else { return actionMenu(for: target, ctx: ctx) }
        return popoverEntries([MenuEntry(title: L10n.openTerminal, icon: .shell) { app.openHostShell(host) },
                               MenuEntry(title: L10n.closeTerminal, icon: .close) { app.closeHostShell(host) }])
    }

    /// Pin and «⋯» (shown on hover, no animation); the pin is white while pinned. They cover the name's tail on the
    /// row's own colour, so the name keeps the full width when not hovered (HD-160).
    private func actions(shown: Bool, selected: Bool) -> some View {
        HStack(spacing: 0) {
            if host == nil {
                IconButton(icon: .pin, tint: task.pinned ? Theme.ui.text0 : nil, help: task.pinned ? L10n.unpin : L10n.pin) {
                    app.setPinned(task.id, !task.pinned)
                }
            }
            PopoverMenuButton { menu }
        }
        .padding(.leading, Theme.rowEndGap)
        .background(HoverPalette.focus.background(selected: selected, hover: true, base: Theme.ui.bg1))
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
    }

    /// The disclosure triangle left of a parent's status (HD-128); nothing for a chat without open sub-chats.
    @ViewBuilder private var subsChevron: some View {
        if !app.state.subSessions(of: task.id).isEmpty {
            let help = task.subsCollapsed ? L10n.subChatsShow : L10n.subChatsHide
            Button { app.toggleSubsCollapsed(task.id) } label: {
                IconView(icon: task.subsCollapsed ? .chevronRight : .chevronDown, size: Theme.Icon.inline, tint: Theme.ui.text3)
                    .frame(width: Theme.Icon.toolbar, height: Theme.Icon.toolbar)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: Theme.subChatChevronDX)
            .help(help)
            .accessibilityLabel(help)
        }
    }
}

/// A chat in its own list with its running subagents under it (spec agent-subagents §4).
struct ChatBlock: View {
    let ctx: ActionContext
    let task: HangarTask
    let depth: Int
    let collapsed: Bool
    var onDrag: ((CGFloat) -> Void)?
    var onDragEnd: ((CGFloat) -> Void)?

    var body: some View {
        ChatRow(ctx: ctx, task: task, depth: depth, collapsed: collapsed, onDrag: onDrag, onDragEnd: onDragEnd)
        SidebarSubagents(app: ctx.app, task: task, indent: Theme.chatIndent + ChatRow.indent(depth), textX: Theme.chatTextX, collapsed: collapsed,
                         open: { leaf, id in ctx.openSubagent(leaf, id) })
    }
}

/// A plain row in the chats' columns: «+ Новый чат», «Архив · N», «Все чаты (N)…», «Ещё N». Not in the rail.
struct SidebarLinkRow: View {
    var icon: Icon?
    var tint = Theme.ui.text3
    let title: String
    let help: String
    let collapsed: Bool
    /// nil: dimmed, nothing to click.
    let action: (() -> Void)?

    var body: some View {
        if !collapsed {
            HoverRow(action: action) { _ in
                GutterRow(collapsed: false, textX: Theme.chatTextX, indent: Theme.chatIndent, trailing: Theme.sessionRowTrailing) {
                    if let icon { IconView(icon: icon, size: Theme.Icon.row, tint: tint) }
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
