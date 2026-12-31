import ControlServer
import Exec
import Foundation
import Observation
import Power

public enum HostState: Equatable, Sendable {
    case disconnected, connecting, connected
    case reconnecting(attempt: Int)
    case unreachable(String)
}

public struct HostInfo: Equatable {
    public var state: HostState = .disconnected
    public var home: String?
    public var report: ServerReport?
    /// What became of forwarding the host socket to the server; nil — not connected.
    public var socket: SocketForward?
    /// The host socket is forwarded to the server: agent statuses and limits arrive.
    public var forwarding: Bool { socket == .ready }
    /// Hooks can reach Hangar: the socket is there and something on the server can write to it.
    public var canHear: Bool { forwarding && report?.socketClient != nil }
    /// `canHear` of the last connection, kept after its loss.
    public var hears = false
    /// The agents' hooks are wanted there but could not be installed: nothing would tell their statuses.
    public var hooksMissing = false
    public var authFailed = false
    /// The login did not end in time: the key may be waiting for the user (HD-202).
    public var loginTimedOut = false
    /// The login shell (path) is csh/tcsh: given up with a readable reason, no retry.
    public var unsupportedShell: String?
    /// `reconnecting` with no timer: the next attempt waits for the app to become active.
    public var retryPaused = false

    /// Something on the server is missing or stale (sidebar warning, HD-047).
    public var needsAttention: Bool {
        guard state == .connected, let r = report else { return false }
        return !r.missingRequired.isEmpty || r.remoteOutdated(current: hangarRemoteVersion) || r.socketClient == nil || !forwarding || hooksMissing
    }

    /// The dot on the server's row and on the «Серверы» tab, the row at the bottom of its projects: `needsAttention`, or the connection was given up.
    public var hasProblem: Bool {
        if case .unreachable = state { return true }
        return needsAttention
    }
}

public enum RemoteHostError: LocalizedError, Equatable, CustomStringConvertible {
    case notConnected(String)
    public var description: String {
        switch self { case let .notConnected(h): "host \(h) is not connected" }
    }
    public var errorDescription: String? { description }
}

/// Every ssh host: its master, the events-only host socket and bounded reconnect (HD-047). No timers while idle:
/// a retry is scheduled only while the app is active or the host had working agents; a host given up on gets one more
/// attempt when something may have changed: activation, wake, another network, at most one a minute (HD-202).
@MainActor @Observable public final class RemoteHosts {
    public private(set) var hosts: [String: HostInfo] = [:]
    @ObservationIgnored public var onConnected: ((String) -> Void)?
    /// Reconnect gave up or was refused (auth, unsupported shell): the host's leaves are no longer running anything we see.
    @ObservationIgnored public var onUnreachable: ((String) -> Void)?
    /// A connected host's link broke or was closed by the user: its agents go on unseen.
    @ObservationIgnored public var onLost: ((String) -> Void)?
    /// Any change of a host's info (AppKit views that don't observe, e.g. a leaf's «connecting» bar).
    @ObservationIgnored public var onChange: ((String) -> Void)?

    /// Test seams.
    @ObservationIgnored var connectTimeout: Double = 30
    @ObservationIgnored var checkTimeout: Double = 30
    @ObservationIgnored var probeTimeout: Double = 10
    @ObservationIgnored var forwardTimeout: Double = 10
    /// Between two attempts that events cause.
    @ObservationIgnored var retryGap: Duration = .seconds(60)
    static let maxAttempts = 10
    /// The check prints ~1 KB; a flood from the server is cut here.
    static let maxCheckOutput = 262_144
    /// Any other command's stdout/stderr (git, `cat` of an integration file) from the untrusted server.
    static let maxOutput = 64 << 20

    @ObservationIgnored private let paths: SSHPaths
    @ObservationIgnored private let sshPath: String
    @ObservationIgnored private let schedule: (Duration, @escaping @MainActor () -> Void) -> (() -> Void)
    @ObservationIgnored private let isActive: () -> Bool
    @ObservationIgnored private let hasWorking: (String) -> Bool
    @ObservationIgnored private let onMessage: (String, ControlMessage) -> Void
    @ObservationIgnored private var links: [String: Link] = [:]
    /// Kept across `remove`: a re-added host's `connect` then waits for the old master's pending `-O exit`.
    @ObservationIgnored private var masters: [String: SSHMaster] = [:]

    /// Given-up hosts to try once more, at most `maxDialing` at a time.
    @ObservationIgnored private var toDial: [String] = []
    @ObservationIgnored private var dialing = 0
    static let maxDialing = 3
    @ObservationIgnored private var networkChanges = 0
    @ObservationIgnored private var cancelSettling: (() -> Void)?

    private final class Link {
        let master: SSHMaster
        var server: ControlServer?
        var inFlight: Task<Void, Never>?
        /// Forwarding asked for once more over the live master.
        var forwardingAgain: Task<Void, Never>?
        /// Identifies `inFlight`: an older attempt finishing must not clear a newer one.
        var attemptID = 0
        var cancelTimer: (() -> Void)?
        /// Attempts made since the loss; > 0 (or `waiting`) means failures go on with the backoff.
        var attempts = 0
        var reconnecting = false
        /// Lost while inactive and idle: the next attempt waits for `appBecameActive`.
        var waiting = false
        /// Given up on for a reason that may pass and needs no person (`giveUp`): an event tries once more.
        var gaveUp = false
        /// When an event last did.
        var retried: ContinuousClock.Instant?
        /// The last attempt did not get as far as the server: there was no network.
        var offline = false
        /// A probe is on its way: one at a time.
        var probing = false
        /// The master exited while an attempt was still running.
        var died = false
        /// Bumped by disconnect / stopAll: a running attempt must not resurrect the host.
        var generation = 0
        init(master: SSHMaster) { self.master = master }
    }

    /// Hangar's status line for a host's `hangar-remote statusline` (HD-105); set before the first connect.
    @ObservationIgnored public var statusline: (@Sendable (Data, [WireWindow]) -> String?)?
    /// The app's Claude limits snapshot (HD-137); set before the first connect.
    @ObservationIgnored public var usage = UsageSnapshot()

    public init(paths: SSHPaths, sshPath: String,
                schedule: @escaping (Duration, @escaping @MainActor () -> Void) -> (() -> Void) = KeepAwake.taskSchedule,
                isActive: @escaping () -> Bool, hasWorking: @escaping (String) -> Bool,
                onMessage: @escaping (String, ControlMessage) -> Void) {
        self.paths = paths; self.sshPath = sshPath; self.schedule = schedule
        self.isActive = isActive; self.hasWorking = hasWorking; self.onMessage = onMessage
    }

    /// User or launch: a fresh attempt (pending backoff dropped). A call during an attempt waits for that attempt.
    @discardableResult public func connect(_ host: String) async -> HostState {
        let link = self.link(host)
        if let t = link.inFlight { await t.value; return state(host) }
        if state(host) == .connected { return .connected }
        link.cancelTimer?(); link.cancelTimer = nil
        link.attempts = 0; link.reconnecting = false; link.waiting = false
        set(host) { $0.state = .connecting; $0.authFailed = false; $0.loginTimedOut = false; $0.unsupportedShell = nil; $0.retryPaused = false }
        await startAttempt(host).value
        return state(host)
    }

    /// «Проверить сервер»: the check again over the live master, and the forwarding if it is not there.
    public func recheck(_ host: String) async {
        guard state(host) == .connected, let link = links[host] else { return }
        if case let .success(r) = await check(host, link.master), state(host) == .connected { set(host) { $0.report = r; $0.hears = $0.canHear } }
        await forwardAgain(host)
    }

    func setHooksMissing(_ host: String, _ missing: Bool) {
        guard state(host) == .connected else { return }
        set(host) { $0.hooksMissing = missing }
    }

    private func forwardAgain(_ host: String) async {
        guard let link = links[host], let info = hosts[host], info.state == .connected, !info.forwarding, let home = info.home else { return }
        if let t = link.forwardingAgain { return await t.value }
        let attempt = link.attemptID, gen = link.generation
        let t = Task {
            let socket = await openSocket(host, link, home: home, again: true)
            link.forwardingAgain = nil
            guard link.attemptID == attempt, link.generation == gen, state(host) == .connected else { return }
            set(host) { $0.socket = socket; $0.hears = $0.canHear }
        }
        link.forwardingAgain = t
        await t.value
    }

    /// The host's own socket, passed on to the server. Not to be listened on here — nothing to pass on yet: as `late`.
    private func openSocket(_ host: String, _ link: Link, home: String, again: Bool) async -> SocketForward {
        if link.server == nil {
            let server = ControlServer(path: paths.hostSocket(host), remote: true, handler: { [weak self] m in self?.onMessage(host, m) },
                                       statusline: statusline, usage: usage)
            do { try server.start(); link.server = server } catch {
                uiLog.error("host socket \(host, privacy: .public): \(String(describing: error), privacy: .public)")
                return .late
            }
        }
        return await link.master.forward(remote: home + "/.hangar/hangar.sock", local: paths.hostSocket(host), again: again, timeout: forwardTimeout)
    }

    /// Commands on the host; while it is not connected they fail at once instead of dialing ssh directly.
    /// They run with the login PATH of the last check, where it found git and tmux (before any check: sshd's PATH).
    public func runner(_ host: String) -> Runner {
        let (controlPath, sshPath) = (paths.controlPath(host), sshPath)
        return Runner { [weak self] args, cwd in
            guard let self, await state(host) == .connected else { throw RemoteHostError.notConnected(host) }
            let path = await loginPath(host)
            return try await Runner.ssh(host: host, controlPath: controlPath, sshPath: sshPath, maxOutput: Self.maxOutput, path: path)
                .run(args, cwd)
        }
    }

    /// `sshWrite` over the master (file writes after the user confirmed them); not connected → status -1 at once.
    public func write(_ host: String, script: String, args: [String], input: Data) async -> RunResult {
        guard state(host) == .connected else { return RunResult(status: -1, stdout: "", stderr: RemoteHostError.notConnected(host).description) }
        do {
            return try await sshWrite(host: host, controlPath: paths.controlPath(host), sshPath: sshPath, script: script, args: args, input: input)
        } catch {
            return RunResult(status: -1, stdout: "", stderr: "\(error)")
        }
    }

    public func target(_ host: String) -> RemoteTarget? {
        guard let info = hosts[host], info.state == .connected, let home = info.home else { return nil }
        return RemoteTarget(host: host, controlPath: paths.controlPath(host), home: home, tmux: info.report?.tmux ?? false, sshPath: sshPath)
    }

    /// User action: `-O exit`, no reconnect.
    public func disconnect(_ host: String) {
        guard let link = links[host] else { return }
        close(link, host)
        set(host) { $0.state = .disconnected }
        onLost?(host)
    }

    /// The host's last project went away (Task 9): disconnect and forget it; repeating is harmless.
    public func remove(_ host: String) {
        if let link = links[host] { close(link, host) }
        links[host] = nil
        hosts[host] = nil
        onChange?(host)
    }

    /// A host paused for activation gets its next attempt now; a socket the server did not take in time is offered again.
    public func appBecameActive() {
        for (host, info) in hosts where info.state == .connected && info.socket == .late { Task { await forwardAgain(host) } }
        for (host, link) in links where link.waiting && link.inFlight == nil {
            link.waiting = false
            link.attempts += 1
            set(host) { $0.state = .reconnecting(attempt: link.attempts); $0.retryPaused = false }
            startAttempt(host)
        }
        retryGivenUp(news: false)
    }

    /// One attempt each, no backoff behind it, at most once a `retryGap`: a server that sees many logins may ban this Mac.
    /// `news` (wake, another network) within the gap is not lost: tried at its end, or at once if there was no network before.
    private func retryGivenUp(news: Bool) {
        let now = ContinuousClock.now
        for (host, link) in links.sorted(by: { $0.key < $1.key }) where link.gaveUp && !toDial.contains(host) {
            if let last = link.retried, now - last < retryGap, !(news && link.offline) {
                if news, link.cancelTimer == nil {
                    link.cancelTimer = schedule(retryGap - (now - last)) { [weak self] in
                        link.cancelTimer = nil
                        self?.retryGivenUp(news: true)
                    }
                }
                continue
            }
            link.cancelTimer?(); link.cancelTimer = nil
            link.retried = now
            toDial.append(host)
        }
        dialNext()
    }

    private func dialNext() {
        while dialing < Self.maxDialing, !toDial.isEmpty {
            let host = toDial.removeFirst()
            guard let link = links[host], link.gaveUp, link.inFlight == nil else { continue }
            set(host) { $0.state = .connecting }
            let attempt = startAttempt(host)
            dialing += 1
            Task {
                await attempt.value
                dialing -= 1
                dialNext()
            }
        }
    }

    /// After sleep a master may look alive but be dead.
    public func didWake() {
        probeAll()
        retryGivenUp(news: true)
    }

    /// The Mac's network changed (a system event, no polling): Wi-Fi, VPN, a cable. A change comes as a burst, so it settles first.
    public func networkChanged(available: Bool) {
        networkChanges += 1
        let n = networkChanges
        cancelSettling?()
        cancelSettling = schedule(.seconds(2)) { [weak self] in
            guard let self, networkChanges == n else { return }
            probeAll()
            if available { retryGivenUp(news: true) }
        }
    }

    /// One probe per connected host: a master that does not answer is a lost link.
    private func probeAll() {
        for (host, link) in links where state(host) == .connected && !link.probing {
            let gen = link.generation, attempt = link.attemptID, master = link.master, timeout = probeTimeout
            link.probing = true
            Task {
                let alive = await master.probe(timeout: timeout)
                link.probing = false
                guard !alive, link.generation == gen, link.attemptID == attempt, state(host) == .connected else { return }
                master.exit()
                lost(host, .unreachable("no response"))
            }
        }
    }

    /// App quit: every master gets `-O exit`, host sockets go, timers are cancelled; no reconnect.
    public func stopAll() {
        cancelSettling?()
        networkChanges += 1
        toDial = []
        for (host, link) in links {
            close(link, host)
            set(host) { $0.state = .disconnected }
        }
    }

    // MARK: Private

    private func state(_ host: String) -> HostState { hosts[host]?.state ?? .disconnected }
    private func loginPath(_ host: String) -> String? { hosts[host]?.report?.path }

    private func set(_ host: String, _ change: (inout HostInfo) -> Void) {
        var info = hosts[host] ?? HostInfo()
        change(&info)
        guard hosts[host] != info else { return }
        hosts[host] = info
        onChange?(host)
    }

    private func link(_ host: String) -> Link {
        if let l = links[host] { return l }
        let master = masters[host] ?? SSHMaster(host: host, controlPath: paths.controlPath(host), sshPath: sshPath)
        masters[host] = master
        let l = Link(master: master)
        links[host] = l
        return l
    }

    /// A still-running attempt is detached (its generation is stale), so a `connect` right after starts fresh.
    private func close(_ link: Link, _ host: String) {
        link.generation += 1
        link.inFlight = nil
        link.cancelTimer?(); link.cancelTimer = nil
        link.attempts = 0; link.reconnecting = false; link.waiting = false; link.gaveUp = false
        link.master.exit()
        link.server?.stop()  // unlinks the host socket
        link.server = nil
        set(host) { $0.socket = nil }
    }

    /// Stores the attempt before returning, so any `connect` from now on awaits this same task.
    @discardableResult private func startAttempt(_ host: String) -> Task<Void, Never> {
        let link = self.link(host)
        if let t = link.inFlight { return t }
        link.attemptID += 1
        link.gaveUp = false
        // Captured now: a disconnect before the body runs must still cancel it.
        let id = link.attemptID, gen = link.generation
        let t = Task {
            await establish(host, link, gen: gen)
            if link.attemptID == id { link.inFlight = nil }
        }
        link.inFlight = t
        return t
    }

    /// master → check → host socket → forward → connected.
    private func establish(_ host: String, _ link: Link, gen: Int) async {
        guard gen == link.generation else { return }
        link.died = false
        guard validSSHHost(host) != nil else { return failed(host, link, .exited(255, "invalid host")) }
        do { try paths.prepare() } catch { return failed(host, link, .exited(-1, "\(error)")) }
        link.master.onExit = { [weak self] f in Task { @MainActor in self?.lost(host, f) } }
        let home: String
        switch await link.master.connect(timeout: connectTimeout) {
        case let .success(h): home = h
        case let .failure(f):
            if gen == link.generation { failed(host, link, f) }
            return
        }
        // Disconnected meanwhile: `close` already stopped this master, and a newer attempt may own it now.
        guard gen == link.generation else { return }
        let report: ServerReport
        switch await check(host, link.master) {
        case let .success(r): report = r
        case let .failure(f):
            guard gen == link.generation else { return }
            link.master.exit()
            return failed(host, link, f)
        }
        guard gen == link.generation else { return }
        // One still trying for the old master would remove the new socket.
        if let t = link.forwardingAgain { await t.value }
        guard gen == link.generation else { return }
        let socket = await openSocket(host, link, home: home, again: false)
        guard gen == link.generation else { return }
        // Checked right before `.connected` with no suspension in between; a later death finds `.connected` (see `lost`).
        if link.died { link.master.exit(); return failed(host, link, .unreachable("connection lost")) }
        link.attempts = 0; link.reconnecting = false
        set(host) { $0 = HostInfo(state: .connected, home: home, report: report, socket: socket, authFailed: false); $0.hears = $0.canHear }
        onConnected?(host)
    }

    /// The server check with a deadline (a hanging `--version`) and an output cap.
    private func check(_ host: String, _ master: SSHMaster) async -> Result<ServerReport, SSHFailure> {
        let runner = Runner.ssh(host: host, controlPath: master.controlPath, sshPath: sshPath, maxOutput: Self.maxCheckOutput)
        let run = Task { await checkServer(runner) }
        let seconds = checkTimeout
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            run.cancel()
        }
        let r = await run.value
        timer.cancel()
        // Only the timer cancels `run`.
        return run.isCancelled ? .failure(.timedOut("server check timed out")) : r
    }

    private func failed(_ host: String, _ link: Link, _ f: SSHFailure) {
        switch f {
        case let .auth(m):
            giveUp(host, link, m.isEmpty ? "authentication failed" : m, auth: true)
        case let .unsupportedShell(shell):
            giveUp(host, link, "unsupported login shell: \(shell)", auth: false, shell: shell)
        // Again by itself would bring the key's window back and back, or leave one more hung command on the server.
        case let .timedOut(m):
            giveUp(host, link, m, auth: false, again: false)
        case let .unreachable(m), let .exited(_, m):
            if link.reconnecting { scheduleRetry(host, link, lastError: m) } else { giveUp(host, link, m, auth: false) }
        }
    }

    private func giveUp(_ host: String, _ link: Link, _ message: String, auth: Bool, shell: String? = nil, again: Bool = true) {
        link.attempts = 0; link.reconnecting = false; link.waiting = false
        link.gaveUp = again && !auth && shell == nil
        link.offline = message.hasPrefix("ssh:") && ["Could not resolve", "Network is unreachable", "No route to host"].contains { message.contains($0) }
        link.server?.stop()
        link.server = nil
        set(host) {
            $0.state = .unreachable(message); $0.socket = nil; $0.retryPaused = false
            if auth { $0.authFailed = true }
            $0.loginTimedOut = message == SSHMaster.loginTimedOut
            $0.unsupportedShell = shell
        }
        onUnreachable?(host)
    }

    private func lost(_ host: String, _ f: SSHFailure) {
        guard let link = links[host] else { return }
        guard state(host) == .connected else {
            if link.inFlight != nil { link.died = true }
            return
        }
        set(host) { $0.socket = nil }
        onLost?(host)
        link.reconnecting = true
        link.attempts = 0
        switch f {
        case .auth, .unsupportedShell, .timedOut: failed(host, link, f)
        case let .unreachable(m), let .exited(_, m): scheduleRetry(host, link, lastError: m)
        }
    }

    /// Backoff 2, 4, 8, 16, 32, 60… s, at most `maxAttempts`; paused while the app is inactive and the host idle.
    private func scheduleRetry(_ host: String, _ link: Link, lastError: String) {
        let n = link.attempts + 1
        guard n <= Self.maxAttempts else { return giveUp(host, link, lastError, auth: false) }
        let paused = !(isActive() || hasWorking(host))
        set(host) { $0.state = .reconnecting(attempt: n); $0.retryPaused = paused }
        guard !paused else { link.waiting = true; return }
        let gen = link.generation
        link.cancelTimer = schedule(.seconds(min(60, 1 << n))) { [weak self] in
            guard let self, link.generation == gen else { return }
            link.cancelTimer = nil
            link.attempts = n
            self.startAttempt(host)
        }
    }
}
