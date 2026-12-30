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
}
