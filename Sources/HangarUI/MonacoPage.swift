import AppKit
import WebKit
import Workspace

/// One WKWebView with Monaco (HD-080): the bundled page over `hangar-editor://`, no network (content rule list + CSP),
/// a non-persistent data store, and the typed bridge (`BridgeMessage` in, `EditorCommand` out).
@MainActor final class MonacoPage: NSObject, WKNavigationDelegate {
    enum Mode: String { case editor, diff }

    let webView: WKWebView
    /// The message and its file tab (`doc`, the shared editor page's tabs, HD-083; nil for the page or the diff).
    var onMessage: ((BridgeMessage, UUID?) -> Void)?
    private var ready = false
    /// `text(of:)` calls in flight: a torn-down page answers them with nil, so a waiting pane move never hangs.
    private var textWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
    var isReady: Bool { ready }
    private(set) var pending: [(EditorCommand, UUID?)] = []
    private static let handlerName = "hangar"
    /// The UI language the page was loaded in: a kept page (HD-167) in another one is replaced once idle.
    private let language = L10n.resolve(L10n.language)
    var isStale: Bool { language != L10n.resolve(L10n.language) }
    /// The latest `revealAfterPaint`: an earlier one's answer doesn't show the view.
    private var revealing = 0

    init(mode: Mode, inline: Bool, minimap: Bool, wrap: Bool = false, appearance: EditorAppearance) {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(MonacoSchemeHandler(), forURLScheme: monacoScheme)
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.suppressesIncrementalRendering = true  // no half-styled flash while Monaco loads
        let settings: [String: Any] = [
            "mode": mode.rawValue, "appearance": appearance.json,
            "inline": inline, "minimap": minimap, "wrap": wrap, "lang": language.rawValue,
            "strings": ["reload": L10n.editorReload, "keepMine": L10n.editorKeepMine, "conflict": L10n.editorConflict, "gone": L10n.editorGone],
            "menu": L10n.editorMenu,
        ]
        let json = (try? JSONSerialization.data(withJSONObject: settings)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        config.userContentController.addUserScript(WKUserScript(source: "window.hangarConfig = \(json);",
                                                                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")  // the panel color shows until the page paints
        #if DEBUG
        webView.isInspectable = true
        // Snapshot runs leave the window behind others: the page must still paint for `edsnap`.
        let occlusion = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        if ProcessInfo.processInfo.environment["HANGAR_DEBUG_NO_ACTIVATE"] != nil, webView.responds(to: occlusion) {
            typealias Set = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(webView.method(for: occlusion), to: Set.self)(webView, occlusion, false)
        }
        #endif
        config.userContentController.add(WeakHandler(self), contentWorld: .page, name: Self.handlerName)
        Self.withBlockList { [weak self] list in
            guard let self else { return }
            if let list { self.webView.configuration.userContentController.add(list) }
            self.webView.load(URLRequest(url: URL(string: "\(monacoScheme)://app/hangar/index.html")!))
        }
    }

    /// Ends the bridge (the handler would otherwise keep the page alive).
    func tearDown() {
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        onMessage = nil
        ready = false
        let waiters = textWaiters.values
        textWaiters = [:]
        for w in waiters { w.resume(returning: nil) }
    }

    func send(_ command: EditorCommand, doc: UUID? = nil) {
        guard ready else { pending.append((command, doc)); return }
        webView.callAsyncJavaScript("hangar.receive(c)", arguments: ["c": command.json(doc: doc)], in: nil, in: .page) { result in
            if case .failure(let error) = result { uiLog.error("editor command failed: \(String(describing: error), privacy: .public)") }
        }
    }

    /// Hides the view until the page has painted the commands sent so far: a kept page shown for another file never
    /// shows the previous one's last frame (HD-167). Two frames: Monaco renders in the first, the second follows its paint.
    /// A page out of the window paints nothing; it answers once it is back on screen.
    func revealAfterPaint() {
        revealing += 1
        let token = revealing
        // Not loaded yet: it shows nothing until it paints (`suppressesIncrementalRendering`).
        guard ready else { webView.alphaValue = 1; return }
        webView.alphaValue = 0
        webView.callAsyncJavaScript("await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)))",
                                    arguments: [:], in: nil, in: .page) { [weak self] _ in
            guard let self, token == self.revealing else { return }
            self.webView.alphaValue = 1  // also on a failure (the page died): never left invisible
        }
    }

    /// The buffer of an open file (to save it before closing): by its tab (`doc`) in the editor, by path in the diff.
    func text(of key: String) async -> String? {
        guard ready else { return nil }
        let id = UUID()
        return await withCheckedContinuation { c in
            textWaiters[id] = c
            webView.callAsyncJavaScript("return hangar.text(p)", arguments: ["p": key], in: nil, in: .page) { [weak self] result in
                guard let c = self?.textWaiters.removeValue(forKey: id) else { return }  // torn down: already answered
                c.resume(returning: (try? result.get()) as? String)
            }
        }
    }

    #if DEBUG
    func run(_ js: String) { webView.evaluateJavaScript(js) }
    #endif

    fileprivate func receive(_ message: WKScriptMessage) {
        // Only the bundled page's own frame speaks for the editor.
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.protocol == monacoScheme,
              let (doc, m) = BridgeMessage.envelope(message.body) else {
            uiLog.error("editor: rejected a page message")
            return
        }
        if case .log(let text) = m { uiLog.error("editor page: \(text, privacy: .public)"); return }
        if case .clipboard(let action) = m {
            // The context menu's Cut / Copy / Paste go through WebKit's own edit commands (as ⌘X/⌘C/⌘V): no clipboard prompt.
            NSApp.sendAction(action.selector, to: webView, from: nil)
            return
        }
        if m == .ready {
            ready = true
            let queued = pending
            pending = []
            queued.forEach { send($0.0, doc: $0.1) }
        }
        onMessage?(m, doc)
    }

    // MARK: Navigation: the page itself and nothing else

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url?.scheme == monacoScheme && action.targetFrame?.isMainFrame == true ? .allow : .cancel
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // The buffers are gone with the process; reload the page (the owner reopens its files on `.ready`).
        ready = false
        webView.load(URLRequest(url: URL(string: "\(monacoScheme)://app/hangar/index.html")!))
    }

    // MARK: No network

    private static var blockList: WKContentRuleList?
    private static var compiling: [(WKContentRuleList?) -> Void]?

    /// http(s) and ws(s) are blocked for every load of the page (compiled once per launch into a temp store).
    static func withBlockList(_ then: @escaping (WKContentRuleList?) -> Void) {
        if let blockList { return then(blockList) }
        if compiling != nil { compiling?.append(then); return }
        compiling = [then]
        // url-filter has no `|`: one rule per scheme.
        let rules = "[" + ["^https?://", "^wss?://", "^ftp://"]
            .map { #"{"trigger":{"url-filter":"\#($0)"},"action":{"type":"block"}}"# }.joined(separator: ",") + "]"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-editor-rules-\(getuid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = WKContentRuleListStore(url: dir) ?? WKContentRuleListStore.default()
        store?.compileContentRuleList(forIdentifier: "hangar-editor-no-network", encodedContentRuleList: rules) { list, error in
            MainActor.assumeIsolated {
                if let error { uiLog.error("editor rule list: \(String(describing: error), privacy: .public)") }
                blockList = list
                let waiting = compiling ?? []
                compiling = nil
                waiting.forEach { $0(list) }
            }
        }
    }
}

/// The content controller keeps its handlers strongly; this one doesn't keep the page.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var page: MonacoPage?
    init(_ page: MonacoPage) { self.page = page }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { page?.receive(message) }
    }
}
