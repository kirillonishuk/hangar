import Darwin
import Foundation
import Testing
import AgentStatus
@testable import ControlServer
import TestSupport

/// `/bin/sh` always; `/bin/dash` too when the system has it (macOS does).
private let shells = ["/bin/sh", "/bin/dash"].filter { FileManager.default.isExecutableFile(atPath: $0) }

private func firstExecutable(_ paths: [String]) -> String? { paths.first { FileManager.default.isExecutableFile(atPath: $0) } }

/// Each client alone on PATH, next to the few tools the script needs.
private let clients: [(name: String, path: String)] = [
    ("python3", firstExecutable(["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"])),
    ("socat", firstExecutable(["/opt/homebrew/bin/socat", "/usr/local/bin/socat", "/usr/bin/socat"])),
    ("nc", firstExecutable(["/usr/bin/nc"])),
].compactMap { c in c.1.map { (c.0, $0) } }

private struct Run {
    var code: Int32
    var out: String
    var err: String
    var seconds: Double
}

/// Script, per-client PATH dirs and the server socket, all under one /tmp dir.
private final class Remote {
    let dir = SocketDir()
    let inbox = Inbox()
    var script: String { dir.dir + "/hangar-remote" }
    let tab = UUID(), leaf = UUID()

    init() throws {
        try hangarRemoteScript.write(toFile: script, atomically: true, encoding: .utf8)
        for c in clients {
            let bin = dir.dir + "/bin-" + c.name
            mkdir(bin, 0o700)
            let tools = ["sh": "/bin/sh", "head": "/usr/bin/head", "tr": "/usr/bin/tr", "wc": "/usr/bin/wc", "cat": "/bin/cat", c.name: c.path]
            for (name, target) in tools { symlink(target, bin + "/" + name) }
        }
    }

    func path(_ client: String = clients[0].name) -> String { dir.dir + "/bin-" + client }

    func leafEnv(_ client: String = clients[0].name) -> [String: String] {
        ["HANGAR_TAB_ID": tab.uuidString, "HANGAR_LEAF_ID": leaf.uuidString, "HANGAR_SOCKET": dir.path, "PATH": path(client)]
    }

    func start(onRequest: @escaping @MainActor (Int, ControlCall) async -> ControlResponse = { id, _ in .ok(id, [String: String]()) },
               statusline: (@Sendable (Data, [WireWindow]) -> String?)? = nil) throws -> ControlServer {
        let inbox = inbox
        let server = ControlServer(path: dir.path, remote: true, handler: { inbox.messages.append($0) }, onRequest: onRequest,
                                   statusline: statusline)
        try server.start()
        return server
    }

    func run(_ args: [String], shell: String = "/bin/sh", env: [String: String], stdin: String = "") throws -> Run {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = [script] + args
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: dir.dir)
        let input = Pipe(), out = Pipe(), err = Pipe()
        p.standardInput = input
        p.standardOutput = out
        p.standardError = err
        let started = Date()
        try p.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Run(code: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self),
                   seconds: Date().timeIntervalSince(started))
    }
}

private func hook(_ tab: UUID, _ leaf: UUID, kind: String = "stop", len: Int, extra: String = "") -> String {
    #"{"v":1,"type":"hook","tab":"\#(tab.uuidString)","leaf":"\#(leaf.uuidString)","kind":"\#(kind)"\#(extra),"len":\#(len)}"# + "\n"
}

/// Lets late (wrongly accepted) messages reach the main actor before a "nothing arrived" check.
private func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

@Suite struct RemoteSocketTests {
    @Test func hookDelivered() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        #expect(clients.contains { $0.name == "python3" } && clients.contains { $0.name == "nc" })
        var n = 0
        for shell in shells {
            for c in clients {
                let run = try r.run(["event", "session-start"], shell: shell, env: r.leafEnv(c.name),
                                    stdin: #"{"session_id":"abc","source":"startup"}"#)
                #expect(run.code == 0 && run.out.isEmpty && run.err.isEmpty, "\(shell) \(c.name): \(run.err)")
                n += 1
                let got = await r.inbox.wait(count: n)
                guard got.count == n, case let .event(m) = got[n - 1] else {
                    Issue.record("\(shell) \(c.name): no event")
                    return
                }
                #expect(m == EventMessage(tab: r.tab, leaf: r.leaf, kind: .sessionStart, session: "abc", source: "startup"))
            }
        }
    }

    /// hangar-remote 9 (HD-202): a `python3` that cannot run (a stub) or an `nc` without `-U` does not swallow the event.
    @Test func aClientThatCannotIsPassedOver() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let bin = r.path("nc")
        try writeScript("#!/bin/sh\nexit 1\n", to: bin + "/python3")
        try writeScript("#!/bin/sh\necho 'socat without sockets'\n", to: bin + "/socat")
        for (i, shell) in shells.enumerated() {
            let run = try r.run(["event", "stop"], shell: shell, env: r.leafEnv("nc"), stdin: "{}")
            #expect(run.code == 0 && run.out.isEmpty && run.err.isEmpty)
            try #require(await r.inbox.wait(count: i + 1, polls: 500).count == i + 1, "\(shell)")
        }
        // A client that works sends once, whatever becomes of the socket.
        server.stop()
        let dead = try r.run(["event", "stop"], env: r.leafEnv("python3"), stdin: "{}")
        #expect(dead.code == 0 && dead.out.isEmpty && dead.err.isEmpty)
        #expect(await r.inbox.wait(count: 1).count == shells.count)
    }

    @Test func sessionFlagIsSanitized() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let run = try r.run(["event", "stop", "--session", "a b;c$(x)"], env: r.leafEnv(), stdin: "{}")
        #expect(run.code == 0)
        let got = await r.inbox.wait(count: 1)
        guard case let .event(m)? = got.first else { Issue.record("no event"); return }
        #expect(m.session == "abcx")
    }

    /// hangar-remote 6 forwards Hangar's `--agent-pid` (digits only) to the Mac (HD-119).
    @Test func agentPidForwarded() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let run = try r.run(["event", "session-start", "--tab-agent", "--agent-pid", "4242"], env: r.leafEnv(),
                            stdin: #"{"session_id":"abc","source":"resume"}"#)
        #expect(run.code == 0)
        let got = await r.inbox.wait(count: 1)
        guard case let .event(m)? = got.first else { Issue.record("no event"); return }
        #expect(m.agentPid == 4242 && m.tabAgent == true && m.session == "abc" && m.source == "resume")
    }

    /// hangar-remote 8 (HD-181): `CLAUDE_PID` in its own field; the Mac, not the script, knows the kinds.
    @Test func claudePidAndNewKindsForwarded() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        var n = 0
        for shell in shells {
            for kind in [HookKind.interrupt, .toolFailure, .elicitationResult, .sessionEnd] {
                let run = try r.run(["event", kind.rawValue], shell: shell, env: r.leafEnv().merging(["CLAUDE_PID": "4242"]) { $1 },
                                    stdin: #"{"session_id":"abc"}"#)
                #expect(run.code == 0 && run.out.isEmpty && run.err.isEmpty)
                n += 1
                let got = await r.inbox.wait(count: n)
                guard got.count == n, case let .event(m) = got[n - 1] else { Issue.record("\(shell) \(kind): no event"); return }
                #expect(m.kind == kind && m.claudePid == 4242 && m.agentPid == nil && m.session == "abc")
            }
            for bad in ["Bad", "a b", #"x","y":"z"#, String(repeating: "a", count: 33)] {
                let run = try r.run(["event", bad], shell: shell, env: r.leafEnv(), stdin: "{}")
                #expect(run.code == 0 && run.out.isEmpty)
            }
            for pid in ["", "0", "012", "99999999999"] {
                let run = try r.run(["event", "stop"], shell: shell, env: r.leafEnv().merging(["CLAUDE_PID": pid]) { $1 }, stdin: "{}")
                #expect(run.code == 0)
                n += 1
                let got = await r.inbox.wait(count: n)
                guard got.count == n, case let .event(m) = got[n - 1] else { Issue.record("\(shell) pid \(pid): no event"); return }
                #expect(m.kind == .stop && m.claudePid == nil, "\(pid)")
            }
        }
        await settle()
        #expect(await r.inbox.messages.count == n)
    }

    /// Over the script's limit (256 KB) the payload arrives cut: the owner and the call are still known (HD-181).
    @Test func cutToolPayloadKeepsItsOwner() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let big = String(repeating: "x", count: 300_000), input = #""tool_name":"Bash","tool_input":{"command":"make"}"#
        let payloads = [#"{"session_id":"s1",\#(input),"tool_response":{"stdout":"\#(big)"}}"#,
                        #"{"session_id":"s1","agent_id":"a1",\#(input),"tool_response":{"stdout":"\#(big)"}}"#,
                        #"{"session_id":"s1","tool_name":"Write","tool_input":{"content":"\#(big)"}}"#]
        for (i, json) in payloads.enumerated() {
            #expect(try r.run(["event", "tool"], env: r.leafEnv(), stdin: json).code == 0)
            let got = await r.inbox.wait(count: i + 1)
            guard got.count == i + 1, case let .event(m) = got[i] else { Issue.record("\(i): no event"); return }
            #expect(m.session == "s1" && m.fromAgent == (i == 1 ? "a1" : nil) && m.tool == (i == 2 ? "Write" : "Bash"))
            #expect(m.fingerprint == (i == 2 ? nil : toolFingerprint(tool: "Bash", input: ["command": "make"])))
        }
    }

    @Test func remoteSocketRejectsRequests() async throws {
        let r = try Remote()
        let calls = CallCount()
        let server = try r.start { id, _ in
            calls.n += 1
            return .ok(id, [String: String]())
        }
        defer { server.stop() }
        let c1 = try RawClient(r.dir.path)
        c1.send(#"{"v":1,"id":1,"method":"tabs.send","params":{"tab":"\#(UUID().uuidString)","text":"rm -rf ~\n"}}"# + "\n")
        let reply = await c1.readToEOF()
        #expect(reply.eof)
        #expect(reply.replies == [#"{"id":1,"error":{"code":"unknown-method","message":"not available over ssh"}}"#])

        let event = ControlMessage.event(EventMessage(tab: r.tab, leaf: r.leaf, kind: .stop))
        let usage = ControlMessage.usage(UsageMessage(agent: "claude", windows: [WireWindow(name: "five_hour", usedPercent: 1, resetsAt: nil)]))
        for m in [event, usage] {
            let c = try RawClient(r.dir.path)
            c.send(m.encoded())
            let rr = await c.readToEOF()
            #expect(rr.eof && rr.replies == [#"{"ok":false,"error":"unknown-type"}"#])
        }
        await settle()
        #expect(await calls.n == 0)
        #expect(await r.inbox.messages.isEmpty)
    }

    @Test func oneMessagePerConnection() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let c = try RawClient(r.dir.path)
        c.send(hook(r.tab, r.leaf, len: 2) + "{}" + hook(r.tab, r.leaf, kind: "prompt", len: 2) + "{}")
        let reply = await c.readToEOF()
        #expect(reply.eof && reply.replies == [#"{"ok":true}"#])
        await settle()
        let got = await r.inbox.messages
        #expect(got.count == 1)
        if case let .event(m)? = got.first { #expect(m.kind == .stop) }
    }

    @Test func payloadArrivesInPieces() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let c = try RawClient(r.dir.path)
        let payload = #"{"session_id":"s9"}"#
        let all = hook(r.tab, r.leaf, len: payload.utf8.count) + payload
        for ch in all { c.send(String(ch)) }
        #expect(await c.readToEOF().replies == [#"{"ok":true}"#])
        let got = await r.inbox.wait(count: 1)
        guard case let .event(m)? = got.first else { Issue.record("no event"); return }
        #expect(m.session == "s9")
    }

    @Test func badPayloadStillCounts() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let cut = #"{"session_id":"#
        let c1 = try RawClient(r.dir.path)
        c1.send(hook(r.tab, r.leaf, len: cut.utf8.count) + cut)
        #expect(await c1.readToEOF().replies == [#"{"ok":true}"#])
        let got = await r.inbox.wait(count: 1)
        guard case let .event(m)? = got.first else { Issue.record("no event"); return }
        #expect(m.kind == .stop && m.session == nil)

        let c2 = try RawClient(r.dir.path)
        c2.send(hook(r.tab, r.leaf, len: 300_000))
        let big = await c2.readToEOF()
        #expect(big.eof && big.replies == [#"{"ok":false,"error":"too-large"}"#])

        let c3 = try RawClient(r.dir.path)
        c3.send(String(repeating: "x", count: 5000))
        #expect(await c3.readToEOF().eof)
        await settle()
        #expect(await r.inbox.messages.count == 1)
    }

    @Test func noHangarEnvIsSilent() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        for shell in shells {
            let run = try r.run(["event", "stop"], shell: shell, env: ["PATH": r.path()], stdin: "{}")
            #expect(run.code == 0 && run.out.isEmpty && run.err.isEmpty)
            var env = r.leafEnv()
            env["HANGAR_SOCKET"] = r.dir.dir + "/missing.sock"
            let missing = try r.run(["event", "stop"], shell: shell, env: env, stdin: "{}")
            #expect(missing.code == 0 && missing.out.isEmpty && missing.err.isEmpty && missing.seconds < 3)
            env = r.leafEnv()
            env["HANGAR_LEAF_ID"] = "not-a-uuid"
            let bad = try r.run(["event", "stop"], shell: shell, env: env, stdin: "{}")
            #expect(bad.code == 0 && bad.out.isEmpty && bad.err.isEmpty)
            let badKind = try r.run(["event", "boom"], shell: shell, env: r.leafEnv(), stdin: "{}")
            #expect(badKind.code == 0 && badKind.out.isEmpty && badKind.err.isEmpty)
        }
        await settle()
        #expect(await r.inbox.messages.isEmpty)
    }

    @Test func statuslineChains() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let input = #"{"rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":1760000000}}}"# + "\n"
        var n = 0
        for shell in shells {
            let run = try r.run(["statusline", "--then", "cat; echo X"], shell: shell, env: r.leafEnv(), stdin: input)
            #expect(run.code == 0 && run.out == input + "X\n", "\(shell): \(run.out) \(run.err)")
            n += 1
            let got = await r.inbox.wait(count: n)
            guard got.count == n, case let .usage(u) = got[n - 1] else { Issue.record("\(shell): no usage"); return }
            #expect(u == UsageMessage(agent: "claude", windows: [WireWindow(name: "five_hour", usedPercent: 42.5, resetsAt: 1_760_000_000)]))
            let three = try r.run(["statusline", "--then", "exit 3"], shell: shell, env: r.leafEnv(), stdin: input)
            #expect(three.code == 3)
            n += 1
            _ = await r.inbox.wait(count: n)
            let plain = try r.run(["statusline"], shell: shell, env: ["PATH": r.path()], stdin: input)
            #expect(plain.code == 0 && plain.out.isEmpty)
        }
    }

    /// HD-105: the Mac renders Hangar's line and the script prints it instead of the user's command, with every client.
    @Test func statuslineRenderedOnMac() async throws {
        let r = try Remote()
        let server = try r.start(statusline: { payload, _ in
            String(decoding: payload, as: UTF8.self).contains("five_hour") ? "Opus 5.5 │ 5h 42%" : ""
        })
        defer { server.stop() }
        let input = #"{"rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":1760000000}}}"#
        var n = 0
        for shell in shells {
            for c in clients {
                let run = try r.run(["statusline", "--then", "echo own"], shell: shell, env: r.leafEnv(c.name), stdin: input)
                #expect(run.code == 0 && run.out == "Opus 5.5 │ 5h 42%\n", "\(shell) \(c.name): \(run.out) \(run.err)")
                n += 1
                _ = await r.inbox.wait(count: n)
            }
            // Before the first reply there are no rate limits: no usage, but the line still comes (here empty → nothing).
            let early = try r.run(["statusline", "--then", "echo own"], shell: shell, env: r.leafEnv(), stdin: #"{"model":{"id":"x"}}"#)
            #expect(early.code == 0 && early.out.isEmpty, "\(shell): \(early.out)")
        }
        await settle()
        #expect(await r.inbox.messages.count == n)
    }

    /// «Ваша» (the renderer says nil), no socket, or a Mac that does not answer in time: the user's own command runs.
    @Test func statuslineFallsBackToOwn() async throws {
        let r = try Remote()
        let server = try r.start(statusline: { _, _ in nil })
        let input = #"{"rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":1760000000}}}"#
        for shell in shells {
            let run = try r.run(["statusline", "--then", "echo own"], shell: shell, env: r.leafEnv(), stdin: input)
            #expect(run.code == 0 && run.out == "own\n", "\(shell): \(run.out)")
        }
        server.stop()
        // A socket that accepts but never answers.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { strlcpy($0.baseAddress!.assumingMemoryBound(to: CChar.self), r.dir.path, $0.count) }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        try #require(bound == 0 && listen(fd, 8) == 0)
        for c in clients {
            let run = try r.run(["statusline", "--then", "echo own"], env: r.leafEnv(c.name), stdin: input)
            #expect(run.code == 0 && run.out == "own\n" && run.seconds < 3, "\(c.name): \(run.out) \(run.seconds)")
        }
        var env = r.leafEnv()
        env["HANGAR_SOCKET"] = r.dir.dir + "/missing.sock"
        let missing = try r.run(["statusline", "--then", "echo own"], env: env, stdin: input)
        #expect(missing.out == "own\n")
    }

    /// HD-137: the Mac renders with the freshest limits of all chats; a plain ssh shell (no Hangar ids) gets only its own
    /// line and sends nothing, even with a socket in its environment.
    @Test func statuslineFreshAndOutsideHangar() async throws {
        let r = try Remote()
        let server = try r.start(statusline: { _, fresh in
            fresh.map { "\($0.name)=\(Int($0.usedPercent ?? -1))" }.joined(separator: ",")
        })
        defer { server.stop() }
        let reset = Int(Date().timeIntervalSince1970) + 3600
        func input(_ p: Int) -> String { #"{"rate_limits":{"five_hour":{"used_percentage":\#(p),"resets_at":\#(reset)}}}"# }
        let busy = try r.run(["statusline", "--then", "echo own"], env: r.leafEnv(), stdin: input(13))
        #expect(busy.out == "five_hour=13\n", "\(busy.out) \(busy.err)")
        let idle = try r.run(["statusline", "--then", "echo own"], env: r.leafEnv(), stdin: input(7))
        #expect(idle.out == "five_hour=13\n", "\(idle.out)")
        let fresh = try r.run(["statusline", "--then", "echo own"], env: r.leafEnv(), stdin: #"{"model":{"id":"x"}}"#)
        #expect(fresh.out == "five_hour=13\n", "\(fresh.out)")
        _ = await r.inbox.wait(count: 2)
        for shell in shells {
            var env = r.leafEnv()
            env["HANGAR_TAB_ID"] = nil
            let outside = try r.run(["statusline", "--then", "cat; exit 4"], shell: shell, env: env, stdin: input(99))
            #expect(outside.code == 4 && outside.out == input(99), "\(shell): \(outside.out)")
            let none = try r.run(["statusline"], shell: shell, env: ["PATH": r.path(), "HANGAR_SOCKET": r.dir.path], stdin: input(99))
            #expect(none.code == 0 && none.out.isEmpty)
        }
        await settle()
        let windows = await r.inbox.messages.compactMap { m -> [WireWindow]? in if case let .usage(u) = m { u.windows } else { nil } }
        #expect(windows.map { $0.map(\.usedPercent) } == [[13], [13]])
    }

    @Test func codexNotifyArgPayload() async throws {
        let r = try Remote()
        let server = try r.start()
        defer { server.stop() }
        let json = #"{"type":"agent-turn-complete","thread-id":"t1"}"#
        var n = 0
        for shell in shells {
            let rec = r.dir.dir + "/rec-" + (shell as NSString).lastPathComponent
            let run = try r.run(["event", "codex-notify", "--then", "/bin/sh", "-c", #"printf '%s\n' "$@" > "$0""#, rec, "hi", json],
                                shell: shell, env: r.leafEnv())
            #expect(run.code == 0 && run.out.isEmpty && run.err.isEmpty)
            n += 1
            let got = await r.inbox.wait(count: n)
            guard got.count == n, case let .event(m) = got[n - 1] else { Issue.record("\(shell): no event"); return }
            #expect(m.kind == .codexNotify && m.session == "t1")
            var text = ""
            _ = await waitUntil {
                text = (try? String(contentsOfFile: rec, encoding: .utf8)) ?? ""
                return text.hasSuffix("}\n")
            }
            #expect(text == "hi\n" + json + "\n")
        }
    }

    @Test func scriptParsesAsPOSIX() throws {
        let lines = hangarRemoteScript.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines[0] == "#!/bin/sh" && lines[1] == "# hangar-remote \(hangarRemoteVersion)" && hangarRemoteVersion == 9)
        let r = try Remote()
        for shell in shells {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = ["-n", r.script]
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0, "\(shell)")
            let v = try r.run(["version"], shell: shell, env: ["PATH": r.path()])
            #expect(v.code == 0 && v.out == "\(hangarRemoteVersion)\n")
        }
    }

    @Test func decodeValidates() {
        let tab = UUID(), leaf = UUID()
        func decode(_ header: String, _ payload: String = "") -> Result<ControlMessage, ProtocolError> {
            RemoteMessage.decode(header: Data(header.utf8), payload: Data(payload.utf8))
        }
        let ok = decode(hook(tab, leaf, kind: "notification", len: 0, extra: #","session":"s-1""#),
                        #"{"notification_type":"permission_prompt","message":"\#(String(repeating: "m", count: 900))"}"#)
        guard case let .success(.event(m)) = ok else { Issue.record("\(ok)"); return }
        #expect(m.session == "s-1" && m.notificationType == "permission_prompt" && m.message?.count == 500)
        let perm = decode(hook(tab, leaf, kind: "permission-request", len: 0),
                          #"{"tool_name":"\#(String(repeating: "t", count: 65))","tool_input":{"command":"\#(String(repeating: "c", count: 900))"}}"#)
        guard case let .success(.event(pm)) = perm else { Issue.record("\(perm)"); return }
        #expect(pm.kind == .permissionRequest && pm.tool == nil && pm.command?.count == 500)
        let sf = decode(hook(tab, leaf, kind: "stop-failure", len: 0), #"{"error":"server_error"}"#)
        guard case let .success(.event(sm)) = sf else { Issue.record("\(sf)"); return }
        #expect(sm.error == "server_error")
        #expect(decode(#"{"v":2,"type":"hook","len":0}"#) == .failure(.badVersion))
        #expect(decode(#"{"v":1,"type":"hook","tab":"x","leaf":"\#(leaf.uuidString)","kind":"stop","len":0}"#) == .failure(.badField))
        #expect(decode(hook(tab, leaf, kind: "boom", len: 0)) == .failure(.badField))
        #expect(decode(hook(tab, leaf, kind: "codex-notify", len: 0), #"{"type":"other"}"#) == .failure(.badField))
        #expect(decode(hook(tab, leaf, len: 0, extra: #","session":"bad id!""#), #"{"session_id":"good"}"#)
                    == .success(.event(EventMessage(tab: tab, leaf: leaf, kind: .stop, session: "good"))))
        #expect(decode(#"{"v":1,"type":"statusline","len":0}"#, "{}") == .failure(.badField))
        #expect(decode(#"{"v":1,"type":"event","len":0}"#) == .failure(.unknownType))
        #expect(decode("nope") == .failure(.badJSON))
        let far = Int(Date().timeIntervalSince1970) + 365 * 86_400
        let usage = decode(#"{"v":1,"type":"statusline","len":0}"#, #"{"rate_limits":{"seven_day":{"resets_at":\#(far)}}}"#)
        guard case let .success(.usage(u)) = usage, let got = u.windows.first?.resetsAt else { Issue.record("\(usage)"); return }
        #expect(got <= Date().timeIntervalSince1970 + 30 * 86_400)
    }

    @Test func socatHasTotalIdleTimeout() {
        #expect(hangarRemoteScript.contains(#"socat -T"$t" - "#) && hangarRemoteScript.contains("t=${2:-2}"))
    }
}

@MainActor private final class CallCount {
    var n = 0
}
