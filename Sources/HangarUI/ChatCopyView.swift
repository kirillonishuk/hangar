import SwiftUI

/// The tab area of a chat whose copy is being made, or was not made (HD-205).
struct ChatCopyView: View {
    let app: AppState
    let task: UUID
    let phase: ChatCopyPhase
    /// The fetch takes long: it can be left out. Usually it is over before the button would be read.
    @State private var slow = false

    /// The first look at the folder (a server's, maybe one still connecting) is not over at once: then it is told.
    @State private var lasting = false

    var body: some View {
        let _ = app.language
        Group {
            switch phase {
            case .checking: progress(" ").opacity(lasting ? 1 : 0)
            case .fetching: progress(L10n.copyFetching)
            case .creating(let entry): progress(entry.map(L10n.copyingEntry) ?? " ")
            case .failed(let failure): failed(failure)
            }
        }
        .padding(Theme.Space.s4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: task) {
            lasting = false
            try? await Task.sleep(for: .milliseconds(400))
            lasting = !Task.isCancelled
        }
    }

    /// Every line keeps its height: nothing moves from step to step.
    private func progress(_ step: String) -> some View {
        VStack(spacing: Theme.Space.s3) {
            HStack(spacing: Theme.Space.iconGap) {
                ProgressView().controlSize(.small)
                Text(verbatim: L10n.copyBeingMade).font(Theme.Typography.body.font()).foregroundStyle(Theme.ui.text2)
            }
            Text(verbatim: step)
                .font(Theme.Typography.secondary.font()).foregroundStyle(Theme.ui.text3)
                .lineLimit(1).truncationMode(.middle)
            let skippable = slow && phase == .fetching
            Button(L10n.createWithoutFetch) { app.chatCopies[task]?.model.cancelFetch() }
                .buttonStyle(.hangar())
                .opacity(skippable ? 1 : 0)
                .disabled(!skippable)
        }
        .task {
            try? await Task.sleep(for: .seconds(3))
            slow = !Task.isCancelled
        }
    }

    private func failed(_ failure: ChatCopy.Failure) -> some View {
        VStack(spacing: Theme.Space.s3) {
            Text(verbatim: L10n.copyNotMade).font(Theme.Typography.body.font(.semibold)).foregroundStyle(Theme.ui.text0)
            Text(verbatim: failure.reason).font(Theme.Typography.body.font()).foregroundStyle(Theme.ui.text2)
                .multilineTextAlignment(.center)
            if let details = failure.details, !details.isEmpty {
                Text(verbatim: details).font(Theme.Typography.mono.font()).foregroundStyle(Theme.ui.failedText)
                    .multilineTextAlignment(.center)
                    .wrappingError()
            }
            HStack(spacing: Theme.Space.s2) {
                Button(L10n.retry) { app.makeCopy(for: task) }
                    .buttonStyle(.hangar(.primary))
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("\(L10n.retry) — ⌘↩")
                if failure.withoutFetch {
                    Button(L10n.createWithoutFetch) { app.makeCopy(for: task, fetching: false) }.buttonStyle(.hangar())
                }
                Button(L10n.startInProjectFolder) { app.startInProjectFolder(task) }
                    .buttonStyle(.hangar())
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .help("\(L10n.startInProjectFolder) — ⇧⌘↩")
            }
        }
        .frame(maxWidth: Theme.sheetWidth)
    }
}
