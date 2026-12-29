import AppKit
import AVFoundation
import SwiftUI
import Testing
import TestSupport
@testable import HangarUI

@MainActor @Suite struct TimerProbe {
    @Test func timers() async throws {
        let w = OpenWindow(showing: NSView()); defer { w.close() }
        func run(_ n: String) async {
            let t = ContinuousClock.now
            for _ in 0..<100 { try? await Task.sleep(for: .milliseconds(20)) }
            print("PROBE timer \(n)", (ContinuousClock.now - t) / 100)
        }
        await run("plain")
        let a = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "probe")
        await run("activity")
        ProcessInfo.processInfo.endActivity(a)
        await run("ended")
        await onThread { let t = ContinuousClock.now; for _ in 0..<100 { usleep(20_000) }; print("PROBE timer usleep", (ContinuousClock.now - t) / 100) }
    }
}

extension ExplorerFlowTests.Keyboard {
    @MainActor @Suite struct MenuFieldProbe {
        typealias Stage = InputFieldTests.Stage

        struct Variant: View {
            var native = true, input = true, icon = true, shapes = 4
            var ringTakesClicks = true, dark = true, focused = true
            @State var text = ""
            var body: some View {
                let shape = RoundedRectangle(cornerRadius: Theme.Radius.popover)
                let base = AnyView(VStack(spacing: 0) { field }.padding(Theme.menuPadding).frame(width: Theme.menuWidth))
                let filled = shapes > 0 ? AnyView(base.background(shape.fill(Theme.ui.bg2))) : base
                let ring = shapes > 1 ? AnyView(filled.overlay(shape.strokeBorder(Theme.ui.line2, lineWidth: 1).allowsHitTesting(ringTakesClicks))) : filled
                let cut = shapes > 2 ? AnyView(ring.clipShape(shape)) : ring
                dark ? AnyView(cut.environment(\.colorScheme, .dark)) : cut
            }
            @ViewBuilder private var field: some View {
                let inner = native
                    ? AnyView(PickerSearchField(text: $text, placeholder: "branch", onMove: { _ in }, onSubmit: {}, onCancel: {}))
                    : AnyView(TextField("", text: $text))
                if input { inner.inputField(focused: focused, icon: icon ? .search : nil) } else { inner.fieldClickArea() }
            }
        }

        private func all(_ v: NSView) -> [NSView] { v.subviews.flatMap { [$0] + all($0) } }
        private func chain(_ v: NSView?) -> String { sequence(first: v) { $0?.superview }.prefix(5).map { $0.map { "\(type(of: $0))" } ?? "nil" }.joined(separator: "<").prefix(260).description }

        private func look(_ name: String, _ stage: Stage) async {
            for (when, ms) in [("0", 0), ("300ms", 300), ("1.5s", 1200)] {
                if ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
                for layout in [false, true] {
                    if layout { stage.host.layoutSubtreeIfNeeded() }
                    print("PROBE \(name) @\(when) layout \(layout): fields \(stage.fields.count)")
                }
            }
            guard let f = all(stage.host).compactMap({ $0 as? NSTextField }).first else { print("PROBE \(name) NO TEXT FIELD; \(stage.report)"); return }
            let l = stage.line(f)
            if stage.fields.isEmpty { print("PROBE \(name) REPORT \(stage.report)") }
            print("PROBE \(name) line \(l) hits", [0.02, 0.25, 0.5, 0.75, 0.98].map { x in chain(stage.hit(NSPoint(x: l.minX + l.width * x, y: l.midY))) })
            print("PROBE \(name) hits by height", [0.05, 0.3, 0.7, 0.95].map { y in chain(stage.hit(NSPoint(x: l.midX, y: l.minY + l.height * y))) })
            for (n, p) in [("line", NSPoint(x: l.midX, y: l.midY)), ("above", NSPoint(x: l.midX, y: l.maxY + 4)), ("left", NSPoint(x: l.minX - 5, y: l.midY))] {
                stage.window.makeFirstResponder(nil)
                let before = chain(stage.hit(p))
                stage.press(p)
                print("PROBE \(name) press \(n): typing \(stage.typing(in: f)), hit unfocused \(before)")
            }
        }

        @Test func variants() async throws {
            func go(_ n: String, _ v: some View) async { let s = await Stage(v); await look(n, s); s.close() }
            let menu = PopoverMenuContent(search: .init(placeholder: "branch"), entries: { _ in [] })
            await go("MENU", PopoverMenuView(content: menu, state: PopoverMenuState(), panel: nil))
            let filled = PopoverMenuState(), list = PopoverMenuContent(search: .init(placeholder: "branch"), entries: { _ in (0..<5).map { .item(PopoverMenuItem(title: "row \($0)", action: {})) } })
            filled.refresh(list)
            await go("MENU5", PopoverMenuView(content: list, state: filled, panel: nil))
            await go("full", Variant(shapes: 3))
            await go("swiftui-full", Variant(native: false, shapes: 3))
            await go("ring-passes", Variant(shapes: 3, ringTakesClicks: false))
            await go("no-clip", Variant(shapes: 2))
            await go("no-ring", Variant(shapes: 1))
            await go("bare-dark", Variant(shapes: 0))
            await go("bare", Variant(shapes: 0, dark: false))
            await go("no-dark", Variant(shapes: 3, dark: false))
            await go("no-icon", Variant(icon: false, shapes: 3))
            await go("no-input", Variant(input: false, shapes: 3))
            await go("unfocused-look", Variant(shapes: 3, focused: false))
        }

        /// The panel the app opens.
        @Test func panel() async throws {
            for n in [0, 5] {
                let p = PopoverMenuPanel(content: PopoverMenuContent(search: .init(placeholder: "branch"), entries: { _ in (0..<n).map { .item(PopoverMenuItem(title: "row \($0)", action: {})) } }))
                let host = p.contentView!, size = host.fittingSize
                p.hidesOnDeactivate = false
                p.setFrame(NSRect(origin: NSPoint(x: 200, y: 200), size: size), display: false)
                p.orderFrontRegardless()
                for ms in [0, 200, 1500] {
                    try await Task.sleep(for: .milliseconds(ms))
                    host.layoutSubtreeIfNeeded()
                    let f = try #require(all(host).compactMap { $0 as? NSTextField }.first), l = f.superview!.convert(f.superview!.bounds, to: nil)
                    print("PROBE PANEL\(n) @\(ms): \(p.frame) visible \(p.isVisible) key \(p.isKeyWindow) line \(l) hit", chain(host.hitTest(host.superview!.convert(NSPoint(x: l.midX, y: l.midY), from: nil))), "first", chain(p.firstResponder as? NSView))
                }
                p.close()
            }
        }
    }
}
