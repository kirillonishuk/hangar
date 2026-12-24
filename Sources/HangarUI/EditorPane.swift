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
    private var held = false
    private var saving: Task<Void, Never>?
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
    /// A document, or the notice of a binary file, over the page (HD-177); only while the tab is on screen.
    private(set) var document: (path: String, stamp: FileStamp?, view: DocumentPreviewView)?
    /// An .rtf as a document over Monaco, which holds its source («Код»); its own «Просмотр» (HD-177).
    private(set) var richText: (path: String, stamp: FileStamp?, view: DocumentPreviewView)?
    /// Where the PDF released with a hidden tab (or being replaced) was scrolled to.
    private var documentPlace: (path: String, place: DocumentPreviewView.Place)?
    /// Bumped by every preview load: only the latest one's result is shown.
    private var previewLoad = 0
    /// The image, media file or document being watched; kept when a decode fails (a rewrite caught half-way), so the next change retries.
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
    /// What takes the keyboard: a page, a player or a document covers Monaco.
    var keyView: NSView {
        if pageShown, let browser { return browser.keyView }
        return media?.view.keyView ?? document?.view.keyView ?? richText?.view.keyView ?? webView
    }

    /// The keyboard is in this tab: Monaco or what covers it.
    var hasKeyboard: Bool { visible && (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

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
        if image != nil || imagePath != leaf?.openFile {
            // Its file was renamed (HD-175): the keyboard waits in Monaco for the preview of the new path.
            let focused = keyView !== webView && (window?.firstResponder as? NSView)?.isDescendant(of: keyView) == true
            removeImage()
            if focused { window?.makeFirstResponder(webView) }
        }
        guard let leaf, let path = leaf.openFile else { return }
        let cursor = leaf.editorFileList.first { $0.path == path }
        // The buffer goes to the leaf's path of now: the file may have been renamed (HD-175), or the chat's folder changed (HD-134).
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
            if imagePath != nil {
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
        // By the session's path: the leaf's may be new already, its buffer not reopened under it yet (HD-175).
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

    /// The file is about to be renamed, moved or deleted in «Файлы» (HD-175): a save under way ends first, a new one is
    /// dropped (the buffer stays unsaved) — it would write the old path anew.
    func holdSaves() async {
        held = true
        await saving?.value
    }

    func releaseSaves() { held = false }

    /// The leaf's file has a new path: the model reopens under it — an unsaved buffer as it is, a clean one from disk.
    /// Returns when the pane is done with the old path, so saves may go on.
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
        // An unsaved buffer that couldn't be read stays as it is rather than reloading from disk without it (its save then
        // finds the old path gone and asks).
        if !lost, host.holds(self) {
            host.closeModel(of: self, page: page)
            let was = imagePath
            load()
            if let was, documentPlace?.path == was { documentPlace?.path = path }  // a PDF stays where it was scrolled to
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
        if media != nil || document != nil || richText != nil {
            window?.giveKeyboard(to: keyView)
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
        } else {
            releaseDocument()  // opened again when shown
        }
        syncRendered()
        restartWatcher()
    }

    func handle(_ m: BridgeMessage) {
        switch m {
        case .focus:
            // Monaco focuses itself on opening a file: under a preview the keys must not reach its buffer.
            // Late (the keyboard has gone to a terminal or the tree meanwhile): it stays there.
            if rendered != nil || keyView !== webView, (window?.firstResponder as? NSView)?.isDescendant(of: webView) == true { focusEditor() }
            app.focused(leafId: leafId)
            onFocus?()
            if !session.io.isLocal { Task { await session.checkDisk() } }
        case .save(let path, _):
            // Held, or the buffer waits for its page to reopen under the file's new path: dropped, it stays unsaved.
            guard !held, carried == nil || app.editorLeaf(leafId)?.openFile == path else { return }
            let before = saving
            saving = Task { await before?.value; await session.handle(m) }
        case .changed, .conflict: Task { await session.handle(m) }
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
    /// video and audio (HD-174; a rewritten one opens again, paused at its start), a document (HD-177), an image (HD-142),
    /// else the binary file's notice; gone → «Файл не найден». Still the file and stamp on screen → nothing.
    private func showPreview(_ path: String) {
        // shortcut: a server's file keeps the notice — EditorIO reads text only; add a byte read when asked for.
        guard session.io.isLocal else { return }
        previewLoad += 1  // a file still being written: an earlier, slower load must not replace this one
        let io = session.io, limit = session.limits.refuse, gen = generation, loadId = previewLoad
        let current = { [weak self] in
            guard let self else { return false }
            return gen == generation && loadId == previewLoad && app.editorLeaf(leafId)?.openFile == path
        }
        if DocumentPreview.isDocumentType(realPath(path)) { app.editorImage.insert(leafId) }  // no «Миникарта» flash while it loads
        Task { [weak self] in
            let stamp = try? await io.stat(path)
            guard let self, current() else { return }
            if let media, media.path == path, media.stamp == stamp { return }
            if let image, image.path == path, image.stamp == stamp { return }
            if let document, document.path == path, document.stamp == stamp { return }
            if stamp == nil {
                showMedia(path, stamp: nil, .missing)
            } else if await MediaPreview.isMedia(path) {
                let playable = await MediaPreview.load(path: path)
                if current() { showMedia(path, stamp: stamp, playable.map { .player($0) } ?? .unplayable) }
            } else if let loaded = await DocumentPreview.load(path) {
                if current() { showDocument(path, stamp: stamp, loaded.content, openable: loaded.openable) }
            } else if let decoded = await ImagePreview.load(path: path) {
                if current() { showImage(path, stamp: stamp, decoded) }
            } else {
                let read = try? await io.read(path, limit), head = (try? EditorIO.header(path)) ?? Data()
                guard current() else { return }
                let isDocument = DocumentPreview.isDocumentType(realPath(path))
                switch read {
                case .text(let text, _) where !DocumentPreview.isNotText(text, path: realPath(path)): self.load()  // rewritten as text
                case .tooLarge where !isDocument && !head.contains(0): showTooLarge(path)
                default: showDocument(path, stamp: stamp, isDocument ? .unshowable : .binary)
                }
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
        addPreview(view)
        media = (path, stamp, view)
        app.editorImage.insert(leafId)
        if focused { window?.giveKeyboard(to: keyView) }
        imagePath = path
        restartWatcher()
    }

    /// A hidden tab gets its document when shown (`setVisible`): until then nothing is held.
    private func showDocument(_ path: String, stamp: FileStamp?, _ content: DocumentPreview.Content, openable: Bool = false) {
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: keyView) == true
        removeImage()
        imagePath = path
        app.editorImage.insert(leafId)
        if openable { app.editorOpenable.insert(leafId) }
        defer { restartWatcher() }
        guard visible else { return }
        let view = documentView(path, content, place: documentPlace?.path == path ? documentPlace?.place : nil)
        document = (path, stamp, view)
        if focused { window?.giveKeyboard(to: keyView) }
    }

    /// Over Monaco (`EditorHost.show` keeps that one at the bottom), under a page: HTML that isn't UTF-8 has a notice for «Код».
    private func addPreview(_ view: NSView) {
        if let browser { addSubview(view, positioned: .below, relativeTo: browser) } else { addSubview(view) }
    }

    private func documentView(_ path: String, _ content: DocumentPreview.Content, place: DocumentPreviewView.Place? = nil) -> DocumentPreviewView {
        let view = DocumentPreviewView(app: app, path: path, content: content, place: place)
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        view.onFocus = { [weak self] in
            guard let self else { return }
            app.focused(leafId: leafId)
            onFocus?()
        }
        view.onFailed = { [weak self] in
            if let self { app.editorOpenable.remove(leafId) }
        }
        addPreview(view)
        return view
    }

    private func releaseDocument() {
        guard let shown = document else { return }
        // A notice (the file caught half-written) has no place: the last one stays.
        if let place = shown.view.place { documentPlace = (shown.path, place) }
        shown.view.stop()
        shown.view.removeFromSuperview()
        document = nil
    }

    /// Text over the editor's limit: the page's own notice; the file stays watched.
    private func showTooLarge(_ path: String) {
        removeImage()
        imagePath = path
        restartWatcher()
    }

    private func showImage(_ path: String, stamp: FileStamp?, _ decoded: PreviewImage) {
        if media != nil || document != nil { removeImage() }
        imagePath = path
        defer { restartWatcher() }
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
        addPreview(view)
        image = (path, stamp, view)
        app.editorImage.insert(leafId)
    }

    /// Shows, refreshes or removes the document over an .rtf's source.
    private func syncRichText() {
        guard visible, !app.state.richTextSource, session.io.isLocal, let path = app.editorLeaf(leafId)?.openFile,
              DocumentPreview.isRichText(path), imagePath == nil, session.files[path]?.refused == false else { removeRichText(); return }
        let io = session.io, gen = generation
        Task { [weak self] in
            let stamp = try? await io.stat(path)
            guard let self, gen == generation else { return }
            if let richText, richText.path == path, richText.stamp == stamp { return }
            let loaded = await DocumentPreview.load(path)
            guard gen == generation, visible, !app.state.richTextSource, app.editorLeaf(leafId)?.openFile == path, imagePath == nil else { return }
            if let richText, richText.path == path, richText.stamp == stamp { return }  // an earlier load of the same bytes
            let focused = (window?.firstResponder as? NSView)?.isDescendant(of: keyView) == true
            removeRichText()
            guard let loaded else { return }  // not RTF inside, or gone: Monaco's source or notice
            let view = documentView(path, loaded.content)
            richText = (path, stamp, view)
            app.editorRendered.insert(leafId)
            if loaded.openable { app.editorOpenable.insert(leafId) }
            if focused { window?.giveKeyboard(to: view.keyView) }
        }
    }

    private func removeRichText() {
        guard let view = richText?.view else { return }
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: view) == true
        view.stop()
        view.removeFromSuperview()
        richText = nil
        app.editorRendered.remove(leafId)
        app.editorOpenable.remove(leafId)
        if focused { focusEditor() }
    }

    /// Shows, refreshes or removes the rendered file per «Код · Просмотр»; an HTML file has its page or its source (HD-176), never this one (called on every sync, open, show and disk event).
    func syncRendered() {
        syncRichText()  // first: an .rtf renamed to .html hands over to the page
        if syncPage() { return removeRendered() }
        guard visible, app.state.renderPreview, session.io.isLocal, let leaf = app.editorLeaf(leafId), let path = leaf.openFile,
              RenderKind(path: path) != nil, !LocalPage.isHTML(path), image == nil, document == nil else { removeRendered(); return }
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
              let target = app.pageTarget(file: path, in: task, loading: !pageShown) else {
            if pageShown, let browser {
                let focused = (window?.firstResponder as? NSView)?.isDescendant(of: browser) == true
                browser.setVisible(false)
                browser.isHidden = true
                app.pages[leafId] = nil
                if focused { focusEditor() }  // back to «Код»: Monaco gets the keys again
            }
            return false
        }
        let focused = (window?.firstResponder as? NSView).map { $0.isDescendant(of: self) && browser.map($0.isDescendant(of:)) != true } == true  // Monaco or a notice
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
        if focused { window?.giveKeyboard(to: keyView) }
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
        releaseDocument()
        removeRichText()
        imagePath = nil
        app.editorImage.remove(leafId)
        app.editorOpenable.remove(leafId)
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
