import AgentStatus
import ControlServer
import Exec
import Foundation
import Testing
@testable import HangarUI
import TestSupport

/// What Hangar knows of a server's link and how it mends itself (HD-202). Fake ssh only.
@MainActor @Suite struct RemoteLinkTests {
    typealias Harness = RemoteHostsTests.Harness

    /// A failure shows in seconds, not in `waitUntil`'s minute.
    private func soon(_ cond: () -> Bool) async -> Bool { await waitUntil(polls: 500, cond) }

    private func warned(_ h: Harness, _ text: String) -> Bool {
        remoteAddWarnings(h.remote.hosts["dev"] ?? HostInfo()).contains { $0.contains(text) }
    }

    private func unreachable(_ h: Harness, _ host: String = "dev") -> Bool {
        if case .unreachable = h.state(host) { true } else { false }
    }

    // MARK: Forwarding

    /// Not in time is not «refused», and coming back to Hangar tries again over the same master.
    @Test func aLateForwardIsTriedAgainOnActivation() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try h.flag("slowforward")
        h.remote.forwardTimeout = 5
        #expect(await h.remote.connect("dev") == .connected)
        #expect(h.remote.hosts["dev"]?.forwarding == false && !warned(h, "refused") && warned(h, "not ready in time"))
        try FileManager.default.removeItem(atPath: h.fakeDir + "/slowforward")
        h.remote.forwardTimeout = 600
        h.remote.appBecameActive()
        #expect(await soon { h.remote.hosts["dev"]?.forwarding == true })
        #expect(h.masterCalls() == 1 && h.remote.hosts["dev"]?.hears == true)
        let dev = h.leaf("dev")
        try await h.hangarRemote(["event", "prompt"], leaf: dev, stdin: "{}")
        #expect(await soon { h.app.state(ofLeaf: dev.leaf) == .working })
    }

    /// A refusal is the server's setting: only «Проверить сервер» asks again.
    @Test func aRefusedForwardIsTriedAgainByTheCheck() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try h.flag("noforward")
        #expect(await h.remote.connect("dev") == .connected)
        #expect(warned(h, "refused"))
        try FileManager.default.removeItem(atPath: h.fakeDir + "/noforward")
        h.remote.appBecameActive()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.remote.hosts["dev"]?.forwarding == false)
        await h.remote.recheck("dev")
        #expect(h.remote.hosts["dev"]?.forwarding == true)
    }

    /// Nothing there can write to the socket; installed, «Проверить сервер» is enough for the host to hear.
    @Test func aClientInstalledLaterIsNoticed() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try writeScript("#!/bin/sh\nexit 1\n", to: h.bin + "/python3")
        try writeScript("#!/bin/sh\necho 'usage: nc [-hlnruvz] host port' >&2\nexit 1\n", to: h.bin + "/nc")
        #expect(await h.remote.connect("dev") == .connected)
        #expect(h.remote.hosts["dev"]?.hears == false && warned(h, "no socket client"))
        for t in ["python3", "nc"] { try FileManager.default.removeItem(atPath: h.bin + "/" + t) }
        await h.remote.recheck("dev")
        #expect(h.remote.hosts["dev"]?.hears == true && !warned(h, "no socket client"))
    }

    // MARK: A dead link

    /// Another network: one probe once the changes settle, and a link that does not answer is lost.
    @Test func aNetworkChangeProbesTheLink() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        #expect(await h.remote.connect("dev") == .connected)
        h.remote.networkChanged(available: true)
        h.remote.networkChanged(available: true)
        #expect(h.scheduled.map(\.delay) == [.seconds(2), .seconds(2)])
        guard h.scheduled.count == 2 else { return }
        func probes() -> Int { FakeSSH.calls(h.log).filter { $0.last == "true" }.count }
        h.scheduled[0].body()  // put off by the second change
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(probes() == 0)
        h.scheduled[1].body()
        #expect(await soon { probes() == 1 })
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.state() == .connected && h.lost.isEmpty)
        // One channel more than the server allows is no dead link.
        try h.flag("fail", "refused")
        h.remote.networkChanged(available: false)
        h.scheduled[2].body()
        #expect(await soon { probes() == 2 })
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.state() == .connected && h.lost.isEmpty)
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        h.remote.probeTimeout = 0.3
        try h.flag("hang")
        defer { try? FileManager.default.removeItem(atPath: h.fakeDir + "/hang") }
        h.remote.networkChanged(available: false)
        h.scheduled[3].body()
        #expect(await soon { h.lost == ["dev"] })
        #expect(h.state() == .reconnecting(attempt: 1))
    }

    // MARK: A host given up on

    enum Event: CaseIterable { case activation, wake, network }

    private func send(_ e: Event, _ h: Harness) {
        switch e {
        case .activation: h.remote.appBecameActive()
        case .wake: h.remote.didWake()
        case .network:
            h.remote.networkChanged(available: true)
            h.scheduled.last?.body()
        }
    }

    @Test(arguments: Event.allCases) func aFailedFirstConnectionIsTriedAgain(event: Event) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try h.flag("fail", "refused")
        _ = await h.remote.connect("dev")
        #expect(unreachable(h))
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        send(event, h)
        #expect(await soon { h.state() == .connected })
        #expect(h.masterCalls() == 2)
    }

    /// One attempt per event: still dead, it is given up on again, and switching to and fro does not dial each time.
    @Test func oneAttemptAMinute() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try h.flag("fail", "refused")
        _ = await h.remote.connect("dev")
        h.remote.appBecameActive()
        #expect(await soon { h.masterCalls() == 2 && unreachable(h) })
        #expect(h.scheduled.isEmpty)
        for _ in 0..<3 { h.remote.appBecameActive() }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.masterCalls() == 2)
        // Another network is news, but a flapping VPN must not look like an attack: at the minute's end, once.
        for _ in 0..<3 { send(.network, h) }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.masterCalls() == 2)
        let later = h.scheduled.filter { $0.delay > .seconds(2) }
        #expect(later.count == 1 && later.allSatisfy { $0.delay <= .seconds(60) })
        h.remote.retryGap = .zero
        later.first?.body()
        #expect(await soon { h.masterCalls() == 3 && unreachable(h) })
        // No network at all is not.
        h.remote.networkChanged(available: false)
        h.scheduled.last?.body()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.masterCalls() == 3)
    }

    /// Woken before the Wi-Fi: that attempt never got to the server, the network's arrival does not wait for the minute.
    @Test func anAttemptWithoutNetworkDoesNotCount() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try h.flag("fail", "offline")
        _ = await h.remote.connect("dev")
        h.remote.didWake()
        #expect(await soon { h.masterCalls() == 2 && unreachable(h) })
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        send(.network, h)
        #expect(await soon { h.state() == .connected })
    }

    /// Hangar's own deadline: the key may be waiting for a person, whose window must not come back with every event. No more
    /// attempts by itself, neither after a loss.
    @Test(arguments: [false, true]) func aLoginNobodyConfirmedIsNotRepeated(afterLoss: Bool) async throws {
        let h = try await Harness(); defer { h.cleanup() }
        if afterLoss {
            #expect(await h.remote.connect("dev") == .connected)
            h.killMaster()
            #expect(await soon { h.scheduled.count == 1 })
        }
        try h.flag("hang")
        h.remote.connectTimeout = 0.5
        if afterLoss { h.scheduled.first?.body() } else { _ = await h.remote.connect("dev") }
        #expect(await soon { unreachable(h) })
        #expect(hostFailure("dev", h.remote.hosts["dev"]).text == L10n.sshLoginTimedOut)
        try FileManager.default.removeItem(atPath: h.fakeDir + "/hang")
        h.remote.connectTimeout = 600
        let before = h.masterCalls()
        for e in Event.allCases { send(e, h) }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(h.masterCalls() == before && unreachable(h))
        #expect(await h.remote.connect("dev") == .connected)
        #expect(h.remote.hosts["dev"]?.loginTimedOut == false)
    }

    /// A check that hangs leaves its command on the server: not one more with every event.
    @Test func aHungCheckIsNotRepeated() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try await h.hangingGit()
        h.remote.checkTimeout = 1
        #expect(await h.remote.connect("dev") == .unreachable("server check timed out"))
        for e in Event.allCases { send(e, h) }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(h.masterCalls() == 1 && unreachable(h))
    }

    /// A refused login (also an unknown host key) or an unsupported shell needs the user; a disconnect was the user's.
    @Test func whatNeedsTheUserIsLeftAlone() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try h.flag("fail", "auth")
        _ = await h.remote.connect("dev")
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        try (h.bin + "/tcsh").write(toFile: h.root + "/shell", atomically: true, encoding: .utf8)
        _ = await h.remote.connect("other")
        try FileManager.default.removeItem(atPath: h.root + "/shell")
        #expect(await h.remote.connect("third") == .connected)
        h.remote.disconnect("third")
        let before = h.masterCalls()
        for e in Event.allCases { send(e, h) }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(h.masterCalls() == before)
        #expect(unreachable(h) && unreachable(h, "other") && h.state("third") == .disconnected)
    }

    /// Many dead servers are dialed three at a time.
    @Test func onlyAFewAreDialedAtOnce() async throws {
        let h = try await Harness(); defer { h.cleanup() }
        try h.flag("fail", "refused")
        let hosts = (1...5).map { "h\($0)" }
        for host in hosts { _ = await h.remote.connect(host) }
        try FileManager.default.removeItem(atPath: h.fakeDir + "/fail")
        try h.flag("hang")
        h.remote.didWake()
        #expect(await soon { h.masterCalls() == 5 + 3 })
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.masterCalls() == 5 + 3)
        // One goes: the next takes its place.
        h.remote.disconnect(hosts.first { h.state($0) == .connecting } ?? "")
        #expect(await soon { h.masterCalls() == 5 + 4 })
    }
}
