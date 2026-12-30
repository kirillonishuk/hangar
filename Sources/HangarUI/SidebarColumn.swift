import SwiftUI

/// The sidebar from top to bottom (HD-204), four views: the scrolling list, «Новый чат», «Ждут в других вкладках», the rest.
/// While there is room «Новый чат» follows the last chat; in a long list it stays in sight and the list scrolls above it. The
/// block of waiting ones first gives up its rows.
struct SidebarColumn: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        func ideal(_ i: Int) -> CGFloat { subviews[i].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height }
        let add = ideal(1), rest = ideal(3)
        let h = Self.heights(total: bounds.height, list: ideal(0), add: add, rest: rest) {
            subviews[2].sizeThatFits(ProposedViewSize(width: bounds.width, height: $0)).height
        }
        func put(_ i: Int, _ y: CGFloat, _ height: CGFloat) {
            subviews[i].place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
        }
        put(0, bounds.minY, h.list)
        put(1, bounds.minY + h.list, add)
        put(2, bounds.maxY - rest - h.waiting, h.waiting)
        put(3, bounds.maxY - rest, rest)
    }

    /// `waiting`: the block's height when offered so much.
    static func heights(total: CGFloat, list: CGFloat, add: CGFloat, rest: CGFloat, waiting: (CGFloat) -> CGFloat) -> (list: CGFloat, waiting: CGFloat) {
        let block = waiting(max(total - list - add - rest, 0))
        return (min(list, max(total - add - rest - block, 0)), block)
    }
}
