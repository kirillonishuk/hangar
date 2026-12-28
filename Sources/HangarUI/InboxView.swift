import AgentStatus
import SwiftUI

/// «< 1 мин», «3 мин», «2 ч»: from `since` to the clock taken when the inbox opened (no ticking).
@MainActor func waitingTime(since: Date, now: Date) -> String {
    let minutes = Int(now.timeIntervalSince(since) / 60)
    if minutes < 1 { return L10n.durationUnderMin }
    return minutes < 60 ? L10n.durationMin(minutes) : L10n.durationHour(minutes / 60)
}

/// The reason's glyph in an inbox row (permission and question must differ at a glance).
func inboxIcon(_ reason: AttentionReason) -> Icon {
    switch reason {
    case .permission: .lock
    case .question: .question
    case .failed: .alert
    case .limit: .limits
    case .done: .check
    }
}

/// An inbox row's two lines (§3.16): «проект › чат · агент», then the agent's text — or the notice's title when the
/// text would only repeat the agent's name (a tab without a message falls back to its label).
func inboxLines(subtitle: String, body: String, agent: String, title: String) -> (place: String, text: String) {
    let place = agent.isEmpty ? subtitle : "\(subtitle) · \(agent)"
    let bare = body.trimmingCharacters(in: .whitespaces)
    return (place, bare.isEmpty || bare.caseInsensitiveCompare(agent) == .orderedSame ? title : body)
}

/// A row's action: the leaf, the request it was shown for, what was pressed.
typealias InboxAction = (UUID, UUID?, NoticeAction) -> Void

/// «Требуют внимания» (§3.16): urgent first, then «Готово недавно» (newest first) with «Очистить»; empty — «Всё спокойно».
struct InboxPopover: View {
    let app: AppState
    let act: InboxAction

    var body: some View {
        let (urgent, done) = inboxSections(app.attentionItems)
        VStack(alignment: .leading, spacing: 0) {
            Text(L10n.s(.inboxTitle))
                .font(Theme.Typography.body.font(.semibold))
                .foregroundStyle(Theme.ui.text0)
                .padding(.horizontal, Theme.Inbox.rowPaddingH)
                .frame(height: Theme.Height.barPane)
            content(urgent, done)
        }
        .padding(.vertical, Theme.Inbox.popoverPaddingV)
        .padding(.horizontal, Theme.Inbox.popoverPaddingH)
        .frame(width: Theme.Inbox.popoverWidth)
        .presentationBackground(Theme.ui.bg2)
    }

    @ViewBuilder private func content(_ urgent: [AttentionItem], _ done: [AttentionItem]) -> some View {
        Group {
            if urgent.isEmpty, done.isEmpty {
                Text(L10n.s(.inboxEmpty))
                    .font(Theme.Typography.secondary.font())
                    .foregroundStyle(Theme.ui.text3)
                    .frame(maxWidth: .infinity, minHeight: Theme.Inbox.emptyHeight)
            } else if urgent.count + done.count > Theme.Inbox.scrollAfter {
                ScrollView { list(urgent, done) }.frame(height: Theme.Inbox.listHeight)
            } else {
                list(urgent, done)
            }
        }
    }

    private func list(_ urgent: [AttentionItem], _ done: [AttentionItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(urgent) { InboxRow(app: app, item: $0, first: $0.id == urgent.first?.id, act: act) }
            if !done.isEmpty {
                if !urgent.isEmpty {
                    Rectangle().fill(Theme.ui.line2).frame(height: 1).padding(.horizontal, -Theme.Inbox.popoverPaddingH)
                }
                HStack {
                    Text(L10n.inboxRecentDone).foregroundStyle(Theme.ui.text3)
                    Spacer(minLength: Theme.Inbox.rowGap)
                    Button(L10n.inboxClear) { app.clearDone() }
                        .buttonStyle(.hangar(.plain, .small))
                        .fixedSize()
                }
                .font(Theme.Typography.caption.font())
                .padding(.horizontal, Theme.Inbox.rowPaddingH)
                .padding(.top, urgent.isEmpty ? 0 : Theme.Inbox.sectionPaddingTop)
                ForEach(done) { InboxRow(app: app, item: $0, first: false, act: act) }
            }
        }
    }
}

/// Reason icon, «Проект › сессия», time; the text in one line with the banner's buttons. A click opens the leaf.
private struct InboxRow: View {
    let app: AppState
    let item: AttentionItem
    /// The first urgent row carries the popover's one primary button («Открыть», or «Разрешить»).
    let first: Bool
    let act: InboxAction
    @State private var replying = false
    /// «Убрать» holds the keyboard: shown as under the pointer.
    @FocusState private var dismissFocused: Bool
    @State private var reply = ""
    @FocusState private var focused: Bool

    var body: some View {
        let n = notice(for: item, app: app)
        let a = item.attention
        let mark = item.uncertain ? app.inboxLostMark(item) : nil
        let lines = inboxLines(subtitle: n.subtitle, body: [mark, n.body].compactMap { $0 }.joined(separator: " · "), agent: item.agent, title: n.title)
        VStack(alignment: .leading, spacing: Theme.Inbox.lineGap) {
            HoverRow(action: { act(item.leafId, a.requestKey, .open) }) { hover in
                HStack(alignment: .top, spacing: Theme.Inbox.rowGap) {
                    IconView(icon: inboxIcon(a.reason), size: Theme.Inbox.reasonIcon, tint: item.uncertain ? Theme.ui.text3 : Theme.Inbox.reasonTint(a.reason))
                        .frame(height: Theme.Inbox.firstLine)
                    VStack(alignment: .leading, spacing: Theme.Inbox.lineGap) {
                        HStack(spacing: Theme.Inbox.rowGap) {
                            Text(verbatim: lines.place).foregroundStyle(Theme.ui.text2).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(verbatim: waitingTime(since: a.since, now: app.inboxClock))
                                .font(Theme.Typography.caption.font().monospacedDigit())
                                .foregroundStyle(Theme.ui.text3)
                        }
                        .font(Theme.Typography.secondary.font())
                        .frame(height: Theme.Inbox.firstLine)
                        HStack(spacing: Theme.railInset) {
                            Text(verbatim: lines.text)
                                .font(Theme.Typography.body.font())
                                .foregroundStyle(Theme.ui.text1)
                                .truncationMode(.tail)
                            Spacer(minLength: Theme.Inbox.rowGap)
                            buttons(n, hover: hover)
                        }
                        .frame(height: Theme.Inbox.buttonHeight)
                    }
                }
                .lineLimit(1)
                .padding(.vertical, Theme.Inbox.rowPaddingV)
                .padding(.horizontal, Theme.Inbox.rowPaddingH)
            }
            .environment(\.rowHighlight, RowHighlight(radius: Theme.Radius.control))
            .help([n.title, mark, mark == nil ? nil : n.body].compactMap { $0 }.joined(separator: "\n"))
            if replying {
                // Several lines: ↩ is a new line, ⌘↩ or «Отправить» sends.
                VStack(alignment: .trailing, spacing: Theme.Inbox.lineGap) {
                    // The typed lines get their height: a vertical field in a popover of an inactive window doesn't grow by itself.
                    TextField("", text: $reply, axis: .vertical)
                        .lineLimit(1...Theme.Inbox.replyMaxLines)
                        .frame(minHeight: CGFloat(min(reply.count { $0.isNewline } + 1, Theme.Inbox.replyMaxLines))
                               * Theme.Typography.body.lineHeight, alignment: .topLeading)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .inputField(focused: focused, multiline: true, placeholder: reply.isEmpty ? L10n.noticeReply : nil)
                        .onKeyPress(.return, phases: .down) { press in
                            if press.modifiers.contains(.command) { send(a.requestKey) } else { newLine() }
                            return .handled
                        }
                        .onExitCommand { replying = false }
                        .onAppear { focused = true }
                    Button(L10n.noticeSend) { send(a.requestKey) }
                        .buttonStyle(.hangar(.secondary, .small))
                        .fixedSize()
                        .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help(L10n.noticeSend + " — ⌘↩")
                }
                .padding(.horizontal, Theme.Inbox.rowPaddingH)
                .padding(.bottom, Theme.Inbox.rowPaddingV)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(n.title)
        #if DEBUG
        .onAppear {
            guard n.category == .questionReply else { return }
            debugInboxReply = { text in
                if let text { replying = true; reply = text } else { send(a.requestKey) }
            }
        }
        #endif
    }

    private func send(_ requestKey: UUID?) {
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        act(item.leafId, requestKey, .reply(reply))
        reply = ""
        replying = false
    }

    /// A literal line break at the cursor: what ⌥↩ does in a text field (plain ↩ would end the editing).
    private func newLine() {
        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
    }

    /// The banner's buttons under the same conditions (`notice(for:)`'s category): «Разрешить» is the row's one
    /// filled `accent` action; done rows get «Убрать» only under the pointer (controls-v2 B′).
    @ViewBuilder private func buttons(_ n: AgentNotice, hover: Bool) -> some View {
        switch n.category {
        case .permissionAllow:
            InboxButton(title: L10n.noticeAllow, primary: true) { act(item.leafId, n.requestKey, .allow) }
        case .questionReply:
            InboxButton(title: L10n.noticeReply) { replying.toggle() }
        case .limit:
            InboxButton(title: L10n.noticeOpenLimits) { act(item.leafId, n.requestKey, .limits) }
        case .permission, .open:
            if item.attention.reason == .failed, item.attention.exitCode != nil {
                InboxButton(title: L10n.noticeRelaunch, primary: true) { act(item.leafId, n.requestKey, .relaunch) }
            } else if first {
                InboxButton(title: L10n.noticeOpen, primary: true) { act(item.leafId, n.requestKey, .open) }
            } else if item.attention.reason == .done {
                // Hidden at rest but still a button: Tab reaches it (and shows it), VoiceOver reads and presses it.
                InboxButton(title: L10n.inboxDismiss) { app.dismissDone(leafId: item.leafId) }
                    .focused($dismissFocused)
                    .opacity(hover || dismissFocused ? 1 : 0)
                    .allowsHitTesting(hover)
            }
        }
    }
}

private struct InboxButton: View {
    let title: String
    var primary = false
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.hangar(primary ? .primary : .secondary, .small))
            .fixedSize()
    }
}

#if DEBUG
/// Debug channel `inbox reply <text>` / `inbox send`: «Ответить» with that text typed, then «Отправить»
/// (an inactive window drops synthetic clicks).
@MainActor var debugInboxReply: ((String?) -> Void)?
#endif
