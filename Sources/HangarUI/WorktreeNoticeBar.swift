import Git
import SwiftUI
import Workspace

/// The one row over the selected chat's terminals (`ChatNotice`): «Копия перенесена в … · Обновить путь» / «Копия не
/// найдена: …» (HD-122), the agent in another copy (HD-134), a new chat in a busy folder (HD-183). A `barPane` row (§2.4)
/// like the pane header; hidden otherwise (height 0).
struct WorktreeNoticeBar: View {
    let app: AppState
    /// The sheet for one more chat of this project, «В отдельной копии» chosen.
    var newChatInCopy: (UUID) -> Void = { _ in }

    var body: some View {
        switch app.selectedNotice {
        case .worktree(let task, let place): placeBar(task, place)
        case .elsewhere(let task, let entry): agentBar(task, entry)
        case .folderBusy(let task, let copy): busyBar(task, copy: copy)
        case nil: EmptyView()
        }
    }

    private func placeBar(_ task: HangarTask, _ place: WorktreePlace) -> some View {
        HStack(spacing: Theme.Space.iconGap) {
            IconView(icon: .alert, size: Theme.Icon.row, tint: Theme.ui.waiting)
            Text(verbatim: text(place, stored: task.mode))
                .font(Theme.Typography.secondary.font())
                .foregroundStyle(Theme.ui.text1)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Theme.Space.s2)
            if case .moved = place {
                Button(L10n.relinkWorktree) { app.relinkWorktree(task.id) }
                    .buttonStyle(.hangar(.secondary, .small))
                    .fixedSize()
                    .help(L10n.relinkWorktreeHelp)
            }
        }
        .modifier(NoticeRow())
    }

    /// Informational like `agentBar`: this chat works as it is; the button makes a second one.
    private func busyBar(_ task: HangarTask, copy: Bool) -> some View {
        HStack(spacing: Theme.Space.iconGap) {
            IconView(icon: .project, size: Theme.Icon.row, tint: Theme.ui.text2)
            Text(L10n.folderBusy)
                .font(Theme.Typography.secondary.font())
                .foregroundStyle(Theme.ui.text1)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(L10n.folderBusy)
            Spacer(minLength: Theme.Space.s2)
            if copy {
                Button(L10n.newChatInCopy) { newChatInCopy(task.projectId) }
                    .buttonStyle(.hangar(.secondary, .small))
                    .fixedSize()
                    .help(L10n.newChatInCopyHelp)
            }
            Button(L10n.hideAgentBar) { app.freshChats[task.id] = nil }
                .buttonStyle(.hangar(.plain, .small))
                .fixedSize()
        }
        .modifier(NoticeRow())
    }

    /// The agent entered another worktree of the project itself (HD-134): informational, so no warning colour; the
    /// action only re-points the chat, «Скрыть» hides it for this chat and copy.
    private func agentBar(_ task: HangarTask, _ entry: WorktreeEntry) -> some View {
        let shown = shortCopyPath(entry.path, project: app.project(task.projectId)?.path)
        let text = L10n.agentInCopy(shown, branch: entry.branch)
        return HStack(spacing: Theme.Space.iconGap) {
            IconView(icon: .branch, size: Theme.Icon.row, tint: Theme.ui.text2)
            Text(monoSpan(text, span: entry.branch, font: Theme.Typography.secondary.font(), mono: Theme.Typography.monoSmall.font()))
                .foregroundStyle(Theme.ui.text1)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(entry.path)
            Spacer(minLength: Theme.Space.s2)
            Button(L10n.adoptCopy) { app.adoptAgentWorktree(task.id) }
                .buttonStyle(.hangar(.secondary, .small))
                .fixedSize()
                .disabled(entry.branch == nil)
                .help(entry.branch == nil ? L10n.adoptCopyDetached : L10n.adoptCopyHelp)
            Button(L10n.hideAgentBar) { app.hideAgentPlace(task.id) }
                .buttonStyle(.hangar(.plain, .small))
                .fixedSize()
        }
        .modifier(NoticeRow())
    }

    private func text(_ place: WorktreePlace, stored: TaskMode) -> String {
        switch place {
        case .moved(let path): L10n.worktreeMovedTo(abbreviatedHomePath(path))
        default:
            if case .worktree(let path, _, _) = stored { L10n.worktreeNotFound(abbreviatedHomePath(path)) } else { "" }
        }
    }
}

/// The row's frame: a `barPane` strip over the terminals, `bg1`, a line under it.
private struct NoticeRow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Theme.Space.s3)
            .frame(maxWidth: .infinity, minHeight: Theme.Height.barPane, maxHeight: Theme.Height.barPane)
            .background(Theme.ui.bg1)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.ui.line).frame(height: 1) }
    }
}

/// A copy inside the project as `.claude/worktrees/x`; elsewhere with `~`.
func shortCopyPath(_ path: String, project: String?) -> String {
    // git lists real paths (`/private/tmp/…`); the project may be stored through a symlink.
    for root in [project, project.map(realPath)].compactMap({ $0 }) where path.hasPrefix(root + "/") {
        return String(path.dropFirst(root.count + 1))
    }
    return abbreviatedHomePath(path)
}
