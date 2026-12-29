import AppKit
import Observation
import SwiftUI

/// What one archive took (HD-178): the chat first, then its sub-chats; `selected`: the one of them that was on screen.
struct ArchivedChats: Equatable {
    var ids: [UUID]
    var selected: UUID?
}

/// The «Сессия в архиве · Отменить» toast, or a plain message (a dead `hangar://` link, HD-088): one at a time, hides after
/// `delay` by a one-shot work item (no polling).
@MainActor @Observable final class ArchiveUndo {
    private(set) var chats: ArchivedChats?
    var taskId: UUID? { chats?.ids.first }
    /// A message without «Отменить»; nil while the archive toast (or nothing) is shown.
    private(set) var message: String?
    /// The message's own «Вернуть» (a reverted file, HD-156); nil — a plain message.
    private(set) var messageUndo: (() -> Void)?
    /// Set by the window: restores through `undoArchive` (it needs the window's alerts).
    @ObservationIgnored var onUndo: (ArchivedChats) -> Void = { _ in }
    @ObservationIgnored private var hide: DispatchWorkItem?
    /// Archives still under way.
    @ObservationIgnored private var announced: [ArchivedChats] = []
    /// The pointer is over the toast: no hide is scheduled until it leaves.
    @ObservationIgnored private var held = false
    @ObservationIgnored private let delay: TimeInterval
    /// Runs the hide item after the delay (tests run it by hand).
    @ObservationIgnored private let schedule: (TimeInterval, DispatchWorkItem) -> Void

    init(delay: TimeInterval = Theme.toastDuration,
         schedule: @escaping (TimeInterval, DispatchWorkItem) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }) {
        self.delay = delay
        self.schedule = schedule
    }

    /// A newer archive replaces the toast and restarts its timer.
    func show(_ chats: ArchivedChats) {
        present(chats, message: nil)
    }

    /// Its copies are still being checked (HD-178): stays until `finish` or `withdraw`.
    func announce(_ chats: ArchivedChats) {
        announced.append(chats)
        show(chats)
    }

    /// Archived. Announced before: only its timer starts, and a toast replaced or closed meanwhile doesn't come back.
    func finish(_ chats: ArchivedChats) {
        guard let i = announced.firstIndex(of: chats) else { return show(chats) }
        announced.remove(at: i)
        if self.chats == chats { arm() }
    }

    /// Not archived after all.
    func withdraw(_ chats: ArchivedChats) {
        announced.removeAll { $0 == chats }
        if self.chats == chats { dismiss() }
    }

    /// None of its chats is there any more: «Отменить» would do nothing.
    func keep(only chats: Set<UUID>) {
        if let shown = self.chats, chats.isDisjoint(with: shown.ids) { dismiss() }
    }

    func show(message text: String, undo: (() -> Void)? = nil) {
        present(nil, message: text, undo: undo)
    }

    private func present(_ archived: ArchivedChats?, message text: String?, undo: (() -> Void)? = nil) {
        chats = archived
        message = text
        messageUndo = undo
        arm()
    }

    /// The pointer over the toast keeps it (§3.15), also across a newer toast; leaving restarts the full delay.
    func hold(_ on: Bool) {
        held = on
        guard taskId != nil || message != nil else { return }
        if on { hide?.cancel(); hide = nil } else { arm() }
    }

    private func arm() {
        hide?.cancel()
        hide = nil
        guard !held, !announced.contains(where: { $0 == chats }) else { return }
        let item = DispatchWorkItem { [weak self] in self?.dismiss() }
        hide = item
        schedule(delay, item)
    }

    func dismiss() {
        hide?.cancel()
        hide = nil
        held = false  // the view goes away under the pointer: no hover-exit comes
        chats = nil
        message = nil
        messageUndo = nil
    }

    /// Restores what was archived once; the toast goes away.
    func undo(_ restore: (ArchivedChats) -> Void) {
        guard let chats else { return }
        dismiss()
        restore(chats)
    }

    /// The message's «Вернуть» once; the toast goes away.
    func undoMessage() {
        guard let action = messageUndo else { return }
        dismiss()
        action()
    }
}

/// Bottom-centre of the chat area (§3.15): `bg2`, `line2`, `radius.popover`, level 1; 32 high, `body`, up to one
/// primary small button and «×». Takes no space while hidden; the pointer over it holds it. Rows of its own style stack above
/// it: folders (HD-132, HD-178), a deletion cut short (HD-192). Those that stay get a strip of their own under the
/// terminals (`TaskColumnController`), so that no input line is under them for days.
struct UndoToastView: View {
    let app: AppState
    let undo: ArchiveUndo
    let restore: (ArchivedChats) -> Void

    private var hasToast: Bool { undo.message != nil || undo.taskId != nil }

    var body: some View {
        let rows = app.worktreeRemovals.visible
        if !rows.isEmpty || hasToast || app.hasStayingRows {
            VStack(spacing: Theme.Space.s2) {
                ForEach(rows) { WorktreeRemovalToast(item: $0, removals: app.worktreeRemovals) }
                if let folder = app.interruptedRemoval { InterruptedRemovalRow(folder: folder) { app.interruptedRemoval = nil } }
                if let report = app.chatCleaner.report { CleanupReportRow(cleaner: app.chatCleaner, report: report) { app.showCleanupList?() } }
                if let a = app.chatCleaner.announcement {
                    CleanupAnnouncementRow(cleaner: app.chatCleaner, announcement: a) { app.showCleanupList?() }.id(a.made)
                }
                if hasToast { undoToast }
            }
            // Room for the level-1 shadow: the hosting view is sized to its content, at most as wide as the chat area.
            .padding(Theme.toastShadow.radius)
        }
    }

    private var undoToast: some View {
        HStack(spacing: Theme.Space.s2) {
            if let message = undo.message {
                Text(message).foregroundStyle(Theme.ui.text1).truncationMode(.middle).help(message)
                if undo.messageUndo != nil {
                    Button { undo.undoMessage() } label: { ActionLabel(title: L10n.revertUndo, icon: .restore) }
                        .buttonStyle(.hangar(.primary, .small)).fixedSize()
                        .help(L10n.revertUndo)
                }
            } else {
                Text(L10n.chatsArchived(undo.chats?.ids.count ?? 1)).foregroundStyle(Theme.ui.text1)
                Button { undo.undo(restore) } label: { ActionLabel(title: L10n.undoArchive, icon: .restore) }
                    .buttonStyle(.hangar(.primary, .small)).fixedSize()
                    .help(L10n.undoArchive)
            }
            IconButton(icon: .close, size: .small, help: L10n.close) { undo.dismiss() }
        }
        .toastChrome()
        .onHover { undo.hold($0) }
        .accessibilityElement(children: .contain)
    }
}

/// «Удаление копии «x»…» with a small spinner while the folder goes; failed — the alert glyph (`failed`), the reason in
/// the tooltip, «Повторить» (primary small), «Показать в Finder» (local) and «×»; left on purpose (HD-178) — the reason in
/// the text, no «Повторить». Stays until done or dismissed.
struct WorktreeRemovalToast: View {
    let item: WorktreeRemovals.Item
    let removals: WorktreeRemovals

    var body: some View {
        HStack(spacing: Theme.Space.s2) {
            if let failure = item.failure {
                IconView(icon: .alert, size: Theme.Icon.row, tint: Theme.ui.failed)
                // A git or disk error can be long: tooltip only. A folder left on purpose says why.
                Text(verbatim: item.canRetry ? L10n.removeCopyFailed(item.name) : L10n.copyKept(item.name, failure))
                    .foregroundStyle(Theme.ui.text1)
                    .truncationMode(.middle)
                    .help(item.canRetry ? failure : L10n.copyKept(item.name, failure))
                    .accessibilityHint(failure)
                if item.canRetry {
                    Button(L10n.retry) { removals.retry(item.id) }
                        .buttonStyle(.hangar(.primary, .small)).fixedSize()
                        .help(failure)
                }
                if item.local {
                    IconButton(icon: .finder, size: .small, help: L10n.showInFinder) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                    }
                }
                IconButton(icon: .close, size: .small, help: L10n.close) { removals.dismiss(item.id) }
            } else {
                ProgressView().controlSize(.small)
                Text(verbatim: L10n.removingCopy(item.name)).foregroundStyle(Theme.ui.text2)
            }
        }
        .toastChrome(endsWithControl: item.failure != nil)
        .accessibilityElement(children: .contain)
    }
}

/// «Удаление прервано»: until «×», then again at the next launch while the files lie there.
struct InterruptedRemovalRow: View {
    let folder: String
    let close: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.s2) {
            IconView(icon: .alert, size: Theme.Icon.row, tint: Theme.ui.failed)
            Text(verbatim: L10n.deletionInterrupted).foregroundStyle(Theme.ui.text1).fixedSize()
            Text(verbatim: tildePath(folder)).font(Theme.Typography.monoSmall.font()).foregroundStyle(Theme.ui.text2)
                .truncationMode(.middle).help(tildePath(folder))
            IconButton(icon: .finder, size: .small, help: L10n.showInFinder) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
            }
            IconButton(icon: .close, size: .small, help: L10n.close, action: close)
        }
        .toastChrome()
    }
}

extension AppState {
    /// Rows that stay until the user answers them; a toast or a folder on its way out is gone in seconds.
    var hasStayingRows: Bool {
        interruptedRemoval != nil || worktreeRemovals.visible.contains { $0.failure != nil } || chatCleaner.report != nil || chatCleaner.announcement != nil
    }
}

extension View {
    /// §3.15: 32 high, padding 12 (the trailing control centred), `bg2`, `line2`, `radius.popover`, level-1 shadow.
    /// `endsWithControl`: the trailing control sits as far from the edge as from the top; plain text keeps the 12.
    func toastChrome(endsWithControl: Bool = true) -> some View {
        font(Theme.Typography.body.font())
            .lineLimit(1)
            .padding(.leading, Theme.Space.s3)
            .padding(.trailing, endsWithControl ? (Theme.Height.rowLarge - Theme.Height.controlSmall) / 2 : Theme.Space.s3)
            .frame(height: Theme.Height.rowLarge)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.popover).fill(Theme.ui.bg2)
                .shadow(color: .black.opacity(Theme.toastShadow.opacity), radius: Theme.toastShadow.radius, y: Theme.toastShadow.y))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.popover).stroke(Theme.ui.line2, lineWidth: 1))
    }
}
