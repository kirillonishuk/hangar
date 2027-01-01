import AppKit
import CoreGraphics
import Testing
@testable import HangarUI
import Workspace

/// Tab bar geometry (decision HD-069): min/max widths, overflow, scroll-into-view, wheel mapping.
@Suite struct TabStripTests {
    let lo = Theme.tabMinWidth, hi = Theme.tabMaxWidth, gap = Theme.tabGap
    /// `+` with its gap; the overflow chevron takes the same again.
    let control = Theme.tabGap + Theme.Height.controlRegular

    private func total(_ w: [CGFloat]) -> CGFloat { w.reduce(0, +) + gap * CGFloat(max(w.count - 1, 0)) }

    /// An overflowing bar draws only the tabs wholly in view: none half-cut at either edge.
    @Test func onlyWholeTabsInView() {
        let w: [CGFloat] = [110, 110, 110, 110]
        #expect(TabStrip.whole(widths: w, offset: 0, viewport: 230) == [true, true, false, false])
        #expect(TabStrip.whole(widths: w, offset: 20, viewport: 230) == [false, true, false, false])
        #expect(TabStrip.whole(widths: w, offset: 114, viewport: 228) == [false, true, true, false])
    }

    /// Titles are measured in the tabs' font (`body` 13), italic for previews and the diff tab: «math.ts» is never cut.
    @Test @MainActor func titlesMeasuredInTabFont() {
        let small = ("math.ts" as NSString).size(withAttributes: [.font: Theme.Typography.secondary.nsFont()]).width
        #expect(TabBarView.textWidth("math.ts") > small)
        #expect(TabBarView.textWidth("math.ts", italic: true) >= TabBarView.textWidth("math.ts") - 1)
    }

    @Test func roomyBarClampsNaturalWidths() {
        let l = TabStrip.layout(natural: [60, 150, 380, 900], width: 2000)
        #expect(l.widths == [lo, 150, 380, hi])
        #expect(!l.overflow)
        #expect(l.viewport == total(l.widths))
        #expect(l.content == l.viewport)
    }

    @Test func crowdedBarShrinksWidestFirst() {
        // Room for 380 of tabs: the 120 one keeps its width, the two wide ones share the rest.
        let room = 380 + 2 * gap
        let l = TabStrip.layout(natural: [200, 120, 300], width: room + control)
        #expect(!l.overflow)
        #expect(l.widths[1] == 120)
        #expect(abs(l.widths[0] - 130) < 0.01 && abs(l.widths[2] - 130) < 0.01)
        #expect(abs(l.viewport - room) < 0.01)
    }

    @Test func manyTabsOverflowAtMinWidth() {
        let l = TabStrip.layout(natural: Array(repeating: 150, count: 23), width: 1000)
        #expect(l.overflow)
        #expect(l.least.allSatisfy { $0 == lo })
        #expect(l.content == total(l.widths))
        // The scroll area leaves room for the chevron and `+`.
        #expect(l.viewport == 1000 - 2 * control)
    }

    @Test func exactFitDoesNotOverflow() {
        let w: [CGFloat] = [lo, lo, lo]
        let l = TabStrip.layout(natural: w, width: total(w) + control)
        #expect(!l.overflow)
        #expect(TabStrip.layout(natural: w, width: total(w) + control - 1).overflow)
    }

    @Test func noTabs() {
        let l = TabStrip.layout(natural: [], width: 500)
        #expect(l.widths.isEmpty && !l.overflow && l.viewport == 0)
    }

    /// Project tabs scroll by points.
    @Test func revealScrollsTheLeast() {
        let widths = Array(repeating: lo, count: 20), viewport: CGFloat = 500
        let start = { (i: Int) in CGFloat(i) * (lo + gap) }
        #expect(TabStrip.reveal(index: 2, widths: widths, offset: 0, viewport: viewport) == 0)
        #expect(TabStrip.reveal(index: 10, widths: widths, offset: 0, viewport: viewport) == start(10) + lo - viewport)
        #expect(TabStrip.reveal(index: 3, widths: widths, offset: 1000, viewport: viewport) == start(3))
        #expect(TabStrip.reveal(index: 19, widths: widths, offset: 0, viewport: viewport) == total(widths) - viewport)
        #expect(TabStrip.reveal(index: 1, widths: [lo, lo], offset: 40, viewport: viewport) == 0)
        for offset in [CGFloat(0), start(4)] {
            let at = TabStrip.reveal(index: 2, widths: widths, offset: offset, viewport: lo + 10)
            #expect(TabStrip.whole(widths: widths, offset: at, viewport: lo + 10)[2])
        }
    }

    /// An overflowing row: whole tabs flush with the left edge at any scroll, the room shared by those in view; no hole on
    /// the right while a name in view is cut or tabs are left; every tab comes into view with the least scroll.
    @Test func anOverflowingRowIsFull() {
        let names: [CGFloat] = [330, 215, 220, 112, 196, 240, 190, 210, 60, 230, 200, 180, 205, 104, 225]
        for count in [5, 15] {
            for width in stride(from: CGFloat(170), through: 1500, by: 10) {
                let natural = Array(names.prefix(count))
                for active in [0, 2, count - 1] {
                    for first in [0, 1, 3, count - 1, 99] {
                        let l = TabStrip.layout(natural: natural, active: active, first: first, width: width)
                        guard l.overflow else { #expect(l.shown == 0..<count && l.offset == 0); continue }
                        let note = Comment(rawValue: "\(count) in \(width), active \(active), from \(first)")
                        let inView = Array(l.widths[l.shown]), used = total(inView)
                        #expect(!l.shown.isEmpty && l.shown.lowerBound == min(first, l.last), note)
                        #expect(l.offset == TabStrip.start(l.shown.lowerBound, l.widths), note)
                        #expect(used <= l.viewport + 0.5, note)
                        let whole = l.shown.allSatisfy { l.widths[$0] >= max(natural[$0], lo) - 0.01 }
                        #expect(whole || abs(used - l.viewport) < 0.5, note)
                        #expect(l.shown.allSatisfy { l.widths[$0] <= max(natural[$0], lo) + 0.01 && l.widths[$0] >= min(lo, l.viewport) - 0.01 }, note)
                        for i in 0..<count {
                            let at = l.reveal(i, from: first)
                            let there = TabStrip.layout(natural: natural, active: active, first: at, width: width)
                            #expect(there.shown.contains(i) && there.shown.lowerBound == at, note)
                            if l.shown.contains(i) { #expect(at == l.shown.lowerBound, note) }
                        }
                    }
                }
            }
        }
    }

    /// A wider window at the end of the row: tabs come back from the left, nothing is empty.
    @Test func wideningLeavesNoHole() {
        let natural = Array(repeating: CGFloat(300), count: 15)
        let narrow = TabStrip.layout(natural: natural, first: 14, width: 500), wide = TabStrip.layout(natural: natural, first: 14, width: 1300)
        #expect(narrow.shown.upperBound == 15 && wide.shown.upperBound == 15 && wide.shown.count > narrow.shown.count)
        #expect(abs(total(Array(wide.widths[wide.shown])) - wide.viewport) < 0.5)
    }

    /// The name goes up to the right padding: «×» takes nothing from it. An unsaved file's dot keeps its place.
    @Test func theNameHasTheWholeTab() {
        let mark = Theme.rowEndGap + Theme.Icon.inline
        #expect(TabStrip.textRoom(lo) == lo - 2 * Theme.tabPaddingH - Theme.Icon.row - Theme.Space.iconGap)
        #expect(TabStrip.textRoom(lo, keeps: true) == TabStrip.textRoom(lo) - mark)
        #expect(TabStrip.textRoom(20) == 0)
    }

    /// Chat columns of 420, 520 and 640 with the longest names, a short branch and no buttons: a tab always fits; the
    /// action's name goes first, then the branch is cut, then gone. Nothing sticks out of the bar.
    @Test func theBarSharesItsWidth() {
        let long: CGFloat = 160
        let cases: [(width: CGFloat, branch: CGFloat?, action: CGFloat?, names: (Bool, Bool))] = [
            (420, long, long, (true, false)), (520, long, long, (true, false)), (640, long, long, (true, true)),
            (420, 30, 40, (true, true)), (420, long, nil, (true, false)), (420, nil, long, (false, true)), (420, nil, nil, (false, false)),
            (300, long, long, (false, false)),
        ]
        for c in cases {
            let bar = TabStrip.bar(width: c.width, branch: c.branch, action: c.action)
            #expect((bar.branch != nil) == c.names.0 && bar.action == c.names.1, "\(c)")
            #expect(bar.strip >= Theme.tabStripMin, "\(c)")
            var used = bar.strip + Theme.tabTitleTrailing
            if c.branch != nil { used += Theme.Space.s1 + BranchButton.width(name: bar.branch) }
            if let a = c.action { used += Theme.Space.s1 + RunActionButton.width(name: bar.action ? a : nil) }
            #expect(used == c.width, "\(c)")
            let l = TabStrip.layout(natural: Array(repeating: 400, count: 6), whole: Array(repeating: true, count: 6), width: bar.strip - Theme.tabTitleLeading - Theme.tabTitleTrailing)
            #expect(TabStrip.page(l.least, from: l.reveal(3, from: 0), viewport: l.viewport).contains(3), "\(c)")
        }
        #expect(TabStrip.bar(width: 420, branch: long, action: long).branch! >= Theme.branchNameMin)
        #expect(TabStrip.bar(width: 520, branch: long, action: long).branch == long)
    }

    /// «worktree» before the branch (HD-207) is there only when every name is whole and every tab has its room, and is the first to go.
    @Test func theCopysWordGoesFirst() {
        var seen: Set<Bool> = []
        for width in stride(from: CGFloat(300), through: 1400, by: 10) {
            for chat in [nil, 120] as [CGFloat?] {
                let with = TabStrip.bar(width: width, chat: chat, tabs: 400, branch: 150, short: 100, tag: 50, action: 60)
                var without = TabStrip.bar(width: width, chat: chat, tabs: 400, branch: 150, short: 100, action: 60)
                seen.insert(with.tagged)
                if with.tagged {
                    #expect(with.strip >= 400 && with.branch == 150 && !with.short && with.action && with.chat == chat, "\(width)")
                    without.strip -= Theme.Space.s1 + 50
                    without.tagged = true
                }
                #expect(with == without, "\(width)")
            }
        }
        #expect(seen == [true, false])
    }

    /// The chat's name beside a rail: whole while the tabs fit, cut to its least before the branch gives anything up, gone
    /// only when even that has no room; nothing sticks out.
    @Test func theChatsNameGivesWayFirst() throws {
        let long: CGFloat = 160, name = Theme.chatNameMax
        for width in stride(from: CGFloat(300), through: 1400, by: 20) {
            for tabs in [CGFloat(0), 400, 2000] {
                for (branch, action) in [(long, long), (long, nil), (nil, nil)] as [(CGFloat?, CGFloat?)] {
                    let bar = TabStrip.bar(width: width, chat: name, tabs: tabs, branch: branch, action: action)
                    #expect(bar.strip >= Theme.tabStripMin)
                    var used = bar.strip + Theme.tabTitleTrailing + (bar.chat.map { $0 + TabStrip.chatNameChrome } ?? 0)
                    if branch != nil { used += Theme.Space.s1 + BranchButton.width(name: bar.branch) }
                    if let action { used += Theme.Space.s1 + RunActionButton.width(name: bar.action ? action : nil) }
                    #expect(abs(used - max(width, used)) < 0.01 && (bar.chat == nil || abs(used - width) < 0.01), "\(width) \(tabs)")
                    if let chat = bar.chat {
                        #expect(chat >= Theme.chatNameMin && chat <= name)
                        // More than its least only from what the tabs leave.
                        if chat > Theme.chatNameMin { #expect(bar.strip >= tabs - 0.01) }
                    }
                }
            }
        }
        // The narrowest window: 640 less the rail. The name is there, with a branch and an action of any length.
        #expect(try #require(TabStrip.bar(width: 595, chat: name, tabs: 2000, branch: long, action: long).chat) == Theme.chatNameMin)
        #expect(TabStrip.bar(width: 420, chat: name, tabs: 2000, branch: long, action: long).chat != nil)
        #expect(TabStrip.bar(width: 1200, chat: 90, tabs: 300, branch: 100, action: nil).chat == 90)
        #expect(TabStrip.bar(width: 595, branch: nil, action: nil).chat == nil)
        // 640 with the inspector on half of it: one tab leaves room for a short name.
        let one = Theme.tabMinWidth + Theme.tabGap + Theme.Height.controlRegular + Theme.tabTitleLeading + Theme.tabTitleTrailing
        let narrow = TabStrip.bar(width: 274, chat: name, tabs: one, branch: nil, action: nil)
        #expect(try #require(narrow.chat) >= Theme.chatNameMin && narrow.strip >= one)
    }

    /// The least strip draws one tab whole, a file's long name too: with only «⌄» and «+» left there is no chat to click.
    @Test func theLeastStripShowsTheActiveTab() {
        let l = TabStrip.layout(natural: [400, 150, 380], whole: [true, false, true], width: Theme.tabStripMin - Theme.tabTitleLeading - Theme.tabTitleTrailing)
        for i in 0..<3 {
            #expect(l.widths[i] >= lo && TabStrip.page(l.least, from: l.reveal(i, from: 0), viewport: l.viewport).contains(i), "\(i)")
        }
    }

    // MARK: Free space (HD-203)

    /// The bar as `TabBarView` shares it: tabs with names of `text` width, the first or the given one active.
    @MainActor private func share(_ width: CGFloat, tabs: Int, text: CGFloat, branch: String, action: CGFloat? = nil, active: Int = 0) -> (bar: TabStrip.Bar, tabs: TabStrip.Layout) {
        let natural = Array(repeating: text + 64, count: tabs), around = Theme.tabTitleLeading + Theme.tabTitleTrailing
        let strip = TabStrip.layout(natural: natural, active: active, width: .infinity).content + control + around
        let bar = TabStrip.bar(width: width, tabs: strip, branch: BranchButton.nameWidth(branch), short: BranchButton.nameWidth(branchShortName(branch)), action: action)
        return (bar, TabStrip.layout(natural: natural, active: active, width: bar.strip - around))
    }

    private let longBranch = "feature/PROJ-1492-map-form-and-receipts-for-couriers"

    /// Room enough: the tab's name and the branch are whole, whatever their length (the owner's picture).
    @Test @MainActor func freeRoomShowsNamesWhole() {
        for width in [CGFloat(900), 1600] {
            let one = share(width, tabs: 1, text: 240, branch: "fix/PROJ-7-map")
            #expect(one.tabs.widths == [304] && one.bar.branch == BranchButton.nameWidth("fix/PROJ-7-map") && !one.bar.short, "\(width)")
        }
        // A long branch beside one tab: whole too.
        #expect(share(1100, tabs: 1, text: 240, branch: longBranch).bar.branch! < Theme.branchNameMax)
        #expect(!share(1100, tabs: 1, text: 240, branch: longBranch).bar.short)
        let wide = share(1600, tabs: 5, text: 150, branch: longBranch)
        #expect(wide.tabs.widths.allSatisfy { $0 == 214 } && !wide.bar.short)
        #expect(share(1600, tabs: 1, text: 2000, branch: "main").tabs.widths == [hi])
    }

    /// Every width, count and branch: nothing sticks out, one tab is always whole, the branch keeps its number or is an
    /// icon, and tabs shrink only after the branch has.
    @Test @MainActor func theBranchGivesWayBeforeTheTabs() {
        for width in stride(from: CGFloat(300), through: 1600, by: 20) {
            for count in [1, 5, 15] {
                for branch in ["main", longBranch] {
                    for action in [nil, 60] as [CGFloat?] {
                        let (bar, l) = share(width, tabs: count, text: 200, branch: branch, action: action)
                        let note = Comment(rawValue: "\(width) \(count) \(branch) \(String(describing: action))")
                        var used = bar.strip + Theme.tabTitleTrailing + Theme.Space.s1 + BranchButton.width(name: bar.branch)
                        if let action { used += Theme.Space.s1 + RunActionButton.width(name: bar.action ? action : nil) }
                        #expect(abs(used - width) < 0.01, note)
                        let full = BranchButton.nameWidth(branch), useful = BranchButton.nameWidth(branchShortName(branch))
                        if let name = bar.branch { #expect(name >= min(useful, Theme.branchNameMin), note) }
                        // A tab under its name's width: the branch is at its short least already, the action is a bare «▶».
                        if l.overflow || l.widths[0] < 264 {
                            #expect((bar.branch ?? 0) <= min(full, max(useful == full ? full : 0, Theme.branchNameShort)) && !bar.action, note)
                        }
                        #expect(l.viewport <= bar.strip, note)
                    }
                }
            }
        }
        // 15 tabs and a wide window: the number is worth more than one more tab in view.
        let many = share(1600, tabs: 15, text: 200, branch: longBranch)
        #expect(many.tabs.overflow && many.bar.branch == Theme.branchNameShort && many.bar.short)
        // A narrow column with an action: still the number.
        #expect(share(420, tabs: 5, text: 200, branch: longBranch, action: 60).bar.branch != nil)
        #expect(share(320, tabs: 5, text: 200, branch: longBranch, action: 60).bar.branch == nil)
    }

    @Test @MainActor func theActiveTabKeepsMore() {
        let l = share(900, tabs: 5, text: 300, branch: "main", active: 2).tabs
        #expect(!l.overflow && l.widths[2] == Theme.tabActiveMin && l.widths[0] < Theme.tabActiveMin && l.widths[0] >= lo)
        // Its extra never makes the bar scroll: all tabs at the least fit exactly.
        let tight = TabStrip.layout(natural: [300, 300, 300], active: 1, width: 3 * lo + 2 * gap + control)
        #expect(tight.widths == [lo, lo, lo] && !tight.overflow)
        // A short name takes no more than it needs; past the edge the active one is whole after the scroll.
        #expect(TabStrip.layout(natural: Array(repeating: 130, count: 20), active: 3, width: 600).widths[3] == 130)
        let many = TabStrip.layout(natural: Array(repeating: 300, count: 15), active: 14, first: 14, width: 600)
        #expect(many.widths[14] >= Theme.tabActiveMin && many.shown.contains(14))
    }

    @Test func theBranchsUsefulPart() {
        for (name, short) in [("feature/PROJ-1-map", "PROJ-1-map"), ("Fix/PROJ-1", "PROJ-1"), ("chore/deps/vite", "deps/vite"), ("main", "main"),
                              ("release/2.4", "release/2.4"), ("anna/PROJ-1", "anna/PROJ-1"), ("fix/", "fix/"), ("abc1234", "abc1234"), ("origin/main", "origin/main")] {
            #expect(branchShortName(name) == short)
        }
    }

    /// Under the pointer the bar stays: closing tabs and new terminal titles change no width; a new tab, a rename or
    /// another width do.
    @Test func nothingMovesUnderThePointer() {
        let ids = (0..<4).map { _ in UUID() }
        let items = ids.map { TabStrip.Still.Item(id: $0, name: nil) }
        let key = TabStrip.Still.Key(task: UUID(), width: 900, chat: nil, branch: "main", action: nil)
        let still = TabStrip.Still(key: key, bar: TabStrip.bar(width: 900, branch: 30, action: nil), items: items, widths: [120, 200, 130, 140])
        #expect(still.widths(key: key, items: items) == [120, 200, 130, 140])
        #expect(still.widths(key: key, items: [items[0], items[2], items[3]]) == [120, 130, 140])
        #expect(still.widths(key: key, items: [items[3], items[0], items[1], items[2]]) == [140, 120, 200, 130])
        #expect(still.widths(key: key, items: items + [.init(id: UUID(), name: nil)]) == nil)
        #expect(still.widths(key: key, items: [.init(id: ids[0], name: "касса")]) == nil)
        var wider = key
        wider.width = 901
        #expect(still.widths(key: wider, items: items) == nil)
        // Fewer tabs at the same widths: no scroll once they fit.
        let few = TabStrip.fixed([120, 130], first: 1, width: 900)
        #expect(few.widths == [120, 130] && few.viewport == 250 + gap && !few.overflow && few.shown == 0..<2)
        // Still too many: those in view stay as they are, the next ones come at their width.
        let more = TabStrip.fixed([400, 400, 400, 400], first: 1, width: 900)
        #expect(more.overflow && more.widths == [400, 400, 400, 400] && more.shown == 1..<3)
    }

    /// A title that changes every second widens its tab, never narrows it.
    @Test func titlesDontShakeTheBar() {
        var w: CGFloat?, seen: [CGFloat] = []
        for natural in [150, 190, 140, 160, 190, 120] as [CGFloat] { w = TabStrip.held(w, natural); seen.append(w!) }
        #expect(seen == [150, 190, 190, 190, 190, 190])
    }

    @Test func clampKeepsOffsetInsideContent() {
        #expect(TabStrip.clamp(-5, viewport: 100, content: 300) == 0)
        #expect(TabStrip.clamp(250, viewport: 100, content: 300) == 200)
        #expect(TabStrip.clamp(50, viewport: 400, content: 300) == 0)
        #expect(TabStrip.clamp(80, viewport: 100, content: 300) == 80)
    }

    @Test func wheelMapsVerticalToHorizontal() {
        // Trackpad: points as they come; the dominant axis wins.
        #expect(TabStrip.wheel(dx: -12, dy: 3, precise: true) == -12)
        #expect(TabStrip.wheel(dx: 1, dy: -20, precise: true) == -20)
        // Mouse wheel: lines → points.
        #expect(TabStrip.wheel(dx: 0, dy: -2, precise: false) == -2 * Theme.tabWheelLine)
        #expect(TabStrip.wheel(dx: 0, dy: -1, precise: false, line: 112) == -112)
        #expect(TabStrip.wheel(dx: 0, dy: 0, precise: false) == 0)
        // A slow click is 0.1 of a line: a whole notch, one tab in the chat's row.
        for d in [0.1, -0.1, 0.9] as [CGFloat] {
            #expect(TabStrip.wheel(dx: 0, dy: d, precise: false, line: 112) == (d < 0 ? -112 : 112))
            #expect(TabStrip.wheel(dx: 0, dy: d, precise: true) == d)
        }
    }

    /// ⌘1…⌘8 are positional; ⌘9 is the last tab (VS Code, browsers).
    @Test func tabNumberNineIsTheLastTab() {
        #expect(tabIndex(number: 1, count: 25) == 0)
        #expect(tabIndex(number: 8, count: 25) == 7)
        #expect(tabIndex(number: 9, count: 25) == 24)
        #expect(tabIndex(number: 9, count: 3) == 2)
        #expect(tabIndex(number: 5, count: 3) == nil)
        #expect(tabIndex(number: 9, count: 0) == nil)
    }

    /// File tabs (HD-083) keep their whole name, as in VS Code: as wide as the name, up to
    /// `tabMaxWidth`; a crowded strip scrolls instead of truncating "useCheckoutButton.ts" to "useCheckoutButton.…".
    @Test func fileTabsKeepTheirNames() {
        let natural: [CGFloat] = [260, 126, 300, 900]
        let whole = [false, true, true, true]
        let l = TabStrip.layout(natural: natural, whole: whole, width: 500)
        #expect(l.overflow)
        #expect(l.least == [Theme.tabMinWidth, 126, 300, Theme.tabMaxWidth])
        let roomy = TabStrip.layout(natural: natural, whole: whole, width: 3000)
        #expect(roomy.widths == [260, 126, 300, Theme.tabMaxWidth] && !roomy.overflow)
    }

    /// OSC titles lose the agent's leading status glyph (the tab already shows the agent icon and dot).
    @Test func terminalTitleDropsStatusGlyphs() {
        #expect(terminalTitle("✳ JS-14684") == "JS-14684")
        #expect(terminalTitle("⠋ Working on it") == "Working on it")
        #expect(terminalTitle("✻  claude") == "claude")
        #expect(terminalTitle("· JS-1 · fix") == "JS-1 · fix")
        #expect(terminalTitle("✶✢ x") == "x")
        #expect(terminalTitle("~/dev/app") == "~/dev/app")
        #expect(terminalTitle("vim a.ts") == "vim a.ts")
        #expect(terminalTitle("✳ ") == "")
        #expect(terminalTitle("✽ ✺ ✹ ✷ ✸ • ∙ ⋅ x") == "x")
        #expect(terminalTitle("✳\u{FE0F} x") == "x")
        for glyph in "◐◑◒◓◔◕" { #expect(terminalTitle("\(glyph) Card form") == "Card form") }
    }

    @Test func terminalTitleKeepsARealLeadingSymbol() {
        #expect(terminalTitle("* scratch") == "* scratch")
        #expect(terminalTitle("★ favourites") == "★ favourites")
        #expect(terminalTitle("☀ weather") == "☀ weather")
        #expect(terminalTitle("✳ ★ x") == "★ x")
        #expect(terminalTitle("● dot") == "● dot")
        #expect(terminalTitle("Half ◐ moon") == "Half ◐ moon")
    }

    /// Reorder: a neighbour gives way when the dragged tab's leading / trailing edge passes its middle; the last slot
    /// (after the last tab, index == the others' count) is reachable without the dragged tab's centre passing it.
    @Test func reorderReachesTheLastSlot() {
        let w: [CGFloat] = [110, 165, 181]
        let lastMid = 110 + gap + 165 + gap + 181 / 2
        #expect(TabStrip.reorderIndex(widths: w, from: 0, dx: 0) == 0)
        #expect(TabStrip.reorderIndex(widths: w, from: 0, dx: lastMid - 110 + 1) == 2)  // trailing edge past the last's middle
        #expect(TabStrip.reorderIndex(widths: w, from: 0, dx: lastMid - 110 - 1) == 1)
        #expect(TabStrip.reorderIndex(widths: w, from: 1, dx: 181 / 2 + gap + 1) == 2)  // the next-to-last to the end
        #expect(TabStrip.reorderIndex(widths: w, from: 2, dx: -(110 + gap + 165 + gap - 110 / 2) - 1) == 0)  // leading edge past the first's middle
        #expect(TabStrip.reorderIndex(widths: w, from: 2, dx: -10) == 2)
    }

    /// Reorder: the tabs between the dragged one and its slot part by its width, opening the gap where it lands.
    @Test func neighboursPartToOpenTheSlot() {
        let w: [CGFloat] = [100, 120, 80, 90]
        // Tab 0 dragged to slot 2 (after tabs 1 and 2): they move left by its width.
        #expect(TabStrip.shifts(widths: w, from: 0, to: 2) == [0, -(100 + gap), -(100 + gap), 0])
        #expect(TabStrip.slotX(widths: w, from: 0, to: 2) == 120 + 80 + 2 * gap)
        // Tab 3 dragged to slot 1: tabs 1 and 2 move right.
        #expect(TabStrip.shifts(widths: w, from: 3, to: 1) == [0, 90 + gap, 90 + gap, 0])
        #expect(TabStrip.slotX(widths: w, from: 3, to: 1) == 100 + gap)
        #expect(TabStrip.shifts(widths: w, from: 1, to: 1) == [0, 0, 0, 0])
    }

    /// A file tab split with a terminal stays a file tab (HD-163): its name is not cut to «Disco…».
    @Test func splitFileTabKeepsItsName() {
        let editor = Leaf(kind: .editor, cwd: "/p"), shell = Leaf(kind: .shell, cwd: "/p")
        let split = SplitNode.split(axis: .horizontal, ratio: 0.5, first: .leaf(editor), second: .leaf(shell))
        #expect(TabStrip.keepsWhole(Workspace.Tab(title: "", root: .leaf(editor), focusedLeafId: editor.id)))
        #expect(TabStrip.keepsWhole(Workspace.Tab(title: "", root: split, focusedLeafId: shell.id)))
        let terminalFirst = SplitNode.split(axis: .horizontal, ratio: 0.5, first: .leaf(shell), second: .leaf(editor))
        #expect(!TabStrip.keepsWhole(Workspace.Tab(title: "", root: terminalFirst, focusedLeafId: editor.id)))
        #expect(!TabStrip.keepsWhole(Workspace.Tab(title: "", root: split, focusedLeafId: editor.id, customTitle: "Мой")))
    }
}
