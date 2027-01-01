import AppKit
import SwiftUI

/// Tells when the pointer comes over the view's place and leaves it. `.onHover` may keep silent when the window is miniaturised, zoomed
/// or resized, or Hangar is deactivated under the pointer: here each of them ends the stay, and a new one begins only if the pointer is there.
struct PointerWatch: NSViewRepresentable {
    let onPointer: (Bool) -> Void

    final class WatchView: NSView {
        var onPointer: (Bool) -> Void = { _ in }
        /// The pointer in the window and whether Hangar is active; tests set their own.
        var pointer: (NSWindow) -> NSPoint = { $0.mouseLocationOutsideOfEventStream }
        var isActive: () -> Bool = { NSApp.isActive }
        /// No other window lies over the pointer's spot.
        var isOnTop: (NSWindow) -> Bool = { NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == $0.windowNumber }

        override init(frame: NSRect) {
            super.init(frame: frame)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { onPointer(true) }
        override func mouseExited(with event: NSEvent) { onPointer(false) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(self, selector: #selector(left), name: NSWindow.didMiniaturizeNotification, object: window)
            center.addObserver(self, selector: #selector(left), name: NSApplication.didResignActiveNotification, object: nil)
            // A zoom is a resize too.
            for name in [NSWindow.didResizeNotification, NSWindow.didDeminiaturizeNotification] {
                center.addObserver(self, selector: #selector(again), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(again), name: NSApplication.didBecomeActiveNotification, object: nil)
        }

        @objc private func left() { onPointer(false) }

        @objc private func again() {
            onPointer(false)
            guard let window, isActive(), !window.isMiniaturized, bounds.contains(convert(pointer(window), from: nil)), isOnTop(window) else { return }
            onPointer(true)
        }
    }

    func makeNSView(context: Context) -> WatchView { WatchView() }
    func updateNSView(_ view: WatchView, context: Context) { view.onPointer = onPointer }
}
