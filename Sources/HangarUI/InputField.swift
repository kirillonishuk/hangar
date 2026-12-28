import AppKit
import SwiftUI

/// The one text-input look (DESIGN.md «Поля ввода»): every TextField / search field / inline rename goes through it.
extension Theme {
    public enum Input {
        public static let height: CGFloat = Theme.Height.controlRegular
        public static let paddingH: CGFloat = Theme.Space.s2
        /// Multi-line field: its first line sits where a single-line field's text does.
        public static let paddingV: CGFloat = (Theme.Height.controlRegular - Theme.Typography.body.lineHeight) / 2
        public static let radius: CGFloat = Theme.Radius.control
        public static let border: CGFloat = 1
        public static let focusRing: CGFloat = Theme.Control.ringWidth
        /// Search glyph before the text, and the gap after it.
        public static let iconSize: CGFloat = Theme.Icon.row
        public static let iconGap: CGFloat = Theme.Space.iconGap
        /// Inline rename: the box grows this far around the label it replaces (no jump on F2).
        public static let inlinePaddingH: CGFloat = Theme.Space.s1

        public static func font(mono: Bool = false) -> Font { (mono ? Theme.Typography.mono : Theme.Typography.body).font() }
        public static func nsFont(mono: Bool = false) -> NSFont { (mono ? Theme.Typography.mono : Theme.Typography.body).nsFont() }
    }
}

extension Theme.ui {
    static var inputBackground: Color { field }
    static var inputText: Color { text0 }
    static var inputPlaceholder: Color { text3 }
    static var inputBorder: Color { line2 }
    static var inputFocus: Color { accent }
    static var inputError: Color { failed }
}

/// The text field (spec §3.11): `field` fill, 1 pt `line2` edge, radius 6, height 28, side padding 8, `body` text; focused
/// → `accent` edge + 3 pt ring at .25, invalid → `failed`, disabled → .4. Placeholder drawn here in `text3` (a prompt's colour is lost under
/// `foregroundStyle`). `inline` (rename in a row) keeps the row's font and height and grows outwards instead.
struct InputField: ViewModifier {
    var focused: Bool
    var mono = false
    var invalid = false
    var multiline = false
    var inline = false
    var icon: Icon? = nil
    var placeholder: String? = nil
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Input.radius)
        let edge = invalid ? Theme.ui.inputError : focused ? Theme.ui.inputFocus : Theme.ui.inputBorder
        return text(content)
            .padding(.leading, icon == nil ? 0 : Theme.Input.iconSize + Theme.Input.iconGap)
            .overlay(alignment: .leading) {
                if let icon {
                    IconView(icon: icon, size: Theme.Input.iconSize, tint: focused ? Theme.ui.text2 : Theme.ui.text3)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, inline ? Theme.Input.inlinePaddingH : Theme.Input.paddingH)
            .padding(.vertical, multiline ? Theme.Input.paddingV : 0)
            .frame(minHeight: inline ? nil : Theme.Input.height, alignment: multiline ? .topLeading : .leading)
            .fieldClickArea(enabled: enabled)
            .background(shape.fill(Theme.ui.inputBackground))
            .overlay(shape.strokeBorder(edge, lineWidth: Theme.Input.border).allowsHitTesting(false))
            .background(RoundedRectangle(cornerRadius: Theme.Input.radius + Theme.Input.focusRing)
                .fill(edge.opacity(focused && !inline ? Theme.Opacity.ring : 0))
                .padding(-Theme.Input.focusRing))
            .padding(.horizontal, inline ? -Theme.Input.inlinePaddingH : 0)
            .opacity(enabled ? 1 : Theme.Opacity.inactive)
    }

    @ViewBuilder private func text(_ content: Content) -> some View {
        if inline {
            content.textFieldStyle(.plain).foregroundStyle(Theme.ui.inputText).lineLimit(1)
        } else {
            content
                .textFieldStyle(.plain)
                .font(Theme.Input.font(mono: mono))
                .foregroundStyle(Theme.ui.inputText)
                .overlay(alignment: multiline ? .topLeading : .leading) {
                    if let placeholder {
                        Text(verbatim: placeholder)  // prose, so never mono
                            .font(Theme.Input.font())
                            .foregroundStyle(Theme.ui.inputPlaceholder)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }
}

extension View {
    /// The view is a field's visible box: the I-beam and the click cover all of it, not just the text line inside. Goes under
    /// the box's fill (a shape in front takes the click); a label or icon in the box needs `allowsHitTesting(false)`.
    func fieldClickArea(enabled: Bool = true) -> some View {
        background(FieldClickArea(enabled: enabled)).textCursor(enabled)
    }

    /// The app's one input look; `placeholder` only while the text is empty (pass nil otherwise).
    func inputField(focused: Bool, mono: Bool = false, invalid: Bool = false, multiline: Bool = false,
                    icon: Icon? = nil, placeholder: String? = nil) -> some View {
        modifier(InputField(focused: focused, mono: mono, invalid: invalid, multiline: multiline, icon: icon, placeholder: placeholder))
    }
}

private struct FieldClickArea: NSViewRepresentable {
    let enabled: Bool

    func makeNSView(context: Context) -> FieldClickView { FieldClickView() }
    func updateNSView(_ view: FieldClickView, context: Context) { view.enabled = enabled }
}

/// The box around a text field: a press on it puts the caret at the nearest point of the text, so a click, a drag, a double
/// click and the field's own menu work as if the text line filled the box.
class FieldClickView: NSView {
    var enabled = true {
        didSet { if enabled != oldValue { window?.invalidateCursorRects(for: self) } }
    }

    /// macOS 15 and later: `textCursor` shows the I-beam.
    var ownsCursor = if #available(macOS 15, *) { false } else { true }

    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { enabled ? super.hitTest(point) : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { field()?.acceptsFirstMouse(for: event) ?? false }

    /// Tracked here, not forwarded: AppKit's own tracking reads the real pointer, and above the text line it means «to the start».
    override func mouseDown(with event: NSEvent) {
        guard let window, let field = field() else { return super.mouseDown(with: event) }
        let typing = field.currentEditor() != nil
        guard let editor = editor(of: field) else { return }
        // As a press on the text: a composition is the input method's to end, and while it goes on the caret stays.
        if editor.hasMarkedText() {
            let taken = Self.moved(event, to: near(event.locationInWindow, in: field)).map { editor.inputContext?.handleEvent($0) == true } ?? false
            if taken || editor.hasMarkedText() { return }
        }
        let unit: NSSelectionGranularity = event.clickCount > 2 ? .selectByParagraph : event.clickCount == 2 ? .selectByWord : .selectByCharacter
        func index(_ event: NSEvent) -> Int { Self.index(in: editor, at: near(event.locationInWindow, in: field), unit: unit) }
        func range(_ event: NSEvent) -> NSRange {
            editor.selectionRange(forProposedRange: NSRange(location: index(event), length: 0), granularity: unit)
        }
        var anchor = range(event)
        if typing, event.modifierFlags.contains(.shift) {
            // The end farther from the press stays: the selection grows or shrinks at the nearer one.
            let old = editor.selectedRange(), at = index(event)
            anchor = NSRange(location: abs(at - old.location) > abs(at - old.upperBound) ? old.location : old.upperBound, length: 0)
        }
        // A drag held still past the edge sends no events: these keep it scrolling.
        NSEvent.startPeriodicEvents(afterDelay: 0.1, withPeriod: 0.05)
        defer { NSEvent.stopPeriodicEvents() }
        var last = event
        while true {
            let up = last.type == .leftMouseUp
            editor.setSelectedRange(anchor.union(range(last)), affinity: .downstream, stillSelecting: !up)
            if up { return }
            guard let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) else { return }
            if next.type != .periodic { last = next }
            if last.type == .leftMouseDragged { editor.autoscroll(with: last) }
        }
    }

    /// The field's own menu. AppKit asks for it on a right click and on Ctrl-click, and opens it.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let field = field() else { return super.menu(for: event) }
        let typing = field.currentEditor() != nil
        guard let editor = editor(of: field) else { return nil }
        var point = near(event.locationInWindow, in: field)
        if !typing {
            editor.setSelectedRange(NSRange(location: Self.index(in: editor, at: point, unit: .selectByCharacter), length: 0))
        } else if editor.selectedRange().length > 0, let window {
            // Asked at the selection: elsewhere the editor would select the word there instead.
            let rect = window.convertFromScreen(editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil))
            point = NSPoint(x: rect.midX, y: rect.midY)
        }
        return Self.moved(event, to: point).flatMap { editor.menu(for: $0) }
    }

    /// The field's editor; a field not typed in yet gets the keyboard first (which selects all of it).
    private func editor(of field: NSTextField) -> NSTextView? {
        if field.currentEditor() == nil { window?.makeFirstResponder(field) }
        return field.currentEditor() as? NSTextView
    }

    private static func moved(_ event: NSEvent, to point: NSPoint) -> NSEvent? {
        NSEvent.mouseEvent(with: event.type, location: point, modifierFlags: event.modifierFlags, timestamp: event.timestamp, windowNumber: event.windowNumber,
                           context: nil, eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: event.pressure)
    }

    override func resetCursorRects() {
        if enabled, ownsCursor { addCursorRect(bounds, cursor: .iBeam) }
    }

    /// The caret position nearest to a window point; for words and lines the character under it.
    private static func index(in editor: NSTextView, at point: NSPoint, unit: NSSelectionGranularity) -> Int {
        let i = editor.characterIndexForInsertion(at: editor.convert(point, from: nil))
        guard unit != .selectByCharacter, i > 0, let window = editor.window else { return i }
        let caret = window.convertPoint(fromScreen: editor.firstRect(forCharacterRange: NSRange(location: i, length: 0), actualRange: nil).origin)
        return caret.x > point.x ? i - 1 : i
    }

    /// The field's visible text area in the window: within its SwiftUI host (AppKit's frame is wider) and this box.
    private func area(of field: NSTextField) -> NSRect {
        guard let host = field.superview else { return .zero }
        return field.convert(field.visibleRect, to: nil).intersection(host.convert(host.bounds, to: nil)).intersection(convert(bounds, to: nil))
    }

    /// The nearest point inside the text: the middle of the first / last line when above / below it.
    private func near(_ point: NSPoint, in field: NSTextField) -> NSPoint {
        let line = field.font.map { $0.ascender - $0.descender } ?? 0
        let r = area(of: field)
        let text = r.insetBy(dx: min(1, r.width / 2), dy: min(line, r.height) / 2)
        return NSPoint(x: min(max(point.x, text.minX), text.maxX), y: min(max(point.y, text.minY), text.maxY))
    }

    /// The field in this box. Asked of the window: one drawn over the text only to show it (`pathField`) takes no clicks.
    private func field() -> NSTextField? {
        guard let root = window?.contentView else { return nil }
        func search(_ view: NSView) -> NSTextField? {
            for sub in view.subviews where !sub.isHidden {
                guard let field = sub as? NSTextField else {
                    if let found = search(sub) { return found }
                    continue
                }
                let r = area(of: field)
                guard field.isEditable, !r.isEmpty else { continue }
                let middle = NSPoint(x: r.midX, y: r.midY)
                if root.hitTest(root.superview?.convert(middle, from: nil) ?? middle)?.isDescendant(of: field) == true { return field }
            }
            return nil
        }
        return search(root)
    }
}
