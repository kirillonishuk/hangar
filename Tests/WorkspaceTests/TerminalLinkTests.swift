import Foundation
import Testing
@testable import Workspace

/// ⌘-click on a terminal link: what the text resolves to (Finder's -50 came from a bare path passed as a URL).
@Suite struct TerminalLinkTests {
    /// root/Sources/a b.swift, root/docs/, outside/x.txt, home/notes.md — in a temp dir with a space.
    private func fixture() throws -> (base: String, root: String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("link test \(UUID().uuidString)").path
        let fm = FileManager.default
        for dir in ["root/Sources", "root/docs", "outside", "home"] {
            try fm.createDirectory(atPath: base + "/" + dir, withIntermediateDirectories: true)
        }
        for file in ["root/Sources/a b.swift", "outside/x.txt", "home/notes.md"] {
            try Data("x".utf8).write(to: URL(fileURLWithPath: base + "/" + file))
        }
        return (base, base + "/root")
    }

    private func target(_ text: String, cwd: String? = nil, _ f: (base: String, root: String)) -> TerminalLinkTarget {
        terminalLinkTarget(text, folders: [cwd].compactMap { $0 }, root: f.root, home: f.base + "/home")
    }

    @Test func relativeToCwdAndRoot() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        #expect(target("Sources/a b.swift", f) == .tree(relative: "Sources/a b.swift", isDir: false, line: nil, column: nil))
        #expect(target("a b.swift", cwd: f.root + "/Sources", f) == .tree(relative: "Sources/a b.swift", isDir: false, line: nil, column: nil))
        #expect(target("./docs", f) == .tree(relative: "docs", isDir: true, line: nil, column: nil))
        #expect(target("../docs/", cwd: f.root + "/Sources", f) == .tree(relative: "docs", isDir: true, line: nil, column: nil))
    }

    /// The agent's folder, the tab's start folder, the chat's root — the first with the file wins (HD-173).
    @Test func foldersAreTriedInOrder() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        let copy = f.root + "/.claude/worktrees/w", start = f.root + "/Sources"
        func add(_ path: String) throws {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        }
        func found() -> TerminalLinkTarget {
            terminalLinkTarget("docs/p.md:7", folders: [copy, start], root: f.root, home: f.base + "/home")
        }
        #expect(found() == .missing(name: "p.md"))
        try add(f.root + "/docs/p.md")
        #expect(found() == .tree(relative: "docs/p.md", isDir: false, line: 7, column: nil))
        try add(start + "/docs/p.md")
        #expect(found() == .tree(relative: "Sources/docs/p.md", isDir: false, line: 7, column: nil))
        try add(copy + "/docs/p.md")
        #expect(found() == .tree(relative: ".claude/worktrees/w/docs/p.md", isDir: false, line: 7, column: nil))
        // An absolute path is what it says, whatever the folders.
        #expect(target(f.root + "/docs/p.md", cwd: copy, f) == .tree(relative: "docs/p.md", isDir: false, line: nil, column: nil))
        // The agent went outside the chat: its file is only revealed.
        #expect(terminalLinkTarget("x.txt", folders: [f.base + "/outside", f.root], root: f.root)
                == .reveal(URL(fileURLWithPath: f.base + "/outside/x.txt")))
    }

    /// Claude's markdown links: `[f](Sources/a%20b.swift#L3)` arrives as written.
    @Test func markdownTargets() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        func swift(_ line: Int?) -> TerminalLinkTarget { .tree(relative: "Sources/a b.swift", isDir: false, line: line, column: nil) }
        #expect(target("Sources/a%20b.swift", f) == swift(nil))
        #expect(target("Sources/a b.swift#L3", f) == swift(3))
        #expect(target("Sources/a%20b.swift#L3-L9", f) == swift(3))
        #expect(target(URL(fileURLWithPath: f.root + "/Sources/a b.swift").absoluteString + "#L3", f) == swift(3))
        // Decoding opens no way around the root: outside is still only revealed.
        #expect(target("%2e%2e/outside/x.txt", f) == .reveal(URL(fileURLWithPath: f.base + "/outside/x.txt")))
        #expect(target("Sources/a%00", f) == .missing(name: "a%00"))
        // A name that really contains `%20` wins over the decoded one.
        try Data("x".utf8).write(to: URL(fileURLWithPath: f.root + "/Sources/a%20b.swift"))
        #expect(target("Sources/a%20b.swift", f) == .tree(relative: "Sources/a%20b.swift", isDir: false, line: nil, column: nil))
        #expect(terminalLinkTarget("https://example.com/a%20b#L3", folders: [], root: nil) == .system(URL(string: "https://example.com/a%20b#L3")!))
    }

    @Test func checkoutRootIsTheNearestUp() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        let fm = FileManager.default
        #expect(checkoutRoot(of: f.root + "/Sources") == nil)
        try fm.createDirectory(atPath: f.root + "/.git", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: f.root + "/w/packages/api", withIntermediateDirectories: true)
        try Data("gitdir: x".utf8).write(to: URL(fileURLWithPath: f.root + "/w/.git"))  // a worktree's is a file
        #expect(checkoutRoot(of: f.root + "/w/packages/api") == f.root + "/w")
        #expect(checkoutRoot(of: f.root + "/w") == f.root + "/w")
        #expect(checkoutRoot(of: f.root + "/Sources/") == f.root)
        #expect(checkoutRoot(of: f.base + "/outside") == nil)
    }

    /// A hook's `cwd` is untrusted: `/..` once kept the walk up going for ever.
    @Test(.timeLimit(.minutes(1))) func checkoutRootEndsAtTheTop() {
        final class NoFiles: FileManager, @unchecked Sendable { override func fileExists(atPath path: String) -> Bool { false } }
        for folder in ["/..", "/a/../..", "/../..", "/", "/a/b"] { #expect(checkoutRoot(of: folder, fileManager: NoFiles()) == nil) }
    }

    /// `[f](docs/a.md#usage)`: the heading is dropped only when no file has that name.
    @Test func markdownHeadings() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        let plain = TerminalLinkTarget.tree(relative: "Sources/a b.swift", isDir: false, line: nil, column: nil)
        #expect(target("Sources/a b.swift#usage", f) == plain)
        #expect(target("Sources/a%20b.swift#%D0%B0", f) == plain)
        #expect(target("Sources/none.md#usage", f) == .missing(name: "none.md#usage"))
        #expect(target("#usage", f) == .missing(name: "#usage"))
        try Data("x".utf8).write(to: URL(fileURLWithPath: f.root + "/Sources/a b.swift#usage"))
        // The real name wins, wherever among the folders it is.
        #expect(terminalLinkTarget("a b.swift#usage", folders: [f.base + "/outside", f.root + "/Sources"], root: f.root)
                == .tree(relative: "Sources/a b.swift#usage", isDir: false, line: nil, column: nil))
    }

    @Test func lineAndColumn() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        #expect(target("Sources/a b.swift:12", f) == .tree(relative: "Sources/a b.swift", isDir: false, line: 12, column: nil))
        #expect(target(f.root + "/Sources/a b.swift:12:5", f) == .tree(relative: "Sources/a b.swift", isDir: false, line: 12, column: 5))
    }

    @Test func fileURLWithPercentEncoding() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        let url = URL(fileURLWithPath: f.root + "/Sources/a b.swift").absoluteString
        #expect(url.contains("%20"))
        #expect(target(url, f) == .tree(relative: "Sources/a b.swift", isDir: false, line: nil, column: nil))
        #expect(target(url + ":3", f) == .tree(relative: "Sources/a b.swift", isDir: false, line: 3, column: nil))
    }

    @Test func tildeAndOutsideRootAreOnlyRevealed() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        #expect(target("~/notes.md", f) == .reveal(URL(fileURLWithPath: f.base + "/home/notes.md")))
        #expect(target("../outside/x.txt:4", f) == .reveal(URL(fileURLWithPath: f.base + "/outside/x.txt"), line: 4))
        // The root itself is not a tree row; a sibling whose name starts with the root's is outside.
        #expect(target(f.root, f) == .reveal(URL(fileURLWithPath: f.root)))
        try FileManager.default.createDirectory(atPath: f.root + "-copy", withIntermediateDirectories: true)
        #expect(target(f.root + "-copy", f) == .reveal(URL(fileURLWithPath: f.root + "-copy")))
        // Without a session root every existing file is the system's.
        #expect(terminalLinkTarget(f.root + "/docs", folders: [], root: nil) == .reveal(URL(fileURLWithPath: f.root + "/docs")))
    }

    /// Untrusted output must not launch anything: an app, a `.command` or an executable outside the chat is only revealed.
    @Test func outsideExecutablesAreRevealedNotOpened() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        let fm = FileManager.default
        let app = f.base + "/outside/Evil.app", command = f.base + "/outside/run.command", tool = f.base + "/outside/tool"
        try fm.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
        for file in [command, tool] {
            try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: file))
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
        }
        #expect(target(app, f) == .reveal(URL(fileURLWithPath: app)))
        #expect(target("../outside/run.command", f) == .reveal(URL(fileURLWithPath: command)))
        #expect(target(tool + ":1", f) == .reveal(URL(fileURLWithPath: tool), line: 1))
        #expect(target(URL(fileURLWithPath: command).absoluteString, f) == .reveal(URL(fileURLWithPath: command)))
        #expect(target(URL(fileURLWithPath: app).absoluteString, f) == .reveal(URL(fileURLWithPath: app)))
    }

    @Test func missingPathsAreNamed() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        #expect(target("Sources/missing.swift:3", f) == .missing(name: "missing.swift"))
        #expect(target("~/missing", f) == .missing(name: "missing"))
        #expect(target("", f) == .none)
        #expect(terminalLinkTarget("relative.txt", folders: [], root: nil) == .missing(name: "relative.txt"))
    }

    @Test func webLinksKeepTheirText() {
        #expect(terminalLinkTarget("https://example.com/a?b=1", folders: [], root: nil) == .system(URL(string: "https://example.com/a?b=1")!))
        #expect(terminalLinkTarget("http://localhost:8080", folders: [], root: nil) == .system(URL(string: "http://localhost:8080")!))
        #expect(terminalLinkTarget("mailto:someone@example.com", folders: [], root: nil) == .system(URL(string: "mailto:someone@example.com")!))
        // Other handlers (app schemes, network mounts) are not untrusted output's to call.
        #expect(terminalLinkTarget("x-apple.systempreferences:com.apple.preference.security", folders: [], root: nil) == .none)
        #expect(terminalLinkTarget("smb://server/share", folders: [], root: nil) == .none)
    }
}
