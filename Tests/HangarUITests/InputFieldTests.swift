import AppKit
import Git
import SwiftUI
import Testing
import TestSupport
import Workspace
@testable import HangarUI

/// In `Keyboard`, which runs one test at a time: SwiftUI has one focus for the app, and these windows claim to be key too.
extension ExplorerFlowTests.Keyboard {
    /// Real presses on the real views: anywhere in a field's visible box gives it the keyboard, not only on the text line.
    @MainActor @Suite struct InputFieldTests {
        final class KeyWindow: NSWindow {
            override var canBecomeKey: Bool { true }
            override var isKeyWindow: Bool { true }  // the test process is never the active app
            /// What the text view's press tracking reads: events posted to `NSApp` stop the run loop the test process lives in.
            var queued: [NSEvent] = []
            private var last: NSEvent?
            override func nextEvent(matching mask: NSEvent.EventTypeMask, until date: Date?, inMode mode: RunLoop.Mode, dequeue: Bool) -> NSEvent? {
                guard let i = queued.firstIndex(where: { mask.contains(NSEvent.EventTypeMask(type: $0.type)) }) else {
                    // Asked again after the release: the button is still up (nil would track for ever).
                    return mask.contains(.leftMouseUp) ? last : nil
                }
                last = queued[i].type == .leftMouseUp ? queued[i] : nil
                return dequeue ? queued.remove(at: i) : queued[i]
            }
            override func nextEvent(matching mask: NSEvent.EventTypeMask) -> NSEvent? {
                nextEvent(matching: mask, until: .distantFuture, inMode: .eventTracking, dequeue: true)
            }
        }

        /// Counts what the box asks of AppKit instead of doing it: no real timer events reach the test process, no menu ever opens.
        @MainActor final class Periodic {
            private(set) var log: [String] = []
            private var saved: [(Method, IMP)] = []

            init() {
                let start: @convention(block) (AnyObject, TimeInterval, TimeInterval) -> Void = { [weak self] _, _, _ in MainActor.assumeIsolated { self?.log.append("start") } }
                let stop: @convention(block) (AnyObject) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.log.append("stop") } }
                for (name, block) in [(#selector(NSEvent.startPeriodicEvents(afterDelay:withPeriod:)), start as Any), (#selector(NSEvent.stopPeriodicEvents), stop as Any)] {
                    let method = class_getClassMethod(NSEvent.self, name)!
                    saved.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
                }
            }

            func restore() { for (method, imp) in saved { method_setImplementation(method, imp) } }
        }

        /// A view in an offscreen window, pressed through the window as the mouse does it.
        @MainActor final class Stage {
            let window: KeyWindow
            let host: NSView

            init(_ view: some View) async {
                let hosting = NSHostingView(rootView: AnyView(view))
                window = KeyWindow(contentRect: NSRect(origin: NSPoint(x: -3000, y: 0), size: hosting.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                host = hosting
                window.orderBack(nil)
                hosting.layoutSubtreeIfNeeded()
                // The field and its box in place, then a moment for the focus asked for on appear.
                func laidOut(_ v: NSView, _ type: NSView.Type) -> Bool { v.subviews.contains { ($0.isKind(of: type) && !$0.bounds.isEmpty) || laidOut($0, type) } }
                _ = await waitUntil {
                    hosting.layoutSubtreeIfNeeded()
                    return laidOut(hosting, NSTextField.self) && laidOut(hosting, FieldClickView.self)
                }
                try? await Task.sleep(for: .milliseconds(100))
                hosting.layoutSubtreeIfNeeded()
            }

            /// Fields a press on the text line reaches (not a copy drawn over another field).
            var fields: [NSTextField] {
                func all(_ v: NSView) -> [NSTextField] { v.subviews.flatMap { sub in (sub as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? all(sub) } }
                return all(host).filter { f in hit(NSPoint(x: line(f).midX, y: line(f).midY))?.isDescendant(of: f) == true }
            }

            /// Every text field and click box, seen or not, and what a press on its middle reaches.
            var report: String {
                func all(_ v: NSView) -> [NSView] { v.subviews.flatMap { [$0] + all($0) } }
                func chain(_ v: NSView?) -> String { sequence(first: v) { $0?.superview }.prefix(6).map { $0.map { "\(type(of: $0))" } ?? "nil" }.joined(separator: " < ") }
                let rows = all(host).filter { $0 is NSTextField || $0 is FieldClickView }.map { v in
                    let r = v is NSTextField ? line(v as! NSTextField) : v.convert(v.bounds, to: nil)
                    return "\(type(of: v)) frame \(v.frame) line \(r) hidden \(v.isHiddenOrHasHiddenAncestor) editable \((v as? NSTextField)?.isEditable as Any) hit \(chain(hit(NSPoint(x: r.midX, y: r.midY))))"
                }
                return (["macOS \(ProcessInfo.processInfo.operatingSystemVersionString), window \(window.frame) visible \(window.isVisible) occlusion \(window.occlusionState.rawValue), "
                    + "host \(host.frame) fits \(host.fittingSize), screens \(NSScreen.screens.map(\.frame)), first responder \(chain(window.firstResponder as? NSView))"] + rows).joined(separator: "\n")
            }

            /// The text line in window points.
            func line(_ field: NSTextField) -> NSRect { field.superview!.convert(field.superview!.bounds, to: nil) }
            func hit(_ point: NSPoint) -> NSView? { host.hitTest(host.superview!.convert(point, from: nil)) }
            var editor: NSTextView? { window.firstResponder as? NSTextView }
            func typing(in field: NSTextField) -> Bool { editor?.delegate === field }

            /// Down, moves, up: the text view tracks a press in the event queue, so the rest is queued before it.
            func press(_ point: NSPoint, to end: NSPoint? = nil, ticks: Int = 0, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
                // In a run loop of its own: AppKit's tracking stops the current one, and the test process lives in the outer one.
                var sent = false
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                    MainActor.assumeIsolated { self.send(point, to: end, ticks: ticks, clicks: clicks, flags: flags) }
                    sent = true
                    CFRunLoopStop(CFRunLoopGetMain())
                }
                while !sent { CFRunLoopRunInMode(.defaultMode, 1, false) }  // something else may stop it first
            }

            private func send(_ point: NSPoint, to end: NSPoint?, ticks: Int, clicks: Int, flags: NSEvent.ModifierFlags) {
                func event(_ type: NSEvent.EventType, _ at: NSPoint, _ count: Int) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: at, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1)!
                }
                for n in 1...clicks {
                    let tick = NSEvent.otherEvent(with: .periodic, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                  subtype: 0, data1: 0, data2: 0)!  // the mouse held still
                    window.queued = (end.map { [event(.leftMouseDragged, $0, n)] } ?? []) + Array(repeating: tick, count: ticks) + [event(.leftMouseUp, end ?? point, n)]
                    window.sendEvent(event(.leftMouseDown, point, n))
                    // Not tracked (nobody took the press): delivered as usual.
                    while !window.queued.isEmpty { window.sendEvent(window.queued.removeFirst()) }
                }
            }

            func close() { window.makeFirstResponder(nil); window.close() }
        }

        struct Box: View {
            enum Kind: CaseIterable { case plain, icon, multiline, inline, counter, disabled }
            let kind: Kind
            @State var text: String
            var cleared: () -> Void = {}
            @FocusState private var focused: Bool

            var body: some View {
                Group {
                    let field = TextField("", text: $text).focused($focused)
                    switch kind {
                    case .plain: field.inputField(focused: focused)
                    case .icon: field.inputField(focused: focused, icon: .search, placeholder: text.isEmpty ? "name" : nil)
                    case .multiline:
                        TextField("", text: $text, axis: .vertical).lineLimit(4, reservesSpace: true).focused($focused)
                            .inputField(focused: focused, multiline: true, placeholder: text.isEmpty ? "task" : nil)
                    case .inline: field.modifier(InputField(focused: focused, inline: true))
                    case .counter:
                        HStack {
                            field
                            Text(verbatim: "5 found").allowsHitTesting(false)
                            Button("X", action: cleared).buttonStyle(.plain)
                        }
                        .inputField(focused: focused, icon: .search)
                    case .disabled: field.inputField(focused: focused, icon: .search).disabled(true)
                    }
                }
                .frame(width: 200)
                .padding(20)
            }
        }

        /// The visible box of `Box`, in window points.
        private func box(_ kind: Box.Kind, _ stage: Stage) -> NSRect {
            let whole = NSRect(x: 20, y: 20, width: 200, height: stage.host.frame.height - 40)
            return kind == .inline ? whole.insetBy(dx: -Theme.Input.inlinePaddingH, dy: 0) : whole
        }

        /// Corners, edge middles (on the border itself) and the middle.
        private func spots(_ r: NSRect) -> [NSPoint] {
            [r.minX + 0.5, r.midX, r.maxX - 0.5].flatMap { x in [r.minY + 0.5, r.midY, r.maxY - 0.5].map { NSPoint(x: x, y: $0) } }
        }

        @Test(arguments: [Box.Kind.plain, .icon, .multiline, .inline], ["", "hello world"])
        func aPressAnywhereInTheBoxTypes(_ kind: Box.Kind, _ text: String) async throws {
            let stage = await Stage(Box(kind: kind, text: text))
            defer { stage.close() }
            let field = try #require(stage.fields.first)
            for spot in spots(box(kind, stage)) {
                stage.window.makeFirstResponder(nil)
                stage.press(spot)
                let ok = stage.typing(in: field)  // a Bool: a failure prints its operands, and a stage is a whole view tree
                #expect(ok, "\(kind) \(spot)")
            }
            // Outside the box nothing takes it.
            stage.window.makeFirstResponder(nil)
            stage.press(NSPoint(x: 5, y: 5))
            #expect(!stage.typing(in: field))
        }

        @Test(arguments: [Box.Kind.plain, .icon, .multiline, .inline])
        func theCaretLandsNearThePress(_ kind: Box.Kind) async throws {
            let stage = await Stage(Box(kind: kind, text: "hello world"))
            defer { stage.close() }
            let r = box(kind, stage), field = try #require(stage.fields.first)
            let top = r.maxY - 2, word = stage.line(field).minX + 10
            stage.press(NSPoint(x: r.minX + 2, y: top))
            #expect(stage.editor?.selectedRange() == NSRange(location: 0, length: 0))
            stage.press(NSPoint(x: r.maxX - 2, y: top))  // typing already: the same
            #expect(stage.editor?.selectedRange() == NSRange(location: 11, length: 0))
            guard kind != .inline else { return }  // its box is as high as the line: the rest is AppKit's
            stage.press(NSPoint(x: word, y: top), clicks: 2)
            #expect(stage.editor?.selectedRange() == NSRange(location: 0, length: 5))
            stage.press(NSPoint(x: word, y: top), clicks: 3)
            #expect(stage.editor?.selectedRange() == NSRange(location: 0, length: 11))
            stage.window.makeFirstResponder(nil)
            stage.press(NSPoint(x: r.minX + 2, y: top), to: NSPoint(x: r.maxX - 2, y: top))
            #expect(stage.editor?.selectedRange() == NSRange(location: 0, length: 11))
        }

        @Test func belowTheLastLineIsTheEndOfTheText() async throws {
            let stage = await Stage(Box(kind: .multiline, text: "one\ntwo"))
            defer { stage.close() }
            let r = box(.multiline, stage)
            stage.press(NSPoint(x: r.maxX - 2, y: r.minY + 2))
            #expect(stage.editor?.selectedRange() == NSRange(location: 7, length: 0))
        }

        @Test func theCounterTypesAndTheButtonStaysAButton() async throws {
            var cleared = 0
            let stage = await Stage(Box(kind: .counter, text: "hello", cleared: { cleared += 1 }))
            defer { stage.close() }
            let r = box(.counter, stage), field = try #require(stage.fields.first)
            stage.press(NSPoint(x: stage.line(field).maxX + 20, y: r.midY))
            #expect(stage.typing(in: field))
            #expect(!(stage.hit(NSPoint(x: r.maxX - 12, y: r.midY)) is FieldClickView))
            stage.window.makeFirstResponder(nil)
            stage.press(NSPoint(x: r.maxX - 12, y: r.midY))
            #expect(await waitUntil { cleared == 1 })
            #expect(!stage.typing(in: field))
        }

        /// A rename field sits in a row that opens on a click: no press on the box may reach the row's view.
        @Test func theRowUnderTheFieldDoesNotGetThePress() async throws {
            let stage = await Stage(Box(kind: .inline, text: "hello").contentShape(Rectangle()).onTapGesture {})
            defer { stage.close() }
            let field = try #require(stage.fields.first)
            for spot in spots(box(.inline, stage)) {
                let hit = stage.hit(spot)
                let own = hit is FieldClickView || hit?.isDescendant(of: field) == true
                #expect(own, "\(spot)")
            }
            let row = stage.hit(NSPoint(x: 5, y: 5)) === stage.host
            #expect(row)
        }

        @Test func aDisabledFieldTakesNothing() async {
            let stage = await Stage(Box(kind: .disabled, text: "hello"))
            defer { stage.close() }
            for spot in spots(box(.disabled, stage)) {
                #expect(!(stage.hit(spot) is FieldClickView))
                stage.press(spot)
                #expect(stage.editor == nil)
            }
        }

        /// The first click in an inactive window: what the field itself answers.
        @Test func firstClickIsTheFieldsOwn() async throws {
            let stage = await Stage(Box(kind: .plain, text: "hello"))
            defer { stage.close() }
            let r = box(.plain, stage), field = try #require(stage.fields.first)
            func answer(_ p: NSPoint) -> Bool? {
                let e = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: stage.window.windowNumber,
                                           context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
                return stage.hit(p)?.acceptsFirstMouse(for: e)
            }
            #expect(stage.hit(NSPoint(x: r.midX, y: r.midY))?.isDescendant(of: field) == true)
            #expect(answer(NSPoint(x: r.midX, y: r.maxY - 2)) == answer(NSPoint(x: r.midX, y: r.midY)))
            #expect(stage.hit(NSPoint(x: r.midX, y: r.maxY - 2))?.mouseDownCanMoveWindow == false)
        }

        // MARK: What a press on the text line does too

        /// AppKit asks the view for this on a right click and on Ctrl-click alike. Never sent as an event: a real menu would open.
        @Test func theMenuIsTheFieldsAndKeepsTheSelection() async throws {
            let stage = await Stage(Box(kind: .icon, text: "hello world"))
            defer { stage.close() }
            let r = box(.icon, stage), field = try #require(stage.fields.first)
            func menu(_ x: CGFloat, _ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags) throws -> NSMenu? {
                let p = NSPoint(x: x, y: r.maxY - 2), area = try #require(stage.hit(p) as? FieldClickView)
                return area.menu(for: try #require(NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: 0, windowNumber: stage.window.windowNumber,
                                                                      context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
            for (type, flags) in [(NSEvent.EventType.rightMouseDown, NSEvent.ModifierFlags()), (.leftMouseDown, .control)] {
                stage.window.makeFirstResponder(nil)
                let unfocused = try menu(r.minX + 2, type, flags)
                #expect(unfocused?.items.contains { $0.action == #selector(NSText.paste(_:)) } == true)
                #expect(stage.typing(in: field))
                let editor = try #require(stage.editor)
                #expect(editor.selectedRange() == NSRange(location: 0, length: 0))  // not all of it
                for kept in [NSRange(location: 6, length: 5), NSRange(location: 2, length: 2)] {
                    for x in [r.minX + 2, r.maxX - 2] {
                        editor.setSelectedRange(kept)
                        let shown = try menu(x, type, flags)
                        #expect(shown?.items.contains { $0.action == #selector(NSText.copy(_:)) } == true)
                        #expect(editor.selectedRange() == kept)
                    }
                }
            }
        }

        @Test func shiftClickMovesTheNearerEnd() async throws {
            let stage = await Stage(Box(kind: .plain, text: "hello world"))
            defer { stage.close() }
            let r = box(.plain, stage), field = try #require(stage.fields.first), top = r.maxY - 2
            stage.press(NSPoint(x: r.minX + 2, y: top))
            let editor = try #require(stage.editor)
            func x(_ i: Int) -> CGFloat {
                stage.window.convertPoint(fromScreen: editor.firstRect(forCharacterRange: NSRange(location: i, length: 0), actualRange: nil).origin).x
            }
            func after(_ from: NSRange, _ point: NSPoint) -> NSRange {
                editor.setSelectedRange(from)
                stage.press(point, flags: .shift)
                return editor.selectedRange()
            }
            let middle = NSRange(location: 2, length: 7)
            #expect(after(middle, NSPoint(x: x(7), y: top)) == NSRange(location: 2, length: 5))  // shrinks from the end
            #expect(after(middle, NSPoint(x: x(4), y: top)) == NSRange(location: 4, length: 5))  // and from the start
            #expect(after(middle, NSPoint(x: r.maxX - 2, y: top)) == NSRange(location: 2, length: 9))
            #expect(after(middle, NSPoint(x: r.minX + 2, y: top)) == NSRange(location: 0, length: 9))
            #expect(after(NSRange(location: 4, length: 0), NSPoint(x: r.maxX - 2, y: top)) == NSRange(location: 4, length: 7))
            // Not typing yet: a plain click, not everything.
            stage.window.makeFirstResponder(nil)
            stage.press(NSPoint(x: r.maxX - 2, y: top), flags: .shift)
            #expect(stage.typing(in: field))
            #expect(stage.editor?.selectedRange() == NSRange(location: 11, length: 0))
        }

        /// Held still past the edge, a drag goes on scrolling and selecting; the timer lives only as long as the drag.
        @Test func aDragHeldPastTheEdgeScrolls() async throws {
            let stage = await Stage(Box(kind: .plain, text: String(repeating: "word ", count: 60)))
            defer { stage.close() }
            let r = box(.plain, stage), top = r.maxY - 2, periodic = Periodic()
            defer { periodic.restore() }
            func selected(_ ticks: Int) -> Int {
                stage.press(NSPoint(x: r.minX + 2, y: top))  // the caret at the visible start
                stage.editor?.setSelectedRange(NSRange(location: 0, length: 0))
                stage.editor?.scrollRangeToVisible(NSRange(location: 0, length: 0))
                stage.press(NSPoint(x: r.minX + 2, y: top), to: NSPoint(x: r.maxX + 30, y: top), ticks: ticks)
                return stage.editor?.selectedRange().length ?? 0
            }
            let still = selected(0), held = selected(20)
            #expect(held > still + 5, "\(still) \(held)")
            #expect(periodic.log == Array(repeating: ["start", "stop"], count: 4).flatMap { $0 })
        }

        /// A composition the input method keeps is left alone, as by a click on the text line: only the input method may end it.
        @Test func aCompositionIsTheInputMethods() async throws {
            let stage = await Stage(Box(kind: .plain, text: "hello"))
            defer { stage.close() }
            let r = box(.plain, stage), field = try #require(stage.fields.first), line = stage.line(field)
            func typed(_ point: NSPoint) throws -> [String] {
                stage.window.makeFirstResponder(nil)
                stage.press(NSPoint(x: r.maxX - 2, y: line.midY))
                let editor = try #require(stage.editor), none = NSRange(location: NSNotFound, length: 0)
                editor.insertText("hello", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: none)
                stage.press(point)
                var seen = [editor.string, "\(editor.markedRange()) \(editor.selectedRange())"]
                editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)  // the input method goes on
                seen.append(editor.string)
                editor.insertText("X", replacementRange: none)
                return seen + [editor.string]
            }
            for x in [r.minX + 9, r.maxX - 9] {
                let onLine = try typed(NSPoint(x: x, y: line.midY)), onBox = try typed(NSPoint(x: x, y: r.maxY - 2))
                #expect(onBox == onLine)
                #expect(onBox.last == "helloX")
            }
        }

        /// The caret is nearer to the gap after «hello», the letter under the pointer is still its «o».
        @Test func aDoubleClickTakesTheLetterUnderThePointer() async throws {
            let stage = await Stage(Box(kind: .plain, text: "hello world"))
            defer { stage.close() }
            let r = box(.plain, stage)
            stage.press(NSPoint(x: r.minX + 2, y: r.maxY - 2))
            let editor = try #require(stage.editor)
            let gap = stage.window.convertPoint(fromScreen: editor.firstRect(forCharacterRange: NSRange(location: 5, length: 0), actualRange: nil).origin).x
            stage.press(NSPoint(x: gap - 1, y: r.maxY - 2), clicks: 2)
            #expect(editor.selectedRange() == NSRange(location: 0, length: 5))
            stage.press(NSPoint(x: gap + 1, y: r.maxY - 2), clicks: 2)
            #expect(editor.selectedRange() == NSRange(location: 5, length: 1))
        }

        /// A second press moves the caret only: ending and starting the editing would commit a rename or lose the undo.
        @Test func aPressWhileTypingKeepsTheEditing() async throws {
            let stage = await Stage(Box(kind: .plain, text: "hello"))
            defer { stage.close() }
            let r = box(.plain, stage)
            stage.press(NSPoint(x: r.maxX - 2, y: r.maxY - 2))
            let editor = try #require(stage.editor)
            var ended = 0
            let token = NotificationCenter.default.addObserver(forName: NSText.didEndEditingNotification, object: editor, queue: nil) { _ in MainActor.assumeIsolated { ended += 1 } }
            defer { NotificationCenter.default.removeObserver(token) }
            editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
            stage.press(NSPoint(x: r.minX + 2, y: r.maxY - 2))
            #expect(ended == 0 && stage.editor === editor && editor.string == "hello!")
            #expect(editor.selectedRange() == NSRange(location: 0, length: 0))
        }

        /// The box alone over a plain AppKit field: what SwiftUI never hands it.
        @Test func aFieldThatTakesNoTextTakesNoPress() throws {
            let window = KeyWindow(contentRect: NSRect(x: -3000, y: 0, width: 200, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let area = CursorRects(frame: NSRect(x: 0, y: 0, width: 200, height: 60)), host = NSView(frame: NSRect(x: 20, y: 20, width: 160, height: 20))
            let field = NSTextField(string: "hello")
            field.frame = host.bounds
            host.addSubview(field)
            window.contentView!.addSubview(area)
            window.contentView!.addSubview(host)
            func press(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 5, y: 5), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            #expect(area.acceptsFirstMouse(for: try press(.leftMouseDown)) == field.acceptsFirstMouse(for: nil))
            field.isEditable = false
            #expect(!area.acceptsFirstMouse(for: try press(.leftMouseDown)))
            #expect(area.menu(for: try press(.rightMouseDown)) == nil)
            area.mouseDown(with: try press(.leftMouseDown))
            #expect(field.currentEditor() == nil)

            let point = area.superview!.convert(NSPoint(x: 5, y: 5), from: nil)
            #expect(area.hitTest(point) === area)
            area.enabled = false
            #expect(area.hitTest(point) == nil)

            // macOS 14, where SwiftUI has no pointer style: the box's own cursor rect, none while disabled.
            for (own, enabled, count) in [(true, true, 1), (true, false, 0), (false, true, 0)] {
                (area.ownsCursor, area.enabled, area.rects) = (own, enabled, [])
                area.resetCursorRects()
                #expect(area.rects == Array(repeating: area.bounds, count: count))
            }
        }

        private final class CursorRects: FieldClickView {
            var rects: [NSRect] = []
            override func addCursorRect(_ rect: NSRect, cursor: NSCursor) { if cursor == .iBeam { rects.append(rect) } }
        }

        /// The counter only shows once the commits are read.
        @Test func theGitCounterIsPartOfTheField() async throws {
            let repo = try await TempRepo.offMain()
            defer { repo.cleanup() }
            let model = GitPanelModel(textDebounce: .zero)
            model.show(taskId: UUID(), root: repo.repo, git: { Git(repo: $0) }, remote: false)
            model.tabShown = true
            model.setOnScreen(true)
            model.query.text = "zzz"
            #expect(await waitUntil { model.loaded && model.loadTask == nil })
            let stage = await Stage(GitSearchField(model: model).frame(width: 300).padding(10))
            defer { stage.close() }
            let field = try #require(stage.fields.first), line = stage.line(field)
            let counter = NSPoint(x: line.maxX + Theme.Input.iconGap + 3, y: line.midY)  // «0»: a digit wide
            let onCounter = stage.hit(counter) is FieldClickView
            #expect(onCounter)
            stage.press(counter)
            let ok = stage.typing(in: field)
            #expect(ok)
        }

        // MARK: The app's own views

        /// Above, below and (in a box with side padding) left of every text line.
        private func check(_ name: String, fields count: Int, side: Bool = true, _ view: some View) async {
            let stage = await Stage(view)
            defer { stage.close() }
            // The project settings ask git first.
            _ = await waitUntil { stage.host.layoutSubtreeIfNeeded(); return stage.fields.count == count }
            let fields = stage.fields
            #expect(fields.count == count, "\(name): \(fields.count == count ? "" : stage.report)")
            for field in fields {
                let l = stage.line(field)
                var spots = [NSPoint(x: l.midX, y: l.maxY + 4), NSPoint(x: l.midX, y: l.minY - 4)]
                if side { spots.append(NSPoint(x: l.minX - 5, y: l.midY)) }
                for spot in spots {
                    stage.window.makeFirstResponder(nil)
                    stage.press(spot)
                    let ok = stage.typing(in: field)
                    #expect(ok, "\(name) \(field.stringValue) \(spot) in \(l)")
                }
            }
        }

        @Test func everyFieldOfTheRealViews() async throws {
            let repo = try await TempRepo.offMain()
            defer { repo.cleanup() }
            let dir = URL(fileURLWithPath: repo.root + "/state")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var s = WorkspaceState()
            let id = s.addProject(name: "app", path: repo.repo)
            _ = s.addTask(projectId: id, name: "a")
            let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("c.toml"))
            let project = try #require(app.project(id))

            await check("connect host", fields: 1, ConnectHostSheet(configHosts: [], onConnect: { _ in }, onCancel: {}))
            await check("subchat", fields: 1, SubSessionSheet(parentName: "a", canWorktree: false, agent: .claude, onStart: { _, _, _ in }, onCancel: {}))
            await check("shortcuts", fields: 1, ShortcutsSheet(onClose: {}))
            await check("terminal find", fields: 1, side: false, TerminalFindBar(model: TerminalFind()).frame(width: 400, height: Theme.Height.barPane))
            let git = GitPanelModel()
            git.query.text = "fix"
            await check("git search", fields: 1, GitSearchField(model: git).frame(width: 300).padding(10))
            await check("palette", fields: 1, side: false, PaletteView(app: app, model: PaletteModel(tasks: [], files: [], commands: [], query: ""), choose: { _ in }, close: {}))
            await check("project settings", fields: 5, ProjectSettingsSheet(project: project, git: app.git(for: project), runner: app.runner(for: project), known: .ready,
                                                                           onSave: { _, _, _, _, _ in }, onCancel: {}).frame(height: 1400))
            let menu = PopoverMenuContent(search: .init(placeholder: "branch"), entries: { _ in [] })
            await check("menu search", fields: 1, PopoverMenuView(content: menu, state: PopoverMenuState(), panel: nil))
            let task = app.state.tasks[0].id
            app.renaming = .task(task)
            let rename = await Stage(RenameField(app: app, target: .task(task)).frame(width: 160).padding(10))
            defer { rename.close() }
            let field = try #require(rename.fields.first), left = NSPoint(x: rename.line(field).minX - 3, y: rename.line(field).midY)
            rename.press(left)
            #expect(rename.typing(in: field) && rename.editor?.selectedRange() == NSRange(location: 0, length: 0))
            #expect(app.renaming == .task(task))  // the press didn't end the renaming
            let cross = NSPoint(x: rename.host.frame.width - 10 - Theme.tabCloseInset - Theme.Icon.inline / 2, y: left.y)
            let onCross = rename.hit(cross) is FieldClickView
            #expect(!onCross)
        }
    }
}
