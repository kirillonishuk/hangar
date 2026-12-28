import AppKit
import SwiftUI

/// «Удалить навсегда» (HD-192, spec §3.14). An ordinary chat: the question, one checkbox with its size, a line or two under
/// it. The rest appears only when it applies.
struct DeleteChatSheet: View {
    @Bindable var model: DeleteChatModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.phase {
            case .refused(let text, let path): notice(L10n.deleteRefused(model.name), text, path)
            case .failed(let text, let path): notice(L10n.deleteFailed, text, path)
            case .checking, .ready, .deleting: question
            }
        }
        .sheetFrame()
        .task { model.start() }
    }

    // MARK: The question

    /// Something stands between the checkboxes and the footer: the explanation goes last, its spare line next to the footer.
    private var more: Bool { !model.notes.isEmpty || !model.stays.isEmpty }

    @ViewBuilder private var question: some View {
        SheetHeader(title: L10n.deleteTaskConfirm(model.name))
        VStack(alignment: .leading, spacing: Theme.sheetFieldGap) {
            if model.changed { line(L10n.deleteChanged, Theme.ui.text0) }
            VStack(alignment: .leading, spacing: Theme.Space.s2) {
                if !model.own.isEmpty { Checkbox(model.ownLabel, isOn: $model.ownTicked) }
                if !model.others.isEmpty {
                    Checkbox(model.othersLabel, isOn: $model.otherTicked)
                    names(model.otherTitles).opacity(model.known ? 1 : 0)  // their place is kept until they are read
                }
                if model.offersCopy { Checkbox(L10n.alsoDeleteWorktree, isOn: $model.copyTicked) }
                if !more { explanation }
            }
            .disabled(!model.canDelete)
            if !model.notes.isEmpty {
                VStack(alignment: .leading, spacing: Theme.sheetLineGap) { ForEach(model.notes, id: \.self) { line($0) } }
            }
            if !model.stays.isEmpty { stays }
            if more { explanation }
        }
        .padding(.top, Theme.sheetFieldsTop)
        SheetFooter {
            if let progress = model.progress {
                ProgressView().controlSize(.small)
                Text(verbatim: progress).font(Theme.Typography.secondary.font()).foregroundStyle(Theme.ui.text2)
            }
        } buttons: {
            Button(L10n.cancel) { model.cancel() }
                .buttonStyle(.hangar(.secondary))
                .keyboardShortcut(.cancelAction)
                .disabled(model.isDeleting)
            Button(L10n.delete) { Task { await model.delete() } }
                .buttonStyle(.hangar(.destructive))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canDelete)
        }
    }

    /// Two lines are kept while a tick may bring the second one: nothing moves under the pointer.
    private var explanation: some View {
        ZStack(alignment: .topLeading) {
            if !model.own.isEmpty || !model.others.isEmpty {
                VStack(alignment: .leading, spacing: Theme.sheetLineGap) { ForEach([L10n.deleteFreesSpace, L10n.deleteCloseOthers], id: \.self) { line($0) } }
                    .hidden()
            }
            VStack(alignment: .leading, spacing: Theme.sheetLineGap) { ForEach(model.explanation, id: \.self) { line($0) } }
        }
        .help(L10n.deleteMemoryStays)
    }

    private func line(_ text: String, _ color: Color = Theme.ui.text2) -> some View {
        Text(verbatim: text).font(Theme.Typography.secondary.font()).foregroundStyle(color)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func names(_ list: [String]) -> some View {
        VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
            ForEach(Array(list.enumerated()), id: \.offset) { _, name in
                Text(verbatim: name).font(Theme.Typography.secondary.font()).foregroundStyle(Theme.ui.text3)
                    .truncationMode(.tail).help(name)
            }
        }
        .padding(.leading, Theme.Control.checkbox + Theme.Space.s2)
    }

    // MARK: «Останется»

    private var stays: some View {
        let rows = model.stays, folds = rows.count > Theme.deleteStaysShown + 1
        return VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
            HStack(spacing: Theme.sheetButtonGap) {
                Text(verbatim: L10n.deleteStays).font(Theme.Typography.secondary.font(.semibold)).foregroundStyle(Theme.ui.text1)
                Spacer(minLength: 0)
                if model.canCheckAgain {
                    Button(L10n.checkAgain) { model.start() }.buttonStyle(.hangar(.plain, .small))
                        .padding(.trailing, -Theme.Space.s2)  // its text in line with the rows
                }
            }
            .frame(height: Theme.Height.controlSmall)
            if model.unfolded, rows.count > Theme.deleteStaysUnfolded {
                ScrollView { list(rows) }.frame(height: Theme.deleteStaysHeight)
            } else {
                list(folds && !model.unfolded ? Array(rows.prefix(Theme.deleteStaysShown)) : rows)
            }
            if folds, !model.unfolded {
                Button(L10n.moreCount(rows.count - Theme.deleteStaysShown)) { model.unfolded = true }
                    .buttonStyle(.hangar(.plain, .small))
                    .padding(.leading, -Theme.Space.s2)  // its text in line with the rows
            }
        }
    }

    private func list(_ rows: [DeleteChatModel.Row]) -> some View {
        VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
            ForEach(rows) { row in
                HStack(spacing: Theme.Space.s3) {
                    Text(verbatim: row.title).foregroundStyle(Theme.ui.text1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    Text(verbatim: row.reason).foregroundStyle(Theme.ui.text3).truncationMode(.middle).layoutPriority(1)
                }
                .font(Theme.Typography.secondary.font())
                .help(row.title + "\n" + row.detail)
            }
        }
    }

    // MARK: The chat stays

    @ViewBuilder private func notice(_ title: String, _ text: String, _ path: String?) -> some View {
        SheetHeader(title: title)
        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            Text(verbatim: text).foregroundStyle(Theme.ui.text2).wrappingError()
            if let path {
                Text(verbatim: tildePath(path)).font(Theme.Typography.mono.font()).foregroundStyle(Theme.ui.text1)
                    .truncationMode(.middle).textSelection(.enabled).help(tildePath(path))
            }
        }
        .padding(.top, Theme.sheetNameTop)
        SheetFooter {
            if let path {
                Button(L10n.showInFinder) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    .buttonStyle(.hangar(.secondary))
            }
            Button(L10n.ok) { model.cancel() }
                .buttonStyle(.hangar(.primary))
                .keyboardShortcut(.defaultAction)
                .background {
                    Button("") { model.cancel() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
                }
        }
    }
}

#if DEBUG
extension MainWindowController {
    private static weak var debugDeleteModel: DeleteChatModel?

    /// `deleteChat <closed chat index> [copy] [hold] [noTrash]`: the sheet over this run's own folders. `claude` is never asked:
    /// nothing is open in it, or (`hold`) no answer for a minute; `noTrash`: the Trash refuses. Then `deleteChat own|others|copy|unfold|again|delete|cancel`.
    func debugDeleteChat(_ arg: String) {
        let words = arg.split(separator: " ").map(String.init)
        guard let n = words.first.flatMap(Int.init) else {
            let model = Self.debugDeleteModel
            switch arg {
            case "own": model?.ownTicked.toggle()
            case "others": model?.otherTicked.toggle()
            case "copy": model?.copyTicked.toggle()
            case "unfold": model?.unfolded.toggle()
            case "again": model?.start()
            case "delete": Task { await model?.delete() }
            case "cancel": model?.cancel()
            default: break
            }
            return
        }
        guard app.archivedTasks.indices.contains(n), let window else { return }
        let hold = words.contains("hold")
        app.askClaudeAgents = {
            if hold { try? await Task.sleep(for: .seconds(60)) }
            return []
        }
        if words.contains("noTrash") { app.chatTrash = { _ in throw CocoaError(.fileWriteNoPermission) } }
        let gone: @MainActor () async -> Bool = { true }
        window.beginHangarSheet { end in
            let model = DeleteChatModel(app: app, task: app.archivedTasks[n], removeCopy: words.contains("copy") ? gone : nil) { how in
                uiLog.info("deleteChat: \(String(describing: how), privacy: .public)")
                end(.OK)
            }
            Self.debugDeleteModel = model
            return DeleteChatSheet(model: model)
        }
    }
}
#endif
