import SwiftUI

/// The sidebar from top to bottom (HD-204), four views: the scrolling list, «Новый чат», «Ждут в других вкладках», the rest.
/// While there is room «Новый чат» follows the last chat; in a long list it stays in sight and the list scrolls above it. The
/// block of waiting ones first gives up its rows, in a low window the open archive too.
struct SidebarColumn: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        func height(_ i: Int, _ room: CGFloat?) -> CGFloat { subviews[i].sizeThatFits(ProposedViewSize(width: bounds.width, height: room)).height }
        let add = height(1, nil)
        let h = Self.heights(total: bounds.height, list: height(0, nil), add: add, waiting: { height(2, $0) }, rest: { height(3, $0) })
        func put(_ i: Int, _ y: CGFloat, _ height: CGFloat) {
            subviews[i].place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
        }
        put(0, bounds.minY, h.list)
        put(1, bounds.minY + h.list, add)
        put(2, bounds.maxY - h.rest - h.waiting, h.waiting)
        put(3, bounds.maxY - h.rest, h.rest)
    }

    /// `waiting`, `rest`: how high the block and what is under it get when offered so much. The open archive gives up its rows
    /// before a chat of the list, «Новый чат» and one waiting chat have no place. That chat's place is kept while nobody waits too:
    /// else the archive would drop by a whole step as the block comes, the list grow and show the very row the block is there for.
    static func heights(total: CGFloat, list: CGFloat, add: CGFloat, waiting: (CGFloat) -> CGFloat, rest: (CGFloat) -> CGFloat)
        -> (list: CGFloat, waiting: CGFloat, rest: CGFloat) {
        let rest = rest(max(total - add - min(list, Theme.Height.cardRow) - Theme.waitingBlockMin, 0))
        let block = waiting(max(total - list - add - rest, 0))
        return (min(list, max(total - add - rest - block, 0)), block, rest)
    }
}
