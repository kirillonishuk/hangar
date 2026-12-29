import AppKit

/// When Hangar asks before it quits and how long a «Выйти» holds; the sheets and `NSApp.terminate` stay in `MainWindowController`.
@MainActor final class QuitQuestion {
    private let app: AppState
    /// The question is on screen.
    var isOpen = false
    private(set) var confirmed = false
    private var moveTimer: Timer?
    /// Agreed to, a chat is on its way to the Trash: one more ⌘Q would make AppKit quit right in the middle of it.
    var waitsForMove: Bool { moveTimer != nil }

    init(app: AppState) { self.app = app }

    func decision(creating: Bool, forced: Bool = false) -> QuitDecision {
        app.quitDecision(creating: creating, confirmed: confirmed, asking: isOpen, forced: forced)
    }

    /// `typed`: text in «Новый чат». A quit agreed to that waits for a move counts as a question that is up: nothing to add.
    func answer(reason: OSType?, typed: Bool, creating: Bool) -> QuitRequestAnswer {
        quitRequestAnswer(reason: reason, unsaved: typed || app.unsavedCount > 0, creating: creating,
                          moving: !app.movingConversations.isEmpty, questionUp: isOpen || waitsForMove)
    }

    func route(sheetOpen: Bool) -> TerminateRoute { terminateRoute(waitsForMove: waitsForMove, confirmed: confirmed, sheetOpen: sheetOpen) }

    /// The answer to `applicationShouldTerminate`. `reply`: for a later one. A worktree being created would be left half-done: refused.
    func shouldTerminate(creating: Bool, forced: Bool, refuse: () -> Void, ask: (QuitRisks, @escaping @MainActor (Bool) -> Void) -> Void,
                         reply: @escaping @MainActor (Bool) -> Void) -> NSApplication.TerminateReply {
        switch decision(creating: creating, forced: forced) {
        case .terminateNow: return waitsForMove(forced: forced) { reply(true) } ? .terminateLater : .terminateNow
        case .cancelCreating:
            refuse()
            return .terminateCancel
        // A repeated ⌘Q while the sheet is up must not open a second one nor reply twice.
        case .alreadyAsking: return .terminateCancel
        case .ask(let risks):
            ask(risks) { [weak self] yes in
                if yes, self?.waitsForMove(forced: false, { reply(true) }) == true { return }
                reply(yes)
            }
            return .terminateLater
        }
    }

    /// Closing the main window, or «Выйти» in the «state.json is newer» alert (HD-179): `ask` also with nothing at risk, an open
    /// sheet has its own question.
    func start(creating: Bool, refuse: () -> Void, ask: (QuitRisks) -> Void) {
        switch decision(creating: creating) {
        case .cancelCreating: refuse()
        case .alreadyAsking: break  // the question was open already: its answer decides
        case .ask(let risks): ask(risks)
        case .terminateNow: ask(QuitRisks())
        }
    }

    /// Quitting is agreed to (or nothing was at risk): a chat on its way to the Trash (HD-192) gets there first, for at most 10 s,
    /// and no other one starts. False: nothing to wait for, `go` is not called. A timer, not a Task: `terminate` runs its own
    /// loop, and one begun inside the main queue would never get to a Task.
    private func waitsForMove(forced: Bool, _ go: @escaping @MainActor () -> Void) -> Bool {
        app.quitting = true
        let began = ProcessInfo.processInfo.systemUptime
        let waits: @MainActor () -> Bool = { [app] in
            quitWaitsForMove(moving: !app.movingConversations.isEmpty, forced: forced, waited: ProcessInfo.processInfo.systemUptime - began)
        }
        guard waits() else { return false }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard !waits(), let self else { return }
                self.moveTimer?.invalidate()
                self.moveTimer = nil
                go()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        moveTimer = timer
        return true
    }

    /// After a yes: `terminate` asks for a decision at once and gets no second question. The yes holds for this one quit.
    func quit(_ terminate: () -> Void) {
        confirmed = true
        defer { confirmed = false }
        terminate()
    }
}
