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
        let l = TabStrip.layout(natural: [60, 150, 400], width: 2000)
        #expect(l.widths == [lo, 150, hi])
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
        #expect(l.widths.allSatisfy { $0 == lo })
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

    @Test func revealScrollsTheLeastAndClearsFades() {
        let widths = Array(repeating: lo, count: 20)  // content 20·110 + 19·2 = 2238
        let viewport: CGFloat = 500
        let m = Theme.tabRevealMargin
        let start = { (i: Int) in CGFloat(i) * (lo + gap) }
        // Already in view: no scroll.
        #expect(TabStrip.reveal(index: 2, widths: widths, offset: 0, viewport: viewport) == 0)
        // Off to the right: its end (plus the margin) lands on the right edge.
        #expect(TabStrip.reveal(index: 10, widths: widths, offset: 0, viewport: viewport) == start(10) + lo + m - viewport)
        // Off to the left: its start (minus the margin) lands on the left edge.
        #expect(TabStrip.reveal(index: 3, widths: widths, offset: 1000, viewport: viewport) == start(3) - m)
        // First and last tabs: clamped to the content's ends.
        #expect(TabStrip.reveal(index: 0, widths: widths, offset: 1000, viewport: viewport) == 0)
        #expect(TabStrip.reveal(index: 19, widths: widths, offset: 0, viewport: viewport) == total(widths) - viewport)
        // Nothing to scroll when everything fits.
        #expect(TabStrip.reveal(index: 1, widths: [lo, lo], offset: 40, viewport: viewport) == 0)
    }

    /// A bar hardly wider than a tab, or narrower: the tab whole comes before its margins, from either side.
    @Test func revealMarginGivesWayInANarrowBar() {
        let widths = Array(repeating: lo, count: 5), step = lo + gap
        for (offset, side) in [(CGFloat(0), "right"), (4 * step, "left")] {
            let at = TabStrip.reveal(index: 2, widths: widths, offset: offset, viewport: lo + 10)
            #expect(TabStrip.whole(widths: widths, offset: at, viewport: lo + 10)[2], "from the \(side)")
        }
        #expect(TabStrip.reveal(index: 2, widths: widths, offset: 0, viewport: lo - 20) == 2 * step + lo - (lo - 20))
    }

    /// Chat columns of 420, 520 and 640 with the longest names, a short branch and no buttons: a tab always fits; the
    /// action's name goes first, then the branch is cut, then gone. Nothing sticks out of the bar.
    @Test func theBarSharesItsWidth() {
        let long = Theme.branchNameMax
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
            let at = TabStrip.reveal(index: 3, widths: l.widths, offset: 0, viewport: l.viewport)
            #expect(TabStrip.whole(widths: l.widths, offset: at, viewport: l.viewport)[3], "\(c)")
        }
        #expect(TabStrip.bar(width: 420, branch: long, action: long).branch! >= Theme.branchNameMin)
        #expect(TabStrip.bar(width: 520, branch: long, action: long).branch == long)
    }

    /// The chat's name beside a rail: whole while the tabs fit, cut to its least before the branch gives anything up, gone
    /// only when even that has no room; nothing sticks out.
    @Test func theChatsNameGivesWayFirst() throws {
        let long = Theme.branchNameMax, name = Theme.chatNameMax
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
            let at = TabStrip.reveal(index: i, widths: l.widths, offset: 0, viewport: l.viewport)
            #expect(l.widths[i] >= lo && TabStrip.whole(widths: l.widths, offset: at, viewport: l.viewport)[i], "\(i)")
        }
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
        #expect(TabStrip.wheel(dx: 0, dy: 0, precise: false) == 0)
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

    /// File tabs (HD-083) keep their whole name, as in VS Code: as wide as the name, past the agent tabs' max, up to
    /// `fileTabMaxWidth`; a crowded strip scrolls instead of truncating "useCheckoutButton.ts" to "useCheckoutButton.…".
    /// Agent / shell tabs stop at `tabMaxWidth`.
    @Test func fileTabsKeepTheirNames() {
        let natural: [CGFloat] = [260, 126, 300, 900]
        let whole = [false, true, true, true]
        let l = TabStrip.layout(natural: natural, whole: whole, width: 500)
        #expect(l.overflow)
        #expect(l.widths == [Theme.tabMinWidth, 126, 300, Theme.fileTabMaxWidth])
        let roomy = TabStrip.layout(natural: natural, whole: whole, width: 3000)
        #expect(roomy.widths == [Theme.tabMaxWidth, 126, 300, Theme.fileTabMaxWidth] && !roomy.overflow)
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
