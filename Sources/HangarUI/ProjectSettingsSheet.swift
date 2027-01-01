import AppKit
import Exec
import Git
import SwiftUI
import Workspace

struct PathInputError: Error, Equatable { let message: String }

/// «Копировать в worktree» (nil = the default list) and «Команда после создания» as the sheet saves them.
struct WorktreeSetup: Equatable { var copy: [String]?; var command: String? }

/// The comma-separated field → entries; blank ones dropped.
func worktreeCopyInput(_ text: String) -> [String] {
    text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
}

/// The «копии внутри проекта» notice: a project whose stored folder for copies is inside it (set before HD-121 refused that).
func worktreesInsideNoticeShown(_ project: Project) -> Bool {
    guard let root = project.worktreeRoot else { return false }
    return worktreeRootInsideProject(root, project: project.path, local: project.host == nil)
}

/// A typed folder for copies that the sheet refuses: inside the project (`path`, as typed), unless it is the folder already
/// stored (existing copies keep working; the notice offers the move instead).
func worktreeRootRefused(_ root: String?, stored: String?, path: String, remote: Bool) -> Bool {
    guard let root, lexicalPath(root) != stored.map(lexicalPath) else { return false }
    return worktreeRootInsideProject(root, project: path, local: !remote)
}

/// «Папка worktree» input: blank → nil (default folder), `~` expanded (`remote`: not — this Mac's home is not the server's),
/// a relative path is an error.
@MainActor func worktreeRootInput(_ text: String, remote: Bool = false) -> Result<String?, PathInputError> {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .success(nil) }
    let expanded = remote ? trimmed : (trimmed as NSString).expandingTildeInPath
    return expanded.hasPrefix("/") ? .success(expanded) : .failure(PathInputError(message: L10n.pathMustBeAbsolute))
}

/// Project settings (sheet 640, HD-157: room for the actions' command): name, path with «Choose…», default base branch and worktree folder (git projects only).
/// A missing folder is shown as an error and nothing is saved. A remote project: paths are typed (no «Choose…»),
/// the folder is checked on its host.
struct ProjectSettingsSheet: View {
    let project: Project
    let git: Git
    let runner: Runner
    let onSave: (_ name: String, _ path: String, _ baseBranch: String?, _ worktreeRoot: String?, _ setup: WorktreeSetup) -> Void
    let onCancel: () -> Void
    /// Applied on «Сохранить», only when changed.
    var onNotifications: (ProjectNotifications) -> Void = { _ in }
    /// Applied on «Сохранить», only when changed.
    var onNewChatsInCopy: (Bool) -> Void = { _ in }
    /// «Хранить рядом с проектом»: applied at once (blank folder = the default one next to the project).
    var onKeepWorktreesBeside: () -> Void = {}
    /// «Действия» (HD-133): own actions and hidden repository ones, applied on «Сохранить» only when changed; `loadRepo`
    /// reads the project folder's `.hangar/actions.json`, `discover` its suggestions (when the «Добавить» picker opens).
    var onActions: ([ProjectAction], [String]) -> Void = { _, _ in }
    var loadRepo: () async -> RepoActions = { RepoActions() }
    var discover: () async -> [ActionSuggestionGroup] = { [] }
    @State private var actionRows: [ActionDraft]
    @State private var hiddenActions: [String]
    @State private var repo = RepoActions()
    @State private var actionsError: ActionInputError?
    /// Worktrees inside the repository git doesn't ignore (HD-134), and the click that hides them locally (nil — done).
    /// Read while drawing: git may answer after the sheet is shown.
    var notIgnored: () -> [String] = { [] }
    var onHideFromGit: () async -> String? = { nil }
    @State private var hideFromGit: HideFromGit = .offered
    private enum HideFromGit: Equatable { case offered, running, done, failed(String) }

    @State private var name: String
    @State private var path: String
    @State private var baseBranch: String?
    @State private var newChatsInCopy: Bool
    @State private var worktreeRoot: String
    @State private var copyText: String
    @State private var setupCommand: String
    @State private var notifications: ProjectNotifications
    /// A project without its own list / command shows its package manager's defaults (the list: only what exists in
    /// the main checkout, prefilled; the command: a placeholder, never run unless saved); saved unchanged, they stay nil.
    @State private var defaults: WorktreeDefaults?
    @State private var suggestedCopy: String?
    @State private var error: String?
    /// The server is not connected: not the path's fault, so not under it (below the card).
    @State private var offline: String?
    @State private var rootError: String?
    /// «Хранить рядом с проектом» was clicked: the notice is gone and the old inside folder is no longer accepted as stored.
    @State private var keptBeside = false
    /// nil until git has answered; the git-only rows appear only for a repository with commits.
    @State private var isGit: Bool?
    /// Why the copy settings are absent: not a repository, or no commits yet.
    private let noCopiesNote: String?
    @State private var branches: [Branch] = []
    @State private var defaultBase: String?
    @State private var branchesError: String?
    @FocusState private var focus: Field?
    private enum Field: Hashable { case name, path, root, copy, setup, actionName(UUID), actionCommand(UUID) }

    /// `known`: the project's repository probe, so the git-only card is there (or its absence explained) from the first frame.
    init(project: Project, git: Git, runner: Runner, known: NewTaskModel.Availability? = nil,
         onSave: @escaping (_ name: String, _ path: String, _ baseBranch: String?, _ worktreeRoot: String?, _ setup: WorktreeSetup) -> Void,
         onNotifications: @escaping (ProjectNotifications) -> Void = { _ in },
         onNewChatsInCopy: @escaping (Bool) -> Void = { _ in },
         onKeepWorktreesBeside: @escaping () -> Void = {},
         onActions: @escaping ([ProjectAction], [String]) -> Void = { _, _ in },
         loadRepo: @escaping () async -> RepoActions = { RepoActions() },
         discover: @escaping () async -> [ActionSuggestionGroup] = { [] },
         notIgnored: @escaping () -> [String] = { [] }, onHideFromGit: @escaping () async -> String? = { nil },
         onCancel: @escaping () -> Void) {
        self.notIgnored = notIgnored
        self.onHideFromGit = onHideFromGit
        self.onActions = onActions
        self.loadRepo = loadRepo
        self.discover = discover
        _actionRows = State(initialValue: (project.actions ?? []).map(ActionDraft.init))
        _hiddenActions = State(initialValue: project.hiddenActions ?? [])
        self.onNotifications = onNotifications
        self.onNewChatsInCopy = onNewChatsInCopy
        self.onKeepWorktreesBeside = onKeepWorktreesBeside
        self.project = project
        self.git = git
        self.runner = runner
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: project.name)
        _path = State(initialValue: project.path)
        _baseBranch = State(initialValue: project.lastBaseBranch)
        _newChatsInCopy = State(initialValue: project.newChatsInCopy)
        _worktreeRoot = State(initialValue: project.worktreeRoot ?? "")
        _copyText = State(initialValue: project.worktreeCopy?.joined(separator: ", ") ?? "")
        _setupCommand = State(initialValue: project.setupCommand ?? "")
        _notifications = State(initialValue: project.notifications)
        switch known {
        case .ready: _isGit = State(initialValue: true)
        case .notRepository, .noCommits: _isGit = State(initialValue: false)
        default: break
        }
        noCopiesNote = known == .notRepository ? L10n.notGitNoCopies : known == .noCommits ? L10n.copyNeedsCommit : nil
    }

    private var remote: Bool { project.host != nil }

    private var canSave: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L10n.projectSettings, subtitle: project.name)

            card.padding(.top, Theme.sheetNameTop)
            messages

            SheetFooter {
                Button(L10n.cancel, action: onCancel)
                    .buttonStyle(.hangar(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(L10n.save, action: save)
                    .buttonStyle(.hangar(.primary))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSave)
            }
        }
        .sheetFrame(width: Theme.projectSettingsWidth)
        .onAppear { focus = .name }
        .task { await loadGit() }
        .task { repo = await loadRepo() }
    }

    // MARK: Card

    /// One card of rows (DESIGN.md «Правила»): name, path + «Выбрать…», then the git-only rows.
    private var card: some View {
        VStack(spacing: Theme.sheetGap) {
            CardSection(title: L10n.sectionProjectTitle) { projectRows }
            VStack(alignment: .leading, spacing: 0) {
                ProjectActionsSection(rows: $actionRows, hidden: $hiddenActions, repo: repo, error: actionsError, discover: discover,
                                      submit: save)
            }
            if isGit == true { CardSection(title: L10n.worktreeLabel) { worktreeRows } }
        }
    }

    @ViewBuilder private var projectRows: some View {
            CardRow(label: L10n.projectName, first: true) {
                TextField("", text: $name)
                    .focused($focus, equals: .name)
                    .onSubmit(save)
                    .inputField(focused: focus == .name)
            }
            CardRow(label: L10n.projectPath, note: error, failed: true) {
                pathField($path, placeholder: "", field: .path, invalid: error != nil)
                    .onChange(of: path) { error = nil }
                if !remote { Button(L10n.chooseEllipsis, action: choose).buttonStyle(.hangar(.secondary)).fixedSize() }
            }
            CardRow(label: L10n.projectNotificationsTitle) {
                Segmented(selection: notifications, options: ProjectNotifications.allCases.map { ($0, L10n.notifySegment($0)) }) { notifications = $0 }
                Spacer(minLength: 0)
            }
    }

    @ViewBuilder private var worktreeRows: some View {
                CardRow(label: "", first: true, note: L10n.newChatsInCopyNote) {
                    Checkbox(L10n.newChatsInCopy, isOn: $newChatsInCopy)
                    Spacer(minLength: 0)
                }
                CardRow(label: L10n.defaultBranch, note: branchesError, failed: true) {
                    BranchPicker(selection: $baseBranch, branches: branches, defaultBase: defaultBase, taskBranches: [],
                                 defaultOption: L10n.branchAuto(defaultBase ?? "origin/HEAD"))
                    Spacer(minLength: 0)
                }
                CardRow(label: L10n.worktreeFolder, note: rootError ?? L10n.worktreeFolderNote, failed: rootError != nil) {
                    pathField($worktreeRoot, placeholder: defaultRootPlaceholder, field: .root, invalid: rootError != nil)
                        .onChange(of: worktreeRoot) { rootError = nil }
                    if !remote { Button(L10n.chooseEllipsis, action: chooseRoot).buttonStyle(.hangar(.secondary)).fixedSize() }
                }
                .help(L10n.worktreeRootHint(rootShown))
                CardRow(label: L10n.worktreeCopy, note: L10n.worktreeCopyNote) {
                    // Blank + no own list = the default list; an own empty list copies nothing (no placeholder).
                    TextField("", text: $copyText)
                        .modifier(CardPlaceholder(text: project.worktreeCopy == nil ? (defaults?.copy ?? []).joined(separator: ", ") : "",
                                                  shown: copyText.isEmpty))
                        .focused($focus, equals: .copy)
                        .onSubmit(save)
                        .inputField(focused: focus == .copy, mono: true)
                }
                .help(L10n.worktreeCopyHelp)
                // The lockfile's suggestion explains itself; otherwise what the command is for, and an example.
                CardRow(label: L10n.setupCommand, note: suggestedCommand == nil ? L10n.setupCommandNote : L10n.setupCommandSuggested) {
                    // The lockfile's command is a placeholder only: it runs once typed in and saved (or turned on in the new-task sheet).
                    TextField("", text: $setupCommand)
                        .modifier(CardPlaceholder(text: suggestedCommand ?? L10n.setupCommandPlaceholder, shown: setupCommand.isEmpty))
                        .focused($focus, equals: .setup)
                        .onSubmit(save)
                        .inputField(focused: focus == .setup, mono: true)
                }
                .help(L10n.setupCommandHelp)
    }

    /// Under the card: the notices (a field's own error and explanation are under that field).
    @ViewBuilder private var messages: some View {
        if let offline { message(offline, Theme.ui.failed) }
        if isGit == false, let noCopiesNote { message(noCopiesNote, Theme.ui.text3) }
        if isGit == true {
            if !keptBeside, worktreesInsideNoticeShown(project) { insideNotice }
            let copies = notIgnored()
            if !copies.isEmpty, hideFromGit != .done { notIgnoredNotice(copies) }
        }
    }

    /// Copies inside the project git doesn't ignore (HD-134): what it costs, the exact `info/exclude` lines, and the one
    /// button that adds them — nothing is written unless it is clicked.
    private func notIgnoredNotice(_ copies: [String]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            Text(verbatim: L10n.worktreesNotIgnoredNotice(copies.joined(separator: ", ")))
                .font(Theme.Typography.secondary.font()).foregroundStyle(Theme.ui.text1)
                .lineLimit(nil)  // the sheet's rows are one line; this explanation is not
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: L10n.excludeWillAdd(excludeLines(for: copies).joined(separator: " ")))
                .font(Theme.Typography.secondary.font()).foregroundStyle(Theme.ui.text3)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
            if case .failed(let why) = hideFromGit { message(why, Theme.ui.failed) }
            Button(L10n.hideFromGitButtonLong) {
                hideFromGit = .running
                Task { hideFromGit = await onHideFromGit().map { .failed($0) } ?? .done }
            }
            .buttonStyle(.hangar(.secondary, .small))
            .fixedSize()
            .disabled(hideFromGit == .running)
        }
        .padding(.top, Theme.sheetMessageTop)
    }

    /// Existing copies stay where they are: only the folder for new ones changes (moving them is not offered, see HD-121).
    private var insideNotice: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            Text(verbatim: L10n.worktreesInsideNotice).font(Theme.Typography.secondary.font()).foregroundStyle(Theme.ui.text1)
                .fixedSize(horizontal: false, vertical: true)
            Button(L10n.keepWorktreesBeside) {
                keptBeside = true
                worktreeRoot = ""
                onKeepWorktreesBeside()
            }
            .buttonStyle(.hangar(.secondary, .small))
            .fixedSize()
            .help(L10n.keepWorktreesBesideHelp(remote ? defaultRootPlaceholder : abbreviatedHomePath(defaultRootPlaceholder)))
        }
        .padding(.top, Theme.sheetMessageTop)
    }

    private func message(_ text: String, _ color: Color) -> some View {
        Text(verbatim: text).font(Theme.Typography.secondary.font()).foregroundStyle(color)
            .lineLimit(Theme.errorMaxLines)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, Theme.sheetMessageTop)
    }

    /// The lockfile's command while the project has none of its own: a placeholder, never saved or run as is.
    private var suggestedCommand: String? { project.setupCommand == nil ? defaults?.command : nil }

    /// A path in a card row: unfocused, `~` + cut in the middle so the last components show (full path in the tooltip);
    /// focused, the full text, editable and scrolling. The field stays underneath (only its text is hidden), so nothing moves.
    private func pathField(_ text: Binding<String>, placeholder: String, field: Field, invalid: Bool) -> some View {
        let focused = focus == field
        let value = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let full = value.isEmpty ? placeholder : (remote ? value : (value as NSString).expandingTildeInPath)
        let shown = remote ? full : abbreviatedHomePath(full)
        return TextField("", text: text)
            .foregroundStyle(focused ? Theme.ui.inputText : .clear)
            .focused($focus, equals: field)
            .onSubmit(save)
            .overlay(alignment: .leading) {
                // The same plain field (not a `Text`): identical baseline and inset to the editor, so focus doesn't move the text.
                GeometryReader { geo in
                    TextField("", text: .constant(middleTruncatedPath(shown, maxLength: Int((geo.size.width - Theme.fieldTextInset) / Self.monoCharWidth))))
                        .foregroundStyle(value.isEmpty ? Theme.ui.inputPlaceholder : Theme.ui.inputText)  // inside the field's, so it wins
                        .focusable(false)
                        .frame(maxHeight: .infinity, alignment: .leading)
                }
                .opacity(focused && !value.isEmpty ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .inputField(focused: focused, mono: true, invalid: invalid)
            .help(full)
    }

    /// A `TextField` prompt ignores its colour here and reads as a value: the placeholder is drawn over the field instead.
    private struct CardPlaceholder: ViewModifier {
        let text: String
        let shown: Bool

        func body(content: Content) -> some View {
            content.overlay(alignment: .leading) {
                Text(verbatim: text)
                    .font(Theme.Input.font(mono: true))
                    .foregroundStyle(Theme.ui.inputPlaceholder)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(false)
            }
        }
    }

    /// One character of the card's monospaced font (the cut is counted in characters).
    private static let monoCharWidth = ("0" as NSString).size(withAttributes:
        [.font: Theme.Input.nsFont(mono: true)]).width

    /// Default worktree folder for the current project path.
    private var defaultRootPlaceholder: String {
        let typed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return defaultWorktreeRoot(projectPath: remote ? typed : (typed as NSString).expandingTildeInPath)
    }

    /// The folder new worktrees go to, as typed now (the default one while the field is blank or invalid).
    private var rootShown: String {
        if case .success(let root?) = worktreeRootInput(worktreeRoot, remote: remote) { return root }
        return defaultRootPlaceholder
    }

    /// Reads branches without fetching, then fills what the project leaves to its package manager's defaults.
    private func loadGit() async {
        guard await loadBranches() else { isGit = false; return }
        guard project.worktreeCopy == nil || project.setupCommand == nil else { isGit = true; return }
        let found = WorktreeDefaults(lockfiles: (try? await git.lockfiles()) ?? [])
        defaults = found
        isGit = true  // after the defaults: the suggestion hint comes with the rows, not a moment later
        guard project.worktreeCopy == nil, let entries = try? await git.ignoredEntries() else { return }
        let present = found.copy.filter { !matchIgnored([$0], entries).isEmpty }.joined(separator: ", ")
        suggestedCopy = present
        if copyText.isEmpty { copyText = present }
    }

    /// Reads branches without fetching; false: not a repository with commits.
    private func loadBranches() async -> Bool {
        guard (try? await git.isRepository()) == true, await git.hasCommits() else { return false }
        do { branches = try await git.listBranches() } catch {
            branchesError = (error as? GitError)?.errorDescription ?? error.localizedDescription
        }
        defaultBase = try? await git.defaultBranch()
        return true
    }

    private func commit(_ name: String, _ path: String, _ base: String?, _ root: String?, _ setup: WorktreeSetup) {
        if notifications != project.notifications { onNotifications(notifications) }
        if newChatsInCopy != project.newChatsInCopy { onNewChatsInCopy(newChatsInCopy) }
        if case .success(let actions) = projectActionsInput(actionRows),
           actions != (project.actions ?? []) || hiddenActions != (project.hiddenActions ?? []) { onActions(actions, hiddenActions) }
        onSave(name, path, base, root, setup)
    }

    private func save() {
        guard canSave else { return }
        if case .failure(let e) = projectActionsInput(actionRows) { actionsError = e; return }
        actionsError = nil
        var root: String?
        var setup = WorktreeSetup(copy: project.worktreeCopy, command: project.setupCommand)  // hidden rows keep what is stored
        if isGit == true {
            setup = WorktreeSetup(copy: project.worktreeCopy == nil && copyText == (suggestedCopy ?? "") ? nil : worktreeCopyInput(copyText),
                                  command: project.setupCommand == nil && setupCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : setupCommand)
            switch worktreeRootInput(worktreeRoot, remote: remote) {
            case .success(let value): root = value
            case .failure(let e): rootError = e.message; return
            }
            let typedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
            if worktreeRootRefused(root, stored: keptBeside ? nil : project.worktreeRoot,
                                   path: remote ? typedPath : (typedPath as NSString).expandingTildeInPath, remote: remote) {
                rootError = L10n.worktreeRootInsideProject(remote ? defaultRootPlaceholder : abbreviatedHomePath(defaultRootPlaceholder))
                return
            }
        } else {
            root = project.worktreeRoot  // hidden rows keep what is stored
        }
        let typed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = remote ? typed : (typed as NSString).expandingTildeInPath
        let base = isGit == true ? baseBranch : project.lastBaseBranch
        guard remote else {
            guard folderExists(trimmed) else { error = L10n.folderMissing(trimmed); return }
            commit(name, trimmed, base, root, setup)
            return
        }
        // Nothing is saved unless the host says the folder is there; a host that isn't connected says so.
        offline = nil
        Task {
            do {
                guard trimmed.hasPrefix("/"), try await directoryExists(trimmed, runner: runner) else { error = L10n.folderMissing(trimmed); return }
            } catch RemoteHostError.notConnected(let host) {
                offline = L10n.hostOffline(host); return
            } catch {
                self.error = L10n.folderMissing(trimmed); return
            }
            commit(name, trimmed, base, root, setup)
        }
    }

    private func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        // The folder itself, else its nearest existing parent: a missing directoryURL makes the panel fall back elsewhere.
        panel.directoryURL = URL(fileURLWithPath: panelStartDirectory(worktreeRoot, fallback: defaultRootPlaceholder, exists: folderExists),
                                 isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url { worktreeRoot = url.path }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        // The current folder's parent, with the folder itself selected.
        let current = panelStartDirectory(path, fallback: project.path, exists: folderExists)
        panel.directoryURL = current == "/" ? URL(fileURLWithPath: "/") : URL(fileURLWithPath: current, isDirectory: false)
        // Modal over the sheet: a sheet can't host another sheet-modal panel.
        if panel.runModal() == .OK, let url = panel.url { path = url.path }
    }
}
