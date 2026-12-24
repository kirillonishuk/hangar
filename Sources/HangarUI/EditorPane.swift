import AppKit
import SwiftUI
import Workspace

/// A file tab (HD-083): one file of a Monaco page of `EditorHost` (`page`), shown in this view while its tab is on screen.
/// The file and its cursor live in the leaf (`Leaf.editorFiles`), so the tab restores; the buffer lives in the page.
/// Exists only while its leaf does; hidden → no watcher.
@MainActor final class EditorPane: NSView {
    let leafId: UUID
    let host: EditorHost
    /// The host's page holding this pane's model; two panes on screen at once are on different pages.
    private(set) var page: Int
    /// A move between pages in flight, and where the latest sync wants the pane.
    private var moving = false { didSet { if !moving { moveEnds.forEach { $0.resume() }; moveEnds = [] } } }
    private var moveEnds: [CheckedContinuation<Void, Never>] = []
    private var wanted: Int?
    /// Bumped with each new session: output of a replaced one (a load still reading, a save finishing) is dropped.
    private var generation = 0
    private let app: AppState
    private(set) var session: EditorSession
    private let remoteHost: String?
    private var watcher: FileWatcher?
    private var watchedPaths: Set<String> = []
    private var visible = false
    /// Language requests in flight, by the page's id (a `cancel` from the page stops one).
    private var requests: [Int: Task<Void, Never>] = [:]
    var onFocus: (() -> Void)?
    /// The image shown over the page instead of its «binary file» notice, and the file's stamp it was decoded at.
    private var image: (path: String, stamp: FileStamp?, view: ImageHostingView)?
    /// A media file's player (or its «can't play» notice) over the page, and the stamp of the file it opened (HD-174).
    private(set) var media: (path: String, stamp: FileStamp?, view: MediaPreviewView)?
    /// Bumped by every preview load: only the latest one's result is shown.
    private var previewLoad = 0
    /// The image or media file being watched; kept when a decode fails (a rewrite caught half-way), so the next change retries.
    private var imagePath: String?
    /// «Просмотр» (HD-151): the rendered file over the page, and the stamp of the disk file it shows. Monaco stays
    /// underneath with its buffer, so «Код» brings back unsaved edits; the page shows the saved file.
    private var rendered: (path: String, stamp: FileStamp?, view: RenderedHostingView)?
    /// An HTML file's page over Monaco (HD-176); kept, suspended, while the tab is hidden or shows «Код».
    private(set) var browser: BrowserView?
    /// The page is what the pane shows, not the code under it.
    var pageShown: Bool { browser?.isHidden == false }

    /// `page`: where its model goes first (a free one when it opens beside another editor).
    init(leafId: UUID, app: AppState, host: EditorHost, page: Int = 0) {
        self.leafId = leafId
        self.app = app
        self.host = host
        self.page = page
        remoteHost = app.remoteLeafHost(leafId)
        session = EditorSession(io: app.editorIO(host: remoteHost)) { _ in }
        super.init(frame: .zero)
        session = makeSession(io: session.io, limits: session.limits)
        host.register(self)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var webView: NSView { host.page(page).webView }
    /// What takes the keyboard: a player covers Monaco.
    var keyView: NSView { browser.flatMap { pageShown ? $0.keyView : nil } ?? media?.view.keyView ?? webView }

    /// The tab is closed: its model, language document and watcher go.
    func tearDown() {
        generation += 1  // a preview still loading must not appear in a closed tab
        app.languages.closedAll(owner: leafId)
        watcher?.stop()
        watcher = nil
        removeImage()
        removeRendered()
        browser?.tearDown()
        browser = nil
        host.unregister(self)
        app.editorDirty.remove(leafId)
        app.editorLanguage[leafId] = nil
    }

    var unsaved: [String] { session.files.filter { $0.value.dirty }.map(\.key).sorted() }

    /// The page (re)loaded or this tab is new: its file from the leaf, at its cursor; a buffer carried over from the
    /// other page (`rehome`) opens as it was.
    func load() {
        guard !moving else { return }  // the new page got ready mid-move: the move loads it, with the carried buffer
        app.languages.closedAll(owner: leafId)  // a reloaded page lost its models
        let moved = carried
        carried = nil
        // A save that finished during the move gives its stamp; the buffer stays unsaved (`File.carried`).
        // shortcut: a save still writing when the move ends keeps the old stamp (a false conflict bar on the next save); rare.
        let latest = moved.flatMap { session.files[$0.path] }
        session = makeSession(io: session.io, limits: session.limits)
        let leaf = app.editorLeaf(leafId)
        // A player of the same file goes on through a move to the other page; an image is shown again by the new session.
        if media == nil || media?.path != leaf?.openFile { removeImage() }
        guard let leaf, let path = leaf.openFile else { return }
        let cursor = leaf.editorFileList.first { $0.path == path }
        // The buffer goes to the leaf's path of now: the chat's folder may have changed meanwhile (HD-134).
        if let moved {
            session.adopt(path: path, text: moved.text, file: .carried(moved.file, latest: latest), line: cursor?.line, column: cursor?.column)
            restartWatcher()
            syncRendered()
            if moved.path != path { Task { await session.checkDisk() } }  // another copy of the file: an unsaved buffer asks before it replaces that one
            return
        }
        let gen = generation
        Task {
            await session.open(path: path, line: cursor?.line, column: cursor?.column)
            guard gen == generation else { return }
            if media != nil {
                if session.files[path]?.refused == false { removeImage() } else { showPreview(path) }  // text now, or gone
            }
            restartWatcher()
            syncRendered()
        }
    }

    /// An unsaved buffer on its way to the new page, until that page is ready.
    private var carried: (path: String, text: String, file: EditorSession.File)?

    /// Moves the model to page `target`: an unsaved buffer goes along (text, dirty, conflict), a clean one reloads there.
    func rehome(to target: Int) async {
        guard !moving else { wanted = target; return }
        guard target != page else { return }
        moving = true
        let from = page, old = host.page(from)
        page = target
        host.beginMove(self, from: from)
        // By the session's path: the leaf's may be new already, its buffer not reopened under it yet.
        if let (path, file) = session.files.first(where: { $0.value.dirty }) {
            guard let text = await old.text(of: leafId.uuidString) else {
                // The unsaved buffer couldn't be read: it stays on its page rather than reloading from disk without it.
                page = from
                host.endMove(self)
                moving = false
                wanted = nil
                return
            }
            carried = (path, text, file)
        }
        old.send(.close(path: ""), doc: leafId)
        requests.values.forEach { $0.cancel() }
        requests = [:]
        host.endMove(self)
        moving = false
        guard host.holds(self) else { carried = nil; return }  // closed while its buffer was read
        if host.page(page).isReady { load() } else { app.languages.closedAll(owner: leafId) }  // else its `.ready` loads
        if let next = wanted {
            wanted = nil
            await rehome(to: next)
        }
    }

    /// The leaf's file has a new path: the model reopens under it — an unsaved buffer as it is, a clean one from disk.
    func fileMoved() async {
        while moving { await withCheckedContinuation { moveEnds.append($0) } }
        // A page not ready yet loads the leaf's path of then.
        guard host.holds(self), host.page(page).isReady, let path = app.editorLeaf(leafId)?.openFile, session.files[path] == nil else { return }
        moving = true
        var lost = false
        if let (old, file) = session.files.first(where: { $0.value.dirty }) {
            if let text = await host.page(page).text(of: leafId.uuidString) { carried = (old, text, file) } else { lost = true }
        }
        moving = false
        // An unsaved buffer that couldn't be read stays as it is rather than reloading from disk without it.
        if !lost, host.holds(self) {
            host.page(page).send(.close(path: ""), doc: leafId)
            load()
        }
        if let next = wanted {
            wanted = nil
            await rehome(to: next)
        }
    }

    /// Opened again (Files, ⌘P, a definition): the cursor moves there.
    func open(path: String, line: Int?, column: Int?) {
        guard host.page(page).isReady, session.files[path] != nil else { return }
        Task { await session.open(path: path, line: line, column: column) }
    }

    func focusEditor() {
        if pageShown {
            window?.giveKeyboard(to: keyView)
            return
        }
        if let page = rendered?.view {  // the preview covers Monaco: typing and ⌘S must not reach its hidden buffer
            window?.makeFirstResponder(page)
            return
        }
        if let media {
            window?.makeFirstResponder(media.view.keyView)
            return
        }
        window?.makeFirstResponder(webView)
        host.page(page).send(.focus, doc: leafId)
    }

    /// `page`: where the pane shows when on screen (the sync's assignment; its model follows by `rehome`).
    func setVisible(_ shown: Bool, page shownPage: Int? = nil) {
        if shown { host.show(self, page: shownPage ?? page) }
        guard shown != visible else { return }
        visible = shown
        if shown {
            Task { await session.checkDisk() }
            if let path = imagePath { showPreview(path) }  // rewritten while hidden (no watcher then)
        }
        syncRendered()
        restartWatcher()
    }

    func handle(_ m: BridgeMessage) {
        switch m {
        case .focus:
            app.focused(leafId: leafId)
            onFocus?()
            if !session.io.isLocal { Task { await session.checkDisk() } }
        case .changed, .save, .conflict: Task { await session.handle(m) }
        case .cursor(let path, let line, let column):
            app.perform { $0.setEditorCursor(leafId: leafId, path: path, line: line, column: column) }
        case .openFile(let path, let line, let column): app.openInEditor(path: path, line: line, column: column)
        case .request(let r):
            let io = session.io, limit = EditorLimits.editableBytes, page = host.page(page), doc = leafId
            requests[r.id] = Task { [weak self] in
                let result = await self?.app.languages.request(r, host: self?.remoteHost) { path in
                    guard case .text(let text, _)? = try? await io.read(path, limit) else { return nil }
                    return text
                }
                self?.requests[r.id] = nil
                if !Task.isCancelled { page.send(.resolve(id: r.id, result: result), doc: doc) }
            }
        case .cancel(let id): requests.removeValue(forKey: id)?.cancel()
        case .edit(let path, let edits): app.languages.edited(path, edits, host: remoteHost)
        case .restartLanguage(let path): app.languages.restart(path, host: remoteHost)
        case .sendLines(let path, let from, let to): app.sendLinesToChat(path, from: from, to: to)
        case .ready, .openAt, .inline, .changes, .log, .clipboard: break  // the host's, the diff's, the page's
        }
    }

    /// The tsserver status item (editor header) was clicked.
    func restartLanguage() {
        guard let path = app.editorLeaf(leafId)?.openFile else { return }
        app.languages.restart(path, host: remoteHost)
    }

    /// A session sending to this tab's model on its page now; opened TS/JS files go to tsserver, whose status goes to
    /// the editor header. Once replaced (a new load, a move to the other page) it says nothing more.
    private func makeSession(io: EditorIO, limits: EditorLimits) -> EditorSession {
        generation += 1
        let index = page, gen = generation, page = host.page(page), doc = leafId
        let current = { [weak self] in self?.page == index && self?.generation == gen }
        let session = EditorSession(io: io, limits: limits) { if current() { page.send($0, doc: doc) } }
        session.onDirty = { [weak self] _, dirty in if current() { self?.app.editorDirtyChanged(leafId: doc, dirty: dirty) } }
        session.onNotText = { [weak self] path in if current() { self?.showPreview(path) } }
        session.onOpened = { [weak self] path, text in
            guard let self, current() else { return }
            let owner = Languages.Owner(id: doc, root: app.editorLeaf(doc)?.cwd ?? "/", send: { [weak self] cmd in
                if case .language(_, let status) = cmd { self?.app.editorLanguage[doc] = status } else if current() { page.send(cmd, doc: doc) }
            }, text: { _ in await page.text(of: doc.uuidString) })
            app.languages.opened(path, text: text, host: remoteHost, owner: owner)
        }
        return session
    }

    /// A file that isn't text (or is too large for the editor), opened, shown again or changed on disk: a player for
    /// video and audio (HD-174; a rewritten one opens again, paused at its start), else an image if it is one (HD-142),
    /// else Monaco's own notice; gone → «Файл не найден». Still the file and stamp on screen → nothing.
    private func showPreview(_ path: String) {
        // shortcut: a server's file keeps the notice — EditorIO reads text only; add a byte read when asked for.
        guard session.io.isLocal else { return }
        previewLoad += 1  // a file still being written: an earlier, slower load must not replace this one
        let io = session.io, gen = generation, load = previewLoad
        let current = { [weak self] in
            guard let self else { return false }
            return gen == generation && load == previewLoad && app.editorLeaf(leafId)?.openFile == path
        }
        Task { [weak self] in
            let stamp = try? await io.stat(path)
            guard let self, current() else { return }
            if let media, media.path == path, media.stamp == stamp { return }
            if let image, image.path == path, image.stamp == stamp { return }
            if stamp == nil {
                showMedia(path, stamp: nil, .missing)
            } else if await MediaPreview.isMedia(path) {
                let playable = await MediaPreview.load(path: path)
                if current() { showMedia(path, stamp: stamp, playable.map { .player($0) } ?? .unplayable) }
            } else {
                let decoded = await ImagePreview.load(path: path)
                if current() { showImage(path, stamp: stamp, decoded) }
            }
        }
    }

    private func showMedia(_ path: String, stamp: FileStamp?, _ content: MediaPreview.Content) {
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: keyView) == true
        removeImage()
        let view = MediaPreviewView(app: app, path: path, content: content)
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        view.onFocus = { [weak self] in
            guard let self else { return }
            app.focused(leafId: leafId)
            onFocus?()
        }
        addSubview(view, positioned: .below, relativeTo: browser)  // over the web view, as the image
        media = (path, stamp, view)
        app.editorImage.insert(leafId)
        if focused { window?.makeFirstResponder(view.keyView) }
        imagePath = path
        restartWatcher()
    }

    /// `decoded` nil: not an image; the page's notice shows, and the file stays watched: it may be complete next time.
    private func showImage(_ path: String, stamp: FileStamp?, _ decoded: PreviewImage?) {
        if decoded == nil || media != nil { removeImage() }
        imagePath = path
        defer { restartWatcher() }
        guard let decoded else { return }
        let root = ImagePreviewView(name: (path as NSString).lastPathComponent, sides: [.init(id: 0, image: decoded)], showsBytes: true)
        if let view = image?.view {
            view.rootView = root
            image = (path, stamp, view)
            return
        }
        let view = ImageHostingView(rootView: root)
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        // A click focuses the pane, as one in Monaco does.
        view.onMouseDown = { [weak self] in
            guard let self else { return }
            window?.makeFirstResponder(webView)
            app.focused(leafId: leafId)
            onFocus?()
        }
        addSubview(view, positioned: .below, relativeTo: browser)  // over the web view (`EditorHost.show` keeps that one at the bottom)
        image = (path, stamp, view)
        app.editorImage.insert(leafId)
    }

    /// Shows, refreshes or removes the rendered file per «Код · Просмотр» (called on every sync, open, show and disk event).
    func syncRendered() {
        if syncPage() { return removeRendered() }
        guard visible, app.state.renderPreview, session.io.isLocal, let leaf = app.editorLeaf(leafId), let path = leaf.openFile,
              RenderKind(path: path) != nil, image == nil else { removeRendered(); return }
        let io = session.io, gen = generation
        Task { [weak self] in
            let stamp = try? await io.stat(path)
            guard let self, gen == generation else { return }
            if let rendered, rendered.path == path, rendered.stamp == stamp { return }
            let data = await readForRender(path)
            guard gen == generation, visible, app.state.renderPreview, app.editorLeaf(leafId)?.openFile == path,
                  let kind = RenderKind(path: path) else { return }
            guard let data else { removeRendered(); return }  // too large or gone: Monaco's own notice
            let (root, dir) = renderRoot(path: path, cwd: leaf.cwd)
            let content = RenderedPreviewView(root: root, dir: dir, sides: [.init(id: 0, page: renderedPage(data, kind: kind))])
            if let view = rendered?.view {
                view.rootView = content
                rendered = (path, stamp, view)
            } else {
                let view = RenderedHostingView(rootView: content)
                view.frame = bounds
                view.autoresizingMask = [.width, .height]
                view.onMouseDown = { [weak self] in
                    guard let self else { return }
                    app.focused(leafId: leafId)
                    onFocus?()
                }
                let monacoFocused = (window?.firstResponder as? NSView)?.isDescendant(of: webView) == true
                addSubview(view)  // over the web view, as the image
                rendered = (path, stamp, view)
                if monacoFocused { window?.makeFirstResponder(view) }
                app.editorRendered.insert(leafId)
            }
        }
    }

    /// An HTML file of the chat's folder shows as the page itself (HD-176), unless this tab is on «Код». True: it does.
    private func syncPage() -> Bool {
        guard let leaf = app.editorLeaf(leafId), let path = leaf.openFile, !leaf.asCode, let task = app.localChat(ofLeaf: leafId),
              let target = app.pageTarget(file: path, in: task) else {
            if pageShown, let browser {
                let focused = (window?.firstResponder as? NSView)?.isDescendant(of: browser) == true
                browser.setVisible(false)
                browser.isHidden = true
                app.pages[leafId] = nil
                if focused { focusEditor() }  // back to «Код»: Monaco gets the keys again
            }
            return false
        }
        let monacoFocused = (window?.firstResponder as? NSView)?.isDescendant(of: webView) == true
        if let browser {
            browser.isHidden = false
            if app.pages[leafId] !== browser.status { app.pages[leafId] = browser.status }
            if browser.target != target { browser.open(target) }  // the chat moved to another copy (HD-134)
        } else {
            let view = BrowserView(app: app, leafId: leafId, target: target)
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            view.onFocus = { [weak self] in self?.onFocus?() }
            addSubview(view)  // over the web view, as the image
            browser = view
        }
        browser?.setVisible(visible)
        if monacoFocused { window?.giveKeyboard(to: keyView) }
        return true
    }

    private func removeRendered() {
        guard let view = rendered?.view else { return }
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: view) == true
        view.removeFromSuperview()
        rendered = nil
        app.editorRendered.remove(leafId)
        if focused { focusEditor() }  // back to «Код»: Monaco gets the keys again
    }

    private func removeImage() {
        image?.view.removeFromSuperview()
        image = nil
        media?.view.stop()
        media?.view.removeFromSuperview()
        media = nil
        imagePath = nil
        app.editorImage.remove(leafId)
    }

    /// FSEvents on the folder of the file (local), only while shown; a clean buffer reloads, a dirty one asks, an image
    /// is decoded again.
    private func restartWatcher() {
        var files = Set(session.files.filter { !$0.value.refused }.keys)
        if let path = imagePath { files.insert(path) }
        let paths: Set<String> = visible && session.io.isLocal ? Set(files.map(realPath)) : []
        guard paths != watchedPaths else { return }
        watcher?.stop()
        watcher = nil
        watchedPaths = paths
        guard !paths.isEmpty else { return }
        let dirs = Set(paths.map { ($0 as NSString).deletingLastPathComponent }).sorted()
        watcher = FileWatcher(paths: dirs, onChange: { [weak self] _ in
            guard let self else { return }
            Task { await self.session.checkDisk() }
            if let path = imagePath { showPreview(path) }
            syncRendered()  // a save or an edit on disk
        }, classify: { events in events.contains { paths.contains($0.path) } ? .status : [] })
    }
}

/// The editor's image (HD-142); `onMouseDown` focuses its pane.
final class ImageHostingView: NSHostingView<ImagePreviewView> {
    var onMouseDown: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
        super.mouseDown(with: event)
    }
}
