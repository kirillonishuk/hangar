import AppKit
import SwiftUI
import WebKit
import Workspace

/// What a browser pane shows (HD-176).
enum PageTarget: Equatable {
    /// An HTML file: `path` in `root`, the folder it may load from.
    case file(root: String, path: String, scope: PageScope = .chat)
    case server(URL)
}

enum PageScope: Equatable {
    /// `root` is the chat's folder.
    case chat
    /// A file elsewhere on the disk: `root` is its own folder.
    case folder
    /// That folder holds unrelated things (home, Downloads, /tmp…): nothing but the file itself.
    case alone
}

/// The header's view of a pane's page.
@MainActor @Observable final class PageStatus {
    /// The file's path in the chat's folder, its whole path elsewhere, or `localhost:5173/about`.
    var address = ""
    var canGoBack = false
    /// The HTML file on screen (absolute); nil on a server's page.
    var file: String?
    @ObservationIgnored weak var view: BrowserView?
}

/// The local page of a file tab («Просмотр») or of a localhost tab (HD-176). The page is untrusted: no bridge to Hangar, its own
/// throw-away store, files only through `PageFiles`, navigation only by `pageNavigation`. Hidden → out of the window with its
/// sound stopped: WebKit then suspends it; `tearDown` releases it.
@MainActor final class BrowserView: NSView, WKNavigationDelegate, WKUIDelegate {
    private let app: AppState
    private let leafId: UUID
    private let webView: PageWebView
    private let files = PageFiles()
    let status = PageStatus()
    private(set) var target: PageTarget
    /// The page asked for last: what «Повторить» loads again, also when it never came.
    private var wanted: URL?
    /// The page on screen; nil until the first one comes.
    private var committed: URL?
    /// The address Hangar itself is loading, until it comes or fails: a second load may replace the first before either asks for permission.
    private var ownLoad: URL?
    private var shown = false
    private var attached = false
    /// A load asked for while hidden.
    private var pending = true
    private var notice: NSView?
    private var slow: DispatchWorkItem?
    private var watcher: FileWatcher?
    private var watched: (path: String, stamp: FileStamp?)?
    private var observers: [NSKeyValueObservation] = []
    var onFocus: (() -> Void)?
    /// Tests see what would leave Hangar.
    var openExternal: (URL) -> Void = { NSWorkspace.shared.open($0) }

    init(app: AppState, leafId: UUID, target: PageTarget) {
        self.app = app
        self.leafId = leafId
        self.target = target
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(files, forURLScheme: pageScheme)
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.inactiveSchedulingPolicy = .suspend
        config.mediaTypesRequiringUserActionForPlayback = .audio  // `open` run by an agent must not start talking
        config.userContentController.addUserScript(WKUserScript(source: Self.storageScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        webView = PageWebView(frame: .zero, configuration: config)
        super.init(frame: .zero)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.autoresizingMask = [.width, .height]
        webView.underPageBackgroundColor = Theme.bg0
        webView.onFocus = { [weak self] in
            self?.app.quietPages.remove(leafId)  // a click
            self?.focused()
        }
        status.view = self
        setTarget(target)
        observers = [
            webView.observe(\.canGoBack) { [weak self] _, _ in MainActor.assumeIsolated { self?.update() } },
            webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.update() } },  // also `pushState`
        ]
        app.pages[leafId] = status
        observeTheme(#selector(applyTheme))
        #if DEBUG
        let occlusion = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        if ProcessInfo.processInfo.environment["HANGAR_DEBUG_NO_ACTIVATE"] != nil, webView.responds(to: occlusion) {
            typealias Set = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(webView.method(for: occlusion), to: Set.self)(webView, occlusion, false)
        }
        #endif
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// A page of our scheme has an origin of its own, where storage throws and would stop scripts that remember a theme or a
    /// filter: such a page gets one that lasts as long as it does.
    private static let storageScript = """
    for (const name of ['localStorage', 'sessionStorage']) {
      try { window[name].length } catch (_) {
        const m = new Map();
        const s = { getItem: (k) => m.has(String(k)) ? m.get(String(k)) : null, setItem: (k, v) => { m.set(String(k), String(v)) },
          removeItem: (k) => { m.delete(String(k)) }, clear: () => m.clear(), key: (i) => [...m.keys()][i] ?? null };
        const p = new Proxy(s, {
          get: (t, k) => k === 'length' ? m.size : k in t ? t[k] : m.has(k) ? m.get(k) : undefined,
          set: (t, k, v) => { t.setItem(k, v); return true },
          deleteProperty: (t, k) => { t.removeItem(k); return true },
          has: (t, k) => k in t || m.has(k), ownKeys: () => [...m.keys()],
          getOwnPropertyDescriptor: (t, k) => m.has(k) ? { value: m.get(k), enumerable: true, configurable: true, writable: true } : undefined,
        });
        try { Object.defineProperty(window, name, { value: p, configurable: true }) } catch (_) {}
      }
    }
    """

    // MARK: For the pane

    /// What takes the keyboard: the page, or this view while a notice covers it or a program brought it up (⌘R works in both).
    var keyView: NSView { notice == nil && attached && !quiet ? webView : self }
    private var quiet: Bool { app.quietPages.contains(leafId) }
    var pageHasKeyboard: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: webView) == true }
    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        focused()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        app.quietPages.remove(leafId)
        window?.makeFirstResponder(self)
    }

    /// Meant for the terminal the page replaced: dropped, Tab too — it would go on into the page.
    override func keyDown(with event: NSEvent) { if !quiet { super.keyDown(with: event) } }

    /// Opened again: this page, fresh.
    func open(_ target: PageTarget) {
        setTarget(target)
        if attached { load(home) } else { pending = true }
    }

    func setVisible(_ visible: Bool) {
        guard shown != visible else { return }
        shown = visible
        if !visible { app.quietPages.remove(leafId) }  // the next time it is the user who comes to it
        apply()
    }

    override func viewDidHide() {
        super.viewDidHide()
        applyLater()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        applyLater()
    }

    /// Next turn: AppKit is still walking the subviews.
    private func applyLater() { DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.apply() } } }

    private func apply() {
        let on = shown && !isHiddenOrHasHiddenAncestor && window != nil
        guard on != attached else { return }
        attached = on
        if on {
            webView.frame = bounds
            addSubview(webView, positioned: .below, relativeTo: notice)
            webView.setAllMediaPlaybackSuspended(false)
            if pending { load(home) } else { fileChanged() }  // rewritten while hidden: no watcher then
        } else {
            webView.setAllMediaPlaybackSuspended(true)
            webView.removeFromSuperview()
        }
        watch()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        apply()
    }

    func tearDown() {
        shown = false
        attached = false
        observers = []
        slow?.cancel()
        watcher?.stop()
        watcher = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.setAllMediaPlaybackSuspended(true)
        webView.removeFromSuperview()
        app.quietPages.remove(leafId)
        if app.pages[leafId] === status { app.pages[leafId] = nil }
    }

    // MARK: Header

    func goBack() {
        if notice != nil, let committed, wanted != committed {  // the page that failed never replaced this one
            wanted = committed
            setNotice(nil)
            watch()
            return
        }
        setNotice(nil)
        webView.goBack()
    }

    /// ⌘R and ↻; also «Повторить».
    func reload() {
        guard attached else { pending = true; return }
        // The page's folder may have become a broad one since.
        if case .file(let root, let path, let scope) = target, scope != .chat, let task = app.localChat(ofLeaf: leafId),
           let now = app.pageTarget(file: root + "/" + path, in: task, loading: true), now != target { return open(now) }
        if notice != nil || committed == nil { load(wanted ?? home) } else { webView.reload() }
    }

    /// By the default browser, not by the file's default app (that is what shows HTML as code).
    func openInBrowser() {
        if let file = status.file {
            guard let web = URL(string: "https://example.com"), let browser = NSWorkspace.shared.urlForApplication(toOpen: web) else { return NSSound.beep() }
            NSWorkspace.shared.open([URL(fileURLWithPath: file)], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration())
        } else if let url = current, LocalPage.serverURL(url) != nil {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Loading

    private var home: URL? {
        switch target {
        case .file(_, let path, _): pageURL(token: files.token, path: path)
        case .server(let url): url
        }
    }

    /// The page the header names: the one asked for while a notice explains why it is not there.
    private var current: URL? { notice != nil || committed == nil ? wanted ?? home : webView.url ?? committed }

    private func setTarget(_ target: PageTarget) {
        self.target = target
        if case .file(let root, let path, let scope) = target {
            files.root = root
            files.only = scope == .alone ? path : nil
        }
        wanted = home
        update()
    }

    private func load(_ url: URL?) {
        guard let url else { return }
        pending = false
        wanted = url
        setNotice(nil)
        if let path = filePath(url), !FileManager.default.fileExists(atPath: path) { return failed(.missing(path)) }
        ownLoad = url
        webView.load(URLRequest(url: url))
        slow?.cancel()
        guard committed == nil, case .server(let server) = target else { return }
        // A server that takes long (or never answers) is named instead of an empty pane.
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.committed == nil, self.notice == nil else { return }
                self.setNotice(.waiting(LocalPage.label(server)))
            }
        }
        slow = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: item)
    }

    /// Absolute path of a page address of this pane.
    private func filePath(_ url: URL?) -> String? {
        guard let url, let root = files.root, let path = pageFilePath(url, token: files.token) else { return nil }
        return (root == "/" ? "" : root) + "/" + path
    }

    private func update() {
        let url = current
        status.canGoBack = webView.canGoBack || (notice != nil && committed != nil && wanted != committed)
        status.file = filePath(url)
        if case .file(_, _, let scope) = target, scope != .chat, let file = status.file {
            status.address = (file as NSString).abbreviatingWithTildeInPath
        } else {
            status.address = url.map { pageFilePath($0, token: files.token) ?? LocalPage.label($0) } ?? ""
        }
    }

    private func focused() {
        app.focused(leafId: leafId)
        onFocus?()
    }

    @objc private func applyTheme() { webView.underPageBackgroundColor = Theme.bg0 }

    // MARK: Notices

    private func failed(_ kind: PageNotice.Kind) {
        slow?.cancel()
        setNotice(kind)
        watch()
    }

    private func setNotice(_ kind: PageNotice.Kind?) {
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: self) == true
        notice?.removeFromSuperview()
        notice = nil
        if let kind {
            let view = NSHostingView(rootView: PageNotice(app: app, kind: kind, retry: { [weak self] in self?.reload() },
                                                          browser: { [weak self] in self?.openInBrowser() }))
            view.sizingOptions = []
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
            notice = view
        }
        if focused { window?.giveKeyboard(to: keyView) }
        update()
    }

    // MARK: The file on disk

    /// FSEvents on the shown file's folder, only while the pane is on screen.
    private func watch() {
        let path = attached ? filePath(current).map { p in
            realPath((p as NSString).deletingLastPathComponent) + "/" + (p as NSString).lastPathComponent
        } : nil
        guard path != watched?.path || watcher == nil else { return }
        watcher?.stop()
        watcher = nil
        guard let path else {
            if attached { watched = nil }  // hidden: `watched` stays, to see on show whether the file changed
            return
        }
        if watched?.path != path { watched = (path, fileStamp(path)) }
        let real = realPath(path)
        watcher = FileWatcher(paths: [(path as NSString).deletingLastPathComponent], onChange: { [weak self] _ in self?.fileChanged() },
                              classify: { events in events.contains { $0.path == path || $0.path == real } ? .status : [] })
    }

    private func fileChanged() {
        guard let path = watched?.path, attached else { return }
        let now = fileStamp(path)
        guard now != watched?.stamp else { return }
        watched?.stamp = now
        if now == nil { failed(.missing(path)) } else { reload() }
    }

    private func fileStamp(_ path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileStamp(size: Int64(st.st_size), mtime: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, !action.shouldPerformDownload else { return .cancel }  // shortcut: no downloads; the browser has them
        let main = action.targetFrame?.isMainFrame == true
        let own = main && (url == ownLoad || action.navigationType == .backForward || action.navigationType == .reload)
        let decision = pageNavigation(to: url, from: committed, mainFrame: main, newWindow: action.targetFrame == nil, own: own,
                                      token: files.token, root: files.root, only: files.only)
        if main, decision == .allow { wanted = url }
        return follow(decision) ? .allow : .cancel
    }

    /// True: WebKit goes there itself.
    private func follow(_ decision: PageNavigation) -> Bool {
        switch decision {
        case .allow: return true
        case .load(let url): DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.load(url) } }
        case .file(let path):
            var isDir: ObjCBool = false
            guard webView.takeClick(), let root = files.root, FileManager.default.fileExists(atPath: root + "/" + path, isDirectory: &isDir),
                  !isDir.boolValue else { break }
            app.openInEditor(path: root + "/" + path, line: nil)
        case .external(let url):
            if webView.takeClick() { openExternal(url) } else if committed == nil { failed(.external(url.host ?? "")) }
        case .block: break
        }
        return false
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let url = response.response.url
        // The last word on what the pane itself shows, however the address came about.
        if response.isForMainFrame, url?.scheme != pageScheme, url.flatMap(LocalPage.serverURL) == nil { return .cancel }
        let attachment = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true
        return response.canShowMIMEType && !attachment ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        slow?.cancel()
        ownLoad = nil
        committed = webView.url
        wanted = webView.url
        setNotice(nil)
        watch()
        if let watched { self.watched?.stamp = fileStamp(watched.path) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let error = error as NSError
        // Cancelled, replaced by another load, or by our own policy: not a failure of the page.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", error.code == 102 {
            if committed == nil, notice == nil, ownLoad != nil { failed(.download) }  // nothing on screen yet: not a silent blank pane
            return
        }
        ownLoad = nil
        if let path = filePath(wanted) { return failed(.missing(path)) }
        failed(.unreachable(wanted.map(LocalPage.label) ?? ""))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed(.crashed) }

    // MARK: WKUIDelegate — alert / confirm / prompt and the file picker are not implemented: WebKit then answers «cancel» silently.

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url {
            _ = follow(pageNavigation(to: url, from: committed, mainFrame: true, newWindow: true, token: files.token, root: files.root, only: files.only))
        }
        return nil
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                 type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    #if DEBUG
    var debugState: String {
        "page=\(status.address) attached=\(attached) notice=\(notice != nil) back=\(status.canGoBack) watching=\(watcher != nil)"
    }
    var debugWebView: WKWebView { webView }
    #endif
}

/// Knows a real click or key press from one a script made up: WebKit reports `a.click()` as a clicked link too.
final class PageWebView: WKWebView {
    var onFocus: (() -> Void)?
    private var clicked: TimeInterval?
    /// How long a click counts, in seconds; tests on a stalled main actor raise it.
    var clickLasts: TimeInterval = 2
    fileprivate var given = false

    /// WebKit makes the view first responder when a script calls `focus()`: the page would take the keyboard from a terminal.
    /// Only a click on it and Hangar itself (`giveKeyboard`) may.
    var mayTakeKeyboard: Bool {
        if given { return true }
        return (window as? HangarWindow)?.click.map { bounds.contains(convert($0, from: nil)) } ?? false
    }

    override var acceptsFirstResponder: Bool { mayTakeKeyboard && super.acceptsFirstResponder }  // the Tab loop goes past it

    override func mouseUp(with event: NSEvent) {
        clicked = ProcessInfo.processInfo.systemUptime
        super.mouseUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(event.keyCode) { clicked = ProcessInfo.processInfo.systemUptime }  // ↩, space, keypad Enter
        super.keyDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        guard mayTakeKeyboard else { return false }
        let took = super.becomeFirstResponder()
        if took { onFocus?() }
        return took
    }

    /// A click of the last `clickLasts` seconds, spent: one click opens at most one thing outside the page.
    func takeClick() -> Bool {
        defer { clicked = nil }
        return clicked.map { ProcessInfo.processInfo.systemUptime - $0 < clickLasts } ?? false
    }
}

/// The main window: a web view that asks for the keyboard is refused before the view that has it gives it up. That is a page,
/// or Monaco under a page, a document or a player: it focuses itself when the file is loaded, and would take the keys meant for them.
class HangarWindow: NSWindow {
    /// Where the mouse button goes down, while that event is handled.
    private(set) var click: NSPoint?

    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) { click = event.locationInWindow }
        defer { click = nil }
        super.sendEvent(event)
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let page = responder as? PageWebView, page !== firstResponder, !page.mayTakeKeyboard { return false }
        if let view = responder as? WKWebView, view !== firstResponder, let pane = view.superview as? EditorPane, pane.keyView !== view { return false }
        return super.makeFirstResponder(responder)
    }
}

extension NSWindow {
    /// Hangar moves the keyboard to a pane's `keyView`, which may be a page.
    func giveKeyboard(to view: NSView?) {
        let page = view as? PageWebView
        page?.given = true
        makeFirstResponder(view)
        page?.given = false
    }
}

/// Why there is no page, and what to do about it.
struct PageNotice: View {
    enum Kind: Equatable {
        case missing(String), unreachable(String), waiting(String), external(String), download, crashed
    }

    let app: AppState
    let kind: Kind
    let retry: () -> Void
    let browser: () -> Void

    var body: some View {
        let _ = app.language
        EmptyPrompt(text: text) {
            switch kind {
            case .waiting: EmptyView()
            case .external, .download: Button(L10n.pageOpenInBrowser, action: browser).buttonStyle(.hangar())
            case .missing, .unreachable, .crashed: Button(L10n.retry, action: retry).buttonStyle(.hangar())
            }
        }
        .background(Theme.ui.bg0)
    }

    private var text: String {
        switch kind {
        case .missing(let path): L10n.terminalLinkMissing(shortLinkName((path as NSString).lastPathComponent))
        case .unreachable(let address): L10n.pageUnreachable(shortLinkName(address))
        case .waiting(let address): L10n.pageWaiting(shortLinkName(address))
        case .external(let host): L10n.pageExternal(shortLinkName(host))
        case .download: L10n.pageDownload
        case .crashed: L10n.pageCrashed
        }
    }
}

// MARK: Header

/// Back and Reload before the address in a page's pane header.
struct PageHeaderLeading: View {
    let page: PageStatus

    var body: some View {
        HStack(spacing: Theme.Space.s1) {
            PaneHeaderButton(icon: .chevronLeft, help: L10n.pageBack) { page.view?.goBack() }
                .disabled(!page.canGoBack)
                .opacity(page.canGoBack ? 1 : Theme.Opacity.inactive)
            PaneHeaderButton(icon: .refresh, help: "\(L10n.pageReload) — ⌘R") { page.view?.reload() }
        }
        .padding(.trailing, Theme.Space.iconGap)
    }
}
