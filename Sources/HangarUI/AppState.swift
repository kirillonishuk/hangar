import AgentStatus
import AppKit
import ControlServer
import Exec
import FileOps
import GhosttyBridge
import Git
import History
import Integration
import Observation
import os
import Power
import Usage
import UserNotifications
import Workspace

/// An OSC title without the agent's leading status glyph (Claude's «✳ JS-14684», braille spinners «⠋ …», «✻ ✶ ✢ ·»):
/// the tab and pane header already show the agent's icon and status dot.
func terminalTitle(_ raw: String) -> String {
    func glyph(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        // Only the agents' status glyphs: a real title's leading `*`, ★ or ☀ stays.
        case 0x2800...0x28FF,  // braille spinners
             0x25D0...0x25D5,  // circle spinners: ◐ ◑ ◒ ◓ ◔ ◕
             0x2733, 0x273B, 0x2736, 0x2722, 0x273D, 0x273A, 0x2739, 0x2737, 0x2738,  // Claude: ✳ ✻ ✶ ✢ ✽ ✺ ✹ ✷ ✸
             0x2022, 0x00B7, 0x2219, 0x22C5:  // • · ∙ ⋅
            true
        default: u.properties.isWhitespace || u.value == 0xFE0F
        }
    }
    return String(String.UnicodeScalarView(raw.unicodeScalars.drop(while: glyph))).trimmingCharacters(in: .whitespaces)
}

public let uiLog = Logger(subsystem: "dev.hangar", category: "UI")

/// Single source of UI truth. Every model change goes through `perform`, which schedules a debounced save.
@MainActor @Observable public final class AppState {
    public private(set) var state: WorkspaceState
    /// Changed live from Settings (each change is also written to `configURL`).
    public private(set) var config: HangarConfig {
        didSet {
            if config.keepAwake != oldValue.keepAwake { updateKeepAwake() }
            if config.dockBadge != oldValue.dockBadge { updateDockBadge() }
            if config != oldValue { onBannerPolicy?() }
        }
    }
    /// Runtime-only (not persisted): last terminal title per leaf.
    var leafTitles: [UUID: String] = [:]
    /// True while the sidebar width animates between rail and expanded.
    var sidebarAnimating = false
    /// Adaptive window (HD-162), not saved: the window is too narrow for the inspector / for the expanded sidebar.
    var autoHidesInspector = false
    var autoRailsSidebar = false
    /// The user showed that panel in a window too narrow for it: it stays until hidden or until the window fits it.
    var keepsInspector = false
    var keepsSidebar = false
    /// What the user had chosen before showing it: hiding it again in that window is no new choice.
    @ObservationIgnored private var inspectorBeforeKept = false
    @ObservationIgnored private var railBeforeKept = false
    /// What is on screen: the saved flags, «Только чат» and the adaptive window together.
    var inspectorShown: Bool { state.inspectorVisible && !state.chatOnly && !autoHidesInspector }
    var sidebarRail: Bool { state.sidebarCollapsed || state.chatOnly || autoRailsSidebar }
    /// Set while a project tab is dragged: Esc puts it back.
    @ObservationIgnored var cancelProjectDrag: (() -> Void)?
    /// Grows with every explicit choice of a project, also of the selected one: its tab scrolls into sight.
    var projectChoice = 0
    /// ⌃⌘P and ⌘O: the menus of the window bar's «⌄» and «+» (set by `ProjectTabsView`).
    @ObservationIgnored var showProjectsMenu: (() -> Void)?
    /// «Показать» in the rows of the automatic deletion: their sheet on the main window.
    @ObservationIgnored var showCleanupList: (() -> Void)?
    @ObservationIgnored var showAddProjectMenu: (() -> Void)?
    /// Row or tab currently edited inline (F2 / double-click).
    var renaming: ActionTarget?
    /// Agent state per leaf (hooks + terminal fallbacks); in memory only.
    var statuses = StatusBoard() {
        didSet {
            updateKeepAwake()
            updateDockBadge()
        }
    }
    /// The agents' last finished actions as the rows show them, at most one change a second (HD-204); in memory only.
    var steps: [UUID: AgentStep] = [:]
    @ObservationIgnored var stepQueue = StepQueue()
    /// Claude subagents per agent leaf, from hooks only (spec agent-subagents); in memory only.
    var subagents: [UUID: SubagentList] = [:] {
        didSet { updateKeepAwake() }
    }
    /// The project whose «Архив» is open in the sidebar; another tab's stays closed.
    var archiveShown: UUID?
    /// The main window can be seen (set by `InspectorWatch`): otherwise the rows' minutes stand still.
    var windowOnScreen = true
    /// The inspector's «Субагент» view (spec agent-subagents §5); nil — the inspector shows its segment.
    var subagentPanel: SubagentViewerModel?
    /// The panel was just opened by a click: Esc closes it until a key goes on to a terminal or field.
    @ObservationIgnored var subagentPanelJustOpened = false
    /// Sets the Dock badge text ("" clears it); set by the window controller, nil in tests and `swift run` without it.
    @ObservationIgnored var onDockBadge: ((String) -> Void)?
    /// macOS's notification permission for the settings page; nil without an app bundle (no row).
    @ObservationIgnored var notificationAuthorization: (() async -> UNAuthorizationStatus)?
    /// A new permission or question: bounce the Dock once if the app is inactive (set by the window controller).
    @ObservationIgnored var requestAttention: (() -> Void)?
    /// A leaf's attention changed or went (nil): notifications follow it.
    @ObservationIgnored var onAttention: ((UUID, Attention?) -> Void)?
    /// A sub-session finished, needs input or failed (HD-131): its banner (set by `Notifier.attach`).
    @ObservationIgnored var onSubSessionNotice: ((AgentNotice) -> Void)?
    /// The main window is on screen and the app active (set by the window controller; nil — never, as in tests).
    @ObservationIgnored var screenShown: (() -> Bool)?
    /// What `refreshSeen` found on screen last time.
    @ObservationIgnored var shownLeaves: Set<UUID> = []
    /// A leaf got focus: its delivered banner is no longer needed.
    @ObservationIgnored var onLeafSeen: ((UUID) -> Void)?
    /// Mute, project mode or a notification setting changed: delivered banners no longer allowed go.
    @ObservationIgnored var onBannerPolicy: (() -> Void)?
    /// The badge text last handed to `onDockBadge`.
    @ObservationIgnored private var dockBadge = ""
    /// Sleep assertion while agents work (spec §5.2); tests swap it before the first event.
    @ObservationIgnored public lazy var keepAwake = KeepAwake()
    /// GitHub releases (HD-086); its record lives next to state.json. Nothing is read until `start()` (main.swift).
    @ObservationIgnored public lazy var updates: UpdateModel = {
        let model = UpdateModel(stateDir: URL(fileURLWithPath: (socketPath as NSString).deletingLastPathComponent))
        model.enabled = { [weak self] in self?.config.checkUpdates ?? false }
        return model
    }()
    /// Subscription limits from the statusline / codex; in memory only.
    var usage = UsageBoard()
    /// A leaf's agent turned `done` (the inspector refreshes the visible task's changes).
    @ObservationIgnored var onLeafDone: ((UUID) -> Void)?
    /// Limit thresholds crossed (Task 11).
    @ObservationIgnored var onUsageAlerts: (([UsageAlert]) -> Void)?
    /// A codex turn ended: time to refresh its limits (wired to `refreshCodexUsage(afterTurn: true)` in init).
    @ObservationIgnored var onCodexTurn: (() -> Void)?
    /// A host's master is up: waiting and detached leaves of that host launch (set by `TerminalArea`).
    @ObservationIgnored var onHostConnected: ((String) -> Void)?
    /// File tabs with unsaved edits (the tab's dot) and their tsserver status (the editor header), by editor leaf (HD-083).
    var editorDirty: Set<UUID> = []
    var editorLanguage: [UUID: LanguageStatus] = [:]
    /// File tabs showing an image, a player, a document or the binary notice instead of Monaco (HD-142, HD-174, HD-177):
    /// their header has no «Миникарта».
    var editorImage: Set<UUID> = []
    /// File tabs whose document may be opened in its app: «Открыть в приложении» in the header (HD-177).
    var editorOpenable: Set<UUID> = []
    /// The tab being shown right now doesn't take the keyboard from where it is (`openInEditor(focus: false)`).
    @ObservationIgnored var tabKeepsKeyboardOut = false
    /// Moves an existing file tab's cursor (a line and column) and focuses it; set by `TerminalArea`.
    @ObservationIgnored var onOpenInEditor: ((UUID, String, Int?, Int?) -> Void)?
    /// Esc in an inspector list: the keyboard goes back to the active terminal (HD-161).
    @ObservationIgnored var focusTerminal: (() -> Void)?
    /// A chooser's «Редактор»: the ⌘P file picker for that pane (set by the window controller).
    @ObservationIgnored var onChooseEditor: ((UUID) -> Void)?
    /// Settings → Appearance changed: every editor and diff page restyles (set by `TerminalArea`).
    @ObservationIgnored var onEditorAppearance: ((EditorAppearance) -> Void)?
    /// Unsaved files of an editor leaf (set by `TerminalArea`, which holds the editors).
    @ObservationIgnored var editorUnsaved: ((UUID) -> [String])?
    /// Where the tab/pane being dragged would drop (zone shown), else nil.
    var paneDropTarget: PaneDropTarget?
    /// A tab drag moved / ended (set by the window's `PaneDragController`): true while it is the pane drop's.
    @ObservationIgnored var paneDragMoved: ((PaneDragSource, CGPoint) -> Bool)?
    @ObservationIgnored var paneDragEnded: ((PaneDragSource) -> Bool)?
    /// The drag gesture went away without ending (SwiftUI drops `onEnded` on deactivation, a sheet, …).
    @ObservationIgnored var paneDragCancelled: (() -> Void)?
    /// The selected session's tabs in window points from the top-left (set by the tab bar): a pane's slot when dropped there.
    @ObservationIgnored var tabFrames: [UUID: CGRect] = [:]
    /// A pane is dragged over the tab bar at this window x (set by the tab bar): it scrolls near its edges.
    @ObservationIgnored var tabBarAutoScroll: ((CGFloat) -> Void)?
    /// TS/JS language features of the editors (tsserver, HD-082).
    @ObservationIgnored lazy var languages: Languages = makeLanguages()
    /// `node` from the login shell, looked up once (HD-082).
    @ObservationIgnored var localNode: Task<String?, Never>?
    /// The login shell's PATH, looked up once (language servers, HD-090).
    @ObservationIgnored var loginPath: Task<String?, Never>?
    /// Asks before the diff tab drops an edited buffer (set by `TerminalArea` with the diff editor).
    @ObservationIgnored var confirmLeaveDiff: ((@escaping () -> Void) -> Void)?
    /// Diff tabs with an edited, unsaved working file (quitting asks).
    @ObservationIgnored var diffUnsaved: (() -> Int)?
    /// Full paths of the diff tabs' edited, unsaved working files (a revert refuses them, HD-156).
    /// The one of this chat's diff.
    @ObservationIgnored var diffUnsavedPath: ((UUID) -> String?)?
    @ObservationIgnored var diffUnsavedPaths: (() -> [String])?
    /// A destructive confirmation sheet (message, info, button, then on confirm) — set by the window.
    @ObservationIgnored var confirmDestructive: ((String, String, String, @escaping () -> Void) -> Void)?
    /// The toast with «Вернуть» (message, then on «Вернуть») — set by the window (HD-156).
    @ObservationIgnored var undoToast: ((String, @escaping () -> Void) -> Void)?
    /// A plain toast — set by the window (HD-173, HD-175).
    @ObservationIgnored var showToast: ((String) -> Void)?
    /// The editor pane of a file tab, if it was shown (set by `TerminalArea`): it follows its moved file (HD-175).
    @ObservationIgnored var editorPane: ((UUID) -> EditorPane?)?
    /// The Trash and the pasteboard of the «Файлы» tree (tests use their own).
    @ObservationIgnored var fileTrash = FileOps.systemTrash
    @ObservationIgnored var pasteboard = NSPasteboard.general
    /// Files / Changes of the visible task (stage 4).
    let inspector = InspectorModel()
    /// `+N −M` of the sidebar's session rows.
    /// Live HEAD of each chat (HD-114).
    let branchModel = BranchModel()
    /// Where each worktree chat's copy is, by its repository's worktree list (checked, not assumed: a moved copy's old
    /// folder inside the main checkout would show the main checkout's branch and files).
    var worktreePlaces: [UUID: WorktreePlace] = [:]
    /// The running check of each project's worktrees; one at a time.
    @ObservationIgnored var worktreeChecks: [UUID: Task<Void, Never>] = [:]
    /// Projects asked to check again while their check ran: it reruns once after.
    @ObservationIgnored var worktreeRechecks: Set<UUID> = []
    /// Each project's last `git worktree list` ([] — never answered): where agents work, nested copies (HD-134).
    var worktreeLists: [UUID: [WorktreeEntry]] = [:]
    /// The last `cwd` each agent leaf's hooks reported (HD-134); terminal links resolve against it first (HD-173).
    @ObservationIgnored var agentCwds: [UUID: String] = [:]
    /// Chats whose agent works in another worktree of the project (HD-134), and the «Скрыть» clicks («<chat>|<path>»).
    var agentElsewhere: [UUID: WorktreeEntry] = [:]
    var hiddenAgentPlaces: Set<String> = []
    /// Chats made at once (⌘N) and not yet asked anything: the only ones told that their folder is busy (HD-183). The value:
    /// the project can have copies. «Скрыть» and the first prompt take a chat out.
    /// shortcut: in memory only, a restart drops the hint; persist if it is missed.
    var freshChats: [UUID: Bool] = [:]
    /// Worktrees inside each project's repository git doesn't ignore, relative to its top level (HD-134).
    var unignoredCopies: [UUID: [String]] = [:]
    /// Relinked claude tabs whose conversation is being copied before they launch (HD-122), and those whose copy failed
    /// (they launch without it).
    @ObservationIgnored var transcriptSyncs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var transcriptSyncFailed: Set<UUID> = []
    /// Where each claude tab's current conversation began, until its first prompt puts it on the chat's list (HD-192).
    @ObservationIgnored var conversationStarts: [UUID: (id: String, origin: ChatConversation.Origin?)] = [:]
    /// Conversations may be moved to the Trash (HD-192): only the launcher that holds the single-instance lock turns it on.
    @ObservationIgnored public var conversationRemovalAllowed = false
    @ObservationIgnored var removingChats: Set<UUID> = []
    /// On their way to the Trash right now: no tab starts on one.
    var movingConversations: Set<String> = []
    /// Quitting is agreed to: no other chat starts on its way.
    @ObservationIgnored var quitting = false
    /// Where a removal cut short left conversation files (found once, at launch), for its row.
    var interruptedRemoval: String?
    /// Claude sessions running on this Mac; nil — no answer, which never means «none». Injectable for tests.
    @ObservationIgnored lazy var askClaudeAgents: @MainActor () async -> [RunningClaude]? = { [weak self] in await self?.queryClaudeAgents() }
    @ObservationIgnored var agentLeavePoll: Duration = .milliseconds(100)
    /// Where a chat's conversations go; a DEBUG build has no way to the real Trash.
    @ObservationIgnored public var chatTrash: @Sendable (String) throws -> Void = { path in
        #if DEBUG
        throw CocoaError(.featureUnsupported)
        #else
        _ = try FileOps.systemTrash(path)
        #endif
    }
    /// Tests stop a removal after any step.
    @ObservationIgnored var removalStep: @Sendable (ChatRemovalStep) throws -> Void = { _ in }
    /// A leaf's conversation copy finished: the window starts the waiting leaf again.
    @ObservationIgnored var onTranscriptSynced: ((UUID) -> Void)?
    /// A remote project's last definite repository probe: its sheets open with it at once, no ssh round trip first (HD-122).
    @ObservationIgnored var repoProbes: [UUID: NewTaskModel.Probe] = [:]
    #if DEBUG
    /// Debug hook: the sidebar row drawn as hovered (snapshots can't hover).
    var debugHover: ActionTarget?
    /// «⌄» of the window bar drawn as hovered.
    var debugHoverMore = false
    var debugHoverTabs = false
    /// Debug hook: a tab drag fed to the tab strip as its gesture would (tab, x translation, pointer; nil pointer = end).
    /// An inactive window drops synthetic clicks, so `mouse` can't start one.
    @ObservationIgnored var debugProjectDrag: ((UUID, CGFloat?) -> Void)?
    /// Scrolls the project tabs when given an offset; the offset they stand at.
    @ObservationIgnored var debugProjectScroll: ((CGFloat?) -> CGFloat)?
    @ObservationIgnored var debugTabDrag: ((UUID, CGFloat, CGPoint?) -> Void)?
    #endif
    /// The inspector's Git tab (fed by `InspectorWatch` like the inspector).
    let gitPanel = GitPanelModel()
    /// The inspector's Search tab (find in files, HD-091).
    let search = SearchModel()
    /// Files of the focused host-terminal leaf (HD-124).
    let remoteFiles = RemoteFilesModel()
    /// Host terminal leaves launched with the folder hook (HD-124), with the launch time.
    @ObservationIgnored var hookedLeaves: [UUID: Date] = [:]
    /// Host terminal leaves whose hooked login failed: they log in plain (HD-124).
    @ObservationIgnored var plainLeaves: Set<UUID> = []
    /// Suspected hook failures per host in this run; the second one marks the host `noHook`.
    @ObservationIgnored var hookSuspects: [String: Int] = [:]
    /// A hook failure shows within this long of the launch (password typing included).
    @ObservationIgnored var hookFailWindow: TimeInterval = 20
    @ObservationIgnored var hookClock: () -> Date = Date.init
    /// `ssh -G` of a host (tests and debug runs: the fake ssh's).
    @ObservationIgnored var sshResolve: (_ host: String, _ sshPath: String) -> [String: String]? = { sshResolvedOptions(host: $0, sshPath: $1) }
    /// The temporary diff tab per task (decision HD-044); in memory only, never in `state.json`.
    var diffTabs: [UUID: DiffTab] = [:] {
        didSet { refreshSeen() }  // leaving the diff tab shows the chat's tabs again (HD-135)
    }
    @ObservationIgnored let diffCache = DiffContentCache()
    /// «Просмотрено» marks per task: Changes path → `viewStamp` when marked (HD-151); in memory, kept while the app runs.
    var viewedFiles: [UUID: [String: String]] = [:]
    /// Editor panes showing a rendered HTML / Markdown / SVG file over Monaco (HD-151): no minimap switch then.
    var editorRendered: Set<UUID> = []
    /// Panes showing a local page (HD-176), by leaf: their header is the page's.
    var pages: [UUID: PageStatus] = [:]
    /// Pages a program put on screen (HD-176): no keys reach them until the user clicks one, goes to its pane or comes back to its tab.
    @ObservationIgnored var quietPages: Set<UUID> = []
    /// Whether a page's folder outside the chat's is a broad one, as of its last load: the header and every sync ask, and the answer lists the folder.
    @ObservationIgnored var broadPageFolders: [String: Bool] = [:]
    /// `now` for limits and limit-red dots: advanced on app activation, popover open, ↻ and new data — no ticking clock.
    var usageClock = Date()
    var limitsPopoverShown = false
    var inboxShown = false
    /// `now` for «3 мин» in the inbox: taken when it opens, no ticking clock.
    var inboxClock = Date()
    /// «Сессии» (⌘Y) is shown instead of the session area, for `sessionsScope` (SessionsModel.swift).
    var sessionsViewVisible = false {
        didSet {
            if !sessionsViewVisible { sessionsPointer = nil }  // however it hides, no row stays hovered or chosen
            refreshSeen()
        }
    }
    var sessionsScope: SessionsScope = .all
    /// Its search text.
    var sessionsQuery = ""
    /// «Сессии проекта», the archived hint, a link: only this project, shown as a removable chip (HD-107).
    var sessionsProject: UUID?
    /// Its agent and state chips.
    var sessionsAgents: Set<HistoryAgent> = []
    var sessionsStates: Set<SessionsRowState> = []
    /// The row under the pointer and the keyboard's row; nil while hidden.
    var sessionsPointer: SessionsPointer?
    /// Reads codex limits; nil = codex not installed (no Codex row). Default: finds codex on first use.
    @ObservationIgnored var codexRead: (() async throws -> AgentUsage)?
    @ObservationIgnored var codexGate = CodexRefreshGate()
    /// The popover's «обновить»: a spinner while reading, an error line after a failed read.
    var codexRefresh = CodexRefreshState.idle
    /// Injectable for tests.
    @ObservationIgnored var clock: () -> Date = Date.init
    /// Closed chats deleted by themselves (HD-192): the period is in config.toml, everything else in state.json, written at once.
    @ObservationIgnored private(set) lazy var chatCleaner = ChatCleaner(
        app: self, stored: state.cleanup, period: { [unowned self] in config.deleteClosedChats },
        setPeriod: { [unowned self] new in
            if let new {
                try setConfig("delete_closed_chats", literal: String(new.rawValue)) { $0.deleteClosedChats = new }
            } else {
                try removeConfig("delete_closed_chats") { $0.deleteClosedChats = nil }
            }
        },
        save: { [unowned self] new in
            perform { $0.cleanup = new }
            saveNow()
        })
    @ObservationIgnored var beep: () -> Void = { NSSound.beep() }
    @ObservationIgnored var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Finds the codex executable (login shell); injectable for tests.
    @ObservationIgnored lazy var findCodex: () async -> String? = { [userShell] in await resolveCodex(runner: .local, shell: userShell) }
    /// Uptime of the last popover close; a click within 0.3 s is that close's own mouse-up.
    @ObservationIgnored var limitsPopoverClosedAt: TimeInterval?
    @ObservationIgnored var inboxClosedAt: TimeInterval?
    /// The last lookup found no codex: look again on the next popover open.
    @ObservationIgnored var codexNotFound = false
    /// CLI/MCP `tasks create` calls in progress: like the new-task sheet's create, they hold off ⌘Q.
    private(set) var controlCreating = 0
    /// Copies are made one at a time per copies folder, whoever asks (HD-182).
    @ObservationIgnored let copyQueue = CopyQueue()
    /// The fetch before a copy made at once, one per repository (HD-205).
    @ObservationIgnored let copyFetches = CopyFetches()
    /// Seconds. A fetch over a working connection takes 1–3 s; a VPN that is off answers nothing for a minute and more.
    @ObservationIgnored var copyFetchLimit = 10
    /// The copies being made for chats that wait for them, and those that failed (HD-205).
    var chatCopies: [UUID: ChatCopy] = [:]
    /// The keyboard is in a text field: a tab that comes by itself doesn't take it. Set by the terminal area.
    @ObservationIgnored var typesInField: () -> Bool = { false }
    /// Starts, types into and reads terminals for CLI/MCP; set by the terminal area.
    @ObservationIgnored var terminals: TerminalAccess?
    /// Runtime only, never saved; not observed (written on keystrokes).
    @ObservationIgnored private var interaction: Interaction = .typing

    /// Last user interaction for F2; a clicked target that no longer exists counts as `.typing`.
    var lastInteraction: Interaction {
        guard case .chromeClick(let target) = interaction else { return .typing }
        let exists = switch target {
        case .task(let id): state.tasks.contains { $0.id == id }
        case .project(let id): project(id) != nil
        case .tab(let task, let tab): state.tasks.first { $0.id == task }?.tabs.contains { $0.id == tab } == true
        case .leaf(_, _, let leaf): location(ofLeaf: leaf) != nil
        }
        return exists ? interaction : .typing
    }

    /// Click on a sidebar row or tab: remembered as the F2 target; the keyboard stays where it was.
    func chromeClicked(_ target: ActionTarget) { interaction = .chromeClick(target) }

    /// A key event went on to a terminal or text field (called by the key monitor).
    func keyReachedTerminal() {
        if interaction != .typing { interaction = .typing }
        subagentPanelJustOpened = false
    }

    /// Hangar consumed a non-F2 shortcut (⌘T, ⌘D, …): the earlier row/tab click is no longer F2's target.
    func hangarShortcutConsumed() { keyReachedTerminal() }

    @ObservationIgnored private let store: StateStore
    @ObservationIgnored let socketPath: String
    /// Claude's freshest limits, shared with every control socket (Mac and hosts) so each chat's line shows them (HD-137).
    @ObservationIgnored let usageSnapshot: UsageSnapshot
    @ObservationIgnored let userShell: String
    /// First message from the new-task sheet, consumed when the leaf's surface starts (decision HD-029).
    @ObservationIgnored var pendingPrompts: [UUID: String] = [:]
    /// A new worktree's setup leaves (HD-058, HD-127) until they end or are relaunched: never saved, so a restart brings back
    /// no dead setup tab; one that ends without its code (Ctrl-C) is still marked failed.
    @ObservationIgnored var setupLeaves: Set<UUID> = []
    /// `.hangar/actions.json` per chat folder as last read (HD-133); the tab bar, menus and palette show these.
    var repoActions: [String: RepoActions] = [:]
    /// Action leaves being stopped by Hangar (restart, «Остановить»): their exit is not a failure; the value runs once they end.
    @ObservationIgnored var stoppingActions: [UUID: () -> Void] = [:]
    /// Asks before a `.hangar/actions.json` command runs for the first time or changed (name, command, then on «Запустить»).
    @ObservationIgnored var confirmActionRun: ((String, String, @escaping () -> Void) -> Void)?
    /// «Настроить действия…»: the project's settings.
    @ObservationIgnored var editActions: ((UUID) -> Void)?
    /// An action could not start (its folder is missing): title, details.
    @ObservationIgnored var actionFailed: ((String, String) -> Void)?
    /// Leaf → tabs it was launched under in this process (merge / move / detach); not saved: a relaunch gets the current tab.
    @ObservationIgnored var formerTabs: [UUID: Set<UUID>] = [:]
    /// Leaves from state.json, an unarchived task or an opened conversation: their first launch resumes.
    @ObservationIgnored var restoredLeaves: Set<UUID> = []
    /// The remote tmux kills the last `perform` started.
    @ObservationIgnored var lastKills: [Task<Void, Never>] = []
    /// Worktree folders being removed, shown over the chat area (HD-132).
    let worktreeRemovals = WorktreeRemovals()
    /// Pending wipes (HD-178): timers armed, running now, asked back by a restore; and what a finished one goes on with.
    @ObservationIgnored var scheduledRemovals: Set<UUID> = []
    @ObservationIgnored var runningRemovals: Set<UUID> = []
    /// Their folders left for good in this run; only the wipe goes on.
    @ObservationIgnored var givenUpRemovals: Set<UUID> = []
    @ObservationIgnored var cancelledRemovals: Set<UUID> = []
    /// Stops the check of a copy that runs now: by removal id, or by chat while its archive checks the copy.
    @ObservationIgnored var runningChecks: [UUID: () -> Void] = [:]
    /// Chats an «Отменить» or «Восстановить» is bringing back: an archive still checking their copies leaves those alone.
    @ObservationIgnored var returningTasks: Set<UUID> = []
    /// Chats being brought back from the archive now: seconds with a copy of their own (HD-204).
    var restoring: Set<UUID> = []
    /// Drawn rows of the sidebar's list that call for the user but are scrolled out of sight, and their chats.
    var outOfSight: [UUID: UUID] = [:]
    /// Runs the block once after the seconds (tests run it by hand).
    @ObservationIgnored var removalTimer: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, run in
        Task {
            try? await Task.sleep(until: .now + .seconds(delay), clock: .continuous)
            run()
        }
    }
    /// Sessions an archive is checking or stopping right now (HD-154): a second archive of one waits for nothing, it refuses.
    @ObservationIgnored var archivingTasks: Set<UUID> = []
    /// Called after every mutation (AppKit parts that don't use Observation sync from here).
    @ObservationIgnored var didChange: (() -> Void)?
    /// AppKit parts that build strings once (main menu) rebuild from here.
    @ObservationIgnored var languageDidChange: (() -> Void)?
    @ObservationIgnored let configURL: URL
    /// Past conversations («Сессии»), cached per file across scans.
    @ObservationIgnored let history = ConversationHistory()
    /// «Продолжить» of an empty session or a chooser: the folder's latest conversations from the last scan (in memory only).
    var recentByFolder: [String: [Conversation]] = [:]
    /// Agent integration files (Settings); DEBUG runs point them at temp copies (main.swift).
    /// Projects whose own status line Hangar overrides (HD-105), with problems; Settings lists them.
    var statuslineNotes: [StatuslineNote] = []
    /// Off in tests: syncing reads the agent's settings and writes into project folders (the launcher turns it on).
    @ObservationIgnored public var statuslineSync = false
    /// The last queued status line sync: the next one waits for it (`enqueueStatusline`).
    @ObservationIgnored var statuslineQueue: Task<Void, Never>?
    @ObservationIgnored public var claudeSettingsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    @ObservationIgnored public var codexConfigURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
    /// `CLAUDE_CONFIG_DIR` / `CODEX_HOME` from the login shell (they move the files above); nil keeps the URLs as set.
    /// An answer of nil: the shell said nothing, so nobody knows where the files are.
    @ObservationIgnored public lazy var findAgentDirs: (() async -> (claude: String?, codex: String?)?)? = { [userShell] in
        await resolveAgentDirs(runner: .local, shell: userShell)
    }
    /// Integrations by function (HD-111): marks, MCP, the questions waiting.
    let integrations = IntegrationStatus()
    /// The bundled `Contents/Helpers/hangar` the agents are pointed at; nil = nothing is written or asked (tests, `swift run`).
    @ObservationIgnored public var integrationCLI: String?
    /// The `hangar` every claude tab's own hooks call (`--settings`, HD-119), whatever the integration; nil — no such hooks.
    @ObservationIgnored public var tabHookCLI: String?
    /// The `open` on the PATH of this Mac's tabs (HD-176); nil — the system's.
    @ObservationIgnored public var openShim: OpenShim?
    /// Claude's `.claude.json` (MCP); nil = from `CLAUDE_CONFIG_DIR` or home. DEBUG runs pin it (main.swift).
    @ObservationIgnored public var claudeJSONURL: URL?
    @ObservationIgnored var integrationPathsCache: (claude: URL, codex: URL, claudeJSON: URL)?
    /// The login shell gave no answer: the paths above are a guess.
    @ObservationIgnored var agentDirsSilent = false
    /// The question to the login shell under way: whoever needs the answer waits for this one.
    @ObservationIgnored var askingAgentDirs: Task<(claude: URL, codex: URL, claudeJSON: URL), Never>?
    /// The agent's executable on this Mac (login shell, `agentExecutable`); injectable for tests.
    @ObservationIgnored lazy var findAgentCLI: (MCPAgent) async -> String? = { [weak self, userShell] agent in
        let command = await MainActor.run { self?.config.agentCommands[agent == .claude ? .claude : .codex] } ?? agent.rawValue
        let name = agentExecutable(command, agent: agent)
        #if DEBUG
        // Verification runs never start the real agents' `mcp add`: only an absolute `[agents]` command (a fake) is used.
        guard name.hasPrefix("/") else { return nil }
        #endif
        return await resolveCommand(name, runner: .local, shell: userShell)
    }
    /// `claude --version` on this Mac, asked anew before every write: claude updates itself, and it warns about hooks it
    /// doesn't know (HD-181). nil — not found or no answer; injectable for tests.
    @ObservationIgnored lazy var findClaudeVersion: @MainActor () async -> String? = { [weak self, userShell] in
        guard let cli = await self?.agentCLIPath(.claude) else { return nil }
        return await answer(within: .seconds(10)) {
            let r = try? await Runner.local.run(loginShellArgv([cli, "--version"], shell: userShell), NSHomeDirectory())
            return r?.status == 0 ? r.flatMap { claudeVersion($0.stdout) } : nil
        }
    }
    /// Runs the agents' `mcp add` / `mcp remove`; tests use a fake.
    @ObservationIgnored var mcpRunner: Runner = .local
    /// A sheet is asked for (the main window shows `integrations.ask`).
    @ObservationIgnored var onIntegrationAsk: (() -> Void)?
    /// An answer (or a host's decision) came: tabs waiting for it start.
    @ObservationIgnored var onIntegrationAnswered: (() -> Void)?
    /// An answer couldn't be saved: the main window says why.
    @ObservationIgnored var onIntegrationError: ((String) -> Void)?
    /// Connect upgrades an older `hangar-remote` and the Claude hooks on the server (HD-096); DEBUG: only with a fake ssh.
    @ObservationIgnored public var autoUpgradeRemote = true
    /// How long the tabs of a host wait for the list of its surviving sessions (HD-191), seconds.
    @ObservationIgnored var survivorsTimeout = 10.0
    /// ssh binary for remote hosts; DEBUG runs may point it at a fake (`HANGAR_SSH`, main.swift) before first use.
    @ObservationIgnored public var sshPath = "/usr/bin/ssh"
    /// The user's ssh config (read-only): its `Host` names fill the remote-project drop-down; DEBUG: `HANGAR_SSH_CONFIG`.
    @ObservationIgnored public var sshConfigPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config").path
    /// `Host` names of the ssh config for the SSH HOSTS section (HD-064); read at launch and on activation.
    var configHostList: [String] = []
    /// Leaves whose tmux session is to be killed once their host is connected again (closed/archived while offline).
    // shortcut: in memory only; a quit or the host's removal while offline leaves those sessions on the server.
    @ObservationIgnored var pendingKills: [String: Set<UUID>] = [:]
    /// `tabs send --wait` callers waiting for their leaf to turn `working`, by waiter token.
    @ObservationIgnored var workingWaiters: [UUID: (leaf: UUID, done: CheckedContinuation<Bool, Never>)] = [:]
    /// `tabs_wait` callers, woken when their leaf's status changes, by token.
    @ObservationIgnored var tabWaiters: [UUID: (leaf: UUID, wake: CheckedContinuation<Void, Never>)] = [:]
    /// The agent's last message of a turn per leaf (Stop, codex notify, a question): what `tabs_wait` returns; a new prompt clears it.
    @ObservationIgnored var lastAgentMessage: [UUID: String] = [:]
    /// Turn ends per leaf (Stop, codex notify, a question): `tabs_wait --next` waits for a newer one.
    @ObservationIgnored var turnEnds: [UUID: Int] = [:]
    /// Sub-sessions' done detection, by task (spec sub-sessions §6); in memory, rebuilt lazily after a restart.
    @ObservationIgnored var subWatches: [UUID: SubSessionWatch] = [:]
    /// `sessions_wait` callers, woken on every re-evaluation, by token.
    @ObservationIgnored var subWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// The next scheduled re-evaluation of sub-sessions (one at a time; none while nothing is settling).
    @ObservationIgnored var subCheck: (at: Date, task: Task<Void, Never>)?
    /// Tests shorten it.
    @ObservationIgnored var subPollInterval: Duration = .seconds(10)
    /// Detached tool shells of an agent pid (`detachedChildren`); tests replace it.
    /// Hooks of another session in a server's shell, held while the server says whether the leading claude is alive (HD-181).
    @ObservationIgnored var heldHooks: [UUID: HeldHooks] = [:]
    /// The leaf whose held events are being applied.
    @ObservationIgnored var replayingLeaf: UUID?
    /// How long a server may take to say whether a shell's leader is alive; tests raise it.
    @ObservationIgnored var heldHooksWait: Duration = .seconds(5)
    @ObservationIgnored var shellAgentWatches: [UUID: ShellAgentWatch] = [:]
    /// Calls back once that process exited; returns what stops watching. Injectable for tests (their pids are made up).
    @ObservationIgnored var watchExit: @MainActor (Int32, @escaping @MainActor () -> Void) -> () -> Void = watchProcessExit
    @ObservationIgnored var processAlive: (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }
    @ObservationIgnored var probeDetached: (Int32) -> Int? = detachedChildren(of:)
    /// What runs in the terminals of this Mac, looked up only when one is about to be closed (HD-194); tests replace it.
    @ObservationIgnored var probePrograms: () -> [UUID: ForegroundProgram]? = { foregroundPrograms() }
    /// How long `tabs send --wait` waits for the turn to start; tests shorten it.
    @ObservationIgnored var sendWaitTimeout: Duration = .seconds(ControlMethod.sendWaitSeconds)
    /// A host's state changed (leaf bars of AppKit views; set by `TerminalArea`).
    @ObservationIgnored var onHostChange: ((String) -> Void)?
    /// ssh hosts of remote projects (HD-047); tests replace it with `makeRemoteHosts(...)`.
    @ObservationIgnored public lazy var remote: RemoteHosts = makeRemoteHosts(
        paths: SSHPaths(stateDir: (socketPath as NSString).deletingLastPathComponent), sshPath: sshPath,
        isActive: { NSApp?.isActive ?? false })

    public init(state: WorkspaceState, store: StateStore, config: HangarConfig, configURL: URL,
                socketPath: String? = nil, usageSnapshot: UsageSnapshot = UsageSnapshot()) {
        self.usageSnapshot = usageSnapshot
        // Chats without a project run next to the state: a test or debug store gets its own folder, never the real one.
        var state = state
        state.chatsFolder = store.directory.appendingPathComponent("Chats").path
        state.adoptOrphanFreeChats()  // saved by an older build, which drops `freeChats` (HD-126)
        self.state = state
        self.store = store
        self.config = config
        self.configURL = configURL
        Theme.current = config.theme
        L10n.language = config.language
        userShell = resolveUserShell(passwd: getpwuid(getuid())?.pointee.pw_shell.map { String(cString: $0) },
                                     env: ProcessInfo.processInfo.environment["SHELL"])
        // Socket, backups and update files follow the store's folder: a test or debug store never reaches the real one.
        self.socketPath = socketPath ?? store.directory.appendingPathComponent("hangar.sock").path
        markRestored(state.tasks.filter { !$0.archived })
        recallResults()
        recallAgents()
        codexRead = lazyCodexRead()
        onCodexTurn = { [weak self] in Task { await self?.refreshCodexUsage(afterTurn: true) } }
        inspector.onDiffApplied = { [weak self] in self?.pruneDiffSelection() }
        inspector.onStatusLoad = { [weak self] id in
            self?.refreshHead(taskId: id)
        }
        search.launcher = { [weak self] q, target, column in await self?.searchLaunch(q, target, gitColumn: column) }
        search.currentTarget = { [weak self] in self?.searchTarget }
    }

    /// Tab leaves whose process runs in this run of the app: showing any other one starts it.
    @ObservationIgnored private var runningLeaves: Set<UUID> = []

    /// Showing the chat starts nothing: its tab in front runs already.
    func isRunning(_ task: HangarTask) -> Bool {
        guard let tab = task.tabs.first(where: { $0.id == task.activeTabId }) else { return false }
        return tab.root.leaves.allSatisfy { runningLeaves.contains($0.id) }
    }

    func isRestored(leafId: UUID) -> Bool { restoredLeaves.contains(leafId) }

    private func markRestored(_ tasks: [HangarTask]) {
        for task in tasks {
            for leaf in task.tabs.flatMap(\.root.leaves) + [task.drawer.leaf].compactMap({ $0 }) { restoredLeaves.insert(leaf.id) }
        }
    }

    /// Context of a leaf's first launch in its view; the new-task prompt is consumed here.
    func launchContext(for leafId: UUID) -> LaunchContext {
        runningLeaves.insert(leafId)
        if let prompt = pendingPrompts.removeValue(forKey: leafId) { return .created(prompt: prompt) }
        return restoredLeaves.contains(leafId) ? .restored : .created(prompt: nil)
    }

    /// Saves right away (quit): the debounce would not fire.
    public func saveNow() {
        do { try store.saveNow(savedState) } catch { uiLog.error("state save on quit failed: \(String(describing: error), privacy: .public)") }
    }

    /// Open, or archived but not for sure yet: until then its unsaved editors and diff wait hidden, in case it stays (HD-178).
    func keepsBuffers(_ task: HangarTask) -> Bool { !task.archived || archivingTasks.contains(task.id) }

    /// Writes right away and says when it could not (HD-178).
    func saveState() throws { try store.saveNow(savedState) }

    public func perform(_ mutate: (inout WorkspaceState) -> Void) {
        let remoteBefore = liveRemoteLeaves()
        let hostsBefore = Set(state.projects.compactMap(\.host))
        let selectedBefore = state.selectedTaskId
        let removalsBefore = state.pendingRemovals
        let closedBefore = state.tasks.filter(\.archived).count
        mutate(&state)
        // The last server went while its tab was open (HD-184).
        if state.selectedTab == .servers, !hasServers { state.select(tab: .chats) }
        // A chat or project gone with its waiting removal (HD-178): the folder stays, the row about it goes.
        for old in removalsBefore where pendingRemoval(old.id) == nil {
            worktreeRemovals.finish(old.id)
        }
        // One refused now: a row on screen says so, without «Повторить».
        for old in removalsBefore where old.keptReason == nil && pendingRemoval(old.id)?.keptReason != nil
            && worktreeRemovals.items.contains(where: { $0.id == old.id }) { showKept(old.id) }
        // Archived or closed leaves drop their status (and their attention) here.
        let live = liveLeafIds
        // A host whose last project went is forgotten (after its sessions are killed).
        lastKills = killSessions(of: remoteBefore.filter { !live.contains($0.key) }, removing: hostsBefore.subtracting(state.projects.compactMap(\.host)))
        remoteFiles.retain(live)
        hookedLeaves = hookedLeaves.filter { live.contains($0.key) }
        plainLeaves.formIntersection(live)
        if !setupLeaves.isEmpty { setupLeaves.formIntersection(state.tasks.flatMap { $0.tabs.flatMap(\.root.leaves).map(\.id) }) }
        if formerTabs.keys.contains(where: { !live.contains($0) }) { formerTabs = formerTabs.filter { live.contains($0.key) } }
        if heldHooks.keys.contains(where: { !live.contains($0) }) { heldHooks = heldHooks.filter { live.contains($0.key) } }
        if subagents.keys.contains(where: { !live.contains($0) }) { subagents = subagents.filter { live.contains($0.key) } }
        if stepQueue.steps.keys.contains(where: { !live.contains($0) }) { stepQueue.retain(live); showSteps() }
        if lastAgentMessage.keys.contains(where: { !live.contains($0) }) { lastAgentMessage = lastAgentMessage.filter { live.contains($0.key) } }
        if turnEnds.keys.contains(where: { !live.contains($0) }) { turnEnds = turnEnds.filter { live.contains($0.key) } }
        // A chat closed while its copy waits for the server: nobody needs that fetch.
        for id in chatCopies.keys where !waitsForCopy(id) { copyFetches.leave(id) }
        wakeTabWaiters(nil)  // a closed tab's waiters answer «closed» now
        let dropped = statuses.leaves.filter { !live.contains($0.key) }
        if !dropped.isEmpty {
            statuses.retain(live)
            for id in dropped.keys { shellAgentWatches.removeValue(forKey: id)?.cancel() }
            for (id, s) in dropped where s.attention != nil { onAttention?(id, nil) }
        }
        // Archived or deleted tasks drop their diff tab.
        if diffTabs.keys.contains(where: { id in !state.tasks.contains { $0.id == id && keepsBuffers($0) } }) {
            diffTabs = diffTabs.filter { entry in state.tasks.contains { $0.id == entry.key && keepsBuffers($0) } }
        }
        if viewedFiles.keys.contains(where: { id in !state.tasks.contains { $0.id == id && keepsBuffers($0) } }) {
            viewedFiles = viewedFiles.filter { entry in state.tasks.contains { $0.id == entry.key && keepsBuffers($0) } }
        }
        inspector.retainPlaces { id in state.tasks.contains { $0.id == id && !$0.archived } }
        // Another session getting selected (palette, a new or restored one) leaves «Сессии».
        if state.selectedTaskId != selectedBefore, state.selectedTaskId != nil { sessionsViewVisible = false }
        // A chat's copy may have been moved since it was last shown (HD-122).
        if state.selectedTaskId != selectedBefore, let id = state.selectedTaskId { recheckWorktree(of: id) }
        store.scheduleSave(savedState)
        didChange?()
        refreshSeen()
        if state.tasks.filter(\.archived).count > closedBefore { chatCleaner.wake() }  // one was closed
    }

    /// What state.json gets: the state without setup leaves (their tab goes when it has nothing else), with the open folders
    /// of the shown chats' trees — they go along with other saves (a chat switch, quit), a click in the tree writes nothing.
    var savedState: WorkspaceState {
        var saved = state
        saved.setOpenFolders(inspector.openFolders)
        guard !setupLeaves.isEmpty else { return saved }
        for task in state.tasks {
            for tab in task.tabs {
                for leaf in tab.root.leaves where setupLeaves.contains(leaf.id) { saved.closeLeaf(taskId: task.id, tabId: tab.id, leafId: leaf.id) }
            }
        }
        return saved
    }

    // MARK: Queries

    var selectedTask: HangarTask? {
        state.selectedTaskId.flatMap { id in state.tasks.first { $0.id == id && !$0.archived } }
    }

    func project(_ id: UUID) -> Project? { state.projects.first { $0.id == id } }

    /// Changes are compared with this (decision HD-044): a worktree task's `base`, else the project's last base or default branch.
    func baseBranch(of task: HangarTask) async -> String? {
        if case .worktree(_, _, let base) = task.mode { return base }
        guard let project = project(task.projectId) else { return nil }
        if let last = project.lastBaseBranch { return last }
        return try? await git(for: project).defaultBranch()
    }

    /// Branches of the project's worktree tasks (archived too: archive keeps a branch with work on it), labelled in the base picker.
    func taskBranches(_ projectId: UUID) -> Set<String> {
        Set(state.tasks.filter { $0.projectId == projectId }.compactMap(\.branch))
    }

    /// Folders of every copy on `host` the app knows of: all chats, archived too, and those waiting to be deleted.
    func copyPaths(host: String?) -> [String] {
        let projects = Set(state.projects.filter { $0.host == host }.map(\.id))
        return state.tasks.compactMap { task in
            guard projects.contains(task.projectId), case .worktree(let path, _, _) = task.mode else { return nil }
            return path
        } + state.pendingRemovals.filter { $0.host == host }.map(\.path)
    }

    /// Pinned chats of every project: «Закреплённые» of «Чаты».
    var pinnedTasks: [HangarTask] { state.projects.flatMap { state.tasks(in: $0.id).filter(\.pinned) } }

    /// Unpinned active tasks of a project, in order.
    func groupTasks(_ projectId: UUID) -> [HangarTask] { state.tasks(in: projectId).filter { !$0.pinned } }

    var archivedTasks: [HangarTask] { state.tasks.filter(\.archived) }

    var selectedProject: Project? { state.selectedProjectId.flatMap(project) }

    /// The selected tab's chats as its sidebar lists them (⇧⌘[ and ⇧⌘]): a project's, or on «Чаты» those without a project.
    /// Pinned chats of projects are not its own, and an asleep chat is only woken by a click; so are servers' terminals,
    /// which would start connecting.
    var orderedTasks: [HangarTask] {
        if state.selectedTab == .servers { return [] }
        guard let id = state.selectedProjectId else { return state.withSubSessions(sidebarFreeChats()).map(\.task).filter { !$0.archived } }
        let rows = projectRows(id)
        return (rows.pinned + rows.rest).map(\.task)
    }

    func defaultTitle(_ kind: LeafKind) -> String {
        switch kind {
        case .claude, .codex: kind.rawValue
        case .editor: L10n.editor
        case .shell: (userShell as NSString).lastPathComponent
        case .choose: L10n.paneNew
        case .browser: L10n.pageTitle
        }
    }

    /// A file tab is its file's name (HD-083; «Editor» without one); others go by their terminal title.
    func title(of leaf: Leaf) -> String {
        if leaf.kind == .editor { return leaf.openFile.map { ($0 as NSString).lastPathComponent } ?? defaultTitle(.editor) }
        if leaf.kind == .browser { return leaf.url.map(LocalPage.label) ?? defaultTitle(.browser) }
        if let action = leaf.action { return action }
        return leafTitles[leaf.id] ?? defaultTitle(leaf.kind)
    }

    /// A pane's header: its own name, else its terminal / file title.
    func paneTitle(_ leaf: Leaf) -> String { leaf.customTitle ?? title(of: leaf) }

    /// A file tab and an editor pane are named by their file, a page by its address: none can be renamed (double click, menu, F2).
    func renameable(_ target: ActionTarget) -> Bool {
        switch target {
        case .task, .project: return true
        case .tab(let task, let tab):
            guard let tab = state.tasks.first(where: { $0.id == task })?.tabs.first(where: { $0.id == tab }) else { return true }
            if case .leaf(let leaf) = tab.root, leaf.kind == .editor || leaf.kind == .browser { return false }
            return true
        case .leaf(_, _, let leaf):
            let kind = state.tasks.lazy.flatMap(\.tabs).compactMap { $0.root.leaf(id: leaf) }.first?.kind
            return kind != .editor && kind != .browser
        }
    }

    /// The tab's own name, else its first pane's: a split tab never joins its panes' names (their headers show them)
    /// and keeps one label, so moving focus between panes never resizes the tab.
    func tabLabel(_ tab: Tab) -> String { tab.label(auto: tab.root.leaves.first.map(paneTitle) ?? "") }

    /// Tooltip title: an unsplit, unrenamed editor tab shows its active file's path from the session folder; others their label.
    func tabHelpTitle(_ tab: Tab, taskId: UUID) -> String {
        guard case .leaf(let leaf) = tab.root, leaf.kind == .editor, let file = leaf.openFile,
              tab.customTitle == nil else { return tabLabel(tab) }
        return pathInChat(file, taskId: taskId)
    }

    /// The file's path from the chat's folder (outside it: the whole path).
    func pathInChat(_ file: String, taskId: UUID) -> String {
        let root = path(of: .task(taskId)).map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        return root.flatMap { file.hasPrefix($0) ? String(file.dropFirst($0.count)) : nil } ?? file
    }

    /// Folder an action opens/copies: the task's worktree or project folder.
    func path(of target: ActionTarget) -> String? {
        switch target {
        case .project(let id): return project(id)?.path
        case .task(let id):
            guard let task = state.tasks.first(where: { $0.id == id }), !task.awaitsCopy else { return nil }
            if case .worktree(let path, _, _) = task.mode { return path }
            return project(task.projectId)?.path
        case .tab, .leaf: return nil
        }
    }

    /// Current name shown in the inline rename field.
    func name(of target: ActionTarget) -> String {
        switch target {
        case .project(let id): return project(id)?.name ?? ""
        case .task(let id): return state.tasks.first { $0.id == id }?.name ?? ""
        case .tab(let task, let tab):
            return state.tasks.first { $0.id == task }?.tabs.first { $0.id == tab }.map(tabLabel) ?? ""
        case .leaf(_, _, let leaf): return self.leaf(id: leaf).map(paneTitle) ?? ""
        }
    }

    /// Spec for one launch of `leaf` (its current model version: cwd may have moved since the view was made).
    func spec(for leaf: Leaf, tabId: UUID, context: LaunchContext) throws -> (LaunchSpec, LaunchMode) {
        var leaf = self.leaf(id: leaf.id) ?? leaf
        // An action runs only when asked (HD-133): a restored or never-run action tab waits for ↩.
        if leaf.action != nil, !actionLaunches(context, remote: remoteLeafHost(leaf.id) != nil) { throw LaunchError.actionNotStarted }
        if leaf.cwd == state.chatsFolder { ensureChatsFolder() }
        // Before anything replaces the tab's conversation id: a launch that waits or fails must find it as it was.
        if integrationGate(leaf.kind, host: nil) { throw LaunchError.awaitingConsent }
        if leaf.kind == .claude, remoteLeafHost(leaf.id) == nil, !folderExists(leaf.cwd) { throw LaunchError.missingCwd(leaf.cwd) }
        var mode = launchMode(for: leaf, context)
        // An agent resumes only by its own id (HD-119): without one it starts anew.
        if mode.restoring, leaf.kind == .claude || leaf.kind == .codex, validSessionId(leaf.agentSessionId) == nil {
            mode.restoring = false
            if context == .restored { mode.unlinked = true }
        }
        var newId = leaf.kind == .claude && !mode.restoring
        // A relinked chat's conversation is copied first, off the main thread; the leaf starts again when it is done (HD-122).
        if prepareRelinkedTranscript(leaf, restoring: mode.restoring) { throw LaunchError.preparing }
        // On this Mac the transcript decides (on a server, the launch command does): resumed only where claude finds it.
        if leaf.kind == .claude, mode.restoring, remoteLeafHost(leaf.id) == nil, let id = validSessionId(leaf.agentSessionId),
           UUID(uuidString: id) != nil {
            if movingConversations.contains(id) { throw LaunchError.conversationMoving }
            let listed = listedConversation(id, of: leaf.id)
            // Under the same id: nothing is known to have been said. Whose the id is, only the launch that chose it knows.
            func startSame() {
                mode.restoring = false
                if conversationStarts[leaf.id]?.id != id { conversationStarts[leaf.id] = (id, nil) }
            }
            func startNew() {
                mode.restoring = false
                newId = true
            }
            let choice = transcriptChoice(id: id, cwd: leaf.cwd, configDir: claudeConfigDir)
            if choice != .resume, !claudeFolderKnown {
                // It may be in a folder Hangar doesn't know: claude looks there itself, and the tab keeps its id.
                if integrationPathsCache != nil { Task { await learnClaudeFolder() } }
                if listed == nil, choice != .foreign {
                    startSame()
                } else if context == .retryOrNew {
                    mode.lost = .notResumed
                    startNew()
                } else if case .relaunch(let previous, let code?) = context, previous.restoring, !previous.used, code != 0, conversationStarts[leaf.id]?.id != id {
                    throw LaunchError.conversationNotResumed  // a short run without input or SessionStart: claude did not find it
                }
            } else {
                switch choice {
                case .resume: break
                case .unreadable(let folder, let own) where listed != nil:
                    if own, context != .retryOrNew { throw LaunchError.conversationsUnreadable(folder) }
                    mode.lost = .unreadable(folder)
                    startNew()
                case .start, .unreadable:
                    if let listed {
                        mode.lost = listed.origin == nil ? .unknown : .spoken
                        startNew()
                    } else {
                        startSame()
                    }
                case .foreign:
                    mode.unlinked = true
                    startNew()
                }
            }
        }
        // A new claude conversation is born under an id stored right away: the tab knows its chat before any hook.
        if newId {
            let id = UUID().uuidString.lowercased()
            leaf.agentSessionId = id
            conversationStarts[leaf.id] = (id, .here)
            setAgentSessionIdQuietly(leaf)
        }
        // Tabs and the drawer alike get the task's port (HD-060).
        let port = state.tasks.first { $0.drawer.leaf?.id == leaf.id || $0.tabs.contains { $0.root.leaf(id: leaf.id) != nil } }?.port
        uiLog.info("launch leaf=\(leaf.id.uuidString.prefix(8), privacy: .public) kind=\(leaf.kind.rawValue, privacy: .public) restoring=\(mode.restoring) prompt=\(mode.initialPrompt != nil)")
        if let host = hostShellHost(ofLeaf: leaf.id) {
            // state.json is editable: a host that is not safe on an ssh command line never launches.
            guard let host = validSSHHost(host) else { throw LaunchError.missingCwd(host) }
            return (hostShellSpec(host: host, leaf: leaf.id), mode)
        }
        if let host = remoteLeafHost(leaf.id) {
            guard let target = remote.target(host) else {
                Task { await remote.connect(host) }
                throw LaunchError.notConnected(host: host)
            }
            // Connected: a new host's connect decides (its sheet or an older install) before its agents start.
            if integrationGate(leaf.kind, host: host) { throw LaunchError.awaitingConsent }
            return (remoteLaunchSpec(for: leaf, tabId: tabId, target: target,
                                     restoring: mode.restoring, initialPrompt: mode.initialPrompt, port: port,
                                     unlinkedNote: L10n.conversationNotLinked), mode)
        }
        let spec = try launchSpec(for: leaf, tabId: tabId, config: config, socketPath: socketPath,
                                  userShell: userShell, restoring: mode.restoring, initialPrompt: mode.initialPrompt, port: port,
                                  hookCLI: tabHookCLI, open: openShim)
        return (spec, mode)
    }

    /// Claude's config folder on this Mac: the login shell's `CLAUDE_CONFIG_DIR` once read at launch, else `~/.claude`.
    var claudeConfigDir: URL { (integrationPathsCache?.claude ?? claudeSettingsURL).deletingLastPathComponent() }

    /// A launch's new conversation id: saved without `perform`, whose sync may be what is starting this launch.
    /// Like `setAgentSessionIdQuietly`: saved, no redraw (a launch is under way).
    func clearRelinkedFromQuietly(_ leafId: UUID) {
        state.clearRelinkedFrom(leafId: leafId)
        store.scheduleSave(savedState)
    }

    func setAgentRunsQuietly(_ leafId: UUID, _ runs: Bool) {
        state.setAgentRuns(leafId: leafId, runs)
        store.scheduleSave(savedState)
    }

    private func setAgentSessionIdQuietly(_ leaf: Leaf) {
        guard let id = leaf.agentSessionId else { return }
        state.setAgentSessionId(leafId: leaf.id, id)
        store.scheduleSave(savedState)
    }

    func leaf(id: UUID) -> Leaf? {
        for task in state.tasks {
            if task.drawer.leaf?.id == id { return task.drawer.leaf }
            for tab in task.tabs { if let leaf = tab.root.leaf(id: id) { return leaf } }
        }
        return nil
    }

    /// Task and tab that own the leaf.
    func location(ofLeaf leafId: UUID) -> (task: UUID, tab: UUID)? {
        for task in state.tasks {
            for tab in task.tabs where tab.root.leaf(id: leafId) != nil { return (task.id, tab.id) }
        }
        return nil
    }

    func location(ofTab tabId: UUID) -> UUID? {
        state.tasks.first { $0.tabs.contains { $0.id == tabId } }?.id
    }

    // MARK: Actions

    /// This Mac's project in that folder, however either path is written (symlinks, a trailing `/`).
    func localProject(at path: String) -> Project? {
        let real = realPath(path)
        return state.projects.first { $0.host == nil && realPath($0.path) == real }
    }

    /// A folder that is a project already gives that project, its closed tab back. `select`: the window also goes to it;
    /// CLI/MCP leave the selection alone.
    @discardableResult func addProject(path: String, select: Bool = false) -> UUID {
        if let known = localProject(at: path)?.id {
            if select { projectChoice += 1 }
            perform { s in if select { s.selectProject(known) } else { s.showTab(known) } }
            return known
        }
        var id = UUID()
        perform { s in
            id = s.addProject(name: (path as NSString).lastPathComponent, path: path)
            if select { s.selectProject(id) }
        }
        Task { await syncProjectStatuslines(host: nil) }
        return id
    }

    /// The new-task sheet remembers its base branch for the next task in this project.
    /// `select: false` (CLI/MCP) leaves the selected task and the remembered base as they are (decision HD-045).
    @discardableResult
    /// `setup`: see `addFirstTabs`. `autoNamed`: the name is the «Чат N» fallback; the agent's first prompt replaces it (HD-116).
    func createTask(projectId: UUID, name: String, firstMessage: String, mode: TaskMode, select: Bool = true,
                    setup: String? = nil, autoNamed: Bool = false, agent: LeafKind? = nil, made: MadeBranch? = nil) -> (task: UUID, tab: UUID) {
        var created = (task: UUID(), tab: UUID())
        var setupTab: UUID?
        perform { s in
            let task = s.addTask(projectId: projectId, name: name, mode: mode)
            s.setMadeBranch(taskId: task, made)
            if autoNamed, let i = s.tasks.firstIndex(where: { $0.id == task }) { s.tasks[i].autoNamed = true }
            if select {
                if case .worktree(_, _, let base) = mode { s.rememberBaseBranch(projectId: projectId, base) }
                s.select(taskId: task)
            }
            let tabs = addFirstTabs(&s, task: task, agent: agent, message: firstMessage, setup: setup)
            (created, setupTab) = ((task, tabs.agent), tabs.setup)
        }
        if let setupTab { terminals?.start(setupTab) }
        if mode != .mainFolder, !select { checkWorktrees(projectId: projectId) }  // which copy it is; a selected chat is checked anyway
        if mode != .mainFolder { Task { await syncProjectStatuslines(host: state.projects.first { $0.id == projectId }?.host) } }
        return created
    }

    /// The agent's tab and, with `setup` (a new worktree's `NewTaskModel.setupScript`), a shell tab behind it, for the caller to
    /// start at once: it closes itself when it succeeds and stays, marked failed, when it does not (HD-127).
    func addFirstTabs(_ s: inout WorkspaceState, task: UUID, agent: LeafKind? = nil, message: String = "", setup: String? = nil) -> (agent: UUID, setup: UUID?) {
        let tab = s.addTab(taskId: task, kind: agent ?? config.defaultAgent)
        guard let i = s.tasks.firstIndex(where: { $0.id == task }) else { return (tab, nil) }
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !message.isEmpty, let leaf = s.tasks[i].tabs.first(where: { $0.id == tab })?.root.leaves.first { pendingPrompts[leaf.id] = message }
        guard let setup else { return (tab, nil) }
        let shell = s.addTab(taskId: task, kind: .shell)
        s.tasks[i].activeTabId = tab
        if let leaf = s.tasks[i].tabs.first(where: { $0.id == shell })?.root.leaves.first {
            pendingPrompts[leaf.id] = setup
            setupLeaves.insert(leaf.id)
        }
        return (tab, shell)
    }

    /// Runs a CLI/MCP task creation, counted in `controlCreating` while it lasts (git may be running).
    func countingCreation<T>(_ work: () async -> T) async -> T {
        controlCreating += 1
        defer { controlCreating -= 1 }
        return await work()
    }

    /// Also the already selected one: a click on it leaves «Сессии».
    func select(taskId: UUID) {
        sessionsViewVisible = false
        perform { $0.select(taskId: taskId) }
    }

    /// Ends inline editing; blank text keeps the old name (the model rejects it).
    func commitRename(_ target: ActionTarget, _ text: String) {
        if renaming == target { renaming = nil }
        var autoName: String?
        if case .leaf(_, _, let id) = target { autoName = leaf(id: id).map(title(of:)) }
        perform { s in
            switch target {
            case .task(let id): s.renameTask(id: id, name: text)
            case .project(let id): s.renameProject(id: id, name: text)
            case .tab(let task, let tab): s.renameTab(taskId: task, tabId: tab, title: text)
            // Blank or the automatic name itself (a field left unchanged): the name keeps following the terminal / file.
            case .leaf(_, _, let leaf): s.renameLeaf(leafId: leaf, title: text == autoName ? nil : text)
            }
        }
    }

    func cancelRename() {
        renaming = nil
        didChange?()
    }

    /// Drag within a project group: `index` is among the group's other (unpinned) tasks; pinned siblings keep their slots.
    func moveTask(_ id: UUID, toGroupIndex index: Int) {
        guard let task = state.tasks.first(where: { $0.id == id }) else { return }
        // Sub-chats move with their parent: the slots are the top-level rows.
        let others = projectRows(task.projectId).rest.filter { $0.depth == 0 }.map(\.task).filter { $0.id != id }
        let all = state.tasks(in: task.projectId).map(\.id).filter { $0 != id }
        guard let last = others.last, let lastSlot = all.firstIndex(of: last.id) else { return }
        let slot = index < others.count ? all.firstIndex(of: others[max(index, 0)].id) ?? lastSlot + 1 : lastSlot + 1
        perform { $0.moveTask(id: id, to: slot) }
    }

    func moveProject(_ id: UUID, to index: Int) { perform { $0.moveProject(id: id, to: index) } }
    func archive(taskId: UUID) { perform { $0.archiveTask(id: taskId) } }
    /// Unarchived agents resume like at startup (their surfaces were closed by the archive).
    /// `fresh` (detached from its worktree): the leaves start anew instead of resuming.
    func restore(taskId: UUID, fresh: Bool = false) {
        perform { $0.restoreTask(id: taskId) }
        let tasks = state.tasks.filter { $0.id == taskId }
        if fresh {
            for leaf in tasks.flatMap({ $0.tabs.flatMap(\.root.leaves) + [$0.drawer.leaf].compactMap { $0 } }) { restoredLeaves.remove(leaf.id) }
        } else {
            markRestored(tasks)
        }
    }
    func setPinned(_ taskId: UUID, _ pinned: Bool) { perform { $0.setPinned(taskId: taskId, pinned) } }

    func addTab(_ kind: LeafKind) {
        guard let task = selectedTask, !refusesTabs(task) else { return }
        deactivateDiff()
        perform { $0.addTab(taskId: task.id, kind: kind) }
    }

    /// Opens a past conversation as a new tab of the selected session: the leaf starts restored with its id,
    /// so the usual resume launch runs `claude --resume <id>` / `codex resume <id>`.
    func openConversation(_ c: Conversation) {
        guard let task = selectedTask, let id = validSessionId(c.id), !refusesTabs(task) else { return }
        deactivateDiff()
        // Marked inside `perform`: its sync starts the new tab's surface, whose first launch must already resume.
        perform { s in
            if let leaf = s.addResumeTab(taskId: task.id, kind: c.agent == .claude ? .claude : .codex, cwd: c.cwd, sessionId: id) {
                restoredLeaves.insert(leaf)
            }
        }
    }

    func activate(tabId: UUID) {
        guard let task = selectedTask else { return }
        deactivateDiff()
        perform { s in
            if let i = s.tasks.firstIndex(where: { $0.id == task.id }) { s.tasks[i].activeTabId = tabId }
        }
    }

    /// Files, Changes, ⌘P, diff ↩, links, Go to Definition: the file's own tab in the selected task (HD-083) — focused if
    /// open, else new (`preview`: a Files click, which reuses the task's preview tab). Without a selected task — nothing.
    /// `focus: false`: the keyboard stays where it is (a click in the tree, so F2 and ⌘⌫ still act on the row).
    func openInEditor(path: String, line: Int?, column: Int? = nil, preview: Bool = false, focus: Bool = true) {
        guard let task = selectedTask, !refusesTabs(task) else { return }
        if focus {  // the inspector's lists don't take the keyboard back a moment later
            inspector.dropListFocus()
            search.dropListFocus()
        }
        tabKeepsKeyboardOut = !focus
        defer { tabKeepsKeyboardOut = false }
        deactivateDiff()  // the file's tab is shown instead
        var opened: (tab: UUID, leaf: UUID)?
        perform { opened = $0.openFileTab(taskId: task.id, path: path, line: line, column: column, preview: preview) }
        guard let opened else { return }
        activate(tabId: opened.tab)
        if focus { onOpenInEditor?(opened.leaf, path, line, column) }
    }

    /// A file tab's buffer became dirty or clean: its dot; the first edit pins a preview tab.
    func editorDirtyChanged(leafId: UUID, dirty: Bool) {
        if dirty { editorDirty.insert(leafId) } else { editorDirty.remove(leafId) }
        guard dirty, let loc = location(ofLeaf: leafId),
              state.tasks.first(where: { $0.id == loc.task })?.tabs.first(where: { $0.id == loc.tab })?.preview == true else { return }
        perform { $0.pinTab(taskId: loc.task, tabId: loc.tab) }
    }

    /// ⌥⌘1 / ⌥⌘2 / ⌥⌘3, ⇧⌘F and the status line's change counter: shows the inspector on that segment. Changes and Git
    /// only for git projects; while the inspector hasn't loaded this task yet, its load resets a non-git one to Files.
    func showInspector(_ segment: InspectorModel.Segment) {
        guard let task = selectedTask else { return }
        if segment == .changes || segment == .git, inspector.shownTaskId == task.id, !inspector.isGit { return }
        closeSubagentPanel()
        inspector.segment = segment
        if !inspectorShown { revealInspector() }
    }

    /// ⌥⌘I and the window bar's button act on what is on screen: an inspector the narrow window hid comes back (HD-162).
    func toggleInspector() {
        guard inspectorShown else { return revealInspector() }
        let peek = keepsInspector
        perform {
            endPeek(&$0)
            if !peek { $0.inspectorVisible = false }
        }
    }

    /// A panel shown only because it was asked for in a narrow window goes: the user's choice for a wide one is back.
    private func endPeek(_ s: inout WorkspaceState) {
        if keepsInspector { s.inspectorVisible = inspectorBeforeKept }
        if keepsSidebar { s.sidebarCollapsed = railBeforeKept }
        keepsInspector = false
        keepsSidebar = false
    }

    /// Shows the inspector even in a narrow window (the sidebar goes to its rail instead) and leaves «Только чат».
    func revealInspector() {
        guard !inspectorShown else { didChange?(); return }
        perform {
            endPeek(&$0)  // the last panel asked for wins the room
            inspectorBeforeKept = $0.inspectorVisible
            keepsInspector = true  // dropped by the window when it isn't needed
            $0.inspectorVisible = true
            $0.chatOnly = false
        }
    }

    /// ⌘0 and the window bar's button, also on what is on screen (HD-162): a rail expands even in a narrow window (the
    /// inspector goes first) and leaves «Только чат».
    func toggleSidebar() {
        let expand = sidebarRail, peek = keepsSidebar
        perform {
            endPeek(&$0)  // the last panel asked for wins the room
            if expand {
                railBeforeKept = $0.sidebarCollapsed
                keepsSidebar = true  // dropped by the window when it isn't needed
                $0.sidebarCollapsed = false
                $0.chatOnly = false
            } else if !peek {
                $0.sidebarCollapsed = true
            }
        }
    }

    /// «Только чат» (HD-162): the sidebar on its rail and no inspector, one key both ways.
    func toggleChatOnly() {
        perform {
            endPeek(&$0)
            $0.chatOnly.toggle()
        }
    }

    /// The inspector shows that segment's own list (what `InspectorView` picks): it can take the keyboard (HD-161).
    func inspectorListShown(_ segment: InspectorModel.Segment) -> Bool {
        guard let task = selectedTask, inspectorShown, subagentPanel == nil, !isHostShellTask(task.id), inspectorNotice == nil,
              inspector.segment == segment else { return false }
        return segment == .files || (segment == .changes && inspector.isGit)
    }

    /// ⌘1…8: n-th tab of the selected task; ⌘9: its last tab.
    func activate(tabNumber n: Int) {
        guard let task = selectedTask, let i = tabIndex(number: n, count: task.tabs.count) else { return }
        activate(tabId: task.tabs[i].id)
    }

    /// ⌘⇧[ / ⌘⇧]: previous/next chat of the selected tab in sidebar order, wrapping around.
    func selectTask(offset: Int) {
        let tasks = orderedTasks
        guard !tasks.isEmpty else { return }
        let current = tasks.firstIndex { $0.id == state.selectedTaskId }
        let next = current.map { ($0 + offset + tasks.count) % tasks.count } ?? (offset > 0 ? 0 : tasks.count - 1)
        select(taskId: tasks[next].id)
    }

    /// The palette's «Следующий работающий чат»: the selected chat's project's next chat where an agent or its
    /// subagents behind the answer work (after the selected one, wrapping).
    func selectNextWorking() {
        guard let task = selectedTask else { return }
        let tasks = state.tasks(in: task.projectId)
        let working = Set(tasks.filter { t in
            (t.tabs.flatMap(\.root.leaves) + [t.drawer.leaf].compactMap { $0 }).contains { displayState(ofLeaf: $0.id, kind: $0.kind) == .working || subagentsWork(behind: $0.id) }
        }.map(\.id))
        if let next = nextWorking(tasks.map(\.id), working: working, after: task.id), next != task.id { select(taskId: next) }
    }

    /// `keepKeyboard`: the tab shown next doesn't take it (a file deleted in the tree, HD-175).
    func closeLeaf(_ leafId: UUID, keepKeyboard: Bool = false) {
        guard let loc = location(ofLeaf: leafId) else { return }
        tabKeepsKeyboardOut = keepKeyboard
        defer { tabKeepsKeyboardOut = false }
        perform { $0.closeLeaf(taskId: loc.task, tabId: loc.tab, leafId: leafId) }
    }

    /// The whole `source` tab joins `target` next to its leaf `leafId`; its panes keep running.
    func mergeTab(_ source: UUID, into target: UUID, at leafId: UUID, edge: SplitEdge) {
        guard let task = location(ofTab: source),
              let moved = state.tasks.first(where: { $0.id == task })?.tabs.first(where: { $0.id == source })?.root.leaves
        else { return }
        perform { if $0.mergeTab(taskId: task, source: source, into: target, at: leafId, edge: edge) { remember(moved.map(\.id), ranIn: source) } }
    }

    /// The pane joins `target` next to `anchor` (same session); it keeps running.
    func moveLeaf(_ leafId: UUID, to target: UUID, at anchor: UUID, edge: SplitEdge) {
        guard let loc = location(ofLeaf: leafId) else { return }
        perform { if $0.moveLeaf(taskId: loc.task, leafId: leafId, to: target, at: anchor, edge: edge) { remember([leafId], ranIn: loc.tab) } }
    }

    /// The pane becomes a tab of its own (after its tab, or at `toIndex`); it keeps running.
    func detachLeaf(_ leafId: UUID, toIndex: Int?) {
        guard let loc = location(ofLeaf: leafId) else { return }
        perform { if $0.detachLeaf(taskId: loc.task, leafId: leafId, toIndex: toIndex) != nil { remember([leafId], ranIn: loc.tab) } }
    }

    /// A moved leaf's process keeps the `HANGAR_TAB_ID` it was launched with: its hooks from that tab stay accepted.
    private func remember(_ leaves: [UUID], ranIn tab: UUID) {
        for id in leaves { formerTabs[id, default: []].insert(tab) }
    }

    /// Splits `leafId` (the focused leaf) with a chooser pane (a host's terminal: a shell).
    func split(leafId: UUID, axis: Workspace.Axis) {
        guard let loc = location(ofLeaf: leafId) else { return }
        perform { $0.split(taskId: loc.task, tabId: loc.tab, leafId: leafId, axis: axis, kind: nil) }
    }

    /// A chooser's button or ↩: the pane starts `kind`. The editor needs a file: it goes through `chooseEditor`.
    func chooseKind(_ leafId: UUID, _ kind: LeafKind) {
        guard kind != .editor, kind != .browser else { return }
        perform { $0.chooseKind(leafId: leafId, kind: kind) }
    }

    /// The chooser's ⌘P pick: a file already open in the session is focused there (the chooser stays), else the pane edits it.
    func chooseEditor(_ leafId: UUID, path: String) {
        guard let loc = location(ofLeaf: leafId) else { return }
        if state.fileTab(taskId: loc.task, path: path) != nil { return openInEditor(path: path, line: nil) }
        var ok = false
        perform { ok = $0.chooseKind(leafId: leafId, kind: .editor, file: path) }
        if !ok { beep() }  // the tab got its second editor meanwhile
    }

    /// «Продолжить» in a chooser: the pane resumes that conversation in its folder.
    func chooseConversation(_ leafId: UUID, _ c: Conversation) {
        guard let id = validSessionId(c.id) else { return }
        perform { s in
            if s.chooseKind(leafId: leafId, kind: c.agent == .claude ? .claude : .codex, resume: (cwd: c.cwd, sessionId: id)) {
                restoredLeaves.insert(leafId)  // before this perform's sync starts it
            }
        }
    }

    /// ↩ relaunched a leaf: the new process carries its tab of now, so the tabs it ran under before are no longer trusted.
    func relaunched(leafId: UUID) {
        runningLeaves.insert(leafId)
        formerTabs[leafId] = nil
        setupLeaves.remove(leafId)  // ↩ after a failed setup gives a plain shell, kept like any other
        signal(.relaunched, leaf: leafId)
    }

    /// A tab leaf's process ended (0 closes it, `SplitView`); a setup leaf without its code (-1: Ctrl-C) still failed (HD-127).
    func exited(leafId: UUID, code: Int32) {
        runningLeaves.remove(leafId)
        if leaf(id: leafId)?.action != nil { return actionExited(leafId, code: code) }
        signal(.exited(code: code < 0 && setupLeaves.contains(leafId) ? 1 : code), leaf: leafId)
    }

    func setTitle(_ title: String, leafId: UUID) {
        let clean = terminalTitle(title)
        leafTitles[leafId] = clean.isEmpty ? nil : clean
        remoteFiles.titleChanged(leafId)
    }

    /// A surface got keyboard focus: the model's focused leaf follows (⌘D splits it; restored on launch).
    func focused(leafId: UUID) {
        onLeafSeen?(leafId)
        guard let loc = location(ofLeaf: leafId),
              state.tasks.first(where: { $0.id == loc.task })?.tabs.first(where: { $0.id == loc.tab })?.focusedLeafId != leafId
        else { return }
        perform { $0.setFocusedLeaf(taskId: loc.task, tabId: loc.tab, leafId: leafId) }
    }

    // MARK: Settings

    var language: Language { config.language }

    /// Writes only `key` in config.toml, then applies the change; a failed write changes nothing.
    func setConfig(_ key: String, _ value: String, apply: (inout HangarConfig) -> Void) throws {
        try HangarConfig.save(key: key, value: value, to: configURL)
        apply(&config)
        uiLog.info("config \(key, privacy: .public) = \(value, privacy: .public)")
    }

    /// A key written as a bare TOML literal (an array of strings).
    func setConfig(_ key: String, literal: String, apply: (inout HangarConfig) -> Void) throws {
        try HangarConfig.save(key: key, literal: literal, to: configURL)
        apply(&config)
        uiLog.info("config \(key, privacy: .public) = \(literal, privacy: .public)")
    }

    /// Bare `true` / `false` key (notifications).
    func setConfig(_ key: String, flag: Bool, apply: (inout HangarConfig) -> Void) throws {
        try HangarConfig.save(key: key, literal: flag ? "true" : "false", to: configURL)
        apply(&config)
        uiLog.info("config \(key, privacy: .public) = \(flag)")
    }

    /// Several keys in one write (Settings → Appearance → theme and colors, #108).
    func editConfig(_ edit: (String) -> String, apply: (inout HangarConfig) -> Void) throws {
        try HangarConfig.save(to: configURL, edit: edit)
        apply(&config)
    }

    /// A key back to its default: it leaves the file.
    func removeConfig(_ key: String, apply: (inout HangarConfig) -> Void) throws {
        try HangarConfig.remove(key: key, from: configURL)
        apply(&config)
        uiLog.info("config \(key, privacy: .public) removed")
    }

    /// The cup, its menu, the palette and «Вид» (HD-189). A refusal of the system: a beep, and nothing shows «on».
    func toggleKeepScreenOn() {
        if !keepAwake.setScreenOn(!keepAwake.screenOn) { beep() }
    }

    private func updateKeepAwake() { keepAwake.update(working: workingLeafCount, enabled: config.keepAwake) }

    /// Called on status and setting changes only (no timer); hands the label over only when it changes.
    func updateDockBadge() {
        guard let onDockBadge else { return }
        let label = dockBadgeLabel(count: attentionCount(attentionItems), enabled: config.dockBadge)
        guard label != dockBadge else { return }
        dockBadge = label
        onDockBadge(label)
    }

    /// Settings → Оформление, live: SwiftUI observes `Theme.current`, AppKit views get `hangarThemeDidChange`,
    /// open terminals and editor pages are reconfigured.
    func setTheme(_ theme: AppTheme) throws {
        try setConfig("theme", theme.rawValue) { $0.theme = theme }
        Theme.current = theme
        GhosttyApp.shared.update(colors: Theme.terminalColors())
        onEditorAppearance?(EditorAppearance(config))
    }

    func setLanguage(_ language: Language) throws {
        try setConfig("language", language.rawValue) { $0.language = language }
        L10n.language = language
        rewordKept()
        languageDidChange?()
        didChange?()
    }
}

/// `NSDockTile.badgeLabel`: the count, or "" (no badge) at 0 or when turned off.
func dockBadgeLabel(count: Int, enabled: Bool) -> String { enabled && count > 0 ? String(count) : "" }

/// Text of the alert shown at launch for a problem with state.json; nil when there is nothing to tell.
@MainActor public func loadAlert(for result: LoadResult) -> String? {
    switch result {
    case .empty, .loaded, .newer: nil  // newer: `stateNewerAlert`
    case .recoveredFromCorrupt(let backup): L10n.stateCorrupt(backup.path)
    case .unreadable(let url): L10n.stateUnreadable(url.path)
    }
}

/// state.json is newer than this app (HD-179): nothing can be saved, so the only way on is out.
@MainActor public func stateNewerAlert(_ url: URL) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .critical
    alert.messageText = L10n.stateNewer
    alert.informativeText = L10n.stateNewerInfo(url.path)
    alert.addButton(withTitle: L10n.quit)
    return alert
}

/// Index of the tab ⌘<number> selects among `count` tabs: 1…8 by position, 9 the last one (as VS Code and browsers).
func tabIndex(number n: Int, count: Int) -> Int? {
    let i = n == 9 ? count - 1 : n - 1
    return (0..<count).contains(i) ? i : nil
}

/// The first id after `after` (wrapping) that is in `working`.
func nextWorking(_ ids: [UUID], working: Set<UUID>, after: UUID?) -> UUID? {
    let start = after.flatMap { ids.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
    return (0..<ids.count).lazy.map { ids[(start + $0) % ids.count] }.first { working.contains($0) }
}
