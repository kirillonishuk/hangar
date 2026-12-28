/// When Hangar asks before it quits and how long a «Выйти» holds; the sheets and `NSApp.terminate` stay in `MainWindowController`.
@MainActor final class QuitQuestion {
    private let app: AppState
    /// The question is on screen.
    var isOpen = false
    private var confirmed = false

    init(app: AppState) { self.app = app }

    func decision(creating: Bool, forced: Bool = false) -> QuitDecision {
        app.quitDecision(creating: creating, confirmed: confirmed, asking: isOpen, forced: forced)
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

    /// After a yes: `terminate` asks for a decision at once and gets no second question. The yes holds for this one quit.
    func quit(_ terminate: () -> Void) {
        confirmed = true
        defer { confirmed = false }
        terminate()
    }
}
