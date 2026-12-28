import AppKit
@testable import HangarUI

/// A window off the screen that counts as seen. WebKit takes a page for hidden in an occluded window (any one off the
/// screen) or in none: 30 s after the load began its process goes to background priority, and on a busy machine the page
/// then never finishes loading. Every test that waits for a page to load shows it in one of these.
class OpenWindow: HangarWindow {
    override var occlusionState: NSWindow.OcclusionState { .visible }

    init(width: CGFloat, height: CGFloat) {
        super.init(contentRect: NSRect(x: -3000, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false  // ARC owns it; the default releases it twice on close
    }

    /// `view` alone in it, shown.
    convenience init(showing view: NSView) {
        self.init(width: 600, height: 400)
        view.frame = contentView!.bounds
        contentView!.addSubview(view)
        orderBack(nil)
    }
}
