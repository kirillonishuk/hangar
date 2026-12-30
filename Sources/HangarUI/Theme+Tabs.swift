import AppKit
import SwiftUI

/// Task-area tokens added by the polish pass (tabs, toast, terminal gutter); Theme.swift holds the rest.
extension Theme {
    /// Ghostty `window-padding-x/y`: terminal text starts at the status line's and pane header's 12 pt gutter.
    public static let terminalPaddingX = 12
    public static let terminalPaddingY = 6

    /// Toast (§3.15): shown 5 s; level-1 shadow `0 8 24 .4` (SwiftUI's radius is half the CSS blur).
    public static let toastDuration: TimeInterval = 5
    /// A drag held over a closed folder of the tree opens it (HD-175).
    public static let dropOpensFolderDelay: TimeInterval = 0.5
    public static let toastShadow = (opacity: 0.4, radius: CGFloat(12), y: CGFloat(8))
    /// 16 above the chat area's bottom: the hosting view's margin for the shadow is counted in.
    public static let toastBottom: CGFloat = Space.s4 - toastShadow.radius
    /// The strip of rows that stay (HD-192): 8 above and under them, the rest of the shadow's room goes over the edges.
    public static let toastStripOverlap: CGFloat = toastShadow.radius - Space.s2

    /// The branch button right of the tabs (HD-203): its name up to this; crowded tabs cut it to `branchNameShort` (a
    /// ticket number and a word); under the least only the icon is left: fewer letters lose the number.
    public static let branchNameMax: CGFloat = tabMaxWidth
    public static let branchNameShort: CGFloat = 112
    public static let branchNameMin: CGFloat = 72
    /// The chat's name before the tabs while the sidebar is a rail: up to this; the least it is cut to.
    public static let chatNameMax: CGFloat = 200
    public static let chatNameMin: CGFloat = 64
    /// The strip is never narrower than one tab with its controls and the paddings around them.
    public static let tabStripMin: CGFloat = tabTitleLeading + tabMinWidth + 2 * (tabGap + Height.controlRegular) + tabTitleTrailing

    /// Tab `×`: its hover box reaches this far around the 12 pt icon (into the tab's padding), corner radius.
    public static let tabCloseInset: CGFloat = Space.s1
    public static let tabCloseRadius: CGFloat = Radius.control
    /// Tab widths (HD-069, HD-203): as wide as the name, up to `tabMaxWidth`; a crowded bar shrinks tabs to `tabMinWidth`
    /// (icon, a few letters, `×`), the active one to `tabActiveMin`, then scrolls.
    public static let tabMinWidth: CGFloat = 110
    public static let tabActiveMin: CGFloat = 200
    public static let tabMaxWidth: CGFloat = 400
    /// A scrolled-to tab stops this far from the bar's edge (an overflowing bar draws only whole tabs).
    public static let tabRevealMargin: CGFloat = 24
    /// A mouse wheel notch (line) scrolls the bar this far.
    public static let tabWheelLine: CGFloat = 16
    /// While dragging a tab this close to the bar's edge, each move scrolls the bar by `tabDragScrollStep`.
    public static let tabDragScrollEdge: CGFloat = 32
    public static let tabDragScrollStep: CGFloat = 12
    /// Reorder: the slot the neighbours open for the dragged tab — `accent` outline over an `accent` tint.
    public static let tabDropSlotLineWidth: CGFloat = 2
}
