import AgentStatus
import AppKit
import SwiftUI
import Workspace

/// Tab bar geometry (decision HD-069, as VS Code / Pane): widths, overflow, scroll-into-view, wheel.
enum TabStrip {
    struct Layout: Equatable {
        var widths: [CGFloat]
        /// Width of the scroll area; `content` is the tabs' full width.
        var viewport: CGFloat
        var content: CGFloat
        var overflow: Bool
        /// The tabs in view, whole ones only: all of them unless the bar overflows.
        var shown: Range<Int>
        /// The widths before those in view took the rest of the bar: they decide how many are in view.
        var least: [CGFloat]

        /// Where the first tab in view starts: the bar scrolls by whole tabs, so it is flush with the left edge.
        var offset: CGFloat { TabStrip.start(shown.lowerBound, widths) }
        /// The last page starts here: scrolling further would leave a hole on the right.
        var last: Int { TabStrip.page(least, from: least.count, viewport: viewport).lowerBound }

        /// The least scroll that brings tab `i` into view: the first tab to show.
        func reveal(_ i: Int, from first: Int) -> Int {
            guard overflow, least.indices.contains(i) else { return 0 }
            var page = TabStrip.page(least, from: first, viewport: viewport)
            if i < page.lowerBound { return i }
            while !page.contains(i) { page = TabStrip.page(least, from: page.lowerBound + 1, viewport: viewport) }
            return page.lowerBound
        }
    }

    static func start(_ i: Int, _ widths: [CGFloat]) -> CGFloat { widths.prefix(i).reduce(0) { $0 + $1 + Theme.tabGap } }

    /// The whole tabs that fit from `first` on; never past the last page. At least one, however narrow the bar.
    static func page(_ widths: [CGFloat], from first: Int, viewport: CGFloat) -> Range<Int> {
        guard !widths.isEmpty else { return 0..<0 }
        let room = viewport + 0.5
        var last = widths.count - 1, x = widths[last]
        while last > 0, x + Theme.tabGap + widths[last - 1] <= room { last -= 1; x += Theme.tabGap + widths[last] }
        let start = Swift.min(Swift.max(first, 0), last)
        var end = start + 1
        x = widths[start]
        while end < widths.count, x + Theme.tabGap + widths[end] <= room { x += Theme.tabGap + widths[end]; end += 1 }
        return start..<end
    }

    /// The title's room in a tab: up to the right padding, «×» comes over it. `keeps`: a mark stands there all the time.
    static func textRoom(_ width: CGFloat, keeps: Bool = false) -> CGFloat {
        Swift.max(width - 2 * Theme.tabPaddingH - Theme.Icon.row - Theme.Space.iconGap - (keeps ? Theme.rowEndGap + Theme.Icon.inline : 0), 0)
    }

    /// Reorder: the tabs between the dragged one (`from`) and its slot (`to`, among the others) part by its width.
    static func shifts(widths: [CGFloat], from: Int, to: Int) -> [CGFloat] {
        let step = widths[from] + Theme.tabGap
        return widths.indices.map { i in
            if to > from, i > from, i <= to { return -step }
            if to < from, i >= to, i < from { return step }
            return 0
        }
    }

    /// Where the opened slot starts (the strip's own coordinates, before scrolling).
    /// The index among the other tabs where tab `from`, dragged by `dx`, lands: a neighbour gives way once the dragged
    /// tab's leading edge (moving left) or trailing edge (moving right) passes its middle, so the last slot (index ==
    /// the others' count) is reached by dragging onto the last tab, not past its middle by the dragged tab's centre.
    static func reorderIndex(widths: [CGFloat], from: Int, dx: CGFloat) -> Int {
        var starts: [CGFloat] = []
        var x: CGFloat = 0
        for w in widths { starts.append(x); x += w + Theme.tabGap }
        let lead = starts[from] + dx
        let probe = dx >= 0 ? lead + widths[from] : lead
        return widths.indices.filter { $0 != from && starts[$0] + widths[$0] / 2 < probe }.count
    }

    static func slotX(widths: [CGFloat], from: Int, to: Int) -> CGFloat {
        let others = widths.indices.filter { $0 != from }.prefix(to)
        return others.map { widths[$0] + Theme.tabGap }.reduce(0, +)
    }

    /// `width` holds the tabs and the fixed controls (`+`, and the chevron when they overflow). Tabs get their natural
    /// width within [min, max]; a crowded bar shrinks the widest first, then scrolls at min. (The status dot is a badge
    /// on the tab's icon, so it takes no title room.)
    /// `whole[i]`: tab i is a file (or diff) tab, whose name never shrinks below its natural width (up to `tabMaxWidth`, HD-083).
    /// The active tab keeps up to `tabActiveMin`, but not at the price of scrolling. An overflowing bar shows whole tabs
    /// from `first` on; they share all of its width.
    static func layout(natural: [CGFloat], whole: [Bool] = [], active: Int? = nil, first: Int = 0, width: CGFloat) -> Layout {
        let control = Theme.tabGap + Theme.Height.controlRegular
        var floors = natural.indices.map { i in
            let least = Theme.tabMinWidth
            return whole.indices.contains(i) && whole[i] ? Swift.max(least, Swift.min(natural[i], Theme.tabMaxWidth)) : least
        }
        if let active, natural.indices.contains(active) {
            let more = Swift.max(Swift.min(natural[active], Theme.tabActiveMin) - floors[active], 0)
            let spare = width - control - content(floors)
            floors[active] += spare >= 0 ? Swift.min(more, spare) : more
        }
        if content(floors) <= width - control {
            let fit = widths(natural, floors: floors, room: width - control)
            let total = content(fit)
            return Layout(widths: fit, viewport: total, content: total, overflow: false, shown: fit.indices, least: fit)
        }
        var l = fixed(floors, first: first, width: width)
        l.widths.replaceSubrange(l.shown, with: widths(Array(natural[l.shown]), floors: Array(l.least[l.shown]), room: l.viewport))
        l.content = content(l.widths)
        return l
    }

    /// Tabs of these widths, whatever their names want: they scroll if they don't fit.
    static func fixed(_ widths: [CGFloat], first: Int = 0, width: CGFloat) -> Layout {
        let control = Theme.tabGap + Theme.Height.controlRegular
        let total = content(widths)
        guard total > width - control + 0.5 else {
            return Layout(widths: widths, viewport: total, content: total, overflow: false, shown: widths.indices, least: widths)
        }
        // Only whole tabs are drawn: a long file name gives way when the bar is narrower than it.
        let viewport = Swift.max(width - 2 * control, 0)
        let fit = widths.map { Swift.min($0, viewport) }
        return Layout(widths: fit, viewport: viewport, content: content(fit), overflow: true, shown: page(fit, from: first, viewport: viewport), least: fit)
    }

    /// The bar as the pointer found it (HD-203): until it leaves, no width changes under it — the next «×» stays in place,
    /// a title that changes every second moves nothing. A new tab, a rename, another chat or bar width end it.
    struct Still: Equatable {
        /// What the bar was shared by, besides the tabs.
        struct Key: Equatable {
            var task: UUID
            var width: CGFloat
            var chat: String?
            var branch: String?
            var copy = false
            var action: String?
        }

        struct Item: Equatable {
            var id: UUID
            /// A name only the user changes; nil for a terminal's own title.
            var name: String?
        }

        var key: Key
        var bar: Bar
        var items: [Item]
        var widths: [CGFloat]

        /// The widths of `now`, or nil: the bar must be shared anew. Closed and moved tabs keep the rest as it was.
        func widths(key: Key, items now: [Item]) -> [CGFloat]? {
            guard key == self.key else { return nil }
            let known = now.compactMap { item in items.firstIndex(of: item).map { widths[$0] } }
            return known.count == now.count ? known : nil
        }
    }

    /// The room a terminal's title keeps in its tab: a longer one widens it, a shorter one leaves it. Only while nothing
    /// in the bar gives way (`bar` for the tabs at those widths): one long command must not squeeze the rest for good.
    static func held(_ was: CGFloat?, _ natural: CGFloat) -> CGFloat { Swift.max(was ?? 0, natural) }

    /// Every tab and name is whole in `bar`, shared for a strip of `tabs`.
    static func roomy(_ bar: Bar, tabs: CGFloat, chat: CGFloat?, branch: CGFloat?, action: CGFloat?) -> Bool {
        bar.strip >= tabs && bar.chat == chat && bar.branch == branch && bar.action == (action != nil)
    }

    struct Bar: Equatable {
        /// The chat's name before the tabs; nil without the rail or without room.
        var chat: CGFloat?
        var strip: CGFloat
        /// nil: only the icon.
        var branch: CGFloat?
        /// The branch by its useful part (`branchShortName`).
        var short = false
        /// «worktree» before the branch.
        var tagged = false
        var action: Bool
    }

    /// A chat's bar of `width`: the strip always has room for one tab. Tabs that lack room for their names take it from
    /// the action's name, then from the branch: its type prefix goes, then its tail down to `branchNameShort`; then they
    /// shrink and scroll. The branch goes under that, and away, only for the strip's least. The chat's name, there while the sidebar is a rail, is cut first, as soon as the tabs (`tabs`:
    /// the strip that shows them all) lack room, but keeps its least until the end. `chat`, `branch`, `action`: the names'
    /// own widths, nil without them; `short`: the width of the branch's useful part; `tag`: of «worktree» before it, the first to go.
    static func bar(width: CGFloat, chat: CGFloat? = nil, tabs: CGFloat = 0, branch: CGFloat?, short: CGFloat? = nil, tag: CGFloat? = nil, action: CGFloat?) -> Bar {
        // Tabs that all fit in less than the least strip need no «⌄» and no more room than their own.
        let strip = tabs > 0 ? Swift.min(tabs, Theme.tabStripMin) : Theme.tabStripMin
        var room = width - Theme.tabTitleTrailing - strip
        if branch != nil { room -= Theme.Space.s1 + BranchButton.width(name: nil) }
        if action != nil { room -= Theme.Space.s1 + RunActionButton.width(name: nil) }
        var name: CGFloat?
        if let chat {
            let least = Swift.min(chat, Theme.chatNameMin)
            if room >= chatNameChrome + least { name = least; room -= chatNameChrome + least }
        }
        let want = Swift.max(tabs - strip, 0)
        let branchFull = branch.map { BranchButton.width(name: $0) - BranchButton.width(name: nil) } ?? 0
        let actionFull = action.map { RunActionButton.width(name: $0) - RunActionButton.width(name: nil) } ?? 0
        let showsAction = action != nil && branchFull + actionFull <= room - want
        if showsAction { room -= actionFull }
        var branchName: CGFloat?
        var isShort = false
        if let branch {
            let gap = branchFull - branch, spare = room - want - gap, useful = short ?? branch
            let cut = branch <= spare ? branch : Swift.min(useful, Swift.max(spare, Theme.branchNameShort), room - gap)
            isShort = branch > spare
            if cut >= Swift.min(useful, Theme.branchNameMin) { branchName = cut; room -= gap + cut }
        }
        if let chat, let least = name {
            let more = Swift.max(Swift.min(chat - least, room - want), 0)
            name = least + more
            room -= more
        }
        // Only from what everything else leaves.
        let tagged = tag.map { branchName != nil && !isShort && name == chat && showsAction == (action != nil) && room - want >= Theme.Space.s1 + $0 } ?? false
        if tagged, let tag { room -= Theme.Space.s1 + tag }
        return Bar(chat: name, strip: Swift.max(strip + room, 0), branch: branchName, short: branchName != nil && isShort, tagged: tagged, action: showsAction)
    }

    /// Around the chat's name: 12 from the bar's edge, 4 to the strip (which starts with its own 8).
    static let chatNameChrome = Theme.Space.s3 + Theme.Space.s1

    /// Water-filling: one cap for all tabs so the narrow ones keep their width; never below a tab's own minimum.
    /// The total is piecewise linear in the cap: found exactly on the segment between two tab widths, so the sum
    /// meets `room` (enough room for every minimum is the caller's check).
    private static func widths(_ natural: [CGFloat], floors: [CGFloat], room: CGFloat) -> [CGFloat] {
        let desired = zip(natural, floors).map { Swift.min(Swift.max($0, $1), Swift.max(Theme.tabMaxWidth, $1)) }
        let rest = room - Theme.tabGap * CGFloat(Swift.max(desired.count - 1, 0))
        guard desired.reduce(0, +) > rest else { return desired }
        let at = { (cap: CGFloat) in zip(desired, floors).map { Swift.max($1, Swift.min($0, cap)) } }
        let marks = Array(Set(desired + floors)).sorted()
        var cap = marks.first ?? 0
        for (lo, hi) in zip(marks, marks.dropFirst()) {
            let sum = at(lo).reduce(0, +)
            let slope = CGFloat(zip(desired, floors).filter { $1 <= lo && $0 >= hi }.count)
            cap = lo
            if sum + slope * (hi - lo) >= rest { if slope > 0 { cap = lo + (rest - sum) / slope }; break }
        }
        return at(cap)
    }

    /// A file tab keeps its name whole: one named by its first pane's file (split or not, HD-163), not renamed.
    static func keepsWhole(_ tab: Workspace.Tab) -> Bool {
        [.editor, .browser].contains(tab.root.leaves.first?.kind) && tab.customTitle == nil
    }

    static func content(_ widths: [CGFloat]) -> CGFloat {
        widths.reduce(0, +) + Theme.tabGap * CGFloat(Swift.max(widths.count - 1, 0))
    }

    static func clamp(_ offset: CGFloat, viewport: CGFloat, content: CGFloat) -> CGFloat {
        Swift.min(Swift.max(offset, 0), Swift.max(content - viewport, 0))
    }

    /// Which tabs lie wholly inside the scrolled viewport: an overflowing bar draws only those (a half tab at an edge
    /// reads as a cut name; the «⌄» menu lists every tab). Visibility only, so nothing moves.
    static func whole(widths: [CGFloat], offset: CGFloat, viewport: CGFloat) -> [Bool] {
        var x: CGFloat = 0
        return widths.map { w in
            defer { x += w + Theme.tabGap }
            return x >= offset - 0.5 && x + w <= offset + viewport + 0.5
        }
    }

    /// The least scroll that shows the tab whole (project tabs, by points).
    static func reveal(index: Int, widths: [CGFloat], offset: CGFloat, viewport: CGFloat) -> CGFloat {
        let all = content(widths)
        guard widths.indices.contains(index) else { return clamp(offset, viewport: viewport, content: all) }
        let start = start(index, widths), end = start + widths[index]
        let target = start < offset || widths[index] > viewport ? start : end > offset + viewport ? end - viewport : offset
        return clamp(target, viewport: viewport, content: all)
    }

    /// Scroll delta in points: the dominant axis (a plain vertical wheel scrolls sideways, as in VS Code).
    static func wheel(dx: CGFloat, dy: CGFloat, precise: Bool, line: CGFloat = Theme.tabWheelLine) -> CGFloat {
        let d = abs(dx) >= abs(dy) ? dx : dy
        // A slow click of a plain mouse is 0.1 of a line: it moves by a whole one.
        return precise || d == 0 ? d : (d < 0 ? Swift.min(d, -1) : Swift.max(d, 1)) * line
    }
}

/// The selected task's tabs, the overflow chevron and `+` (Claude / Codex / Editor / Shell). Row below the window bar.
/// Tabs drag sideways to reorder (as sidebar rows: `dropIndex`, a 2 pt `accent` insertion line); the order is saved.
/// Too many tabs for the bar: it scrolls (decision HD-069); the chevron and `+` stay put at the right.
/// Right of them the chat's branch and its run button (HD-184), left of them the chat's name while the sidebar is a rail:
/// `TabStrip.bar` shares the width.
struct TabBarView: View {
    let app: AppState
    var ctx: ActionContext
    /// How many tabs are scrolled past (clamped on use); the dragged tab with its translation and where in the bar it was.
    @State private var scroll: CGFloat = 0
    /// The row keeps the active tab in view by itself: until the user scrolls away from it.
    @State private var follows = true
    @State private var drag: (tab: UUID, dx: CGFloat, from: CGFloat)?
    /// The dragged tab is below the bar, over the panes (`PaneDragController`): it stays in place, no insertion line.
    @State private var paneMode = false
    /// Room for tabs and controls, kept for scroll-into-view outside of layout.
    @State private var room: CGFloat = 0
    /// The whole bar.
    @State private var barWidth: CGFloat = 0
    /// The strip's left edge in global points, for hooks that outlive a body (read when they run).
    @State private var stripMinX: CGFloat = 0
    /// The room each terminal title has taken since the tabs last changed (`TabStrip.held`).
    @State private var held: [UUID: CGFloat] = [:]
    @State private var pointerInside = false
    @State private var still: TabStrip.Still?

    /// All that the row answers to, in one value: handled in one place, so nothing depends on the order of handlers.
    private struct Row: Equatable {
        /// What shares the bar.
        var key: TabStrip.Still.Key
        var items: [TabStrip.Still.Item]
        var active: UUID?
        var diffActive: Bool
        var tabs: [UUID]
        /// Each tab's own width by its title now.
        var widths: [CGFloat]
    }

    private var row: Row? {
        app.selectedTask.map { t in
            Row(key: key(t, width: barWidth), items: items(t), active: t.activeTabId, diffActive: app.diffTabs[t.id]?.active == true,
                tabs: t.tabs.map(\.id), widths: t.tabs.map(own))
        }
    }

    private func changed(_ old: Row?, _ now: Row?) {
        guard let now else { return }
        let old = old?.key.task == now.key.task ? old : nil  // another chat: nothing is kept
        let same = old?.tabs == now.tabs, was = held
        held = Dictionary(uniqueKeysWithValues: zip(now.tabs, now.widths).map { ($0, TabStrip.held(same ? was[$0] : nil, $1)) })
        // Tabs closed before those in view: the same ones stay in view.
        let from = old.map { Swift.max(first - $0.tabs.prefix(first).count { !now.tabs.contains($0) }, 0) } ?? 0
        if old == nil || old?.active != now.active || old?.diffActive != now.diffActive {
            reveal(from: from)
        } else {
            if from != first { scrollTo(CGFloat(from)) }
            if !same || held != was, still == nil { follow() }
        }
        // Shared anew under the pointer (a tab opened or renamed, another branch): held from here on.
        if pointerInside { hold() }
    }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: Theme.Space.s1) {
                if let task = app.selectedTask {
                    let key = key(task, width: geo.size.width)
                    let (chat, branch, action) = (key.chat, key.branch, app.primaryAction(of: task))
                    let bar = still?.widths(key: key, items: items(task)) != nil ? still!.bar : bar(task, key: key)
                    if let chat, let width = bar.chat {
                        Text(verbatim: chat)
                            .font(Theme.Typography.body.font(.semibold))
                            .foregroundStyle(Theme.ui.text0)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(width: width, alignment: .leading)
                            .padding(.leading, Theme.Space.s3)
                            .help(chat)
                    }
                    tabs.frame(width: bar.strip)
                    if let branch { BranchButton(app: app, task: task, branch: branch, name: bar.branch, short: bar.short, tagged: bar.tagged) }
                    if let action { RunActionButton(app: app, task: task, action: action, showsName: bar.action) }
                }
            }
            .frame(maxHeight: .infinity)
            .onChange(of: geo.size.width, initial: true) { barWidth = $1 }
        }
        .frame(height: Theme.Height.barTabs)
        .background(WindowDragArea())
        .onHover(perform: pointer)
        #if DEBUG
        .onChange(of: app.debugHoverTabs) { pointer(inside: $1) }
        #endif
        // No chat: no strip (§3.19) — the bar takes the empty state's colour and loses its line.
        .background(app.selectedTask == nil ? Theme.ui.bg0 : Theme.ui.bg1)
        .overlay(alignment: .bottom) { if app.selectedTask != nil { Rectangle().fill(Theme.ui.line).frame(height: 1) } }
        .ignoresSafeArea()
        .onChange(of: row, initial: true) { changed($0, $1) }
        // `.hangar/actions.json` of the selected chat's folder: the run button shows its actions too (HD-133).
        .task(id: app.state.selectedTaskId) { if let task = app.selectedTask { await app.loadRepoActions(task) } }
    }

    private var tabs: some View {
        GeometryReader { geo in
            let width = Swift.max(geo.size.width - Theme.tabTitleLeading - Theme.tabTitleTrailing, 0)
            HStack(spacing: Theme.tabGap) {
                if let task = app.selectedTask { strip(task, width: width, minX: geo.frame(in: .global).minX + Theme.tabTitleLeading) }
                Spacer(minLength: 0)
            }
            .padding(.leading, Theme.tabTitleLeading)
            .frame(maxHeight: .infinity)
            .onChange(of: width, initial: true) { _, w in
                room = w
                follow()
            }
            .onChange(of: geo.frame(in: .global).minX + Theme.tabTitleLeading, initial: true) { stripMinX = $1 }
        }
    }

    // MARK: Layout

    /// Natural width of a tab: paddings, icon (the status dot is its badge), title, `×` (kept in place while hidden).
    private static func natural(text: CGFloat) -> CGFloat {
        (text - TabStrip.textRoom(Theme.tabMaxWidth, keeps: true) + Theme.tabMaxWidth).rounded(.up)
    }

    /// In the tabs' own font (`body`, §3.4), so a short title is never cut.
    static func textWidth(_ text: String, italic: Bool = false) -> CGFloat {
        let base = Theme.Typography.body.nsFont()
        let font = italic ? NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(.italic), size: base.pointSize) ?? base : base
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    static func chatNameWidth(_ name: String) -> CGFloat {
        min(ceil((name as NSString).size(withAttributes: [.font: Theme.Typography.body.nsFont(.semibold)]).width), Theme.chatNameMax)
    }

    /// What shares the bar with the tabs.
    private func key(_ task: HangarTask, width: CGFloat) -> TabStrip.Still.Key {
        TabStrip.Still.Key(task: task.id, width: width,
                           // The rail has no names; the open sidebar says it itself (HD-106).
                           chat: app.sidebarRail ? app.state.hostShell(ofTask: task.id).map { L10n.hostTerminal($0.host) } ?? task.name : nil,
                           branch: app.isOutsideProjects(task) ? nil : app.shownBranch(of: task), copy: task.mode != .mainFolder, action: app.primaryAction(of: task)?.name)
    }

    /// The diff tab goes by the chat's id.
    private func items(_ task: HangarTask) -> [TabStrip.Still.Item] {
        let tabs = task.tabs.map { tab in
            let renaming = app.renaming == .tab(task: task.id, tab: tab.id)
            return TabStrip.Still.Item(id: tab.id, name: renaming ? "" : tab.customTitle ?? (TabStrip.keepsWhole(tab) ? app.tabLabel(tab) : nil))
        }
        return tabs + (app.diffTabs[task.id].map { [TabStrip.Still.Item(id: task.id, name: $0.path)] } ?? [])
    }

    private func bar(_ task: HangarTask, key: TabStrip.Still.Key) -> TabStrip.Bar {
        sharing(task, key: key).bar
    }

    /// The bar and the tabs' natural widths: with the room held for terminal titles, while there is room for all of it.
    private func sharing(_ task: HangarTask, key: TabStrip.Still.Key) -> (bar: TabStrip.Bar, natural: [CGFloat]) {
        let chat = key.chat.map(Self.chatNameWidth), branch = key.branch.map(BranchButton.nameWidth), action = key.action.map(RunActionButton.nameWidth)
        let short = key.branch.map { BranchButton.nameWidth(branchShortName($0)) }, tag = key.branch.flatMap { BranchButton.tagWidth(of: task, branch: $0) }
        func bar(_ natural: [CGFloat]) -> (bar: TabStrip.Bar, tabs: CGFloat) {
            // The strip that shows every tab at its own width, with «+».
            let tabs = TabStrip.layout(natural: natural, whole: whole(task), width: .infinity).content
                + Theme.tabGap + Theme.Height.controlRegular + Theme.tabTitleLeading + Theme.tabTitleTrailing
            return (TabStrip.bar(width: key.width, chat: chat, tabs: tabs, branch: branch, short: short, tag: tag, action: action), tabs)
        }
        let wide = natural(task, holding: true), held = bar(wide)
        if TabStrip.roomy(held.bar, tabs: held.tabs, chat: chat, branch: branch, action: action) { return (held.bar, wide) }
        let now = natural(task, holding: false)
        return (bar(now).bar, now)
    }

    private func own(_ tab: Workspace.Tab) -> CGFloat { Self.natural(text: Self.textWidth(app.tabLabel(tab), italic: tab.preview)) }

    private func layout(_ task: HangarTask, width: CGFloat) -> TabStrip.Layout {
        if let widths = still?.widths(key: key(task, width: barWidth), items: items(task)) { return TabStrip.fixed(widths, first: first, width: width) }
        return shared(task, width: width)
    }

    /// By the names.
    private func shared(_ task: HangarTask, width: CGFloat) -> TabStrip.Layout {
        TabStrip.layout(natural: sharing(task, key: key(task, width: barWidth)).natural, whole: whole(task), active: activeIndex(task), first: first, width: width)
    }

    private func whole(_ task: HangarTask) -> [Bool] { task.tabs.map(TabStrip.keepsWhole) + (app.diffTabs[task.id] == nil ? [] : [true]) }

    /// Only a terminal's own title is held.
    private func natural(_ task: HangarTask, holding: Bool) -> [CGFloat] {
        var natural = task.tabs.map { tab in
            if app.renaming == .tab(task: task.id, tab: tab.id) { return Self.natural(text: Theme.tabRenameWidth) }
            return holding && tab.customTitle == nil && !TabStrip.keepsWhole(tab) ? TabStrip.held(held[tab.id], own(tab)) : own(tab)
        }
        if let diff = app.diffTabs[task.id] {
            natural.append(Self.natural(text: Self.textWidth((diff.path as NSString).lastPathComponent, italic: true)))
        }
        return natural
    }

    private var first: Int { Int(scroll.rounded()) }

    private func pointer(inside: Bool) {
        pointerInside = inside
        if inside { hold() } else { release() }
    }

    /// The pointer is over the bar: it stays as it is, unless what it was shared by has changed.
    private func hold() {
        guard let task = app.selectedTask else { return still = nil }
        let key = key(task, width: barWidth), items = items(task)
        guard still?.widths(key: key, items: items) == nil else { return }
        let bar = bar(task, key: key)
        let widths = shared(task, width: Swift.max(bar.strip - Theme.tabTitleLeading - Theme.tabTitleTrailing, 0)).widths
        still = TabStrip.Still(key: key, bar: bar, items: items, widths: widths)
    }

    /// The pointer left: the tabs share the room anew.
    private func release() {
        guard still != nil else { return }
        still = nil
        follow()
    }

    /// Index of the active tab in the strip (the diff tab is last).
    private func activeIndex(_ task: HangarTask) -> Int? {
        if app.diffTabs[task.id]?.active == true { return task.tabs.count }
        return task.tabs.firstIndex { $0.id == task.activeTabId }
    }

    /// The room or the titles changed, not the user's choice.
    private func follow() { if follows { reveal(from: first) } }

    /// Scrolls the active tab into view, the least way from `from`.
    private func reveal(from: Int) {
        follows = true
        guard let task = app.selectedTask, room > 0, let i = activeIndex(task) else { return }
        let l = layout(task, width: room), target = l.reveal(i, from: from)
        if target != Swift.min(first, l.last) { scrollTo(CGFloat(target)) }
    }

    /// Other tabs come into view: they share the bar anew, under the pointer too. A drag keeps the widths it began with.
    private func scrollTo(_ target: CGFloat) {
        let was = first
        scroll = target
        guard first != was, drag == nil, still != nil else { return }
        still = nil
        if pointerInside { hold() }
    }

    /// Scrolls by `points`, a tab for each `tabMinWidth`.
    private func scrollBy(_ points: CGFloat, _ l: TabStrip.Layout) {
        let last = CGFloat(l.last)
        scrollTo(Swift.min(Swift.max(Swift.min(scroll, last) + points / Self.scrollStep, 0), last))
        guard let task = app.selectedTask, let i = activeIndex(task) else { return }
        follows = layout(task, width: room).shown.contains(i)
    }

    private static let scrollStep = Theme.tabMinWidth + Theme.tabGap

    // MARK: Strip

    @ViewBuilder private func strip(_ task: HangarTask, width: CGFloat, minX: CGFloat) -> some View {
        let l = layout(task, width: width)
        let diff = app.diffTabs[task.id]
        let dragDX = paneMode ? nil : dragShift(task, l)
        let slot = dropSlot(task, widths: l.widths, dx: dragDX)
        let tabWidths = Array(l.widths.prefix(task.tabs.count))
        let from = drag.flatMap { d in task.tabs.firstIndex { $0.id == d.tab } }
        let shifts = from.flatMap { f in slot.map { TabStrip.shifts(widths: tabWidths, from: f, to: $0.index) } }
        // A pane header over the bar (`PaneDragController`): the tabs part at its slot as for a reorder.
        let paneSlot: Int? = if drag == nil, case .tabBar(let i)? = app.paneDropTarget { i } else { nil }
        let gap = Theme.tabMinWidth + Theme.tabGap
        let extra = paneSlot == nil || l.overflow ? 0 : Swift.max(0, Swift.min(gap, width - Theme.tabGap - Theme.Height.controlRegular - l.viewport))
        HStack(spacing: Theme.tabGap) {
            ForEach(Array(task.tabs.enumerated()), id: \.element.id) { i, tab in
                TabItem(ctx: ctx, taskId: task.id, tab: tab, number: i < 8 ? i + 1 : i == task.tabs.count - 1 ? 9 : 0, active: tab.id == task.activeTabId && diff?.active != true,
                        width: l.widths[i],
                        onDrag: { dx, p in dragged(tab.id, dx: dx, at: p, l: l, minX: minX) },
                        onDragEnd: { endDrag(task, tab: tab.id) },
                        onDragCancel: { cancelDrag(tab.id) })
                    // Global space includes the parting below: a parted tab reports where it shows (the slot holds still).
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { app.tabFrames[tab.id] = $0 }
                    .onDisappear { app.tabFrames[tab.id] = nil }
                    // Neighbours part to open the slot; the dragged tab itself tracks the pointer, unanimated.
                    .offset(x: shifts?[i] ?? paneSlot.map { i >= $0 ? gap : 0 } ?? 0)
                    .offset(x: drag?.tab == tab.id ? dragDX ?? 0 : 0)
                    .opacity(drag?.tab == tab.id ? Theme.Opacity.inactive : l.shown.contains(i) ? 1 : 0)
                    .allowsHitTesting(l.shown.contains(i) || drag?.tab == tab.id)
                    .shadow(color: Theme.ui.bg0.opacity(drag?.tab == tab.id && !paneMode ? Theme.paneDragGhostShadowOpacity : 0),
                            radius: Theme.paneDragGhostShadowRadius)
                    .zIndex(drag?.tab == tab.id ? 1 : 0)
            }
            if let diff, let w = l.widths.last {
                DiffTabItem(app: app, tab: diff, width: w)
                    .offset(x: paneSlot == nil ? 0 : gap)
                    .opacity(l.shown.upperBound == l.widths.count ? 1 : 0)
                    .allowsHitTesting(l.shown.upperBound == l.widths.count)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .onAppear {
            // A pane header over the bar: near an edge each move scrolls it a step, as a dragged tab does.
            app.tabBarAutoScroll = { x in
                guard let t = app.selectedTask else { return }
                autoScroll(x: x, l: layout(t, width: room), minX: stripMinX)
            }
        }
        #if DEBUG
        .onAppear {
            // Reads the current task and layout on each call: the hook outlives this body.
            app.debugTabDrag = { id, dx, p in
                guard let t = app.selectedTask else { return }
                let l = layout(t, width: room)
                if let p { dragged(id, dx: dx, at: p, l: l, minX: stripMinX) } else { endDrag(t, tab: id) }
            }
        }
        #endif
        .background(alignment: .leading) {
            // The opened slot: an accent outline where the tab will land.
            if let from, let slot {
                slotOutline(width: tabWidths[from])
                    .offset(x: TabStrip.slotX(widths: tabWidths, from: from, to: slot.index))
            } else if let paneSlot {
                slotOutline(width: Theme.tabMinWidth)
                    .offset(x: tabWidths.prefix(paneSlot).reduce(0) { $0 + $1 + Theme.tabGap })
            }
        }
        .offset(x: -l.offset)
        .frame(width: l.viewport + extra, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
        .background(WheelCatcher(enabled: l.overflow, line: Self.scrollStep) { scrollBy(-$0, l) })
        if l.overflow { overflowMenu(task) }
        addMenu(shellOnly: app.isHostShellTask(task.id))
    }

    /// Where a dragged tab or pane will land: an `accent` outline.
    private func slotOutline(width: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control)
        return shape.fill(Theme.ui.accent.opacity(Theme.Opacity.fill))
            .overlay(shape.strokeBorder(Theme.ui.accent, lineWidth: Theme.tabDropSlotLineWidth))
            .frame(width: width)
    }

    // MARK: Drag

    /// Live drag: the translation plus what the bar scrolled since; near an edge each move scrolls the bar a step.
    private func dragged(_ tab: UUID, dx: CGFloat, at p: CGPoint, l: TabStrip.Layout, minX: CGFloat) {
        let i = app.selectedTask?.tabs.firstIndex { $0.id == tab } ?? 0
        drag = (tab, dx, drag?.from ?? TabStrip.start(i, l.widths) - l.offset)
        paneMode = app.paneDragMoved?(.tab(tab), p) ?? false
        if !paneMode { autoScroll(x: p.x, l: l, minX: minX) }
    }

    private func autoScroll(x: CGFloat, l: TabStrip.Layout, minX: CGFloat) {
        guard l.overflow else { return }
        let step = x < minX + Theme.tabDragScrollEdge ? -Theme.tabDragScrollStep
            : x > minX + l.viewport - Theme.tabDragScrollEdge ? Theme.tabDragScrollStep : 0
        if step != 0 { scrollBy(step, l) }
    }

    /// How far the dragged tab is from its place, whatever has scrolled or changed its width since.
    private func dragShift(_ task: HangarTask, _ l: TabStrip.Layout) -> CGFloat? {
        guard let drag, let i = task.tabs.firstIndex(where: { $0.id == drag.tab }) else { return nil }
        return drag.dx + drag.from - (TabStrip.start(i, l.widths) - l.offset)
    }

    /// Where the dragged tab would land: index among the others, and the tab whose edge shows the insertion line.
    private func dropSlot(_ task: HangarTask, widths: [CGFloat], dx: CGFloat?) -> (index: Int, tab: UUID, edge: HorizontalEdge)? {
        guard let drag, let dx, let from = task.tabs.firstIndex(where: { $0.id == drag.tab }) else { return nil }
        let to = TabStrip.reorderIndex(widths: Array(widths.prefix(task.tabs.count)), from: from, dx: dx)
        let others = task.tabs.map(\.id).filter { $0 != drag.tab }
        guard to != from, let last = others.last else { return nil }
        return to < others.count ? (to, others[to], .leading) : (to, last, .trailing)
    }

    /// The gesture went away without an end (deactivation, a sheet…): nothing moves, the pane drop is called off.
    private func cancelDrag(_ tab: UUID) {
        guard drag?.tab == tab else { return }
        app.paneDragCancelled?()
        drag = nil
        paneMode = false
    }

    private func endDrag(_ task: HangarTask, tab: UUID) {
        let handled = app.paneDragEnded?(.tab(tab)) ?? false
        paneMode = false
        if handled { drag = nil }
        guard let d = drag, d.tab == tab else { return }
        let l = layout(task, width: room)
        let slot = dropSlot(task, widths: l.widths, dx: dragShift(task, l))
        var t = Transaction()
        t.disablesAnimations = true  // the order changes and the gap closes in one step, no slide back
        withTransaction(t) {
            drag = nil
            if let slot { app.perform { $0.moveTab(taskId: task.id, tabId: tab, to: slot.index) } }
        }
    }

    // MARK: Controls

    /// Every tab of the task (icon with its status dot, title; the active one checked); shown only while the bar overflows.
    private func overflowMenu(_ task: HangarTask) -> some View {
        PopoverMenuButton(icon: .chevronDown, size: .regular, help: L10n.allTabsHelp) {
            let diff = app.diffTabs[task.id]
            var entries: [PopoverMenuEntry] = task.tabs.map { tab in
                let icon = tab.root.leaves.first.map { Icon.of($0) } ?? .shell
                return .item(PopoverMenuItem(title: app.tabLabel(tab), icon: icon, checked: tab.id == task.activeTabId && diff?.active != true,
                                             dot: app.tabDot(tab, of: task.id), dotSeen: app.doneSeen(tab.root.leaves)) { app.activate(tabId: tab.id) })
            }
            if let diff {
                entries.append(.item(PopoverMenuItem(title: (diff.path as NSString).lastPathComponent, icon: .diff, checked: diff.active) {
                    app.activateDiff()
                }))
            }
            return entries
        }
    }

    /// A host's terminal (HD-064) holds only ssh shells: its menu offers just Shell.
    private func addMenu(shellOnly: Bool) -> some View {
        PopoverMenuButton(icon: .add, size: .regular, help: L10n.help(L10n.newTabHelp, .newTab)) {
            let kinds: [(String, LeafKind)] = (shellOnly ? [] : [("Claude", .claude), ("Codex", .codex)]) + [("Shell", .shell)]
            return kinds.map { title, kind in
                .item(PopoverMenuItem(title: title, icon: Icon.of(kind), shortcut: kind == .shell ? Shortcut.newTab.label : nil) { app.addTab(kind) })
            }
        }
    }
}

/// Wheel and trackpad over the tab strip scroll it sideways. A local monitor: scroll events go to the hit view,
/// and SwiftUI content isn't one; installed only while the bar is in a window, no polling.
struct WheelCatcher: NSViewRepresentable {
    let enabled: Bool
    /// A mouse wheel notch, in points.
    var line = Theme.tabWheelLine
    let onScroll: (CGFloat) -> Void

    final class CatcherView: NSView {
        var enabled = false
        var line = Theme.tabWheelLine
        var onScroll: (CGFloat) -> Void = { _ in }
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                nonisolated(unsafe) let e = event
                let consumed = MainActor.assumeIsolated {
                    guard let self, self.enabled, e.window === self.window,
                          self.bounds.contains(self.convert(e.locationInWindow, from: nil)) else { return false }
                    self.onScroll(TabStrip.wheel(dx: e.scrollingDeltaX, dy: e.scrollingDeltaY, precise: e.hasPreciseScrollingDeltas, line: self.line))
                    return true
                }
                return consumed ? nil : event
            }
        }
    }

    func makeNSView(context: Context) -> CatcherView { CatcherView() }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.enabled = enabled
        view.line = line
        view.onScroll = onScroll
    }
}

/// The `×` of a tab: faint while the tab is hovered, full with its own hover background.
private struct TabCloseButton: View {
    let active: Bool
    let tabHover: Bool
    /// Unsaved file: a dot in the button's place until it is hovered (as in VS Code).
    var dirty = false
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ZStack {
                IconView(icon: .close, active: active || hover, size: Theme.Icon.inline).opacity(dirty && !hover ? 0 : 1)
                Circle().fill(active ? Theme.ui.text0 : Theme.ui.text2).frame(width: Theme.Icon.statusDot, height: Theme.Icon.statusDot)
                    .opacity(dirty && !hover ? 1 : 0)
            }
            .padding(Theme.tabCloseInset)
        }
        .buttonStyle(HoverButtonStyle(radius: Theme.tabCloseRadius))
        .environment(\.hoverPalette, .raised)
        .onHover { h in hover = h }
        .opacity(hover || dirty ? 1 : tabHover ? Theme.Opacity.inactive : 0)
        // The hover box grows into the tab's padding, so the tab keeps its size.
        .padding(.vertical, -Theme.tabCloseInset)
        .padding(.leading, Theme.rowEndGap - Theme.tabCloseInset)
        .padding(.trailing, -Theme.tabCloseInset)
        .help(help)
    }
}

/// «×» comes over the end of a name on the tab's own fill, so a crowded tab gives the name all of its width (HD-203).
/// `keeps`: something stands in its place all the time (an unsaved file's dot, the rename field) and the name ends before it.
private struct TabClose: ViewModifier {
    let active: Bool
    let hover: Bool
    var keeps = false
    let button: TabCloseButton

    func body(content: Content) -> some View {
        let fill = active ? Theme.ui.hover2 : Theme.ui.hover, fade = Theme.Space.s3
        content
            .padding(.trailing, keeps ? Theme.rowEndGap + Theme.Icon.inline : 0)
            .overlay(alignment: .trailing) {
                button.frame(maxHeight: .infinity).background {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [fill.opacity(0), fill], startPoint: .leading, endPoint: .trailing).frame(width: fade)
                        fill
                    }
                    .padding(.leading, -fade)
                    .opacity(hover && !keeps ? 1 : 0)
                    .allowsHitTesting(false)
                }
            }
    }
}

/// Active tab: `hover2` (spec §3.4); others: no fill on the `bg1` strip, `hover` under the pointer.
private struct TabBackground: View {
    let active: Bool
    let hover: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.control)
            .fill(active ? Theme.ui.hover2 : hover ? Theme.ui.hover : .clear)
    }
}

struct TabItem: View {
    let ctx: ActionContext
    let taskId: UUID
    let tab: Workspace.Tab
    /// Its ⌘ number for the tooltip: 1…8 by position, 9 for the last tab, 0 for none.
    var number = 0
    let active: Bool
    /// From `TabStrip.layout`; the title truncates inside it.
    var width: CGFloat
    /// Live drag: translation and pointer (window points from the top-left); then the end.
    var onDrag: (CGFloat, CGPoint) -> Void = { _, _ in }
    var onDragEnd: () -> Void = {}
    /// The gesture went away without `onEnded` (SwiftUI drops it on deactivation, a sheet, window close).
    var onDragCancel: () -> Void = {}
    @State private var hovered = false
    @State private var dragging = false
    /// True while the gesture lives; its reset without `onEnded` is a cancel.
    @GestureState private var pressed = false

    private var app: AppState { ctx.app }
    private var target: ActionTarget { .tab(task: taskId, tab: tab.id) }
    private var hover: Bool {
        #if DEBUG
        if app.debugHover == target { return true }  // snapshots can't hover
        #endif
        return hovered
    }
    /// The file of a file tab (an unsplit editor leaf).
    private var fileLeaf: Leaf? {
        guard case .leaf(let leaf) = tab.root, leaf.kind == .editor else { return nil }
        return leaf
    }

    var body: some View {
        let dirty = fileLeaf.map { app.editorDirty.contains($0.id) } ?? false, renaming = app.renaming == target
        HStack(spacing: 0) {
            // A file tab (HD-083): the file type's icon; a one-click preview reads in italics. The status dot is a badge
            // on the icon (as on the rail's tiles): one marker per tab, not a dot and a logo side by side.
            Group {
                if let file = fileLeaf?.openFile {
                    FileIconView(name: (file as NSString).lastPathComponent, size: Theme.Icon.row)
                } else if let leaf = tab.root.leaves.first {
                    IconView(icon: .of(leaf), active: active, size: Theme.Icon.row)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let dot = app.tabDot(tab, of: taskId) {
                    StatusDot(state: dot, seen: app.doneSeen(tab.root.leaves), size: Theme.Icon.statusBadge, border: active ? Theme.ui.hover2 : hover ? Theme.ui.hover : Theme.ui.bg1,
                              borderWidth: Theme.railDotBorder)
                        .offset(x: Theme.tabDotOffset, y: -Theme.tabDotOffset)
                        .help(app.statusText(dot, leaves: tab.root.leaves))
                }
            }
            .padding(.trailing, Theme.Space.iconGap)
            if renaming {
                RenameField(app: app, target: target).frame(maxWidth: Theme.tabRenameWidth)
            } else {
                // A file name past `tabMaxWidth` keeps its extension; an agent's long OSC title ends in «…».
                Text(verbatim: app.tabLabel(tab)).italic(tab.preview).lineLimit(1).truncationMode(fileLeaf == nil ? .tail : .middle)
                    .frame(width: TabStrip.textRoom(width, keeps: dirty), alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(TabClose(active: active, hover: hover, keeps: dirty || renaming, button: TabCloseButton(
            active: active, tabHover: hover, dirty: dirty, help: L10n.help(L10n.closeTabHelp, Action.closeTab.shortcut(for: target, app: app))) {
                Action.closeTab.perform(target, ctx)
            }))
        .font(Theme.Typography.body.font())
        .foregroundStyle(active ? Theme.ui.text0 : Theme.ui.text2)
        .padding(.horizontal, Theme.tabPaddingH)
        .frame(width: width, height: Theme.Height.tab)
        .background(TabBackground(active: active, hover: hover))
        .contentShape(Rectangle())
        // One tap handler: a separate count-2 gesture would delay every single click.
        .onTapGesture {
            app.chromeClicked(target)
            app.activate(tabId: tab.id)
            // A double click keeps a preview tab (as in VS Code); on any other tab it renames (not a file tab: `renameable`).
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                if tab.preview { app.perform { $0.pinTab(taskId: taskId, tabId: tab.id) } } else { Action.rename.perform(target, ctx) }
            }
        }
        // Global space: the dragged tab is offset while dragging, local translations would feed back.
        .simultaneousGesture(DragGesture(minimumDistance: Theme.dragThreshold, coordinateSpace: .global)
            .updating($pressed) { _, pressed, _ in pressed = true }
            .onChanged { value in
                guard app.renaming != target else { return }
                dragging = true
                onDrag(value.translation.width, windowPoint(NSApp.currentEvent) ?? value.location)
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
        .help(L10n.help(app.tabHelpTitle(tab, taskId: taskId), (1...9).contains(number) ? .tab(number) : nil)
              + (app.isHostShellTask(taskId) ? "\n" + L10n.plainSSHHint : ""))
        .pointingHand(app.renaming != target && !dragging)  // a drag keeps its closed hand (PaneDragController)
        .onHover { h in hovered = h }
    }
}

/// The temporary diff tab (DESIGN «Полоса вкладок»): diff icon + `<file>` in italics, no status dot, no context menu.
private struct DiffTabItem: View {
    let app: AppState
    let tab: DiffTab
    let width: CGFloat
    @State private var hover = false

    var body: some View {
        HStack(spacing: 0) {
            IconView(icon: .diff, active: tab.active, size: Theme.Icon.row).padding(.trailing, Theme.Space.iconGap)
            Text(verbatim: (tab.path as NSString).lastPathComponent).italic().lineLimit(1).truncationMode(.middle).frame(width: TabStrip.textRoom(width), alignment: .leading)
        }
        .modifier(TabClose(active: tab.active, hover: hover, button: TabCloseButton(
            active: tab.active, tabHover: hover, help: L10n.help(L10n.diffTabHelp, .closeTab)) { app.closeDiff() }))
        .font(Theme.Typography.body.font())
        .foregroundStyle(tab.active ? Theme.ui.text0 : Theme.ui.text2)
        .padding(.horizontal, Theme.tabPaddingH)
        .frame(width: width, height: Theme.Height.tab)
        .background(TabBackground(active: tab.active, hover: hover))
        .contentShape(Rectangle())
        .onTapGesture { app.activateDiff() }
        .pointingHand()
        .help(tab.path)
        .onHover { h in hover = h }
    }
}
