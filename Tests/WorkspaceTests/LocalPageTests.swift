import Foundation
import Testing
@testable import Workspace

@Suite struct LocalPageTests {
    @Test(arguments: ["http://localhost:5173", "https://localhost/", "http://LOCALHOST:3000/a?b=1#c", "http://app.localhost:8080/", "http://127.0.0.1:8000/",
                      "http://127.8.9.10/", "http://[::1]:3000/", "http://0.0.0.0:8000/x"])
    func localServers(_ text: String) {
        guard case .server? = LocalPage(text, cwd: nil) else { Issue.record("refused \(text)"); return }
    }

    /// Other hosts, and spellings two URL parsers may read differently.
    @Test(arguments: ["http://example.com", "http://localhost.evil.com/", "http://evillocalhost/", "http://localhost@evil.com/", "http://user:p@localhost/",
                      "http://evil.com\\@localhost/", "http://localhost\\.evil.com/", "http://127.0.0.1.evil.com/", "http://127.1/", "http://2130706433/", "http://0x7f.0.0.1/",
                      "http://128.0.0.1/", "http://10.0.0.1/", "http://192.168.1.2:3000/", "http://[::]/", "http://[::ffff:127.0.0.1]/", "http://.localhost/",
                      "http://a..localhost/", "http://localhost /", " http://localhost/", "http://localhost/\n", "http://lоcalhost/", "ftp://localhost/", "javascript:alert(1)",
                      "hangar://task/x", "ssh://localhost", "http://", "http:localhost", "-a", ""])
    func notLocalServers(_ text: String) {
        #expect(LocalPage(text, cwd: "/tmp") == nil)
    }

    @Test func sameAddressIsOnePage() {
        #expect(LocalPage("http://localhost:5173", cwd: nil) == LocalPage("http://localhost:5173/", cwd: nil))
        #expect(LocalPage("http://0.0.0.0:8000/a", cwd: nil) == LocalPage("http://localhost:8000/a", cwd: nil))
        #expect(LocalPage.label(URL(string: "http://localhost:5173/")!) == "localhost:5173")
        #expect(LocalPage.label(URL(string: "http://localhost:5173/a%20b?x=1")!) == "localhost:5173/a b?x=1")
    }

    @Test func files() {
        #expect(LocalPage("page.html", cwd: "/w/d") == .file("/w/d/page.html"))
        #expect(LocalPage("../p.HTM", cwd: "/w/d") == .file("/w/p.HTM"))
        #expect(LocalPage("/a/p.xhtml", cwd: nil) == .file("/a/p.xhtml"))
        #expect(LocalPage("file:///a/my%20p.html", cwd: nil) == .file("/a/my p.html"))
        #expect(LocalPage("file://localhost/a/p.html", cwd: nil) == .file("/a/p.html"))
        for bad in ["p.txt", "p", "file://host/a/p.html", "file:///a/p.html#x", "file:///a/p.html?x", "file:///a/p.app", "a:b.html"] {
            #expect(LocalPage(bad, cwd: "/w") == nil, "\(bad)")
        }
        #expect(LocalPage("page.html", cwd: nil) == nil)
    }

    /// `open`: only a lone existing HTML file or local address is Hangar's.
    @Test func openArguments() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("open \(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir + "/d.html", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for f in ["p.html", "q.html", "n.txt"] { try Data().write(to: URL(fileURLWithPath: dir + "/" + f)) }
        #expect(openShimPage(["p.html"], cwd: dir) == .file(URL(fileURLWithPath: dir + "/p.html").standardized.path))
        #expect(openShimPage(["http://localhost:3000"], cwd: dir) != nil)
        for args in [[], ["p.html", "q.html"], ["-a", "Safari", "p.html"], ["-R", "p.html"], ["-h"], ["n.txt"], ["missing.html"], ["d.html"], ["."],
                     ["https://example.com"], ["http://localhost:3000", "http://localhost:3001"]] {
            #expect(openShimPage(args, cwd: dir) == nil, "\(args)")
        }
    }

    @Test func pageStaysInTheRoot() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("root \(UUID().uuidString)").path, root = base + "/root"
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        for f in ["/root/sub/in.html", "/out.html"] { try Data().write(to: URL(fileURLWithPath: base + f)) }
        try FileManager.default.createSymbolicLink(atPath: root + "/link.html", withDestinationPath: base + "/out.html")
        try FileManager.default.createSymbolicLink(atPath: base + "/alias", withDestinationPath: root)
        #expect(pagePath(root + "/sub/in.html", in: root) == "sub/in.html")
        #expect(pagePath(base + "/alias/sub/in.html", in: root) == "sub/in.html")
        #expect(pagePath(root + "/link.html", in: root) == nil)
        #expect(pagePath(base + "/out.html", in: root) == nil)
        #expect(pagePath(root + "/../out.html", in: root) == nil)
    }

    @Test func outsidePagesHaveTheirOwnFolder() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("out \(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: made + "/a/b", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: made) }
        for f in ["/a/p.html", "/a/b/q.html", "/a/x.env"] { try Data().write(to: URL(fileURLWithPath: made + f)) }
        try FileManager.default.createSymbolicLink(atPath: made + "/a/b/to.html", withDestinationPath: "../p.html")
        try FileManager.default.createSymbolicLink(atPath: made + "/a/env.html", withDestinationPath: "x.env")
        let base = try #require(outsidePage(made + "/a/p.html")).folder.dropLast(2)  // spelled as the disk does
        func page(_ path: String, broad: [String] = []) -> String? { outsidePage(made + path, broad: broad).map { "\($0.folder.dropFirst(base.count)) \($0.name) \($0.alone)" } }
        #expect(page("/a/p.html") == "/a p.html false")
        #expect(page("/a/b/to.html") == "/a p.html false")  // the real file's folder
        #expect(page("/a/env.html") == nil && page("/a/x.env") == nil)
        #expect(page("/a/gone.html") == "/a gone.html false")
        #expect(page("/a/p.html", broad: [made + "/a"]) == "/a p.html true")
        #expect(page("/a/p.html", broad: [made + "/a/b"]) == "/a p.html true")  // above a broad one
        #expect(page("/a/b/q.html", broad: [made + "/a"]) == "/a/b q.html false")
        // A folder of checkouts, a worktree's `.git` file included; not the checkout itself, nor one further down.
        try Data().write(to: URL(fileURLWithPath: made + "/a/b/.git"))
        #expect(page("/a/p.html") == "/a p.html true" && page("/a/b/q.html") == "/a/b q.html false")
        try FileManager.default.moveItem(atPath: made + "/a/b/.git", toPath: made + "/.git")
        try FileManager.default.createDirectory(atPath: made + "/a/b/c/.git", withIntermediateDirectories: true)
        #expect(page("/a/p.html") == "/a p.html false" && page("/a/b/q.html") == "/a/b q.html true")
    }

    @Test func broadFoldersAreFoundUnderAnyName() {
        let broad = broadFolders(home: NSHomeDirectory())
        for folder in ["/", "/tmp", "/private/tmp", "/var/tmp", NSTemporaryDirectory(), NSHomeDirectory(), NSHomeDirectory() + "/Downloads", NSHomeDirectory().uppercased(),
                       "/Users", "/private", "/System/Volumes/Data"] where FileManager.default.fileExists(atPath: folder) {
            #expect(isBroadFolder(folder, broad: broad), "\(folder)")
        }
        #expect(isBroadFolder("/no/such/folder", broad: []))
        #expect(!isBroadFolder("/usr/bin", broad: broad))
    }

    // MARK: Tabs

    private func state() -> (WorkspaceState, UUID) {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: "/w")
        let t = s.addTask(projectId: p, name: "t")
        for _ in 0..<3 { s.addTab(taskId: t, kind: .shell) }
        return (s, t)
    }

    @Test func pageTabOpensBesideTheCallerAndIsReused() {
        var (s, t) = state()
        let caller = s.tasks[0].tabs[0].id, url = URL(string: "http://localhost:5173/")!
        let first = s.openPageTab(taskId: t, url: url, after: caller)!
        #expect(s.tasks[0].tabs.map(\.id).firstIndex(of: first.tab) == 1)
        #expect(s.tasks[0].activeTabId == first.tab)
        s.tasks[0].activeTabId = caller
        let last = s.tasks[0].tabs[3].id
        let again = s.openPageTab(taskId: t, url: url, after: last)!
        #expect(again.tab == first.tab && s.tasks[0].tabs.count == 4 && s.tasks[0].activeTabId == first.tab)
        let other = s.openPageTab(taskId: t, url: URL(string: "http://localhost:5174/")!)
        #expect(other?.tab != first.tab)
    }

    /// A program's open (HD-176): only the tab it runs in gives way, and the source the user types in stays the source.
    @Test func programsOpenLeavesTheUserWhereTheyAre() throws {
        var (s, t) = state()
        let caller = s.tasks[0].tabs[0].id, active = s.tasks[0].activeTabId, url = URL(string: "http://localhost:5173/")!
        let left = s.openPageTab(taskId: t, url: url, after: caller, focus: .leave)!
        #expect(s.tasks[0].activeTabId == active && s.tasks[0].tabs[1].id == left.tab)
        s.openPageTab(taskId: t, url: url, focus: .leave)
        #expect(s.tasks[0].activeTabId == active && s.tasks[0].tabs.count == 4)
        s.openPageTab(taskId: t, url: url, focus: .show)
        #expect(s.tasks[0].activeTabId == left.tab)
        let code = s.openFileTab(taskId: t, path: "/w/a.html", line: 3, column: nil, preview: false)!
        func asCode() -> Bool? { s.tasks[0].tabs.first { $0.id == code.tab }?.root.leaf(id: code.leaf)?.asCode }
        for focus in [OpenFocus.leave, .show] {
            s.openFileTab(taskId: t, path: "/w/a.html", line: nil, column: nil, preview: false, page: true, focus: focus)
            #expect(asCode() == true)
        }
        s.tasks[0].activeTabId = caller
        s.openFileTab(taskId: t, path: "/w/a.html", line: nil, column: nil, preview: false, page: true, focus: .leave)
        #expect(asCode() == false && s.tasks[0].activeTabId == caller)
    }

    @Test func pageTabIsRestored() throws {
        var (s, t) = state()
        let url = URL(string: "http://localhost:5173/a?b")!
        let opened = s.openPageTab(taskId: t, url: url)!
        var data = try JSONEncoder().encode(s.prunedChoosers())
        // Older versions know no `browser` and would set the whole file aside; a chooser they just drop.
        #expect(!String(decoding: data, as: UTF8.self).contains(#""kind":"browser""#) && String(decoding: data, as: UTF8.self).contains(#""kind":"choose""#))
        #expect(try JSONDecoder().decode(WorkspaceState.self, from: data).tasks[0].tabs.last?.root.leaves.first?.url == url)
        // An edited state.json never makes Hangar load another host.
        data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "localhost:5173", with: "example.com").utf8)
        let leaf = try JSONDecoder().decode(WorkspaceState.self, from: data).tasks[0].tabs.first { $0.id == opened.tab }?.root.leaves.first
        #expect(leaf?.kind == .browser && leaf?.url == nil)
    }

    @Test func htmlOpensAsThePageOrAsLastLeft() throws {
        var (s, t) = state()
        func asCode(_ path: String) -> Bool? { s.fileTab(taskId: t, path: path).flatMap { f in s.tasks[0].tabs.first { $0.id == f.tab }?.root.leaf(id: f.leaf)?.asCode } }
        s.openFileTab(taskId: t, path: "/w/a.html", line: nil, column: nil, preview: false)
        #expect(asCode("/w/a.html") == false)
        s.openFileTab(taskId: t, path: "/w/a.html", line: 3, column: nil, preview: false)  // a line is a line of the source
        #expect(asCode("/w/a.html") == true && !s.htmlAsCode)
        let a = try #require(s.fileTab(taskId: t, path: "/w/a.html"))
        s.setHTMLAsCode(leafId: a.leaf, true)
        s.openFileTab(taskId: t, path: "/w/b.html", line: nil, column: nil, preview: false)
        #expect(asCode("/w/b.html") == true)
        s.openFileTab(taskId: t, path: "/w/b.html", line: nil, column: nil, preview: false, page: true)  // `open b.html`
        #expect(asCode("/w/b.html") == false && s.htmlAsCode)
        let restored = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(s))
        #expect(restored.htmlAsCode && restored == s)
        s.openFileTab(taskId: t, path: "/w/c.md", line: nil, column: nil, preview: false)
        #expect(asCode("/w/c.md") == false)
    }
}
