import AppKit

extension Theme {
    /// Project tabs of the window bar (design system §3.1, HD-184, HD-201).
    public enum ProjectTabs {
        /// The box under the pointer.
        public static let height: CGFloat = Height.controlRegular
        /// The selected tab goes from here down to the bar's bottom.
        public static let top: CGFloat = Space.s1
        /// A longer name is cut at the end; a tab is narrower than its name only when the bar has no room for one tab.
        public static let maxWidth: CGFloat = 200
        public static let minWidth: CGFloat = tabMinWidth
        /// Both sides of a name. The right one holds the state or «×»: names keep an even rhythm with and without a state.
        public static let side: CGFloat = Space.s6
        /// A tighter disc of «?» than elsewhere: air to the name and to the line.
        public static let halo: CGFloat = 1
        /// «Чаты» and «Серверы»: as wide as the bar's buttons.
        public static let iconWidth: CGFloat = Height.controlRegular
        /// Room of «⌄» with a number of one digit, kept without it too: a number never moves the tabs. A longer one takes from `dragGap`.
        public static let moreWidth: CGFloat = 46
        /// The box of «×» on hover.
        public static let closeBox: CGFloat = 16
        /// The status icon of «Чаты» and «Серверы» sits this far out of the corner: the icon stays recognisable under a halo.
        public static let statusOffset = CGSize(width: 6, height: 3)
        /// The lines between groups and tabs; a line between two tabs starts this far left of the second one.
        public static let lineHeight: CGFloat = Space.s4
        public static let lineOffset: CGFloat = tabGap / 2 + 1
        /// Empty bar left after «⌄» to drag the window by; with the 8 before the cup — 40.
        public static let dragGap: CGFloat = 32
        public static let insertionLine: CGFloat = 2
    }
}
