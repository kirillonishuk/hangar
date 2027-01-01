import SwiftUI

/// One row of a sheet card: the label `secondary` `text2` above its field (§3.11: no label column in sheets).
/// `compact` report rows (read-only, the server check) keep a label column instead: they read as a table.
struct CardRow<Value: View>: View {
    /// Empty: the control says it itself (a checkbox), no line above it.
    let label: String
    var mono = false
    /// Report rows (read-only text): label and value side by side, tighter, so the whole server fits the sheet.
    var compact = false
    var first = false
    /// One line under the control (§3.18 «пояснение — в строке, не в тултипе»): what the field is for (`text3`), or
    /// its error (`failedText`, `failed`).
    var note: String? = nil
    var failed = false
    @ViewBuilder var value: Value
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Group {
            if compact {
                HStack(spacing: Theme.Space.s2) {
                    labelText.font((mono ? Theme.Typography.mono : Theme.Typography.body).font())
                        .frame(width: Theme.reportLabelWidth, alignment: .leading)
                    HStack(spacing: Theme.pickGap) { value }
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.s1) {
                    if !label.isEmpty { labelText.font((mono ? Theme.Typography.mono : Theme.Typography.secondary).font()) }
                    HStack(spacing: Theme.pickGap) { value }
                        .frame(maxWidth: .infinity, minHeight: Theme.cardRowMinHeight, alignment: .leading)
                    if let note, !note.isEmpty {
                        Text(verbatim: note)
                            .font(Theme.Typography.secondary.font())
                            .foregroundStyle(failed ? Theme.ui.failedText : Theme.ui.text3)
                            .lineLimit(Theme.errorMaxLines)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, compact ? Theme.reportRowPaddingV : Theme.cardRowPaddingV)
        .padding(.horizontal, Theme.cardRowPaddingH)
        .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1).opacity(first ? 0 : 1) }
    }

    private var labelText: some View {
        Text(verbatim: label)
            .foregroundStyle(Theme.ui.text2)
            .opacity(enabled ? 1 : Theme.Opacity.inactive)  // its controls dim themselves
    }
}

/// A settings card row (spec §3.18): the label `body` with an optional explanation `secondary` `text3` under it on the
/// left, the control on the right; at least `cardRow` high, a `line` above every row but the first.
struct SettingsRow<Detail: View, Value: View>: View {
    let label: String
    var first = false
    @ViewBuilder var detail: Detail
    @ViewBuilder var value: Value
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: Theme.Space.s3) {
            VStack(alignment: .leading, spacing: 0) {
                // The label keeps its line; the explanation wraps and a field gives way first.
                Text(verbatim: label).foregroundStyle(Theme.ui.text1).lineLimit(1).fixedSize()
                detail
                    .font(Theme.Typography.secondary.font())
                    .foregroundStyle(Theme.ui.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .opacity(enabled ? 1 : Theme.Opacity.inactive)  // its controls dim themselves
            .layoutPriority(1)  // the label never truncates: a field shrinks to its minimum first
            Spacer(minLength: 0)
            HStack(spacing: Theme.Space.s2) { value }
                .lineLimit(1)
        }
        .font(Theme.Typography.body.font())
        .frame(maxWidth: .infinity, minHeight: Theme.Height.cardRow - 2 * Theme.settingsRowPaddingV, alignment: .leading)
        .padding(.vertical, Theme.settingsRowPaddingV)
        .padding(.horizontal, Theme.Space.s3)
        .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1).opacity(first ? 0 : 1) }
    }
}

extension SettingsRow where Detail == Text? {
    init(_ label: String, hint: String? = nil, first: Bool = false, @ViewBuilder value: () -> Value) {
        self.init(label: label, first: first, detail: { hint.map { Text(verbatim: $0) } }, value: value)
    }
}

extension EnvironmentValues {
    /// Cards inside the settings window: filled `bg1` with a `line` border (§3.18); in a sheet only outlined.
    @Entry var settingsCards = false
}

extension View {
    /// The card around `CardRow`s / `SettingsRow`s.
    func sheetCard() -> some View { modifier(CardFrame()) }
}

private struct CardFrame: ViewModifier {
    @Environment(\.settingsCards) private var settings

    func body(content: Content) -> some View {
        if settings {
            content
                .background(RoundedRectangle(cornerRadius: Theme.Radius.popover).fill(Theme.ui.bg1))
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.popover))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.popover).stroke(Theme.ui.line, lineWidth: 1))
        } else {
            content.overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).stroke(Theme.ui.line2, lineWidth: 1))
        }
    }
}
