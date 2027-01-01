import AppKit
import Git
import GhosttyBridge
import SwiftUI
import WebKit
import Workspace

/// Empty background that drags the window (titlebar zone is covered by our content).
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            guard event.clickCount == 2 else { window.performDrag(with: event); return }
            // fullSizeContentView hides the real titlebar, so honour the system double-click setting here.
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.miniaturize(nil)
            case "None": break
            default: window.zoom(nil)
            }
        }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}
}

/// Tab bar row and terminal area of the selected session.
final class TaskColumnController: NSViewController {
    let terminalArea: TerminalArea
    let tabBar: NSHostingView<TabBarView>
    /// «Сессия в архиве · Отменить» over the bottom of the terminals.
    let archiveUndo: ArchiveUndo
    private let toast: NSHostingView<UndoToastView>
    /// «Сессии» (⌘Y) over the tab bar and terminals.
    let sessionsModel: SessionsModel
    let sessions: NSHostingView<SessionsHost>
    /// «Копия перенесена / не найдена» between the tabs and the terminals (HD-122); 0 high without one.
    let worktreeNotice: NSHostingView<WorktreeNoticeBar>
    private var noticeHeight: NSLayoutConstraint?
    private let app: AppState

    init(app: AppState) {
        self.app = app
        worktreeNotice = NSHostingView(rootView: WorktreeNoticeBar(app: app))
        sessionsModel = SessionsModel(app: app)
        sessions = NSHostingView(rootView: SessionsHost(app: app, model: sessionsModel, ctx: ActionContext(app: app)))
        terminalArea = TerminalArea(app: app)
        let undo = ArchiveUndo()
        archiveUndo = undo
        toast = NSHostingView(rootView: UndoToastView(app: app, undo: undo) { [weak undo] id in undo?.onUndo(id) })
        tabBar = NSHostingView(rootView: TabBarView(app: app, ctx: ActionContext(app: app)))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = NSView()
        tabBar.sizingOptions = []
        tabBar.safeAreaRegions = []  // laid out by hand, like the window bar
        toast.sizingOptions = [.intrinsicContentSize]
        sessions.sizingOptions = []
        sessions.safeAreaRegions = []  // starts right under the window bar, whatever titlebar inset the window reports
        toast.safeAreaRegions = []
        sessions.isHidden = true
        worktreeNotice.sizingOptions = []
        worktreeNotice.safeAreaRegions = []
        for sub in [tabBar, worktreeNotice, terminalArea, sessions, toast] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(sub)
        }
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: v.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: Theme.Height.barTabs),
            worktreeNotice.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            worktreeNotice.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            worktreeNotice.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            terminalArea.topAnchor.constraint(equalTo: worktreeNotice.bottomAnchor),
            terminalArea.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            terminalArea.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            sessions.topAnchor.constraint(equalTo: v.topAnchor),
            sessions.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            sessions.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            sessions.bottomAnchor.constraint(equalTo: terminalArea.bottomAnchor),
            toast.centerXAnchor.constraint(equalTo: terminalArea.centerXAnchor),
            toast.widthAnchor.constraint(lessThanOrEqualTo: terminalArea.widthAnchor),
        ])
        toast.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        overTerminals = [
            terminalArea.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            toast.bottomAnchor.constraint(equalTo: terminalArea.bottomAnchor, constant: -(Theme.Height.barPane + Theme.toastBottom)),  // above the TERMINAL bar
        ]
        inStrip = [
            terminalArea.bottomAnchor.constraint(equalTo: toast.topAnchor, constant: Theme.toastStripOverlap),
            toast.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: Theme.toastStripOverlap),
        ]
        NSLayoutConstraint.activate(overTerminals)
        let height = worktreeNotice.heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
        noticeHeight = height
        view = v
        trackNotice()
        trackRows()
    }

    private var overTerminals: [NSLayoutConstraint] = [], inStrip: [NSLayoutConstraint] = []

    private func trackRows() {
        let (stay, away) = withObservationTracking { (app.hasStayingRows, app.selectedServerAway) } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.trackRows() } }
        }
        // Above «Нет соединения с … Enter — переподключиться» of its panes.
        overTerminals[1].constant = -(Theme.Height.barPane + Theme.toastBottom + (away ? Theme.Height.barPane : 0))
        guard stay != inStrip[0].isActive else { return }
        NSLayoutConstraint.deactivate(stay ? overTerminals : inStrip)
        NSLayoutConstraint.activate(stay ? inStrip : overTerminals)
    }

    /// The row follows statuses too (another chat's agent starts or stops): observation, no polling.
    private func trackNotice() {
        withObservationTracking { syncNotice() } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.trackNotice() } }
        }
    }

    /// Shows or hides the notice row; the terminals give it its height (only when a notice comes or goes).
    func syncNotice() {
        let want: CGFloat = app.selectedNotice == nil ? 0 : Theme.Height.barPane
        if noticeHeight?.constant != want { noticeHeight?.constant = want }
        worktreeNotice.isHidden = want == 0
    }
}

/// Window content (design system §3.1): the window bar 36 with the traffic lights, the three columns under it.
final class WindowRootController: NSViewController {
    private let split: NSSplitViewController
    let titleBar: NSHostingView<WindowTitleBar>
    let metrics: TitleBarMetrics
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var observesWindow = false

    init(app: AppState, split: NSSplitViewController) {
        self.split = split
        let metrics = TitleBarMetrics()
        self.metrics = metrics
        titleBar = NSHostingView(rootView: WindowTitleBar(app: app, ctx: ActionContext(app: app), metrics: metrics, inboxAction: { _, _, _ in }, toggleSidebar: {}))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func loadView() {
        let v = NSView()
        addChild(split)
        titleBar.sizingOptions = []
        // The bar is placed by hand (36 from the top, centred on the lights): a titlebar safe area the window reports
        // differently on another Mac (screen, macOS version) must not move it.
        titleBar.safeAreaRegions = []
        for sub in [split.view, titleBar] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(sub)
        }
        NSLayoutConstraint.activate([
            split.view.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            split.view.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            split.view.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            split.view.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            titleBar.topAnchor.constraint(equalTo: v.topAnchor),
            titleBar.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            titleBar.heightAnchor.constraint(equalToConstant: Theme.Height.barTabs),
        ])
        view = v
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        TrafficLights.place(in: view.window)
        metrics.update(from: view.window)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        let nc = NotificationCenter.default
        // Once: the window's notifications (a reappearing view must not add them again).
        if !observesWindow, let window = view.window {
            observesWindow = true
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification, NSWindow.didResizeNotification] {
                observers.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        TrafficLights.place(in: self?.view.window)
                        self?.metrics.update(from: self?.view.window)
                    }
                })
            }
        }
        TrafficLights.place(in: view.window)
        metrics.update(from: view.window)
    }
}

/// Traffic lights at x 20, centre y 18 in the 36 window bar (§3.1) without a toolbar, which on macOS 26 would give the window
/// the larger corner radius (HD-123): the titlebar container grows to 36, the buttons keep their size and system spacing.
/// shortcut: re-placed only on content layout, resize and full screen; setting the window's title, subtitle,
/// representedURL or a native tab bar resets the lights, so re-place if any of these is added.
@MainActor enum TrafficLights {
    static func place(in window: NSWindow?) {
        guard let window, !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton), let mini = window.standardWindowButton(.miniaturizeButton),
              let zoom = window.standardWindowButton(.zoomButton), let bar = close.superview,
              let container = bar.superview else { return }
        let height = Theme.Height.barTabs
        let top = window.frame.height - height
        if container.frame.height != height || container.frame.minY != top {
            container.frame = NSRect(x: container.frame.minX, y: top, width: container.frame.width, height: height)
        }
        let gap = mini.frame.minX - close.frame.maxX
        var x = Theme.Space.s5 - 1  // the 14-pt button draws its 12-pt circle 1 in: the circle's edge at x 20
        for button in [close, mini, zoom] {
            let size = button.frame.size
            let y = bar.isFlipped ? (height - size.height) / 2 : bar.bounds.height - height / 2 - size.height / 2
            let origin = NSPoint(x: x, y: y.rounded())
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
            x += size.width + gap
        }
    }
}

public final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let app: AppState
    let split = NSSplitViewController()
    let sidebarItem: NSSplitViewItem
    let inspectorItem: NSSplitViewItem
    let column: TaskColumnController
    nonisolated(unsafe) private var keyMonitor: Any?
    nonisolated(unsafe) private var activeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?
    nonisolated(unsafe) private var accessibilityObserver: NSObjectProtocol?
    private var sheetWindow: NSWindow?
    private(set) var inspectorWatch: InspectorWatch?
    private var newTaskModel: NewTaskModel?
    /// The open «Новый чат» model's repository load (cancelled when the sheet closes or switches project).
    private var newTaskLoad: Task<Void, Never>?
    /// The project last picked in the new-chat sheet's header: a slower probe of an earlier pick never replaces it.
    private var newTaskSwitchTarget: UUID?
    /// Sheets (project + which sheet) waiting for the project's repository probe: the same one asked again meanwhile
    /// does nothing; another sheet waits for its own answer.
    private var probingSheets: Set<String> = []
    static let sheetProbeTimeout: Duration = .milliseconds(400)
    /// The open «Удалённый проект» / «Сервер» sheet's models (debug hooks drive them).
    private(set) var remoteProjectModel: RemoteProjectModel?
    private(set) var serverModel: ServerCheckModel?
    private(set) var remoteProjectAdd: ((String, String) -> Void)?
    /// The shown integration sheet's buttons and «Что изменится» (the debug channel presses them).
    var integrationSheetAnswer: ((Bool) -> Void)?
    var integrationSheetDiff: (() -> Void)?
    /// The integration sheet up now (one at a time; the next ask shows after it ends).
    var integrationSheet: NSWindow?
    #if DEBUG
    var newTaskModelForDebug: NewTaskModel? { newTaskModel }
    #endif
    private var sidebarAnimation: Timer?
    /// A tab dragged onto a pane edge (splits).
    private(set) var paneDrag: PaneDragController?
    /// The open ⌘P / ⇧⌘P palette; nil when closed.
    var palette: PaletteController?
    private var paletteLoad: Task<Void, Never>?
    /// The inspector root its files were taken from.
    private var paletteRoot: String?
    /// The chooser pane whose «Редактор» opened the palette: a picked file opens in that pane.
    private var palettePickFor: UUID?
    #if DEBUG
    var debugPalettePickFor: UUID? { palettePickFor }
    #endif
    private var didApplyInitialLayout = false
    private let configWarning: String?
    lazy var settings = SettingsWindowController(app: app)

    public init(app: AppState, configWarning: String?) {
        self.app = app
        self.configWarning = configWarning
        column = TaskColumnController(app: app)
        TerminalSurfaceView.clipboardPromptText = L10n.clipboardPromptText

        let window = HangarWindow(
            contentRect: NSRect(origin: .zero, size: Theme.windowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // No NSToolbar: on macOS 26 it gives the window the larger corner radius; `TrafficLights` places the lights (HD-123).
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed  // a native tab bar would reset the hand-placed traffic lights
        window.backgroundColor = Theme.bg0
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = Theme.windowMinSize

        let splitView = HangarSplitView(frame: .zero)
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        split.splitView = splitView

        let sidebarHost = NSHostingController(rootView: AnyView(EmptyView()))
        sidebarHost.sizingOptions = []
        sidebarHost.safeAreaRegions = []  // from the window bar down, whatever titlebar inset the window reports
        // Plain item: a `sidebar` item on macOS 26 floats over the content (Liquid Glass), not a full-height column.
        sidebarItem = NSSplitViewItem(viewController: sidebarHost)
        sidebarItem.canCollapse = false
        sidebarItem.holdingPriority = .init(260)
        split.addSplitViewItem(sidebarItem)
        let content = NSSplitViewItem(viewController: column)
        split.addSplitViewItem(content)
        let inspectorHost = NSHostingController(rootView: InspectorView(app: app))
        inspectorHost.sizingOptions = []
        inspectorHost.safeAreaRegions = []
        inspectorItem = NSSplitViewItem(viewController: inspectorHost)
        inspectorItem.canCollapse = true
        inspectorItem.minimumThickness = Theme.inspectorMin
        inspectorItem.maximumThickness = inspectorMaxWidth(window: Theme.windowSize.width)
        inspectorItem.holdingPriority = .init(260)  // window resizes go to the terminal area
        inspectorItem.isCollapsed = !app.inspectorShown
        split.addSplitViewItem(inspectorItem)

        let root = WindowRootController(app: app, split: split)
        window.contentViewController = root
        window.setContentSize(Theme.windowSize)
        window.center()
        super.init(window: window)
        window.delegate = self
        window.setFrameAutosaveName("HangarMainWindow")
        inspectorWatch = InspectorWatch(app: app, window: window)

        sidebarHost.rootView = AnyView(SidebarView(app: app, ctx: ctx))
        column.tabBar.rootView = TabBarView(app: app, ctx: ctx)
        column.terminalArea.actionContext = ctx
        paneDrag = PaneDragController(app: app, area: column.terminalArea, tabBar: column.tabBar)
        root.titleBar.rootView = WindowTitleBar(app: app, ctx: ctx, metrics: root.metrics,
                                                inboxAction: { [weak self] in self?.inboxAction(leaf: $0, requestKey: $1, $2) },
                                                toggleSidebar: { [weak self] in self?.toggleSidebar() },
                                                openSettings: { [weak self] category in
                                                    self?.showSettings(nil)
                                                    self?.settings.model.category = category
                                                })
        column.worktreeNotice.rootView = WorktreeNoticeBar(app: app, newChatInCopy: { [weak self] in self?.presentNewTask(projectId: $0, copy: true) })
        column.sessions.rootView = SessionsHost(app: app, model: column.sessionsModel, ctx: ctx)
        app.branchModel.toast = { [weak self] in self?.column.archiveUndo.show(message: $0) }
        app.showToast = { [weak self] in self?.column.archiveUndo.show(message: $0) }
        app.undoToast = { [weak self] text, undo in self?.column.archiveUndo.show(message: text, undo: undo) }
        app.confirmDestructive = { [weak self] message, info, button, then in self?.confirm(message, info, button, then) }
        column.archiveUndo.onUndo = { [weak self] chats in
            guard let self else { return }
            Task { await undoArchive(chats, ctx: self.ctx) }
        }
        splitView.onDragEnd = { [weak self, weak splitView] in
            switch splitView?.draggedDivider {
            case 0: self?.sidebarDragEnded()
            case 1: self?.inspectorDragEnded()
            default: break
            }
        }

        app.focusTerminal = { [weak self] in self?.column.terminalArea.focusActiveLeaf() }
        app.onChooseEditor = { [weak self] leaf in self?.togglePalette(commands: false, pickFor: leaf) }
        app.didChange = { [weak self] in
            guard let self else { return }
            // «Сессии» overlays the selected session: hiding its terminals hands their focus on; it comes back on Esc.
            let sessionsShown = self.app.sessionsViewVisible
            if self.column.sessions.isHidden == sessionsShown {
                self.column.sessions.isHidden = !sessionsShown
                self.column.tabBar.isHidden = sessionsShown
                self.column.terminalArea.isHidden = sessionsShown
                if !sessionsShown { DispatchQueue.main.async { self.column.terminalArea.focusActiveLeaf() } }
            }
            self.syncPanels()
            self.column.archiveUndo.keep(only: Set(self.app.state.tasks.map(\.id)))
            self.column.syncNotice()
            self.column.terminalArea.sync()
            self.inspectorWatch?.update()
            // Inline rename ended and the field editor left the window without a responder.
            // Checked on the next turn: the field editor resigns after the commit/cancel that triggered this.
            DispatchQueue.main.async {
                if self.app.renaming == nil, let window = self.window, window.firstResponder === window { self.column.terminalArea.focusActiveLeaf() }
            }
        }
        column.terminalArea.onAddProject = { [weak self] in self?.chooseProjectKind() }
        column.terminalArea.onNewTask = { [weak self] in
            guard let self else { return }
            app.emptyAreaButton { self.presentConnectHost() }
        }
        app.onIntegrationAsk = { [weak self] in self?.presentIntegrationAsk() }
        app.editActions = { [weak self] id in self?.presentProjectSettings(id) }
        app.actionFailed = { [weak self] title, details in self?.showError(title, details) }
        // A repository command before its first run (HD-133): not destructive, ⌘↩ runs it.
        app.confirmActionRun = { [weak self] name, command, then in
            guard let self, let window = self.window, window.attachedSheet == nil else { return }
            sheetWindow = window.beginHangarSheet({ end in
                ConfirmSheet(message: L10n.actionConfirmTitle(name), info: L10n.actionConfirmInfo(command), button: L10n.actionConfirmButton,
                             destructive: false, onConfirm: { end(.OK); then() }, onCancel: { end(.cancel) })
            }, done: { [weak self] _ in self?.sheetWindow = nil })
        }
        // A short title; the error itself wraps (and can be copied) below it.
        app.onIntegrationError = { [weak self] text in
            self?.window?.beginHangarSheet { end in ConfirmSheet(message: L10n.integrationSaveFailed, info: text, onConfirm: { end(.OK) }) }
        }
        // A restored tab may have asked while the window was being built: shown once it is up.
        DispatchQueue.main.async { [weak self] in self?.presentIntegrationAsk() }
        app.languageDidChange = { [weak self] in
            self?.installMainMenu()
            self?.settings.updateTitle()
            self?.notifier?.registerCategories()
            self?.column.terminalArea.prewarmMonaco()  // an idle page in the old language is reloaded
        }
        installMainMenu()
        installKeyMonitor()
        observeTheme(#selector(applyTheme))
        accessibilityObserver = Theme.followSystemAccessibility()
        // Passed reset times and «обновлено …» are recomputed when the user comes back, not by a timer.
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.app.refreshUsageClock()
                // The SSH HOSTS list follows ~/.ssh/config edits made while Hangar was in the background (no watcher).
                self?.app.reloadConfigHosts()
                self?.app.updates.checkIfDue()  // at most hourly (HD-086)
                self?.app.refreshSeen()
                self?.app.chatCleaner.wake()
            }
        }
        // Leaving the app forgets what was on screen: coming back shows (and marks seen) the chat in view again (HD-135).
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.app.refreshSeen() }
        }
        app.screenShown = { [weak self] in self?.windowVisible ?? false }
        app.showCleanupList = { [weak self] in self?.showCleanupList() }
        app.reloadConfigHosts()
        app.updates.onShow = { [weak self] in self?.presentUpdate() }
        #if DEBUG
        installDebugHooks()
        #endif
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Theme switch: the window colours set once, and a redraw of AppKit-drawn parts (split dividers); SwiftUI redraws itself.
    @objc private func applyTheme() {
        guard let window else { return }
        window.backgroundColor = Theme.bg0
        window.attachedSheet?.backgroundColor = Theme.bg2
        func redraw(_ view: NSView) { view.needsDisplay = true; view.subviews.forEach(redraw) }
        window.contentView.map(redraw)
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
    }

    /// Minimised, covered or shown again: what is on screen changed (HD-135).
    public func windowDidChangeOcclusionState(_ notification: Notification) { app.refreshSeen() }

    public override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        guard !didApplyInitialLayout, let window else { return }
        didApplyInitialLayout = true
        // Position the divider only after the split view has its real size, else setPosition is ignored.
        window.contentView?.layoutSubtreeIfNeeded()
        syncPanels()
        applySidebarWidth()
        if app.inspectorShown { applyInspectorWidth() }
        column.terminalArea.sync()
        inspectorWatch?.update()
        if let configWarning { showConfigWarning(configWarning) }
        // Once the window is up, not before its first frame: the first file or diff then opens without loading Monaco.
        DispatchQueue.main.async { [weak self] in self?.column.terminalArea.prewarmMonaco() }
    }

    // MARK: Sidebar width

    private var targetSidebarWidth: CGFloat {
        app.sidebarRail ? Theme.sidebarRailWidth : clampSidebarWidth(CGFloat(app.state.sidebarWidth))
    }

    private func setSidebarBounds(collapsed: Bool) {
        sidebarItem.minimumThickness = collapsed ? Theme.sidebarRailWidth : Theme.sidebarMin
        sidebarItem.maximumThickness = collapsed ? Theme.sidebarRailWidth : Theme.sidebarMax
    }

    /// The rail state the split was last laid out for.
    private var appliedRail: Bool?
    private var togglingSidebar = false

    private func applySidebarWidth() {
        appliedRail = app.sidebarRail
        setSidebarBounds(collapsed: app.sidebarRail)
        split.splitView.setPosition(targetSidebarWidth, ofDividerAt: 0)
    }

    private func sidebarDragEnded() {
        guard !app.sidebarRail else { return }
        let width = Double(sidebarItem.viewController.view.frame.width)
        guard abs(width - app.state.sidebarWidth) >= 1 else { return }
        uiLog.info("sidebar width \(width)")
        app.perform { $0.sidebarWidth = width }
    }

    // MARK: Inspector width

    private func applyInspectorWidth() {
        let view = split.splitView
        view.layoutSubtreeIfNeeded()
        let width = clampInspectorWidth(CGFloat(app.state.inspectorWidth), window: view.bounds.width)
        view.setPosition(view.bounds.width - width - view.dividerThickness, ofDividerAt: 1)
    }

    /// Follows `inspectorShown` (⌥⌘I, titlebar button, the adaptive window); expanding restores the saved width.
    private func syncInspector() {
        let collapsed = !app.inspectorShown || app.sessionsViewVisible  // «Сессии» takes the right sidebar's place too
        guard inspectorItem.isCollapsed != collapsed else { return }
        inspectorItem.isCollapsed = collapsed
        if !collapsed, didApplyInitialLayout { applyInspectorWidth() }
    }

    private func inspectorDragEnded() {
        guard app.inspectorShown, !inspectorItem.isCollapsed else { return }
        let width = Double(inspectorItem.viewController.view.frame.width)
        guard abs(width - app.state.inspectorWidth) >= 1 else { return }
        uiLog.info("inspector width \(width)")
        app.perform { $0.inspectorWidth = width }
    }

    // MARK: Adaptive window (HD-162)

    public func windowDidResize(_ notification: Notification) { syncPanels() }

    /// Which panels fit the window now: sets the unsaved auto flags, the inspector's limit (half the window), then the split.
    private func syncPanels() {
        guard let window else { return }
        let width = window.contentView?.bounds.width ?? window.frame.width
        func layout(keepInspector: Bool, keepSidebar: Bool) -> PanelLayout {
            panelLayout(window: width, sidebar: clampSidebarWidth(CGFloat(app.state.sidebarWidth)),
                        inspector: clampInspectorWidth(CGFloat(app.state.inspectorWidth), window: width),
                        wantsInspector: app.state.inspectorVisible, wantsRail: app.state.sidebarCollapsed, chatOnly: app.state.chatOnly,
                        keepInspector: keepInspector, keepSidebar: keepSidebar)
        }
        // A kept panel the window now fits anyway is adaptive again.
        let free = layout(keepInspector: false, keepSidebar: false)
        if app.keepsInspector, free.inspector || !app.state.inspectorVisible { app.keepsInspector = false }
        if app.keepsSidebar, !free.sidebarRail || app.state.sidebarCollapsed { app.keepsSidebar = false }
        let shown = layout(keepInspector: app.keepsInspector, keepSidebar: app.keepsSidebar)
        let autoHide = app.state.inspectorVisible && !app.state.chatOnly && !shown.inspector
        let autoRail = !app.state.sidebarCollapsed && !app.state.chatOnly && shown.sidebarRail
        if app.autoHidesInspector != autoHide { app.autoHidesInspector = autoHide }
        if app.autoRailsSidebar != autoRail { app.autoRailsSidebar = autoRail }
        let maxInspector = inspectorMaxWidth(window: width)
        if inspectorItem.maximumThickness != maxInspector { inspectorItem.maximumThickness = maxInspector }
        // ⌘0 animates its own change; «Только чат» and the adaptive window snap.
        if appliedRail != app.sidebarRail, didApplyInitialLayout, !togglingSidebar, sidebarAnimation == nil { applySidebarWidth() }
        syncInspector()
    }

    /// Animates only the width (ease-in-out); the rows keep their markers in place.
    private func toggleSidebar() {
        sidebarAnimation?.invalidate()
        sidebarAnimation = nil
        let from = sidebarItem.viewController.view.frame.width
        togglingSidebar = true
        defer { togglingSidebar = false }
        app.toggleSidebar()
        if Motion.reduced { applySidebarWidth(); return }
        let to = targetSidebarWidth
        sidebarItem.minimumThickness = min(from, to, Theme.sidebarRailWidth)
        sidebarItem.maximumThickness = Theme.sidebarMax
        app.sidebarAnimating = true
        animation = (from, to, CACurrentMediaTime())
        // A timer only while animating (≈0.18 s), never when idle.
        sidebarAnimation = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stepSidebarAnimation() }
        }
    }

    private var animation: (from: CGFloat, to: CGFloat, start: CFTimeInterval)?

    private func stepSidebarAnimation() {
        guard let (from, to, start) = animation else { return }
        let t = min(1, (CACurrentMediaTime() - start) / Theme.sidebarAnimation)
        let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
        split.splitView.setPosition(from + (to - from) * eased, ofDividerAt: 0)
        guard t >= 1 else { return }
        sidebarAnimation?.invalidate()
        sidebarAnimation = nil
        animation = nil
        app.sidebarAnimating = false
        applySidebarWidth()
    }

    // MARK: Keys

    /// Before the terminal surface: Ghostty would otherwise consume ⌘T/⌘W/⌘D/⌘N/⌘1…9 as its own bindings.
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let event = event
            let consumed = MainActor.assumeIsolated { self?.handleKeyDown(event) ?? false }
            return consumed ? nil : event
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        // Esc mid-drag cancels the drop, before anything else could take it (sheet, palette, «Сессии», terminal).
        if event.keyCode == 53, paneDrag?.cancel() == true { return true }
        if event.keyCode == 53, let cancel = app.cancelProjectDrag {
            cancel()
            return true
        }
        // ⌘⇧L also closes the limits popover while it has the keyboard.
        if app.limitsPopoverShown, !event.isARepeat, shortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) == .limits {
            app.toggleLimitsPopover()
            return true
        }
        // The palette panel keeps its keys (typing, ↑↓, ↩, Esc); only ⌘P / ⇧⌘P reach it from here, to toggle.
        if let palette, event.window === palette.panel {
            let sc = shortcut(keyCode: event.keyCode, modifiers: event.modifierFlags)
            guard sc == .quickOpen || sc == .commandPalette else { return false }
            if !event.isARepeat, let sc { perform(sc) }
            return true
        }
        guard let window, event.window === window, window.attachedSheet == nil else { return false }
        // The usual quit (confirmation when agents work, state saved); the app menu alone misses ⌘Q in a terminal.
        if isQuitKey(keyCode: event.keyCode, modifiers: event.modifierFlags) {
            NSApp.terminate(nil)
            return true
        }
        let consumed = route(event, in: window)
        // A key that goes on to a terminal or field ends the "just clicked a row/tab" state (F2 then passes through).
        if !consumed, firstResponderKind != .other { app.keyReachedTerminal() }
        return consumed
    }

    private func route(_ event: NSEvent, in window: NSWindow) -> Bool {
        // The inline rename field: ↩ must reach it, not relaunch the terminal.
        let editingText = window.firstResponder is NSText
        // Esc closes the subagent panel — not while a terminal or field has the keyboard (the agent's own Esc), unless the
        // panel was just clicked open.
        if app.subagentPanel != nil, event.keyCode == 53, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
           subagentEscCloses(firstResponderKind, inInspector: (window.firstResponder as? NSView)?.isDescendant(of: inspectorItem.viewController.view) == true,
                             justOpened: app.subagentPanelJustOpened) {
            app.closeSubagentPanel()
            return true
        }
        // Esc leaves «Сессии» (also from its search field).
        if app.sessionsViewVisible, event.keyCode == 53, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty {
            app.hideSessionsView()
            return true
        }
        // ⌘R with a page focused reloads it, not the project's action (HD-176).
        if event.keyCode == 15, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, let page = focusedPage {
            app.hangarShortcutConsumed()
            if !event.isARepeat { page.reload() }
            return true
        }
        // Monaco has the keyboard: the keys both want (⌘D, ⌘F, ⌘W, ⌥⌘←/→ …) by the editor policy (DESIGN.md, HD-080).
        let focus = webFocus
        if let key = editorKeyRoute(keyCode: event.keyCode, modifiers: event.modifierFlags, focus: focus) {
            if key == .monaco { return false }
            app.hangarShortcutConsumed()
            switch key {
            case .monaco: break
            case .prevDiffFile: app.diffNeighbour(-1)
            case .nextDiffFile: app.diffNeighbour(1)
            }
            return true
        }
        // The «Файлы» tree has the keyboard: F2, ⌘⌫, ⌘X/C/V, ⌘Z act on its rows (HD-175).
        if !editingText, treeHasKeyboard,
           let key = explorerKey(keyCode: event.keyCode, modifiers: event.modifierFlags), app.perform(key, repeated: event.isARepeat) {
            app.hangarShortcutConsumed()
            return true
        }
        // ⌘F with the keyboard in a terminal (or its find bar): the terminal's find bar, before the Git tab (HD-159).
        if event.keyCode == 3, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           let leaf = terminalLeaf(of: window.firstResponder) {
            if !event.isARepeat { leaf.startFind() }
            return true
        }
        // ⌘F with the Git tab on screen and the keyboard elsewhere: its search field (HD-159).
        if event.keyCode == 3, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           app.inspectorShown, app.inspector.segment == .git, !app.sessionsViewVisible, app.selectedTask != nil {
            app.gitPanel.searchFocusRequest += 1
            return true
        }
        // Before the shortcuts: ⌘W closes the diff tab, not the hidden tab; with focus in the TERMINAL panel keys go there.
        let diffActive = app.activeDiff != nil && column.terminalArea.drawer.focusedLeaf == nil
        // An inspector list has the keyboard: its ↑↓ ↩ are its own (HD-161); the diff's other keys still work.
        let listKeys = !editingText && (window.firstResponder as? NSView)?.isDescendant(of: inspectorItem.viewController.view) == true
        if let key = diffKeyRoute(keyCode: event.keyCode, modifiers: event.modifierFlags, diffActive: diffActive, editingText: editingText,
                                     webFocused: focus == .diff), !(listKeys && [.up, .down, .enter].contains(key)) {
            app.hangarShortcutConsumed()
            switch key {
            case .up: app.diffNeighbour(-1)
            case .down: app.diffNeighbour(1)
            case .enter: if !event.isARepeat { app.openActiveDiffInEditor() }
            case .toggleMode: if !event.isARepeat { app.inspector.toggleMode() }
            case .toggleViewed: if !event.isARepeat { app.toggleDiffViewed() }
            case .close: if !event.isARepeat { app.closeDiff() }
            case .nextChange: column.terminalArea.shownDiffEditor?.goChange(next: true)
            case .prevChange: column.terminalArea.shownDiffEditor?.goChange(next: false)
            }
            return true
        }
        if let sc = shortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) {
            if sc == .rename { return dispatch(sc, fromMenu: false) }
            app.hangarShortcutConsumed()
            if event.isARepeat && sc.firesOnce { return true }  // swallowed, not sent to the terminal
            return dispatch(sc, fromMenu: false)
        }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 36, mods.isEmpty, !editingText, !listKeys { return column.terminalArea.relaunchFocusedIfExited() }  // ↩
        return false
    }

    /// A matched shortcut, from its key or its menu item (HD-161): the same routing by what is on screen and has the
    /// keyboard — ⌘W closes the shown diff, «Сессии» and the TERMINAL panel take theirs, F2 by the focus. false: the key
    /// goes on (F2 to a terminal or Monaco); from the menu there is nothing to pass it to, so the chat is renamed.
    private func dispatch(_ sc: Shortcut, fromMenu: Bool) -> Bool {
        let drawerFocused = column.terminalArea.drawer.focusedLeaf != nil
        // The key monitor's diff route had ⌘W first (`diffKeyRoute`); the menu item gets the same.
        if fromMenu, sc == .closeTab, app.activeDiff != nil, !drawerFocused, !(window?.firstResponder is NSText) {
            app.closeDiff()
            return true
        }
        if sc == .rename {
            switch f2Route(firstResponderKind, lastInteraction: app.lastInteraction, selectedTask: app.selectedTask?.id) {
            case .passthrough:
                guard fromMenu, let id = app.selectedTask?.id else { return false }
                Action.rename.perform(.task(id), ctx)
            // A file tab / editor pane has no name of its own: F2 goes on (Monaco renames a symbol with it).
            case .rename(let target) where !app.renameable(target): return false
            case .rename(let target): Action.rename.perform(target, ctx)
            case .ignore: break
            }
            return true
        }
        switch drawerRoute(sc, drawerFocused: drawerFocused, diffActive: app.activeDiff != nil, sessionsShown: app.sessionsViewVisible) {
        case .ignore: break
        case .closeSessions: app.hideSessionsView()
        case .collapseDrawer: if let id = app.selectedTask?.id { column.terminalArea.toggleDrawer(taskId: id) }
        case .perform: perform(sc)
        }
        return true
    }

    /// Services for `Action.perform`; built on demand (closures hold the controller weakly).
    var ctx: ActionContext {
        ActionContext(
            app: app,
            addProject: { [weak self] in self?.chooseProjectKind() },
            addLocalProject: { [weak self] in self?.chooseProject() },
            addRemoteProject: { [weak self] in self?.presentRemoteProject() },
            connectHost: { [weak self] in self?.presentConnectHost() },
            checkServer: { [weak self] host in self?.presentServer(host) },
            newTask: { [weak self] id in self?.presentNewTask(projectId: id) },
            newSubSession: { [weak self] id in self?.presentNewSubSession(parent: id) },
            openSubagent: { [weak self] leaf, id in self?.app.openSubagentPanel(leaf: leaf, id: id) },
            projectSettings: { [weak self] id in self?.presentProjectSettings(id) },
            toggleSidebar: { [weak self] in self?.toggleSidebar() },
            openSettings: { [weak self] in self?.showSettings(nil) },
            toggleDrawer: { [weak self] id in self?.column.terminalArea.toggleDrawer(taskId: id) },
            confirm: { [weak self] message, info, button, then in self?.confirm(message, info, button, then) },
            ask: { [weak self] message, info, button in await self?.ask(message, info, button) ?? false },
            deleteChat: { [weak self] in self?.presentDeleteChat($0) },
            toast: { [weak self] in self?.column.archiveUndo.show(message: $0) },
            showError: { [weak self] message, info in self?.showError(message, info) },
            didArchive: { [weak self] in self?.column.archiveUndo.finish($0) },
            archiving: { [weak self] in self?.column.archiveUndo.announce($0) },
            didNotArchive: { [weak self] in self?.column.archiveUndo.withdraw($0) })
    }

    /// The terminal leaf whose surface or find bar has the keyboard.
    private func terminalLeaf(of responder: NSResponder?) -> LeafView? {
        guard let view = responder as? NSView else { return nil }
        return sequence(first: view, next: { $0.superview }).lazy.compactMap { $0 as? LeafView }.first { $0.surface != nil }
    }

    /// The «Файлы» tree has the keyboard, its inline name field included (HD-175).
    private var treeHasKeyboard: Bool {
        app.inspectorListShown(.files) && (window?.firstResponder as? NSView)?.isDescendant(of: inspectorItem.viewController.view) == true
    }

    /// Monaco's editor or diff has the keyboard (a view inside its WKWebView is the first responder).
    private var webFocus: WebFocus {
        guard let view = window?.firstResponder as? NSView else { return .none }
        let chain = Array(sequence(first: view, next: { $0.superview }))
        // A local page is not Monaco: Hangar's own shortcuts work in it.
        guard chain.contains(where: { $0 is WKWebView }), !chain.contains(where: { $0 is BrowserView }) else { return .none }
        return chain.contains { $0 is DiffHostView } ? .diff : .editor
    }

    private var focusedPage: BrowserView? {
        guard let view = window?.firstResponder as? NSView else { return nil }
        return sequence(first: view, next: { $0.superview }).lazy.compactMap { $0 as? BrowserView }.first
    }

    private var firstResponderKind: FirstResponderKind {
        guard let responder = window?.firstResponder else { return .other }
        let view = responder as? NSView
        return responderKind(isText: responder is NSText, isWeb: webFocus != .none, inTerminalArea: view?.isDescendant(of: column.terminalArea) == true,
                             isDiff: sequence(first: view, next: { $0?.superview }).contains { $0 is DiffHostView })
    }

    /// Keyboard target of a registry action (F2 is routed in `handleKeyDown`): the selected task, or its active tab.
    private func keyTarget(for action: Action) -> ActionTarget? {
        guard let task = app.selectedTask else { return nil }
        switch action {
        case .splitRight, .splitDown, .closeTab:
            return column.terminalArea.activeTab.map { .tab(task: task.id, tab: $0.id) }
        default: return .task(task.id)
        }
    }

    func perform(_ sc: Shortcut) {
        // ⌘W in a split tab closes the focused pane, the last one closes the tab.
        if sc == .closeTab, let task = app.selectedTask, let tab = column.terminalArea.activeTab,
           case .pane(let leaf) = closeKeyRoute(tab, focused: column.terminalArea.focusedLeaf?.leafId) {
            Action.closePane.perform(.leaf(task: task.id, tab: tab.id, leaf: leaf), ctx)
            return
        }
        if let action = Action.allCases.first(where: { $0.shortcut == sc }) {
            if let target = keyTarget(for: action) { action.perform(target, ctx) }
            return
        }
        switch sc {
        case .newTask: app.newChat()
        case .newTaskSheet: presentNewTask(projectId: nil)
        case .newFreeChat: app.newFreeChat()
        case .newTab: app.addTab(.shell)
        case .closeTab, .splitRight, .splitDown, .rename, .archiveTask, .toggleDrawer, .revealInFinder, .copyPath, .newSubSession:
            break  // Action registry above (F2: handleKeyDown)
        case .tab(let n): app.activate(tabNumber: n)
        case .prevTask: app.selectTask(offset: -1)
        case .nextTask: app.selectTask(offset: 1)
        case .toggleInspector: app.toggleInspector()
        case .chatOnly: app.toggleChatOnly()
        case .toggleSidebar: toggleSidebar()
        case .addProject: if window?.attachedSheet == nil { app.showAddProjectMenu?() }
        case .projectTab(let n): app.selectProject(number: n)
        case .chatsTab: app.selectTab(.chats)
        case .prevProject: app.cycleProject(-1)
        case .nextProject: app.cycleProject(1)
        case .allProjects: if window?.attachedSheet == nil { app.showProjectsMenu?() }
        // shortcut: ⌘, is also the app menu's key (discoverable there, and it serves other windows); the menu alone misses it
        // while a terminal has focus (Ghostty's default super+comma binding takes the key first). Drop this if that binding goes.
        case .settings: showSettings(nil)
        // The shown list takes the keyboard (↑↓ ↩ ←→, Esc back), as VS Code's ⇧⌘E (HD-161).
        case .inspectorFiles, .inspectorChanges:
            let segment: InspectorModel.Segment = sc == .inspectorFiles ? .files : .changes
            app.showInspector(segment)
            // Only when the list itself is on screen (not «хост · терминал»'s folder, a notice or a subagent): otherwise the
            // terminal would let go with nothing to take the keyboard, and a stale request would grab it later.
            if app.inspectorListShown(segment) {
                window?.makeFirstResponder(nil)  // a terminal or Monaco lets go first: SwiftUI focus alone doesn't take it from them
                app.inspector.requestListFocus(segment)
            }
        case .inspectorGit: app.showInspector(.git)
        case .attentionFilter: app.perform { $0.attentionOnly.toggle() }
        case .limits: app.toggleLimitsPopover()
        case .prevTab: cycleTab(-1)
        case .nextTab: cycleTab(1)
        case .focusSplit(let direction):
            if !column.terminalArea.focusSplit(direction), let step = direction.taskFallback { app.selectTask(offset: step) }
        case .quickOpen: togglePalette(commands: false)
        case .commandPalette: togglePalette(commands: true)
        case .sessions: app.toggleSessionsView()
        case .findInFiles: app.showSearch()
        case .nextWorking: app.selectNextWorking()
        case .keepScreenOn: app.toggleKeepScreenOn()
        case .runAction: app.runPrimaryAction()
        case .shortcuts: showShortcuts()
        case .nextAttention:
            // Nothing waiting: nothing happens (R13).
            if let leaf = app.nextAttentionLeaf(drawerFocused: column.terminalArea.drawer.focusedLeaf?.leafId) { reveal(leafId: leaf) }
        }
    }

    // MARK: Palette

    /// ⌘P quick open (tasks, files; a typed `>` → commands), ⇧⌘P commands (the query starts as `>`), as in VS Code.
    /// The same key again closes it, the other one switches. `pickFor`: a chooser pane's «Редактор» (its file goes there).
    func togglePalette(commands: Bool, pickFor leafId: UUID? = nil) {
        if leafId != nil, palette != nil { closePalette() }
        if let palette {
            if palette.model.isCommands == commands { closePalette() } else { palette.model.setQuery(paletteSwitched(palette.model.query, toCommands: commands)) }
            return
        }
        guard let window, window.attachedSheet == nil else { return }
        let tasks = (app.state.freeChatTasks + app.pinnedTasks + app.state.projects.flatMap { app.groupTasks($0.id) }).map { t in
            PaletteItem(task: t.id, name: t.name, project: app.placeName(of: t))
        }
        let task = app.selectedTask
        let project = task.flatMap { app.project($0.projectId) }
        let root = task.flatMap { app.inspectorRoot(of: $0) }
        // The inspector's list when it has this task's; else one `ls-files` (capped) on first need, no watcher.
        var files: [String]?
        var load: (() -> Void)?
        if let task, let project, let root {
            if app.inspector.shownTaskId == task.id, app.inspector.root == root, app.inspector.tree.count > 0 {
                files = paletteFiles(app.inspector.tree)
            } else {
                let git = app.git(for: project, repo: root)
                load = { [weak self] in self?.loadPaletteFiles(git) }
            }
        } else {
            files = []
        }
        let model = PaletteModel(tasks: tasks, files: files, commands: (task.map { app.actions(of: $0).map { PaletteItem(action: $0.name, title: L10n.actionPalette($0.name)) } } ?? [])
                                     + paletteCommands.map { PaletteItem(command: $0, title: L10n.command($0)) } + paletteProjectCommands(app),
                                 query: commands ? ">" : "", loadFiles: load,
                                 pathBlock: task == nil ? .noSession : project?.host != nil || app.isHostShellTask(task!.id) ? .remote : nil)
        paletteRoot = root
        palettePickFor = leafId
        palette = PaletteController(app: app, model: model, parent: window, choose: { [weak self] item in
            if model.completePath(item) { return }  // a folder: its entries, the palette stays
            let pickFor = self?.palettePickFor
            self?.closePalette()
            self?.choosePalette(item, pickFor: pickFor)
        }, close: { [weak self] in self?.closePalette() })
    }

    /// The inspector's own listing (`git ls-files`), capped; a folder that is not a repository has no list here.
    private func loadPaletteFiles(_ git: Git) {
        paletteLoad = Task { [weak self] in
            let listing = try? await git.listFiles(limit: paletteFileCap)
            guard !Task.isCancelled, let self else { return }
            self.palette?.model.setFiles(listing.map { l in l.paths.filter { !l.dirLinks.contains($0) } } ?? [])
        }
    }

    func closePalette() {
        guard let palette else { return }
        self.palette = nil
        palettePickFor = nil
        paletteLoad?.cancel()
        paletteLoad = nil
        palette.dismiss()
        if NSApp.isActive { window?.makeKey() }  // back to the responder the window had (terminal, field)
    }

    func choosePalette(_ item: PaletteItem, pickFor leafId: UUID? = nil) {
        switch item.target {
        case .task(let id):
            if app.isFreeChatTask(id) { app.wakeFreeChat(id) } else { app.select(taskId: id) }
            column.terminalArea.focusActiveLeaf()
        case .file(let path):
            guard let paletteRoot else { return }
            if let leafId { app.chooseEditor(leafId, path: paletteRoot + "/" + path) } else { app.openInEditor(path: paletteRoot + "/" + path, line: nil) }
        case .path(let path, isDir: false):
            if let leafId { app.chooseEditor(leafId, path: path) } else { app.openInEditor(path: path, line: nil) }
        case .path: break
        case .command(let sc): perform(sc)
        case .action(let name): if let task = app.selectedTask { app.runAction(name, taskId: task.id) }
        case .project(let id, let action): action.perform(.project(id), ctx)
        }
    }

    /// ⌃Tab / ⌃⇧Tab: the task's tabs, then its diff tab, wrapping.
    private func cycleTab(_ offset: Int) {
        guard let task = app.selectedTask else { return }
        let diff = app.diffTabs[task.id]
        let slots = task.tabs.map { TabSlot.tab($0.id) } + (diff == nil ? [] : [.diff])
        let current: TabSlot? = diff?.active == true ? .diff : task.activeTabId.map { .tab($0) }
        switch cycled(slots, from: current, by: offset) {
        case .tab(let id): app.activate(tabId: id)
        case .diff: app.activateDiff()
        case nil: break
        }
    }

    // MARK: Notifications

    private var notifier: Notifier?
    #if DEBUG
    /// What would be on screen without a bundle (a recording center): `notices` / `noticeAction` debug commands.
    var debugNotices: [AgentNotice] = []
    #endif

    /// The app is active and the main window is on screen (a key Settings window or sheet doesn't hide it) (a notification for a hidden leaf is due otherwise).
    var windowVisible: Bool {
        guard let window else { return false }
        return NSApp.isActive && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// Banners for attention out of sight (`Notifier.attach`); buttons go through `notificationAction`.
    /// Without a bundle: nothing in release, a recording center in DEBUG (`debugNotices`).
    public func enableNotifications() {
        // Dock badge and bounce: no bundle needed, so before the notifier's guard.
        app.onDockBadge = { NSApp.dockTile.badgeLabel = $0 }
        app.requestAttention = { if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) } }
        app.updateDockBadge()
        #if DEBUG
        notifier = Notifier.makeIfAvailable() ?? Notifier(center: .recorder { [weak self] edit in
            guard let self else { return }
            self.debugNotices = edit(self.debugNotices)
        })
        #else
        notifier = Notifier.makeIfAvailable()
        #endif
        guard let notifier else { return }
        if Notifier.hasBundle { app.notificationAuthorization = { await notifier.authorizationStatus() } }
        notifier.onAction = { [weak self] leaf, key, action in self?.noticeAction(leaf: leaf, requestKey: key, action) }
        notifier.attach(to: app, leafVisible: { [weak self] leaf in
            guard let self else { return false }
            return leafVisible(leaf, app: self.app, windowVisible: self.windowVisible)
        }, appActive: { NSApp.isActive })
        app.onUsageAlerts = { [weak self] alerts in
            guard let self else { return }
            for n in limitNotices(alerts, app: self.app) { self.notifier?.post(n) }
        }
    }

    /// A notification button or click; typing goes into the leaf without bringing the window up.
    func noticeAction(leaf: UUID?, requestKey: UUID?, _ action: NoticeAction) {
        apply(app.notificationAction(leaf: leaf, requestKey: requestKey, action), leaf: leaf, requestKey: requestKey)
    }

    /// An inbox row: the same guarded actions as a banner; the popover stays open only while typing into a terminal.
    func inboxAction(leaf: UUID, requestKey: UUID?, _ action: NoticeAction) {
        let result = app.notificationAction(leaf: leaf, requestKey: requestKey, action)
        if case .send = result {} else { app.setInboxShown(false) }
        apply(result, leaf: leaf, requestKey: requestKey)
    }

    /// One routing for banners and the inbox: reveal, type without activating, or show the limits.
    private func apply(_ result: NoticeResult, leaf: UUID?, requestKey: UUID?) {
        switch result {
        case .reveal:
            if let leaf { reveal(leafId: leaf) }
        case .send(let text, let keys):
            if let leaf { app.sendAnswer(leafId: leaf, requestKey: requestKey, text: text, keys: keys) }
        case .relaunch:
            if let leaf {
                reveal(leafId: leaf)
                column.terminalArea.relaunch(leafId: leaf)
            }
        case .showLimits:
            bringUp()
            if !app.limitsPopoverShown { app.toggleLimitsPopover() }
        }
    }

    public func reveal(leafId: UUID) {
        app.reveal(leafId: leafId)
        bringUp()
        column.terminalArea.focus(leafId: leafId)
    }

    private func bringUp() {
        #if DEBUG
        // Verification runs (HANGAR_DEBUG_BEHIND=1) never take the owner's screen or keyboard.
        if ProcessInfo.processInfo.environment["HANGAR_DEBUG_BEHIND"] == "1" { return }
        #endif
        NSApp.activate()
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// A clicked `hangar://` link (HD-066, HD-088): select and bring the window up; a tab link focuses its terminal.
    /// A malformed or dead link: the window comes up with a toast, nothing else changes.
    public func openLink(_ url: URL) {
        let target = app.openLink(url)
        if target == nil { column.archiveUndo.show(message: L10n.linkNotFound) }
        if case .tab(let task, let tab)? = target,
           let leaf = app.state.tasks.first(where: { $0.id == task })?.tabs.first(where: { $0.id == tab })?.focusedLeafId {
            reveal(leafId: leaf)
            return
        }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }

    @objc func showSettings(_ sender: Any?) { settings.present(over: window) }

    /// Rebuilt on every language switch (menus keep the titles they were built with).
    /// App menu and a standard Edit menu (text fields get copy/paste/undo); «Чат», «Вкладка», «Вид», «Справка» from the
    /// shortcut table, their keys shown only (the key monitor matches them, HD-161); a standard «Окно» (system tiling).
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let settingsItem = appMenu.addItem(withTitle: L10n.settingsEllipsis, action: #selector(showSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.menuHide, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.menuQuit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: L10n.menuEdit)
        edit.addItem(withTitle: L10n.undo, action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: L10n.redo, action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: L10n.cut, action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L10n.copy, action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L10n.paste, action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L10n.selectAll, action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        for group in ShortcutGroup.menus {
            let menu = shortcutMenu(group, target: self, action: #selector(menuShortcut(_:)))
            main.addItem(withTitle: menu.title, action: nil, keyEquivalent: "").submenu = menu
        }

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: L10n.menuWindow)
        windowMenu.addItem(withTitle: L10n.menuMinimize, action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: L10n.menuZoom, action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let fullScreen = windowMenu.addItem(withTitle: L10n.menuFullScreen, action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: L10n.menuBringAllToFront, action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)

        let helpItem = NSMenuItem()
        let help = shortcutMenu(.help, target: self, action: #selector(menuShortcut(_:)))
        helpItem.submenu = help
        main.addItem(helpItem)

        NSApp.mainMenu = main
        // The system adds tiling («Переместить и изменить размер») and the window list here, and the search field to «Справка».
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = help
    }

    /// A «Чат» / «Вкладка» / «Вид» / «Справка» item: the same `dispatch` as its key.
    @objc private func menuShortcut(_ sender: NSMenuItem) {
        guard let sc = sender.representedObject as? Shortcut else { return }
        // `ShownKeysMenu` never takes a key; if AppKit ever matched one anyway, the key monitor already had it.
        if let e = NSApp.currentEvent, e.type == .keyDown, shortcut(keyCode: e.keyCode, modifiers: e.modifierFlags) == sc { return }
        _ = dispatch(sc, fromMenu: true)
    }

    /// Under a sheet the keys do nothing (the monitor skips them), so neither do the menus.
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let sc = item.representedObject as? Shortcut { item.state = shortcutMenuState(sc, app: app) }
        return item.action != #selector(menuShortcut(_:)) || window?.attachedSheet == nil
    }

    /// ⌘/ and «Справка → Сочетания клавиш».
    private func showShortcuts() {
        guard let window, window.attachedSheet == nil else { return }
        window.beginHangarSheet { end in ShortcutsSheet(onClose: { end(.OK) }) }
    }

    // MARK: Projects, tasks

    /// «+ проект», ⌘⇧N, the empty state: «Локальная папка…» / «Удалённый (SSH)…» at the pointer (keyboard: mid-window).
    private func chooseProjectKind(thenNewTask: Bool = false) {
        guard let window, window.attachedSheet == nil, let content = window.contentView else { return }
        let items = [
            MenuEntry(title: L10n.addLocalProject, icon: .project) { [weak self] in self?.chooseProject(thenNewTask: thenNewTask) },
            MenuEntry(title: L10n.addRemoteProject, icon: .sshHost) { [weak self] in self?.presentRemoteProject(thenNewTask: thenNewTask) },
            MenuEntry(title: L10n.connectToHost, icon: .shell) { [weak self] in self?.presentConnectHost() },
        ]
        let mouse = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].contains(NSApp.currentEvent?.type)
        if mouse {
            popUpMenu(items)
        } else {
            popUpMenu(items, at: NSPoint(x: content.bounds.midX, y: content.bounds.midY), in: content)
        }
    }

    /// `thenNewTask`: "+ Новая сессия" with no projects — the new-task sheet follows the added project.
    private func chooseProject(thenNewTask: Bool = false) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.addProject
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let id = self.app.addProject(path: url.path, select: true)
                // The open panel is still attached until this handler returns.
                if thenNewTask { DispatchQueue.main.async { self.presentNewTask(projectId: id) } }
            }
        }
    }

    /// The sheet; `copy`: with «В отдельной копии» chosen, whatever the project's default.
    func presentNewTask(projectId: UUID?, copy: Bool = false) {
        guard let window, window.attachedSheet == nil else { return }
        let id = projectId ?? app.state.newChatProjectId()
        guard let id, let project = app.project(id) else { chooseProjectKind(thenNewTask: true); return }
        withRepository(project, sheet: "newTask") { [weak self] known in self?.showNewTask(project, known: known, copy: copy) }
    }

    /// Runs `then` with the project's repository answer, so a sheet never shows git-only parts that then vanish: a
    /// local project's fresh one (a few milliseconds of git; at most `sheetProbeTimeout`, then the sheet loads as
    /// before); a remote one's last answer at once, or none (loading, as before), and a fresh probe for next time.
    private func withRepository(_ project: Project, sheet: String, _ then: @escaping (NewTaskModel.Probe?) -> Void) {
        if project.host != nil {
            then(remoteProbe(project))
            return
        }
        let key = project.id.uuidString + sheet
        guard probingSheets.insert(key).inserted else { return }
        let app = self.app
        Task { [weak self] in
            let known = await answer(within: Self.sheetProbeTimeout) { await app.probeRepository(project) }
            guard let self else { return }
            self.probingSheets.remove(key)
            guard self.window?.attachedSheet == nil else { return }
            then(known)
        }
    }

    /// A remote project's last repository answer (nil before any), and a fresh probe for next time.
    private func remoteProbe(_ project: Project) -> NewTaskModel.Probe? {
        let app = self.app
        Task { _ = await app.probeRepository(project) }
        return app.repoProbes[project.id].map { var p = $0; p.cached = true; return p }
    }

    private func showNewTask(_ project: Project, known: NewTaskModel.Probe?, copy: Bool) {
        guard let window, window.attachedSheet == nil else { return }
        let sheet = makeSheet(over: window)
        sheet.autorecalculatesKeyViewLoop = true  // Tab reaches the copy's fields, which appear after the sheet opens
        let host = NSHostingController(rootView: newTaskSheet(project, known: known, carrying: nil, copy: copy))
        host.sizingOptions = [.preferredContentSize]
        sheet.contentViewController = host
        sheetWindow = sheet
        window.beginSheet(sheet)
    }

    /// «Новый чат» for `project` with a fresh model; `old`: the model of the project switched away from — its name,
    /// prompt, fold and agent carry over (HD-164).
    private func newTaskSheet(_ project: Project, known: NewTaskModel.Probe?, carrying old: NewTaskModel?, copy: Bool = false) -> NewTaskSheet {
        let id = project.id
        newTaskLoad?.cancel()
        old?.cancelFetch()
        let model = NewTaskModel(project: project, git: app.git(for: project), taskBranches: app.taskBranches(id), known: known,
                                 chatNames: { [weak app] in app?.state.tasks.filter { $0.projectId == id }.map(\.name) ?? [] },
                                 branchHolder: { [weak app] in app?.branchHolder($0, at: $1, projectId: id) },
                                 copyPaths: { [weak app] in app?.copyPaths(host: project.host) ?? [] }, copyQueue: app.copyQueue)
        if copy { model.worktree = true }
        model.agent = old?.agent ?? app.config.defaultAgent
        model.promptOpen = old?.promptOpen ?? app.state.newChatPromptOpen
        if let old {
            model.name = old.name
            model.message = old.message
        }
        newTaskModel = model
        newTaskLoad = Task { await model.load() }
        return NewTaskSheet(model: model, projects: app.state.projects, projectId: id,
                            onProject: { [weak self] in self?.switchNewTask(to: $0) },
                            onPromptOpen: { [weak app] open in app?.perform { $0.newChatPromptOpen = open } },
                            onCreate: { [weak self] name, message, mode in
                                self?.closeNewTask()
                                guard let app = self?.app else { return }
                                // Turning the suggested command on is the opt-in: it becomes the project's own.
                                if let command = model.commandToSave, let p = app.project(id) {
                                    app.perform { $0.setWorktreeSetup(id: id, copy: p.worktreeCopy, command: command) }
                                }
                                app.createTask(projectId: id, name: name, firstMessage: message, mode: mode, setup: model.setupScript,
                                               autoNamed: model.chatNameIsAuto, agent: model.agent, made: model.madeBranch)
                            },
                            onCancel: { [weak self] in self?.closeNewTask() })
    }

    /// The header's project pop-up: the same sheet, a new model for that project once its repository answered.
    func switchNewTask(to id: UUID) {
        guard let old = newTaskModel, !old.creating, let project = app.project(id),
              let host = sheetWindow?.contentViewController as? NSHostingController<NewTaskSheet> else { return }
        newTaskSwitchTarget = id
        if project.host != nil {
            host.rootView = newTaskSheet(project, known: remoteProbe(project), carrying: old)
            return
        }
        let app = self.app
        Task { [weak self] in
            let known = await answer(within: Self.sheetProbeTimeout) { await app.probeRepository(project) }
            // Closed, switched, or another project picked meanwhile (A → B fast: B's sheet stays, whichever answers last).
            guard let self, self.newTaskModel === old, !old.creating, self.newTaskSwitchTarget == id else { return }
            host.rootView = self.newTaskSheet(project, known: known, carrying: old)
        }
    }

    private func closeNewTask() {
        guard let window, let sheet = sheetWindow, newTaskModel != nil else { return }
        newTaskLoad?.cancel()
        newTaskLoad = nil
        newTaskModel?.cancelFetch()
        if let wait = sheet.attachedSheet { sheet.endSheet(wait) }  // the «Создаётся worktree…» alert
        window.endSheet(sheet)
        sheetWindow = nil
        newTaskModel = nil
    }

    /// No closing (→ quitting) while the new-task sheet runs `git worktree add`.
    /// A new-task create is in progress: closing the window or quitting would abandon a half-made worktree.
    public var isCreatingTask: Bool { newTaskModel?.creating == true }
    /// Closing the main window quits, also with the settings window open: that one alone would keep the app running.
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        askAndQuit()
        return false
    }

    private lazy var quitQuestion = QuitQuestion(app: app)
    private weak var creatingNotice: NSWindow?
    private struct DeletionSheet { weak var window: NSWindow?; weak var model: DeleteChatModel? }
    private var deletionSheet: DeletionSheet?

    private var deletingSheet: NSWindow? { deletionSheet?.model?.isDeleting == true ? deletionSheet?.window : nil }

    /// Sheet (not modal) on the main window; `then(true)` = quit confirmed. Never stacks a second alert:
    /// with one already up, `then(false)` right away; also when a copy began to be created meanwhile (CLI/MCP).
    /// `then` is always called exactly once.
    public func confirmQuit(_ risks: QuitRisks, then: @escaping @MainActor (Bool) -> Void) {
        // An open sheet («Новый чат», settings) may hold typed text; `terminate` itself never gets here past one.
        // A deletion under way holds nothing typed: the quit waits for its move by itself (HD-192).
        let sheetOpen = NSApp.windows.compactMap(\.attachedSheet).contains { $0 !== deletingSheet }
        let text = risks.question ?? (sheetOpen ? (L10n.sheetOpenQuit, L10n.sheetOpenQuitInfo) : nil)
        guard let window, let text else { then(true); return }
        guard !quitQuestion.isOpen else { then(false); return }
        quitQuestion.isOpen = true
        // Quit from Settings («Обновить до …» there): the question would hide behind that window.
        if NSApp.isActive, !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        comeForwardToAsk()
        topSheet(of: window).beginHangarSheet({ end in  // on the window it would queue unseen behind an open sheet
            ConfirmSheet(message: text.message, info: text.info, button: L10n.quit,
                         onConfirm: { end(.OK) }, onCancel: { end(.cancel) })
        }, done: { [weak self] response in
            self?.quitQuestion.isOpen = false
            guard response == .OK, let self else { then(false); return }
            guard !self.creatingCopy else {
                then(false)
                quitAfterSheet { self.notifyCreatingTask() }
                return
            }
            then(true)
        })
    }

    /// Asked to quit from the Dock or a script while another app is in front: an unseen question looks like an app that won't
    /// quit. macOS may refuse to bring it forward, then its Dock icon bounces until it is.
    func comeForwardToAsk() {
        guard !NSApp.isActive else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["HANGAR_DEBUG_NO_ACTIVATE"] != nil { return }  // a verification run beside the user's work
        #endif
        bringUp()
        NSApp.requestUserAttention(.criticalRequest)
    }

    /// A worktree is being made, from «Новый чат» or for the CLI/MCP.
    private var creatingCopy: Bool { isCreatingTask || app.controlCreating > 0 }

    /// `applicationShouldTerminate`; `reply` comes later when a question or a chat on its way to the Trash holds the quit.
    public func shouldTerminate(forced: Bool, reply: @escaping @MainActor (Bool) -> Void) -> NSApplication.TerminateReply {
        let answer = quitQuestion.shouldTerminate(creating: creatingCopy, forced: forced, refuse: notifyCreatingTask,
                                                  ask: { confirmQuit($0, then: $1) }, reply: reply)
        // Refused, or asked already: what says so must be seen.
        if answer == .terminateCancel { comeForwardToAsk() }
        return answer
    }

    /// A quit from the window's close button, or from the «state.json is newer» alert (HD-179) once that one is gone: past the
    /// other open sheets, which would hold `terminate`.
    public func askAndQuit() {
        quitQuestion.start(creating: creatingCopy, refuse: notifyCreatingTask) { risks in
            confirmQuit(risks) { [weak self] ok in
                if ok { self?.quitPastSheets() }
            }
        }
    }

    /// Before `NSApp.terminate`: true — nothing is left to it, past a sheet the close button's way is taken.
    public func quitsByItself() -> Bool {
        let route = quitQuestion.route(sheetOpen: NSApp.windows.contains { $0.attachedSheet != nil })
        if route == .pastSheets {
            comeForwardToAsk()
            askAndQuit()
        }
        return route != .appKit
    }

    /// The quit Apple event: does what the answer says, except for `ordinary` and `force`, which are the caller's.
    public func answerQuit(reason: OSType?) -> QuitRequestAnswer {
        let answer = quitQuestion.answer(reason: reason, typed: newTaskModel?.hasTypedText == true, creating: creatingCopy)
        switch answer {
        case .ordinary, .force: break
        case .keepQuestion: comeForwardToAsk()
        case .ask:
            comeForwardToAsk()
            askAndQuit()
        case .waitForMove: quitPastSheets()
        }
        return answer
    }

    /// After «Выйти», once its sheet is gone, or with nothing to ask about.
    private func quitPastSheets() {
        quitAfterSheet { [weak self] in
            guard let self else { return }
            // Again: one may have begun since the answer, and the sheets must not go for a quit that is refused.
            if creatingCopy { notifyCreatingTask(); return }
            dismissModalsForForcedQuit()
            quitQuestion.quit { NSApp.terminate(nil) }
        }
    }

    /// Non-modal feedback for a refused close/quit: a sheet on the new-task sheet (or whatever is open, or the window);
    /// it goes when the creation ends.
    public func notifyCreatingTask() {
        guard let window, creatingNotice?.sheetParent == nil else { return }
        creatingNotice = topSheet(of: window).beginHangarSheet { end in ConfirmSheet(message: L10n.creatingWorktreeWait, onConfirm: { end(.OK) }) }
        closeCreatingNoticeWhenDone()
    }

    private func closeCreatingNoticeWhenDone() {
        let creating = withObservationTracking { creatingCopy } onChange: { [weak self] in
            Task { @MainActor in self?.closeCreatingNoticeWhenDone() }
        }
        if !creating, let notice = creatingNotice { notice.sheetParent?.endSheet(notice) }
    }

    private func makeSheet(over window: NSWindow) -> NSWindow {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.sheetWidth, height: Theme.sheetPlaceholderHeight),
                             styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        sheet.backgroundColor = Theme.bg2
        sheet.appearance = window.appearance
        return sheet
    }

    private func begin<V: View>(_ sheet: NSWindow, _ view: V, on window: NSWindow) {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        sheet.contentViewController = host
        sheetWindow = sheet
        window.beginSheet(sheet)
    }

    /// «Удалённый проект»: connect, find the folder, show the server; «Добавить» adds the project.
    func presentRemoteProject(thenNewTask: Bool = false) {
        guard let window, window.attachedSheet == nil else { return }
        let sheet = makeSheet(over: window)
        let model = RemoteProjectModel(remote: app.remote, configHosts: app.configHosts(),
                                       release: { [weak self] in self?.app.releaseUnusedHost($0) })
        let close: () -> Void = { [weak self, weak sheet] in
            guard let self, let sheet else { return }
            window.endSheet(sheet)
            self.sheetWindow = nil
            self.remoteProjectModel = nil
            self.remoteProjectAdd = nil
        }
        let add: (String, String) -> Void = { [weak self] host, path in
            close()
            guard let self else { return }
            let id = self.app.addRemoteProject(host: host, path: path, select: true)
            if thenNewTask { DispatchQueue.main.async { self.presentNewTask(projectId: id) } }
        }
        remoteProjectModel = model
        remoteProjectAdd = add
        let height = window.contentLayoutRect.height
        begin(sheet, RemoteProjectSheet(model: model, windowHeight: height, onAdd: add, onCancel: { model.cancel(); close() }), on: window)
    }

    /// «Доступна версия X» (HD-086): from the status-bar pill or Settings.
    func presentUpdate() {
        guard let window, window.attachedSheet == nil, app.updates.offer != nil else { return }
        let sheet = makeSheet(over: window)
        let close: () -> Void = { [weak self, weak sheet] in
            guard let self, let sheet else { return }
            window.endSheet(sheet)
            self.sheetWindow = nil
            self.app.updates.closeSheet = nil
        }
        app.updates.closeSheet = close
        begin(sheet, UpdateSheet(model: app.updates, onClose: close), on: window)
    }

    /// «Подключиться к хосту…»: a plain ssh shell tab on the host (HD-064).
    func presentConnectHost() {
        guard let window, window.attachedSheet == nil else { return }
        let sheet = makeSheet(over: window)
        let close: () -> Void = { [weak self, weak sheet] in
            guard let self, let sheet else { return }
            window.endSheet(sheet)
            self.sheetWindow = nil
        }
        let view = ConnectHostSheet(configHosts: app.configHosts(), onConnect: { [weak self] host in
            close()
            self?.app.openHostShell(host)
        }, onCancel: close)
        begin(sheet, view, on: window)
    }

    /// «Новый подчат…» (HD-128, HD-131): the sub-chat starts at once in the chat's folder (or a copy made first); a failure is an alert.
    func presentNewSubSession(parent id: UUID) {
        guard let window, window.attachedSheet == nil, let parent = app.state.tasks.first(where: { $0.id == id && !$0.archived }) else { return }
        let sheet = makeSheet(over: window)
        let close: () -> Void = { [weak self, weak sheet] in
            guard let self, let sheet else { return }
            window.endSheet(sheet)
            self.sheetWindow = nil
        }
        let canWorktree = !app.isFreeChatTask(id) && app.project(parent.projectId)?.host == nil
        let view = SubSessionSheet(parentName: parent.name, canWorktree: canWorktree, agent: app.config.defaultAgent,
                                   onStart: { [weak self] prompt, agent, worktree in
            close()
            guard let self else { return }
            let app = self.app, ctx = self.ctx
            let name = messageChatName(prompt) ?? L10n.newSubChat
            Task {
                if case .failure(let e) = await app.spawnSubSession(parent: id, name: name, prompt: prompt, kind: agent, worktree: worktree,
                                                                    base: nil) {
                    ctx.showError(L10n.subChatFailed, e.message)
                }
            }
        }, onCancel: close)
        begin(sheet, view, on: window)
    }

    /// «Сервер <host>»: the check again, the plan, installs and the server's integrations.
    func presentServer(_ host: String) {
        guard let window, window.attachedSheet == nil else { return }
        let sheet = makeSheet(over: window)
        let model = ServerCheckModel(host: host, remote: app.remote, run: ServerCheckModel.sshRun(remote: app.remote, host: host))
        let close: () -> Void = { [weak self, weak sheet] in
            guard let self, let sheet else { return }
            window.endSheet(sheet)
            self.sheetWindow = nil
            self.serverModel = nil
        }
        serverModel = model
        Task { [app] in
            await model.refresh()
            await app.retryHooks(host)
        }
        begin(sheet, ServerCheckSheet(model: model, windowHeight: window.contentLayoutRect.height, onClose: close), on: window)
    }

    private func presentProjectSettings(_ id: UUID) {
        guard let window, window.attachedSheet == nil, let project = app.project(id) else { return }
        withRepository(project, sheet: "settings") { [weak self] known in self?.showProjectSettings(project, known: known) }
    }

    private func showProjectSettings(_ project: Project, known: NewTaskModel.Probe?) {
        guard let window, window.attachedSheet == nil else { return }
        let id = project.id
        app.loadWorktrees(projectId: id)  // its tab may not have been opened since launch
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.sheetWidth, height: Theme.sheetPlaceholderHeight),
                             styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        sheet.backgroundColor = Theme.bg2
        sheet.appearance = window.appearance
        let close: () -> Void = { [weak self, weak sheet] in
            guard let self, let sheet else { return }
            window.endSheet(sheet)
            self.sheetWindow = nil
        }
        let view = ProjectSettingsSheet(project: project, git: app.git(for: project), runner: app.runner(for: project), known: known?.availability, onSave: { [weak self] name, path, baseBranch, worktreeRoot, setup in
            close()
            self?.app.perform {
                $0.updateProject(id: id, name: name, path: path, baseBranch: baseBranch, worktreeRoot: worktreeRoot)
                $0.setWorktreeSetup(id: id, copy: setup.copy, command: setup.command)
            }
            // The visible task's diff base may be this project's default.
            if self?.app.selectedTask?.projectId == id { self?.app.inspector.baseChanged() }
        }, onNotifications: { [weak self] in self?.app.setProjectNotifications(id, $0) },
        onNewChatsInCopy: { [weak self] on in self?.app.perform { $0.setNewChatsInCopy(projectId: id, on) } }, onKeepWorktreesBeside: { [weak self] in
            self?.app.perform { s in s.projects.firstIndex { $0.id == id }.map { s.projects[$0].worktreeRoot = nil } }
        }, onActions: { [weak self] actions, hidden in self?.app.perform { $0.setActions(projectId: id, actions, hidden: hidden) } },
        loadRepo: { [weak self] in await self?.app.loadRepoActions(folder: project.path, project: project) ?? RepoActions() },
        discover: { [weak self] in await self?.app.discoverActions(folder: project.path, project: project) ?? [] },
        notIgnored: { [weak self] in self?.app.unignoredCopies[id] ?? [] }, onHideFromGit: { [weak self] in await self?.app.hideCopiesFromGit(id) },
        onCancel: close)
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        sheet.contentViewController = host
        sheetWindow = sheet
        window.beginSheet(sheet)
    }

    /// Archive / delete / remove confirmation as a Hangar sheet (`ConfirmSheet`).
    private func confirm(_ message: String, _ info: String, _ button: String, _ then: @escaping () -> Void) {
        guard let window, window.attachedSheet == nil else { return }
        sheetWindow = window.beginHangarSheet({ end in
            ConfirmSheet(message: message, info: info, button: button, onConfirm: { end(.OK); then() }, onCancel: { end(.cancel) })
        }, done: { [weak self] _ in self?.sheetWindow = nil })
    }

    /// The same question over whatever sheet is open; a forced quit answers no.
    private func ask(_ message: String, _ info: String, _ button: String) async -> Bool {
        guard let window else { return false }
        return await withCheckedContinuation { answer in
            topSheet(of: window).beginHangarSheet({ end in
                ConfirmSheet(message: message, info: info, button: button, onConfirm: { end(.OK) }, onCancel: { end(.cancel) })
            }, done: { answer.resume(returning: $0 == .OK) })
        }
    }

    /// «Удалить навсегда» of a closed chat (HD-192).
    func presentDeleteChat(_ id: UUID) {
        guard let window, window.attachedSheet == nil else { return }
        weak var sheet: NSWindow?
        guard let deletion = ChatDeletion(id, ctx: ctx, close: { [weak window] in sheet.map { window?.endSheet($0) } }) else { return }
        #if DEBUG
        Self.debugDeleteModel = deletion.model
        #endif
        sheet = window.beginHangarSheet({ _ in DeleteChatSheet(model: deletion.model) }, done: { _ in Task { await deletion.finish() } })
        deletionSheet = sheet.map { DeletionSheet(window: $0, model: deletion.model) }
    }

    private func showError(_ message: String, _ info: String) {
        guard let window, window.attachedSheet == nil else { return }
        window.beginHangarSheet { end in ConfirmSheet(message: message, info: info, onConfirm: { end(.OK) }) }
    }

    private func showConfigWarning(_ text: String) {
        guard let window else { return }
        window.beginHangarSheet { end in
            ConfirmSheet(message: L10n.configNotApplied, info: "\(text)\n\(L10n.usingDefaults)", onConfirm: { end(.OK) })
        }
    }
}
