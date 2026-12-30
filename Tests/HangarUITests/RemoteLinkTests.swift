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
        func probes() -> Int { FakeSSH.calls(h.log).filter { $0.last?.hasSuffix(" true") == true }.count }
        h.scheduled[0].body()  // put off by the second change
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(probes() == 0)
        h.scheduled[1].body()
        #expect(await soon { probes() == 1 })
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.state() == .connected && h.lost.isEmpty)
        h.remote.probeTimeout = 0.3
        try h.flag("hang")
        defer { try? FileManager.default.removeItem(atPath: h.fakeDir + "/hang") }
        h.remote.networkChanged(available: false)
        h.scheduled[2].body()
        #expect(await soon { h.lost == ["dev"] })
        #expect(h.state() == .reconnecting(attempt: 1))
    }
}
