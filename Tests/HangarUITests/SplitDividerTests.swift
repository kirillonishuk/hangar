import AppKit
import Testing
@testable import HangarUI

@MainActor @Suite struct SplitDividerTests {
    /// AppKit keeps the colour of a split controller's divider: a theme switch has to make it ask again, panes stay put.
    @Test func dividersTakeTheNewTheme() async throws {
        let controller = NSSplitViewController(), split = Colored(frame: .zero)
        split.isVertical = true
        split.dividerStyle = .thin
        controller.splitView = split
        for _ in 0..<2 {
            let pane = NSViewController()
            pane.view = NSView()
            controller.addSplitViewItem(NSSplitViewItem(viewController: pane))
        }
        let window = OpenWindow(showing: controller.view)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        split.setPosition(80, ofDividerAt: 0)
        /// The divider is a private subview; its layer carries the colour.
        func drawn() async throws -> CGColor? {
            split.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let divider = try #require(split.subviews.first { !split.arrangedSubviews.contains($0) }?.layer)
            return ([divider] + (divider.sublayers ?? [])).compactMap(\.backgroundColor).first
        }
        /// Core Animation takes the colour over when it gets to it; a loaded machine needs longer.
        func becomes(_ color: NSColor) async throws {
            var polls = 0
            while try await drawn() != color.cgColor, polls < 100 { polls += 1 }
            #expect(try await drawn() == color.cgColor)
        }
        let widths = split.arrangedSubviews.map(\.frame.width)
        try await becomes(.red)
        split.color = .green
        split.subviews.forEach { $0.needsDisplay = true }
        split.needsDisplay = true
        #expect(try await drawn() == NSColor.red.cgColor)  // a redraw is not enough; once this fails, `recolorDividers` can go
        NotificationCenter.default.post(name: .hangarThemeDidChange, object: nil)
        try await becomes(.green)
        #expect(split.dividerStyle == .thin && split.arrangedSubviews.map(\.frame.width) == widths)
    }

    private final class Colored: HangarSplitView {
        var color = NSColor.red
        override var dividerColor: NSColor { color }
    }
}
