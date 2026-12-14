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
        terminalLinkTarget(text, cwd: cwd, root: f.root, home: f.base + "/home")
    }

    @Test func relativeToCwdAndRoot() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        #expect(target("Sources/a b.swift", f) == .tree(relative: "Sources/a b.swift", isDir: false, line: nil, column: nil))
        #expect(target("a b.swift", cwd: f.root + "/Sources", f) == .tree(relative: "Sources/a b.swift", isDir: false, line: nil, column: nil))
        #expect(target("./docs", f) == .tree(relative: "docs", isDir: true, line: nil, column: nil))
        #expect(target("../docs/", cwd: f.root + "/Sources", f) == .tree(relative: "docs", isDir: true, line: nil, column: nil))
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

    @Test func tildeAndOutsideRootGoToTheSystem() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        #expect(target("~/notes.md", f) == .system(URL(fileURLWithPath: f.base + "/home/notes.md")))
        #expect(target("../outside/x.txt:4", f) == .system(URL(fileURLWithPath: f.base + "/outside/x.txt")))
        // The root itself is not a tree row; a sibling whose name starts with the root's is outside.
        #expect(target(f.root, f) == .system(URL(fileURLWithPath: f.root)))
        try FileManager.default.createDirectory(atPath: f.root + "-copy", withIntermediateDirectories: true)
        #expect(target(f.root + "-copy", f) == .system(URL(fileURLWithPath: f.root + "-copy")))
        // Without a session root every existing file is the system's.
        #expect(terminalLinkTarget(f.root + "/docs", cwd: nil, root: nil) == .system(URL(fileURLWithPath: f.root + "/docs")))
    }

    @Test func missingPathsDoNothing() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.base) }
        #expect(target("Sources/missing.swift:3", f) == .none)
        #expect(target("~/missing", f) == .none)
        #expect(target("", f) == .none)
        #expect(terminalLinkTarget("relative.txt", cwd: nil, root: nil) == .none)
    }

    @Test func webLinksKeepTheirText() {
        #expect(terminalLinkTarget("https://example.com/a?b=1", cwd: nil, root: nil) == .system(URL(string: "https://example.com/a?b=1")!))
        #expect(terminalLinkTarget("http://localhost:8080", cwd: nil, root: nil) == .system(URL(string: "http://localhost:8080")!))
        #expect(terminalLinkTarget("mailto:someone@example.com", cwd: nil, root: nil) == .system(URL(string: "mailto:someone@example.com")!))
    }
}
