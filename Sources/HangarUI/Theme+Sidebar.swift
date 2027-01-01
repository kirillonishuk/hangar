import AppKit
import SwiftUI

/// Sidebar and popover-menu tokens of redesign v1 (redesign-v1.html §2, §3, §9); Theme.swift holds the rest.
extension Theme {
    /// Row highlight (hover, selection) inset from the sidebar edges and its radius (§3.3: inset 8, `radius.control`).
    public static let rowInset: CGFloat = Space.s2
    public static let rowRadius: CGFloat = Radius.control
    /// A row of the sidebar (§3.3): status icon at centre x 26, name at x 40; the footer's buttons stand on the same line.
    public static let chatIndent: CGFloat = Space.s1
    public static let chatTextX: CGFloat = gutterMarkerX + Icon.inline / 2 + Space.s2
    /// Sub-chats (HD-128): each level 16 further in (at most two levels); the parent's disclosure triangle 14 left of its status, inside the highlight.
    public static let subChatIndent: CGFloat = Space.s4
    public static let subChatMaxDepth = 2
    public static let subChatChevronDX: CGFloat = -Icon.row
    /// Server row: its actions end 4 before the highlight's edge (12 from the sidebar's).
    public static let projectRowTrailing: CGFloat = Space.s3
    /// Session row: the time ends 12 inside the highlight (20 from the sidebar's edge), as far as the icon stands from its left
    /// edge: inside an outline unequal sides show (HD-206). The actions overhang it, up to 4 before the edge.
    public static let sessionRowTrailing: CGFloat = Space.s5
    /// Inline row actions (`control.small` icon buttons) overhang the row's edge by this much.
    public static let rowActionsOverhang: CGFloat = sessionRowTrailing - projectRowTrailing
    /// Section header (§3.3, `bar.pane` high): 8 above, text at x 20, its button 12 from the edge.
    public static let sectionHeaderTop: CGFloat = Space.s2
    public static let sectionHeaderX: CGFloat = Space.s5
    public static let sectionHeaderTrailing: CGFloat = Space.s3
    /// Two-line chat row (HD-204, `card.row` 40): 4 + name 18 + words 14 + 4. Its icon stands on the first line, the subagents' triangle on the second.
    public static let chatMarkerDY: CGFloat = Space.s1 + Typography.body.lineHeight / 2 - Height.cardRow / 2
    public static let chatSecondLineDY: CGFloat = (Typography.body.lineHeight + Typography.caption.lineHeight) / 2
    /// Between two chats' cards, whatever their state, and the line round one (HD-206).
    public static let chatGap: CGFloat = Space.s1
    public static let outlineWidth: CGFloat = 1
    /// Below a chat's unfolded subagents, inside its card.
    public static let subagentRowsBottom: CGFloat = Space.s1
    /// Counts, not sizes: a project's name on a row of another tab is cut to so many characters; the open archive lists so many chats.
    public static let rowPlaceMax = 18
    public static let archiveRows = 5
    /// The least of the words after «3 субагента · » worth showing.
    public static let rowTailMin: CGFloat = 56
    /// A share of a row: less than that in view is a row out of sight.
    public static let rowNoticedMargin: CGFloat = 0.25
    /// «Ждут в других вкладках»: a count, not a size; the rest are «Ещё N».
    public static let waitingElsewhereRows = 3
    /// The same block at its lowest: its title, one chat, «Ещё N».
    public static let waitingBlockMin: CGFloat = 2 * Space.s1 + Height.barPane + Height.cardRow + chatGap + Height.rowSidebar
    /// Footer (§3.3): 44 high, icon buttons 28 at 12 from the edges, 4 apart; in the rail they stack, 8 above and below.
    public static let sidebarFooterHeight: CGFloat = 44

    /// `PopoverMenu` (spec §3.12): 256 wide (a run-action list and the cup's menu 320, a branch list 440), padding 6, items `row.list` 24;
    /// a long list scrolls past 16 items (the file row's menu, the longest, fits; HD-175).
    public static let menuWidth: CGFloat = 256
    public static let menuWidthWide: CGFloat = 320
    public static let menuWidthBranch: CGFloat = 440
    public static let menuPadding: CGFloat = 6
    public static let menuListMaxRows = 16
    /// The menu opens this far below its button (left edges aligned).
    public static let menuAnchorGap: CGFloat = Space.s1
}
