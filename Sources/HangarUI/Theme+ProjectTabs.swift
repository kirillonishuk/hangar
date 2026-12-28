import AppKit

extension Theme {
    /// Project tabs of the window bar (design system §3.1, HD-184).
    public enum ProjectTabs {
        public static let height: CGFloat = Height.controlRegular
        /// A longer name is cut at the end; a tab is narrower than its name only when the bar has no room for one tab.
        public static let maxWidth: CGFloat = 200
        public static let minWidth: CGFloat = tabMinWidth
        /// «Чаты» and «Серверы»: the icon with 8 on both sides and 4 more for its status.
        public static let iconWidth: CGFloat = Icon.toolbar + 2 * Space.s2 + Space.s1
        /// «⌄» keeps this width with and without its number, so a number never moves the tabs.
        public static let moreWidth: CGFloat = 56
        /// The box of «×» on hover.
        public static let closeBox: CGFloat = 16
        /// The status icon sits this far out of the folder's corner: with its halo it ends before the name.
        public static let statusOffset: CGFloat = 3
        /// Further out on «Чаты» and «Серверы»: their icon is all that names the tab.
        public static let iconStatusOffset: CGFloat = 6
        /// Empty bar left after «+» to drag the window by.
        public static let dragGap: CGFloat = 40
        public static let insertionLine: CGFloat = 2
    }
}
