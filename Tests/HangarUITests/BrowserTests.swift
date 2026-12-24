import AppKit
import ControlServer
import Network
import Testing
import TestSupport
import WebKit
@testable import HangarUI
import Workspace

/// The rules of the browser pane (HD-176): what a page may load and where it may go.
@Suite struct PageRulesTests {
    private let token = "t0k"
    private func go(_ to: String, from: String? = "hangar-page://t0k/a.html", main: Bool = true, new: Bool = false, own: Bool = false,
                    root: String? = "/w") -> PageNavigation {
        pageNavigation(to: URL(string: to)!, from: from.flatMap(URL.init(string:)), mainFrame: main, newWindow: new, own: own, token: token, root: root)
    }

    @Test func mainFrame() {
        #expect(go("hangar-page://t0k/sub/b.html") == .allow)
        #expect(go("hangar-page://t0k/b.html", new: true) == .load(URL(string: "hangar-page://t0k/b.html")!))
        #expect(go("hangar-page://t0k/notes.md") == .file("notes.md"))
        #expect(go("hangar-page://other/b.html") == .block)
        #expect(go("http://localhost:3000/") == .allow)
        #expect(go("http://0.0.0.0:3000/x") == .load(URL(string: "http://localhost:3000/x")!))
        #expect(go("http://localhost:3000/", new: true) == .load(URL(string: "http://localhost:3000/")!))
        for web in ["https://example.com/", "http://localhost.evil.com/", "http://192.168.0.1/", "http://u@localhost/"] {
            #expect(go(web) == .external(URL(string: web)!) && go(web, new: true) == .external(URL(string: web)!), "\(web)")
        }
        for bad in ["hangar://task/x", "hangar-preview://page/a.html", "ssh://h", "mailto:a@b.c", "about:blank", "data:text/html,x", "blob:null/x", "vscode://file/x"] {
            #expect(go(bad) == .block && go(bad, new: true) == .block, "\(bad)")
        }
    }

    /// A server's page never gets to the chat's files; Back to one is Hangar's own step.
    @Test func filesAreOnlyForFilePages() {
        #expect(go("hangar-page://t0k/b.html", from: "http://localhost:3000/") == .block)
        #expect(go("hangar-page://t0k/b.html", from: "http://localhost:3000/", main: false) == .block)
        #expect(go("file:///w/b.html", from: "http://localhost:3000/") == .block)
        #expect(go("hangar-page://t0k/b.html", from: "http://localhost:3000/", own: true) == .allow)
        #expect(go("hangar-page://t0k/b.html", from: nil, own: true) == .allow)
        #expect(go("hangar-page://t0k/b.html", root: nil) == .block)
        #expect(go("file:///w/sub/b.html") == .load(URL(string: "hangar-page://t0k/sub/b.html")!))
        #expect(go("file:///etc/b.html") == .block)
    }

    @Test func frames() {
        for ok in ["hangar-page://t0k/f.html", "https://example.com/", "http://localhost:3/", "about:srcdoc", "data:text/html,x", "blob:null/x"] {
            #expect(go(ok, main: false) == .allow, "\(ok)")
        }
        for bad in ["file:///w/f.html", "hangar-page://other/f.html", "hangar://task/x", "ssh://h"] { #expect(go(bad, main: false) == .block, "\(bad)") }
    }

    @Test func servedTypes() {
        for ok in ["a.html", "a.XHTML", "a.css", "a.js", "a.mjs", "a.png", "a.svg", "a.webp", "a.mp4", "a.m4a", "a.webm", "a.woff2", "a.ttf"] { #expect(pageMIME(ok) != nil, "\(ok)") }
        for bad in [".env", "a.env", "a.json", "a.ts", "a.tsx", "a.swift", "a.pem", "id_rsa", "a.txt", "a.csv", "a.yml", "a.map", "a.pdf", "a.zip"] { #expect(pageMIME(bad) == nil, "\(bad)") }
        #expect(pageContentType("text/html", head: Data("при".utf8).dropLast()) == "text/html; charset=utf-8")
        #expect(pageContentType("text/html", head: Data([0xEF, 0xF0, 0x20, 0x20, 0x20, 0x20])) == "text/html")
        #expect(pageContentType("image/png", head: Data([1])) == "image/png")
    }

    @Test func ranges() {
        #expect(byteRange("bytes=0-1", size: 10) == 0..<2)
        #expect(byteRange("bytes=4-", size: 10) == 4..<10)
        #expect(byteRange("bytes=4-99", size: 10) == 4..<10)
        for bad in ["bytes=10-", "bytes=5-4", "bytes=-3", "bytes=0-1,3-4", "x"] { #expect(byteRange(bad, size: 10) == nil, "\(bad)") }
        #expect(byteRange(nil, size: 10) == nil && byteRange("bytes=0-", size: 0) == nil)
    }

    @Test func filesOutsideTheRootAreNotOpened() throws {
        let w = try PageWorld()
        defer { w.remove() }
        #expect(openPageFile("ok.js", root: w.root)?.mime == "text/javascript")
        #expect(openPageFile("sub/in.html", root: w.root)?.size == 6)
        for bad in ["link.js", "dir/out.js", "../out.js", "envlink.js", ".env", "data.json", "none.js", "sub", "fifo.js"] {
            #expect(openPageFile(bad, root: w.root) == nil, "\(bad)")
        }
        #expect(pageFilePath(URL(string: "hangar-page://t/a%2F..%2F..%2Fout.js")!, token: "t") == nil)
        #expect(pageFilePath(URL(string: "hangar-page://t/a%20b.html")!, token: "t") == "a b.html")
    }
}

/// `<base>/root` is a chat's folder with things in and around it a page must not get.
struct PageWorld {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("page мир \(UUID().uuidString)").path
    var root: String { base + "/root" }

    init() throws {
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: base + "/away", withIntermediateDirectories: true)
        for (path, text) in ["root/ok.js": "window.okjs = 1", "root/mod.js": "export const m = 1", "root/a.css": "body{color:rgb(1,2,3)}", "root/.env": "ENV_KEY=\"s3cret\"",
                             "root/data.json": "{\"secret\":1}", "root/t.ts": "TS_KEY=\"s3cret\"", "root/asjs.html": "HTML_KEY=\"s3cret\"", "root/other.html": "<p>secret", "root/sub/in.html": "<p>in",
                             "root/a.svg": "<svg xmlns='http://www.w3.org/2000/svg' width='9' height='9'><rect width='9' height='9'/></svg>",
                             "away/out.js": "OUT_KEY=\"s3cret\"", "away/out.svg": "<svg xmlns='http://www.w3.org/2000/svg' width='9' height='9'/>", "out.js": "OUT_KEY=\"s3cret\""] {
            try write(text + (path.hasSuffix("in.html") ? "\n" : ""), path)
        }
        for (link, to) in ["link.js": "../away/out.js", "link.svg": "../away/out.svg", "dir": "../away", "envlink.js": ".env"] {
            try FileManager.default.createSymbolicLink(atPath: root + "/" + link, withDestinationPath: to)
        }
        mkfifo(root + "/fifo.js", 0o600)
    }

    func write(_ text: String, _ path: String) throws { try text.write(toFile: base + "/" + path, atomically: true, encoding: .utf8) }
    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

/// A server on 127.0.0.1 with fixed answers by path.
private final class TinyServer: @unchecked Sendable {
    let listener: NWListener
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    init(_ answers: [String: String]) async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { c in
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                c.send(content: Data((answers[path] ?? "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n").utf8), isComplete: true,
                       completion: .contentProcessed { _ in c.cancel() })
            }
        }
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state { listener.stateUpdateHandler = nil; k.resume() }
            }
            listener.start(queue: .global())
        }
    }
    static func html(_ body: String) -> String {
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    }
    static func redirect(_ to: String) -> String { "HTTP/1.1 302 Found\r\nLocation: \(to)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n" }
}

/// The real WebKit against a hostile page (HD-176).
@MainActor @Suite struct BrowserPaneTests {
    private func makeApp(_ root: String, _ dir: String) -> AppState {
        var s = WorkspaceState()
        let p = s.addProject(name: "p", path: root)
        for name in ["one", "two"] {
            let t = s.addTask(projectId: p, name: name)
            s.addTab(taskId: t, kind: .shell)
            s.addTab(taskId: t, kind: .shell)
        }
        s.select(taskId: s.tasks[0].id)
        let url = URL(fileURLWithPath: dir)
        let app = AppState(state: s, store: StateStore(directory: url), config: HangarConfig(), configURL: url.appendingPathComponent("c.toml"))
        app.keepAwake = .inert()
        app.codexRead = nil
        return app
    }

    /// The pane alone in an offscreen window.
    private func pane(_ app: AppState, _ target: PageTarget) -> (view: BrowserView, window: NSWindow, external: Opened) {
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false  // ARC owns it; the default releases it twice on close
        let view = BrowserView(app: app, leafId: UUID(), target: target), external = Opened()
        view.openExternal = { external.urls.append($0) }
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        window.orderBack(nil)
        view.setVisible(true)
        return (view, window, external)
    }
    @MainActor private final class Opened { var urls: [URL] = [] }

    private func js(_ view: BrowserView, _ source: String) async -> String {
        ((try? await view.debugWebView.evaluateJavaScript("String(\(source))")) as? String) ?? "-"
    }
    private func until(_ view: BrowserView, _ source: String, _ value: String = "true") async -> Bool {
        for _ in 0..<250 {
            if await js(view, source) == value { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    @Test func pageRunsButReadsNoOtherFile() async throws {
        let w = try PageWorld()
        defer { w.remove() }
        try w.write("""
        <!doctype html><title>Проверка</title><link rel=stylesheet href=a.css><body><p id=ru>Привет</p>
        <script src=ok.js></script><script src=.env></script><script src=t.ts></script><script src=asjs.html></script><script src=data.json></script>
        <script src=link.js></script><script src=envlink.js></script><script src=../away/out.js></script><script src=dir/out.js></script>
        <script>
        const R = window.R = {}; localStorage.setItem('k', 1); localStorage.theme = 'dark';
        const t = async (n, f) => { try { R[n] = 'read ' + await f() } catch (e) { R[n] = 'no' } };
        const img = (s) => new Promise((y, j) => { const i = new Image; i.onload = () => y(i); i.onerror = j; i.src = s });
        const xhr = (s) => new Promise((y, j) => { const x = new XMLHttpRequest; x.onload = () => y(x.responseText); x.onerror = j; x.open('GET', s); x.send() });
        const frame = (tag, a, s) => new Promise((y, j) => { const f = document.createElement(tag); const go = () => { try { y(f.contentDocument.body.innerHTML) } catch (e) { j(e) } };
          f.onload = go; f[a] = s; document.body.append(f); setTimeout(go, 1500) });
        const pixels = (i) => { const c = document.createElement('canvas'); c.width = c.height = 9; const x = c.getContext('2d'); x.drawImage(i, 0, 0); return x.getImageData(0, 0, 1, 1).data.join() };
        (async () => {
          await t('fetch', () => fetch('ok.js').then((r) => r.text())); await t('fetchPage', () => fetch('other.html').then((r) => r.text()));
          await t('noCors', () => fetch('ok.js', { mode: 'no-cors' }).then((r) => r.text()).then((s) => s || Promise.reject()));
          await t('xhr', () => xhr('ok.js')); await t('file', () => fetch('file://' + '/etc/hosts').then((r) => r.text()));
          await t('frame', () => frame('iframe', 'src', 'other.html')); await t('object', () => frame('object', 'data', 'other.html'));
          await t('css', () => document.styleSheets[0].cssRules[0].cssText); await t('canvas', () => img('a.svg').then(pixels));
          await t('module', () => import('./mod.js')); await t('handlers', () => Object.keys(window.webkit.messageHandlers).join() || Promise.reject());
          R.image = await img('a.svg').then((i) => i.width, () => 'no'); R.imageLink = await img('link.svg').then((i) => i.width, () => 'no');
          R.done = 1;
        })();
        </script>
        """, "root/page.html")
        let app = makeApp(w.root, w.base + "/state")
        let p = pane(app, .file(root: w.root, path: "page.html"))
        defer { p.view.tearDown(); p.window.close() }
        #expect(await until(p.view, "window.R && R.done", "1"))
        // It works as a page…
        #expect(await js(p.view, "window.okjs") == "1")
        #expect(await js(p.view, "getComputedStyle(document.body).color") == "rgb(1, 2, 3)")
        #expect(await js(p.view, "R.image") == "9")
        #expect(await js(p.view, "document.getElementById('ru').textContent") == "Привет")
        #expect(await js(p.view, "localStorage.getItem('k') + localStorage.theme + localStorage.length") == "1dark2")
        // …and gets nothing of the other files.
        for probe in ["fetch", "fetchPage", "noCors", "xhr", "file", "frame", "object", "css", "canvas", "module", "handlers", "imageLink"] {
            #expect(await js(p.view, "R.\(probe)") == "no", "\(probe)")
        }
        for key in ["ENV_KEY", "TS_KEY", "HTML_KEY", "OUT_KEY"] { #expect(await js(p.view, "typeof \(key)") == "undefined", "\(key)") }
        #expect(await js(p.view, "origin") == "null")
        #expect(p.view.status.address == "page.html" && p.view.status.file == w.root + "/page.html")
    }

    /// Links made up by scripts open nothing outside; the page stays.
    @Test func scriptsLeaveTheLocalPagesNowhere() async throws {
        let w = try PageWorld()
        defer { w.remove() }
        try w.write("<a id=a href='https://example.com/a'>a</a><a id=b target=_blank href='https://example.com/b'>b</a><a id=l target=_blank href='sub/in.html'>l</a><script>window.up=1</script>", "root/page.html")
        let p = pane(makeApp(w.root, w.base + "/state"), .file(root: w.root, path: "page.html"))
        defer { p.view.tearDown(); p.window.close() }
        #expect(await until(p.view, "window.up", "1"))
        for script in ["document.getElementById('a').click()", "document.getElementById('b').click()", "window.open('https://example.com/c')", "location.href='https://example.com/d'",
                       "location.href='hangar://sessions/x'"] {
            _ = await js(p.view, script)
            try await Task.sleep(for: .milliseconds(150))
        }
        #expect(p.external.urls.isEmpty)
        #expect(await js(p.view, "window.up") == "1" && p.view.status.address == "page.html")
        _ = await js(p.view, "document.getElementById('l').click()")  // a local one opens in place
        #expect(await waitUntil { p.view.status.address == "sub/in.html" && p.view.status.canGoBack })
        p.view.goBack()
        #expect(await waitUntil { p.view.status.address == "page.html" })
    }

    @Test func serverPageStaysLocal() async throws {
        let w = try PageWorld()
        defer { w.remove() }
        let server = try await TinyServer(["/": TinyServer.html("<script>window.up=1</script>"), "/out": TinyServer.redirect("https://example.com/"),
                                           "/get": "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Disposition: attachment\r\nConnection: close\r\nContent-Length: 1\r\n\r\nx"])
        defer { server.listener.cancel() }
        let app = makeApp(w.root, w.base + "/state")
        let ok = pane(app, .server(URL(string: "http://127.0.0.1:\(server.port)/")!))
        defer { ok.view.tearDown(); ok.window.close() }
        #expect(await until(ok.view, "window.up", "1"))
        #expect(ok.view.status.address == "127.0.0.1:\(server.port)" && ok.view.status.file == nil)
        // A redirect off this Mac: neither shown nor opened, the pane says why.
        let out = pane(app, .server(URL(string: "http://127.0.0.1:\(server.port)/out")!))
        defer { out.view.tearDown(); out.window.close() }
        #expect(await waitUntil { out.view.debugState.contains("notice=true") })
        let get = pane(app, .server(URL(string: "http://127.0.0.1:\(server.port)/get")!))  // a download: said, not a blank pane
        defer { get.view.tearDown(); get.window.close() }
        #expect(await waitUntil { get.view.debugState.contains("notice=true") })
        #expect(out.external.urls.isEmpty && out.view.debugWebView.url?.host != "example.com")
    }

    @Test func missingFileComesBackAndHiddenPageIsDetached() async throws {
        let w = try PageWorld()
        defer { w.remove() }
        let p = pane(makeApp(w.root, w.base + "/state"), .file(root: w.root, path: "late.html"))
        defer { p.view.tearDown(); p.window.close() }
        #expect(p.view.debugState.contains("notice=true"))
        try w.write("<script>window.v=1</script>", "root/late.html")
        #expect(await until(p.view, "window.v", "1"))  // the watcher saw it
        p.view.setVisible(false)
        #expect(p.view.debugWebView.superview == nil && p.view.debugState.contains("watching=false"))
        try w.write("<script>window.v=22</script>", "root/late.html")
        p.view.setVisible(true)
        #expect(await until(p.view, "window.v", "22"))
        #expect(p.view.debugWebView.superview != nil)
    }

    /// `open page.html` on a tab that is still loading: the second load replaces the first.
    @Test func openedTwiceInARowStillLoads() async throws {
        let w = try PageWorld()
        defer { w.remove() }
        try w.write("<script>window.up=1</script>", "root/page.html")
        let target = PageTarget.file(root: w.root, path: "page.html")
        let p = pane(makeApp(w.root, w.base + "/state"), target)
        defer { p.view.tearDown(); p.window.close() }
        p.view.open(target)
        #expect(await until(p.view, "window.up", "1"))
    }

    /// A real key press or click opens one site outside, once; the page stays.
    @Test func realClickOpensOneSiteOutside() async throws {
        let w = try PageWorld()
        defer { w.remove() }
        try w.write("<a id=a href='https://example.com/a'>a</a><script>window.up=1</script>", "root/page.html")
        let p = pane(makeApp(w.root, w.base + "/state"), .file(root: w.root, path: "page.html"))
        defer { p.view.tearDown(); p.window.close() }
        #expect(await until(p.view, "window.up", "1"))
        let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: p.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                  isARepeat: false, keyCode: 36))
        p.view.debugWebView.keyDown(with: enter)
        _ = await js(p.view, "document.getElementById('a').click()")
        #expect(await waitUntil { !p.external.urls.isEmpty })
        _ = await js(p.view, "document.getElementById('a').click()")
        try await Task.sleep(for: .milliseconds(200))
        #expect(p.external.urls == [URL(string: "https://example.com/a")!])
        #expect(p.view.status.address == "page.html")
    }

    // MARK: Who may open what

    @Test func openFromATabStaysInItsChat() async throws {
        let w = try PageWorld()
        defer { w.remove() }
        let app = makeApp(w.root, w.base + "/state")
        let other = app.state.tasks[1], caller = other.tabs[0].root.leaves[0].id
        func open(_ page: String, _ leaf: UUID) async -> Bool {
            if case .success = await app.respond(1, .pagesOpen(page: page, caller: leaf)).body { true } else { false }
        }
        #expect(await open(w.root + "/other.html", caller))
        #expect(app.selectedTask?.id == app.state.tasks[0].id && app.state.tasks[0].tabs.count == 2)  // the user's chat is as it was
        #expect(app.state.tasks[1].tabs.count == 3 && app.state.tasks[1].tabs[1].root.leaves[0].openFile == w.root + "/other.html")
        #expect(app.state.tasks[1].activeTabId == app.state.tasks[1].tabs[1].id)
        #expect(await open(w.root + "/other.html", caller) && app.state.tasks[1].tabs.count == 3)  // reused
        #expect(await open("http://localhost:5173/", caller) && app.state.tasks[1].tabs.count == 4)
        for bad in [w.base + "/away.html", w.root + "/data.json", w.root + "/none.html", "other.html", "https://example.com/", "http://localhost.evil.com/", "hangar://x", "/bin/ls", "-a"] {
            #expect(await !open(bad, caller), "\(bad)")
        }
        #expect(await !open(w.root + "/other.html", UUID()))
        #expect(app.state.tasks[1].tabs.count == 4)
    }

    @Test func serversChatIsAnotherMachine() async throws {
        let w = try PageWorld()
        defer { w.remove() }
        var s = WorkspaceState()
        let p = s.addRemoteProject(name: "r", host: "dev", path: "/srv")
        let t = s.addTask(projectId: p, name: "t")
        s.addTab(taskId: t, kind: .shell)
        s.select(taskId: t)
        let dir = URL(fileURLWithPath: w.base + "/state")
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("c.toml"))
        app.keepAwake = .inert()
        app.codexRead = nil
        let leaf = app.state.tasks[0].tabs[0].root.leaves[0].id
        #expect(app.localChat(ofLeaf: leaf) == nil)
        #expect(app.openPage(fromControl: "http://localhost:3000/", caller: leaf) != nil)
        #expect(app.state.tasks[0].tabs.count == 1)
    }

    @Test func clickedLinksOpenPages() throws {
        let w = try PageWorld()
        defer { w.remove() }
        let app = makeApp(w.root, w.base + "/state"), leaf = app.state.tasks[0].tabs[0].root.leaves[0].id
        app.openTerminalLink("http://0.0.0.0:5173", leafId: leaf)
        #expect(app.state.tasks[0].tabs[1].root.leaves[0].url?.absoluteString == "http://localhost:5173/")
        app.openTerminalLink("sub/in.html", leafId: leaf)
        #expect(app.state.tasks[0].tabs[1].root.leaves[0].openFile == w.root + "/sub/in.html" && !app.state.tasks[0].tabs[1].root.leaves[0].asCode)
        app.openTerminalLink("sub/in.html:1", leafId: leaf)  // a line: its source
        #expect(app.state.tasks[0].tabs[1].root.leaves[0].asCode && app.state.tasks[0].tabs.count == 4)
    }
}
