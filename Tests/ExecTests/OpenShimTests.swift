import Foundation
import Testing
import TestSupport
import Workspace
@testable import Exec

/// Hangar's `open` on a tab's PATH (HD-176), with the real zsh, the system's rc files and a throw-away home.
@Suite struct OpenShimTests {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent("shim \(UUID().uuidString)")

    private func make() throws -> OpenShim {
        try FileManager.default.createDirectory(at: base.appendingPathComponent("home"), withIntermediateDirectories: true)
        return try #require(OpenShim.install(in: base.appendingPathComponent("state"), cli: "/usr/bin/true"))
    }

    /// Runs the tab's whole command with `input` typed into it.
    private func run(_ spec: LaunchSpec, input: String, env: [String: String] = [:]) async throws -> String {
        let home = base.appendingPathComponent("home").path, command = spec.command
        let environment = ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "dumb"].merging(spec.env) { $1 }.merging(env) { $1 }
        return try await onThread { Result { () throws -> String in
            let p = Process(), out = Pipe(), inp = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", command]
            p.environment = environment
            p.standardInput = inp
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            try inp.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try inp.fileHandleForWriting.close()
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        } }.get()
    }

    private func write(_ text: String, _ path: String) throws {
        let url = base.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    @Test func installPointsAtTheAppAndFollowsIt() throws {
        let shim = try make()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: shim.bin + "/open") == "/usr/bin/true")
        _ = OpenShim.install(in: base.appendingPathComponent("state"), cli: "/usr/bin/false")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: shim.bin + "/open") == "/usr/bin/false")
        #expect(OpenShim.install(in: base.appendingPathComponent("state"), cli: "/nope") == nil)
        #expect(OpenShim.install(in: base.appendingPathComponent("state"), cli: nil) == nil)
    }

    /// A shell tab: path_helper and the user's files run, then ours is first; the user's PATH, ZDOTDIR and files are intact.
    @Test func survivesALoginZsh() async throws {
        let shim = try make()
        defer { try? FileManager.default.removeItem(at: base) }
        try write("export FROM_ENV=1\n", "home/.zshenv")
        try write("export PATH=/usr/bin:/bin\n", "home/.zprofile")
        try write("export PATH=\"/opt/mine:$PATH\"; export FROM_RC=1\n", "home/.zshrc")
        let spec = try launchSpec(for: Leaf(kind: .shell, cwd: base.path), tabId: UUID(), config: HangarConfig(), socketPath: "/tmp/s", userShell: "/bin/zsh",
                                  restoring: false, initialPrompt: nil, open: shim)
        let out = try await run(spec, input: "print -r -- \"W=$(whence -p open) E=$FROM_ENV R=$FROM_RC Z=${ZDOTDIR-none} H=${HANGAR_ZDOTDIR-none} P=$PATH\"\n")
        #expect(out.contains("W=\(shim.bin)/open E=1 R=1 Z=none H=none P=\(shim.bin):/opt/mine:"), "\(out)")
    }

    /// The user's own ZDOTDIR (as Ghostty's integration leaves it) is given back and used.
    @Test func keepsTheUsersZdotdir() async throws {
        let shim = try make()
        defer { try? FileManager.default.removeItem(at: base) }
        try write("export FROM_RC=dot\n", "dot files/.zshrc")
        let dot = base.appendingPathComponent("dot files").path
        let spec = try launchSpec(for: Leaf(kind: .shell, cwd: base.path), tabId: UUID(), config: HangarConfig(), socketPath: "/tmp/s", userShell: "/bin/zsh",
                                  restoring: false, initialPrompt: nil, open: shim)
        let out = try await run(spec, input: "print -r -- \"W=$(whence -p open) R=$FROM_RC Z=$ZDOTDIR\"\n", env: ["ZDOTDIR": dot])
        #expect(out.contains("W=\(shim.bin)/open R=dot Z=\(dot)"), "\(out)")
    }

    /// An agent inherits it; without the shim's files the tab is as before.
    @Test func agentsInheritIt() async throws {
        let shim = try make()
        defer { try? FileManager.default.removeItem(at: base) }
        try write("export PATH=\"/opt/mine:$PATH\"\n", "home/.zshrc")
        try writeScript("#!/bin/sh\necho \"A=$(command -v open)\"\n", to: base.path + "/agent")
        var config = HangarConfig()
        config.agentCommands[.claude] = shellQuote(base.path + "/agent")
        let leaf = Leaf(kind: .claude, cwd: base.path)
        let with = try launchSpec(for: leaf, tabId: UUID(), config: config, socketPath: "/tmp/s", userShell: "/bin/zsh", restoring: false, initialPrompt: nil, open: shim)
        #expect(try await run(with, input: "").contains("A=\(shim.bin)/open"))
        let without = try launchSpec(for: leaf, tabId: UUID(), config: config, socketPath: "/tmp/s", userShell: "/bin/zsh", restoring: false, initialPrompt: nil)
        #expect(without.env["HANGAR_OPEN_DIR"] == nil && !without.command.contains("HANGAR_OPEN_DIR"))
        #expect(try await run(without, input: "").contains("A=/usr/bin/open"))
    }

    /// The state folder's files are gone: the user's rc files still load, `open` is the system's.
    @Test func missingFilesLeaveTheShellAlone() async throws {
        let shim = try make()
        defer { try? FileManager.default.removeItem(at: base) }
        try write("export FROM_RC=1\n", "home/.zshrc")
        try FileManager.default.removeItem(at: base.appendingPathComponent("state"))
        let spec = try launchSpec(for: Leaf(kind: .shell, cwd: base.path), tabId: UUID(), config: HangarConfig(), socketPath: "/tmp/s", userShell: "/bin/zsh",
                                  restoring: false, initialPrompt: nil, open: shim)
        #expect(try await run(spec, input: "print -r -- \"W=$(whence -p open) R=$FROM_RC\"\n").contains("W=/usr/bin/open R=1"))
    }
}
