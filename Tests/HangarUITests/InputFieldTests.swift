import AppKit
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

            /// The text line in window points.
            func line(_ field: NSTextField) -> NSRect { field.superview!.convert(field.superview!.bounds, to: nil) }
            func hit(_ point: NSPoint) -> NSView? { host.hitTest(host.superview!.convert(point, from: nil)) }
            var editor: NSTextView? { window.firstResponder as? NSTextView }
            func typing(in field: NSTextField) -> Bool { editor?.delegate === field }

            /// Down, moves, up: the text view tracks a press in the event queue, so the rest is queued before it.
            func press(_ point: NSPoint, to end: NSPoint? = nil, clicks: Int = 1) {
                // In a run loop of its own: AppKit's tracking stops the current one, and the test process lives in the outer one.
                var sent = false
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                    MainActor.assumeIsolated { self.send(point, to: end, clicks: clicks) }
                    sent = true
                    CFRunLoopStop(CFRunLoopGetMain())
                }
                while !sent { CFRunLoopRunInMode(.defaultMode, 1, false) }  // something else may stop it first
            }

            private func send(_ point: NSPoint, to end: NSPoint?, clicks: Int) {
                func event(_ type: NSEvent.EventType, _ at: NSPoint, _ count: Int) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1)!
                }
                for n in 1...clicks {
                    window.queued = (end.map { [event(.leftMouseDragged, $0, n)] } ?? []) + [event(.leftMouseUp, end ?? point, n)]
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

        // MARK: The app's own views

        /// Above, below and (in a box with side padding) left of every text line.
        private func check(_ name: String, fields count: Int, side: Bool = true, _ view: some View) async {
            let stage = await Stage(view)
            defer { stage.close() }
            _ = await waitUntil { stage.fields.count == count }  // the project settings ask git first
            let fields = stage.fields
            #expect(fields.count == count, "\(name)")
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
