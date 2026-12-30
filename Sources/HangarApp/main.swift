import AppKit
import CoreServices
import os
import ControlServer
import Exec
import GhosttyBridge
import HangarUI
import Network
import Workspace

// Before anything reads the environment: every tab inherits it.
for key in inheritedAgentEnvToScrub(ProcessInfo.processInfo.environment) { unsetenv(key) }

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var windowController: MainWindowController?
    var appState: AppState?
    var server: ControlServer?
    /// Claude's freshest limits: the local socket and every host's socket merge into it (HD-137).
    let usageSnapshot = UsageSnapshot()
    /// `kill -TERM` (logout of a launchd job, a script) or the system going down with nothing to lose: quit through `applicationWillTerminate`, never ask.
    private var mustQuit = false
    private var sigterm: DispatchSourceSignal?

    func applicationWillFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)  // the default action would kill the app before the state is saved
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.quitWithoutAsking() }
        }
        source.resume()
        sigterm = source
    }

    private func quitWithoutAsking() {
        mustQuit = true
        // A sheet or `runModal` would hold `terminate` until Esc; quit once the modal loop has unwound.
        dismissModalsForForcedQuit()
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(quitEvent(_:reply:)),
                                                     forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configURL: URL = {
            #if DEBUG
            // Verification runs must not touch the real config file.
            if let path = ProcessInfo.processInfo.environment["HANGAR_CONFIG"] { return URL(fileURLWithPath: path) }
            #endif
            return home.appendingPathComponent(".config/hangar/config.toml")
        }()
        let (config, warning) = HangarConfig.load(from: configURL)
        L10n.language = config.language  // the Ghostty alert below is already localized

        let stateDir: URL = {
            #if DEBUG
            // Verification runs must not touch the real state file.
            if let dir = ProcessInfo.processInfo.environment["HANGAR_STATE_DIR"] { return URL(fileURLWithPath: dir) }
            #endif
            return home.appendingPathComponent("Library/Application Support/Hangar")
        }()
        let socketPath = stateDir.appendingPathComponent("hangar.sock").path
        startControlServer(stateDir: stateDir, socketPath: socketPath)
        Theme.current = config.theme
        startGhostty(colors: Theme.terminalColors())

        let store = StateStore(directory: stateDir)
        let result = store.load()
        // Without a way to save, anything done here would be lost: say why and quit, the file stays for the newer app (HD-179).
        if case .newer(let url) = result {
            if activateAllowed { NSApp.activate(ignoringOtherApps: true) }
            stateNewerAlert(url).runModal()
            NSApp.terminate(nil)
            return
        }
        let state: WorkspaceState
        if case .loaded(let loaded) = result { state = loaded } else { state = WorkspaceState() }
        let app = AppState(state: state, store: store, config: config, configURL: configURL, socketPath: socketPath,
                           usageSnapshot: usageSnapshot)
        app.integrationCLI = hangarCLIPath(bundle: .main)
        app.tabHookCLI = app.integrationCLI
        app.openShim = OpenShim.install(in: stateDir, cli: app.tabHookCLI)
        app.conversationRemovalAllowed = server != nil  // without the lock another Hangar may own this state
        app.holdIntegrationUntilLaunch()  // restored agent tabs wait for `integrateAtLaunch`'s migration
        Task { await app.sweepTombstones(host: nil) }  // an archive cut short by the last quit
        #if DEBUG
        // Debug runs never touch the real ~/.claude / ~/.codex: overrides, else a throwaway temp copy.
        let env = ProcessInfo.processInfo.environment
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-debug")
        app.claudeSettingsURL = env["HANGAR_CLAUDE_SETTINGS"].map(URL.init(fileURLWithPath:)) ?? scratch.appendingPathComponent("claude/settings.json")
        app.codexConfigURL = env["HANGAR_CODEX_CONFIG"].map(URL.init(fileURLWithPath:)) ?? scratch.appendingPathComponent("codex/config.toml")
        app.conversationRemovalAllowed = server != nil && env["HANGAR_CLAUDE_SETTINGS"] != nil
        let debugTrash = stateDir.appendingPathComponent("DebugTrash")
        app.chatTrash = { path in
            try FileManager.default.createDirectory(at: debugTrash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: path, toPath: debugTrash.path + "/" + (path as NSString).lastPathComponent)
        }
        app.findAgentDirs = nil  // CLAUDE_CONFIG_DIR / CODEX_HOME would lead back to real files
        app.claudeJSONURL = env["HANGAR_CLAUDE_JSON"].map(URL.init(fileURLWithPath:)) ?? scratch.appendingPathComponent("claude.json")
        // A stand-in helper path, so a verification run writes its (temp) agent files like an installed app.
        if let cli = env["HANGAR_DEBUG_CLI"] { app.integrationCLI = cli }
        // The tabs' own hooks call the `hangar` built next to this app.
        app.tabHookCLI = Bundle.main.executableURL.map { $0.deletingLastPathComponent().appendingPathComponent("hangar").path }
        app.openShim = OpenShim.install(in: stateDir, cli: app.tabHookCLI)
        if let ssh = env["HANGAR_SSH"] { app.sshPath = ssh }  // verification runs never dial real hosts
        app.autoUpgradeRemote = env["HANGAR_SSH"] != nil  // a real server's files are never written by a debug run
        if let config = env["HANGAR_SSH_CONFIG"] { app.sshConfigPath = config }  // a fixture instead of ~/.ssh/config
        #endif
        Task { await app.lookAfterChatsAtLaunch() }
        app.statuslineSync = true
        Task { await app.integrateAtLaunch() }  // after the DEBUG overrides: never the real files in a debug run
        let wc = MainWindowController(app: app, configWarning: warning)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        windowController = wc
        store.onNewer = { [weak self] in self?.stateBecameNewer($0) }
        wc.enableNotifications()
        appState = app
        app.updates.start()  // after the window: an offer found shows its pill
        for url in pendingLinks { wc.openLink(url) }
        pendingLinks = []
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appState?.remote.didWake() }
        }
        network.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                defer { self.lastPath = path }
                guard let last = self.lastPath, last != path else { return }  // the first one is the network as it is
                self.appState?.remote.networkChanged(available: path.status == .satisfied)
            }
        }
        network.start(queue: .main)
        if activateAllowed { NSApp.activate(ignoringOtherApps: true) }
        if let text = loadAlert(for: result), let window = wc.window {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = text
            alert.addButton(withTitle: L10n.ok)
            alert.beginSheetModal(for: window)
        }
    }

    /// A newer Hangar wrote state.json while this one runs: the same alert as at launch, then a quit with the usual
    /// questions (`askAndQuit`); cancelled there, the next change brings the alert back.
    private func stateBecameNewer(_ url: URL) {
        if quitting {
            // The last save, at quit: say it once, unless nobody would answer.
            if !newerTold, !mustQuit { newerTold = true; stateNewerAlert(url).runModal() }
            return
        }
        guard !newerAlertUp, let window = windowController?.window else { return }
        newerAlertUp = true
        newerTold = true
        stateNewerAlert(url).beginSheetModal(for: window) { [weak self] response in
            self?.newerAlertUp = false
            guard response != .abort else { return }  // ended by a forced quit, already on its way
            quitAfterSheet { self?.windowController?.askAndQuit() }
        }
    }
    private var newerAlertUp = false
    private let network = NWPathMonitor()
    private var lastPath: NWPath?
    private var newerTold = false
    private var quitting = false

    private var activateAllowed: Bool {
        #if DEBUG
        // Verification runs next to the user's work: don't steal focus.
        return ProcessInfo.processInfo.environment["HANGAR_DEBUG_NO_ACTIVATE"] == nil
        #else
        return true
        #endif
    }

    /// Every quit Apple event. AppKit's own handler drops it before `terminate` while a sheet is open, and lets the system take
    /// unsaved text with it. Still here after `terminate`: refused, and the sender is told so, as AppKit does.
    @objc func quitEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        // 0x7768793F = keyAEQuitReason ('why?')
        let reason = event.attributeDescriptor(forKeyword: AEKeyword(0x7768793F))?.enumCodeValue
        let answer = windowController?.answerQuit(reason: reason) ?? (isSystemShutdown(reason: reason) ? .force : .ordinary)
        if answer == .force { return quitWithoutAsking() }
        if !answer.refusesTheMac {
            if quitsByItself() { return }
            NSApp.terminate(nil)
        }
        reply.setParam(NSAppleEventDescriptor(int32: Int32(userCanceledErr)), forKeyword: AEKeyword(keyErrorNumber))
    }

    func quitsByItself() -> Bool { !mustQuit && windowController?.quitsByItself() == true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let wc = windowController else { return .terminateNow }
        return wc.shouldTerminate(forced: mustQuit) { NSApp.reply(toApplicationShouldTerminate: $0) }
    }

    /// `hangar://` links (HD-066). A cold launch may deliver them before the window exists: kept until it does.
    private var pendingLinks: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let wc = windowController else { pendingLinks += urls; return }
        for url in urls { wc.openLink(url) }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        appState?.remote.appBecameActive()
    }

    func applicationWillTerminate(_ notification: Notification) {
        quitting = true
        appState?.stopLanguages()  // before the ssh masters: remote tsservers end on stdin EOF
        appState?.stopSearch()
        appState?.remote.stopAll()
        appState?.keepAwake.stop()
        appState?.saveNow()
        server?.stop()  // after the save: it is the single-instance lock, a new Hangar must read the saved state
        appState?.updates.launchPendingInstall()  // state is saved: the helper swaps the bundle once we exit
        GhosttyApp.removeConfigFiles()
        // ghostty_surface_free waits for the child with no timeout: one that ignores SIGHUP would hang quit. State is saved and the server stopped by now.
        Thread.detachNewThread { sleep(3); _exit(0) }
        TerminalSurfaceView.freeAll()  // last: blocks until every tab's child has exited
    }

    /// The socket doubles as the single-instance lock: a live one means another Hangar owns this state dir.
    private func startControlServer(stateDir: URL, socketPath: String) {
        ensurePrivateDirectory(stateDir, tightenExisting: stateDir.standardizedFileURL.path == defaultStateDirectoryPath())
        // Messages that arrive before AppState exists are dropped.
        let server = ControlServer(path: socketPath, handler: { [weak self] in self?.appState?.handle($0) },
                                   onRequest: { [weak self] id, call in
                                       await self?.appState?.respond(id, call)
                                           ?? ControlResponse(id: id, body: .failure(ControlError(code: .failed, message: "Hangar is starting")))
                                   }, usage: usageSnapshot)
        do {
            try server.start()
            self.server = server
        } catch .alreadyRunning(let pid) {
            if activateAllowed { NSRunningApplication(processIdentifier: pid)?.activate() }
            exit(0)
        } catch {
            // Without the socket hooks can't reach the app; terminals and fallbacks still work.
            uiLog.error("control socket failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Without Ghostty every terminal would be blank: ask to retry or quit instead of continuing silently.
    private func startGhostty(colors: TerminalColors) {
        while true {
            do {
                try GhosttyApp.shared.start(colors: colors, padding: (x: Theme.terminalPaddingX, y: Theme.terminalPaddingY))
                return
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = L10n.ghosttyFailed
                alert.informativeText = String(describing: error)
                alert.addButton(withTitle: L10n.retry)
                alert.addButton(withTitle: L10n.quit)
                if alert.runModal() != .alertFirstButtonReturn { exit(0) }  // user chose to quit
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Every quit that a person asks for (the menu, ⌘Q, the Dock) comes through here.
final class HangarApplication: NSApplication {
    override func terminate(_ sender: Any?) {
        if (delegate as? AppDelegate)?.quitsByItself() == true { return }
        super.terminate(sender)
    }
}

// A write to a dead child's pipe must not kill the app.
signal(SIGPIPE, SIG_IGN)
let app = HangarApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
