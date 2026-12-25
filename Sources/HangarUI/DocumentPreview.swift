import PDFKit
import Quartz
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Which binary files the editor tab shows as documents, and which of them «Открыть в приложении» may open (HD-177).
enum DocumentPreview {
    /// Read whole (a rewrite must not pull the bytes from under PDFKit); bigger → the notice.
    static let maxPDFBytes = 200 << 20

    /// A document by the name's type: office, iWork, OpenDocument, PDF, RTF. Formats with macros count as executable to
    /// macOS and stay out; other composite types (web archive, epub, PostScript) fall at `bytes`.
    static func isDocumentType(_ path: String) -> Bool {
        guard let type = UTType(filenameExtension: (path as NSString).pathExtension) else { return false }
        if type.conforms(to: .rtf) { return true }
        return type.conforms(to: .compositeContent) && type.conforms(to: .data)
            && !type.conforms(to: .executable) && !type.conforms(to: .archive)
    }

    /// Files kept in the old binary format: only these may be OLE.
    private static let legacyOffice = [
        "com.microsoft.word.doc", "com.microsoft.word.dot", "com.microsoft.excel.xls",
        "com.microsoft.powerpoint.ppt", "com.microsoft.powerpoint.pps", "com.microsoft.powerpoint.pot",
    ].compactMap { UTType($0) }

    enum Bytes { case document, macros }

    /// The bytes are a whole document of the format its name promises; nil: they aren't — a script, a program or a plain
    /// archive named `.docx`, a PDF's first line before a workbook, a file cut short. `macros`: VBA or Excel 4 macro sheets,
    /// also under a macro-free name (an old .doc / .xls / .ppt can't be told: its app guards them). Off the main thread.
    static func bytes(_ path: String) -> Bytes? {
        guard let head = try? EditorIO.header(path), let type = UTType(filenameExtension: (path as NSString).pathExtension) else { return nil }
        if type.conforms(to: .pdf) { return head.starts(with: Data("%PDF-".utf8)) ? .document : nil }
        if type.conforms(to: .rtf) { return head.starts(with: Data("{\\rtf".utf8)) ? .document : nil }
        if legacyOffice.contains(where: type.conforms), isOLE(path, head: head) { return .document }
        guard head.starts(with: Data("PK\u{3}\u{4}".utf8)), let zip = ZipDirectory(path: path) else { return nil }
        func has(_ folder: String) -> Bool { zip.entries.contains { $0.name.hasPrefix(folder) } }
        guard zip.contains("[content_types].xml") && (has("word/") || has("xl/") || has("ppt/"))
            || zip.contains("meta-inf/manifest.xml") && zip.contains("content.xml")
            || zip.contains("index/document.iwa") || zip.contains("index.zip") else { return nil }
        return zip.entries.contains { $0.name.hasSuffix("vbaproject.bin") || $0.name.contains("xl/macrosheets/") } ? .macros : .document
    }

    /// An OLE file whose directory of streams is where its header says: Quick Look shows a damaged one as a blank sheet and
    /// reports nothing.
    private static func isOLE(_ path: String, head: Data) -> Bool {
        let head = [UInt8](head)
        guard head.count >= 512, head.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]), head[28] == 0xFE, head[29] == 0xFF,
              head[30] == 9 || head[30] == 12, head[31] == 0 else { return false }
        let sector = (48..<52).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64(head[$1]) }
        guard let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return false }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: (sector + 1) << UInt64(head[30]))) != nil, let entry = try? file.read(upToCount: 128) else { return false }
        return entry.count == 128 && [UInt8](entry)[66] == 5  // the root storage; its name varies ("Root Entry", "R" from Mac Excel)
    }

    /// What «Открыть в приложении» opens: the file behind any symlink, when both its name and its bytes are a document's
    /// without macros, and its type's default app. The app is found by the type, never by the file: a file can carry its own
    /// «open with», and one swapped after this check still reaches a document app. nil → only Finder. Off the main thread.
    static func openTarget(_ path: String) -> (file: URL, app: URL)? {
        let real = realPath(path)
        guard isDocumentType(real), bytes(real) == .document, let type = UTType(filenameExtension: (real as NSString).pathExtension),
              let app = NSWorkspace.shared.urlForApplication(toOpen: type) else { return nil }
        return (URL(fileURLWithPath: real), app)
    }

    /// Text by its bytes, a document to read: opens as one, its source by «Код».
    static func isRichText(_ path: String) -> Bool { (path as NSString).pathExtension.lowercased() == "rtf" }

    /// Names text files have too (PEM keys, Graphviz, gettext templates; an .rtf is text by its bytes): empty, they are text to type in.
    private static let maybeText: Set<String> = ["rtf", "key", "dot", "pot"]

    /// Text that is no text file under a document's name: an all-ASCII PDF, or nothing at all (never an empty editor).
    static func isNotText(_ text: String, path: String) -> Bool {
        guard isDocumentType(path) else { return false }
        return text.isEmpty ? !maybeText.contains((path as NSString).pathExtension.lowercased()) : text.hasPrefix("%PDF-")
    }

    /// The only links a shown document may open, on a click.
    static func opensLink(_ url: URL) -> Bool { ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") }

    /// What the editor shows for a binary file that isn't media or an image.
    enum Content {
        case quickLook(URL)
        case pdf(PDFDocument)
        /// A document macOS can't show: damaged, locked with a password, too large.
        case unshowable
        case binary
    }

    struct Loaded: @unchecked Sendable {
        let content: Content
        /// «Открыть в приложении» is offered.
        let openable: Bool
    }

    /// nil: not a document, or its bytes are another format's (`notDocument` says what then).
    static func load(_ path: String) async -> Loaded? {
        await Task.detached(priority: .userInitiated) {
            let real = realPath(path)
            guard isDocumentType(real), bytes(real) != nil else { return nil }
            let (content, locked) = content(real)
            // Its app would show a damaged file no better; a locked PDF it asks the password for.
            if case .unshowable = content, !locked { return Loaded(content: content, openable: false) }
            return Loaded(content: content, openable: openTarget(path) != nil)
        }.value
    }

    private static func content(_ path: String) -> (Content, locked: Bool) {
        let url = URL(fileURLWithPath: path)
        let data: Data?
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true {
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
            data = size <= maxPDFBytes ? try? Data(contentsOf: url) : nil
        } else if let zip = ZipDirectory(path: path), let preview = zip.entries.first(where: { $0.name == "quicklook/preview.pdf" }) {
            // iWork's own preview: Quick Look would show it in another process, which gets the clicks past this app.
            data = zip.stored(preview, maxBytes: maxPDFBytes)
        } else {
            return (.quickLook(url), false)
        }
        guard let data, let document = PDFDocument(data: data) else { return (.unshowable, false) }
        if document.isLocked { return (.unshowable, true) }
        return (document.pageCount > 0 ? .pdf(document) : .unshowable, false)
    }

    /// A file Quick Look can't read has no thumbnail either (one it can read may have none, too).
    static func hasThumbnail(_ url: URL) async -> Bool {
        let side = Theme.Icon.toolbar
        nonisolated(unsafe) let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: 1, representationTypes: .thumbnail)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { image, _ in done.resume(returning: image != nil) }
            }
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(request)
        }
    }
}

/// A document in the editor tab, read-only (HD-177): PDF by PDFKit, the rest by Quick Look, or a notice with the file's
/// name and size. Lives only while the tab is on screen; `stop()` releases the file.
@MainActor final class DocumentPreviewView: NSView, @preconcurrency PDFViewDelegate {
    /// Where a PDF was scrolled to, kept through a rewrite and a hidden tab.
    struct Place {
        var page: Int
        var point: CGPoint
    }

    private let app: AppState
    private let path: String
    private(set) var quickLook: QLPreviewView?
    /// Quick Look's file until this view is in a window: closing a `QLPreviewView` that never was in one aborts the app.
    private var file: URL?
    private(set) var pdf: PDFView?
    private(set) var notice: NSView?
    private var pending: Place?
    private var check: Task<Void, Never>?
    private var probe: Task<Void, Never>?
    private var thumbnail: Bool?
    /// Over Quick Look until it shows the document: a blank pane, then a spinner, never its bare file icon.
    private(set) var cover: LoadingCover?
    private var loading: NSKeyValueObservation?
    /// A page's own width when it is wider than the pane; nil until it once was, or for a workbook (it scrolls).
    private var pageWidth: CGFloat?
    private var measuredWidth: CGFloat = 0
    private var wheel = SlideWheel()
    /// Quick Look turned out unable to show the document.
    var onFailed: (() -> Void)?
    var onFocus: (() -> Void)?

    init(app: AppState, path: String, content: DocumentPreview.Content, place: Place?) {
        self.app = app
        self.path = path
        super.init(frame: .zero)
        add(MediaBackdrop())
        switch content {
        case .quickLook(let url): file = url  // `viewDidMoveToWindow` shows it
        case .pdf(let document):
            pending = place
            showPDF(document)
        case .unshowable: showNotice(L10n.editorDocumentUnshowable)
        case .binary: showNotice(L10n.editorBinary)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// What takes the keys (arrows, ⌘C): the document, else this view (off the Monaco under it).
    var keyView: NSView { pdf ?? web ?? self }
    private var web: WKWebView? { quickLook.flatMap { Self.find(in: $0) { $0 is WKWebView } } as? WKWebView }
    override var acceptsFirstResponder: Bool { true }

    var place: Place? {
        guard let pdf, let document = pdf.document, let at = pdf.currentDestination, let page = at.page else { return pending }
        return pending ?? Place(page: document.index(for: page), point: at.point)
    }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(keyView) }

    /// The slide shown, from 0; nil: not slides. Quick Look shows one at a time and leaves the turning to its panel.
    /// shortcut: `CurrentPage` is what `displayState` holds, not a documented key; gone → slides stay at the first one.
    static func slide(in view: NSView?) -> Int? { ((view as? QLPreviewView)?.displayState as? [String: Any])?["CurrentPage"] as? Int }

    /// Past the last slide Quick Look stays where it is.
    @discardableResult private func turn(to slide: Int) -> Bool {
        guard slide >= 0 else { return false }
        quickLook?.displayState = ["CurrentPage": slide]
        return Self.slide(in: quickLook) == slide
    }

    override func scrollWheel(with event: NSEvent) {
        guard cover == nil, let slide = Self.slide(in: quickLook) else { return super.scrollWheel(with: event) }
        let step = wheel.step(delta: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas, began: event.phase == .began,
                              momentum: event.momentumPhase != [], at: event.timestamp)
        if step != 0 { turn(to: slide + step) }
    }

    /// Slides turn by the keys from here, and Quick Look's text view (odt, rtf) doesn't take the keyboard: it scrolls from here, too.
    override func keyDown(with event: NSEvent) {
        if cover == nil, let slide = Self.slide(in: quickLook), event.modifierFlags.isDisjoint(with: [.command, .option, .control]) {
            switch event.keyCode {
            case 125, 124, 121: turn(to: slide + 1)  // ↓ → Page Down
            case 126, 123, 116: turn(to: slide - 1)  // ↑ ← Page Up
            case 49: turn(to: event.modifierFlags.contains(.shift) ? slide - 1 : slide + 1)  // Space
            case 115: turn(to: 0)  // Home
            case 119:  // End: the count isn't told
                var last = slide
                while turn(to: last + 1) { last += 1 }
            default: super.keyDown(with: event)
            }
            return
        }
        guard let scroll = quickLook.flatMap({ Self.find(in: $0) { $0 is NSScrollView } }) as? NSScrollView, let document = scroll.documentView,
              event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else { return super.keyDown(with: event) }
        let clip = scroll.contentView, page = clip.bounds.height - scroll.verticalPageScroll
        var y = clip.bounds.origin.y
        switch event.keyCode {
        case 125: y += Theme.Height.rowList  // ↓
        case 126: y -= Theme.Height.rowList  // ↑
        case 121: y += page  // Page Down
        case 116: y -= page  // Page Up
        case 49: y += event.modifierFlags.contains(.shift) ? -page : page  // Space
        case 115: y = 0  // Home
        case 119: y = document.frame.maxY  // End
        default: return super.keyDown(with: event)
        }
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: CGPoint(x: clip.bounds.origin.x, y: y), size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard let event = NSApp?.currentEvent else { return hit }
        // The document's own views take the click and tell nobody.
        if event.type == .leftMouseDown { DispatchQueue.main.async { [weak self] in self?.onFocus?() } }
        guard let quickLook, hit.isDescendant(of: quickLook) else { return hit }
        if event.type == .scrollWheel, Self.slide(in: quickLook) != nil { return self }
        return Self.reachesQuickLook(hit, event: event.type, control: event.modifierFlags.contains(.control)) ? hit : self
    }

    /// Clicks reach only what is known to be safe: the web view of office files (it opens nothing but web links) and
    /// scrollers. Quick Look's text view (odt, rtf) follows a link of any scheme, and there is no context menu, which has
    /// «Open Link». The wheel always scrolls.
    static func reachesQuickLook(_ hit: NSView, event: NSEvent.EventType, control: Bool) -> Bool {
        switch event {
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged: return false
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            var view: NSView? = hit
            while let v = view {
                if v is WKWebView || v is NSScroller { return !control }
                view = v.superview
            }
            return false
        default: return true
        }
    }

    /// What Quick Look shows by now, told by its views: it reports nothing itself.
    enum Shown {
        case document, loading
        /// Hosted from another process: its clicks go there past `hitTest`, so where its links lead can't be controlled.
        case foreign
        /// A picture of the file, or just its type's icon.
        case icon
    }

    static func shown(in view: NSView) -> Shown {
        if let remote = NSClassFromString("NSRemoteView"), find(in: view, { $0.isKind(of: remote) }) != nil { return .foreign }
        if slide(in: view) != nil || find(in: view, { $0 is WKWebView || $0 is NSScrollView }) != nil { return .document }
        return find(in: view) { $0 is NSProgressIndicator } != nil ? .loading : .icon
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let file else { return }
        self.file = nil
        showQuickLook(file)
    }

    override func layout() {
        super.layout()
        if bounds.width != measuredWidth { fitPage() }
        guard let pdf, let place = pending, pdf.bounds.height > 0 else { return }
        pending = nil
        pdf.layoutDocumentView()
        // The rewritten file may be shorter.
        if let page = pdf.document?.page(at: min(place.page, (pdf.document?.pageCount ?? 1) - 1)) { pdf.go(to: PDFDestination(page: page, at: place.point)) }
    }

    func stop() {
        check?.cancel()
        check = nil
        probe?.cancel()
        probe = nil
        loading = nil
        uncover()
        file = nil
        quickLook?.close()
        quickLook?.removeFromSuperview()
        quickLook = nil
        pdf?.document = nil
        pdf?.removeFromSuperview()
        pdf = nil
    }

    private func add(_ view: NSView) {
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    private func showPDF(_ document: PDFDocument) {
        let view = PDFView()
        view.autoScales = true
        view.backgroundColor = Theme.bg0
        view.delegate = self
        view.document = document
        add(view)
        pdf = view
        observeTheme(#selector(themeChanged))
    }

    @objc private func themeChanged() { pdf?.backgroundColor = Theme.bg0 }

    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        if DocumentPreview.opensLink(url) { NSWorkspace.shared.open(url) }
    }

    /// A link to a page of another file: not followed.
    func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) {}

    private func showQuickLook(_ url: URL) {
        guard let view = QLPreviewView(frame: bounds, style: .normal) else { return showNotice(L10n.editorDocumentUnshowable) }
        view.shouldCloseWithWindow = false  // `stop()` closes it, once
        // A document is black on white: in the dark look its text view (odt, rtf) turns grey under colours made for paper.
        view.appearance = NSAppearance(named: .aqua)
        add(view)
        view.previewItem = url as NSURL
        quickLook = view
        let cover = LoadingCover()
        add(cover)
        self.cover = cover
        check = Task { [weak self] in
            let start = ContinuousClock.now
            var delay = 0.1
            while true {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, let quickLook else { return }
                let waited = ContinuousClock.now - start
                if waited > .seconds(0.5) { cover.spin() }
                switch Self.next(Self.shown(in: quickLook), waited: waited, thumbnail: thumbnail) {
                case .wait: break
                case .askThumbnail:
                    if probe == nil {
                        // Aside: a slow one must not hold up the looking.
                        probe = Task { [weak self] in
                            let found = await DocumentPreview.hasThumbnail(url)
                            if !Task.isCancelled { self?.thumbnail = found }
                        }
                    }
                case .picture: uncover()
                case .appeared: appeared(); return
                case .fail: failed(); return
                case .stop: return
                }
                delay = min(delay * 1.5, 2)
            }
        }
    }

    enum Next { case wait, askThumbnail, picture, appeared, fail, stop }

    /// The icon alone may be a slow document, a damaged one, or (with a thumbnail) a picture that is all there is to show:
    /// two seconds for the picture, ten decide on damage, a minute ends the looking. The spinner is waited for as long as it turns.
    static func next(_ shown: Shown, waited: Duration, thumbnail: Bool?) -> Next {
        switch shown {
        case .document: return .appeared
        case .foreign: return .fail
        case .loading: return .wait
        case .icon:
            if waited < .seconds(2) { return .wait }
            guard let thumbnail else { return waited < .seconds(60) ? .askThumbnail : .fail }
            if !thumbnail { return waited < .seconds(10) ? .wait : .fail }
            return waited < .seconds(60) ? .picture : .stop
        }
    }

    /// The keys go to the document now, unless the user is elsewhere.
    private func appeared() {
        uncover()
        loading = web?.observe(\.isLoading, options: .initial) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.pageLoaded() } }
        }
        if window?.firstResponder === self { window?.makeFirstResponder(keyView) }
    }

    private func uncover() {
        cover?.removeFromSuperview()
        cover = nil
    }

    /// The web view is there before its page. A workbook is a page of tabs around the sheet's frame: the keys go to the
    /// sheet, also after another one is chosen.
    private func pageLoaded() {
        guard let web, !web.isLoading, web.url != nil else { return }
        web.evaluateJavaScript("""
            (() => {
              const sheet = document.querySelector('iframe');
              if (!sheet || sheet.dataset.focused) return;
              sheet.dataset.focused = '1';
              sheet.addEventListener('load', () => sheet.focus());
              sheet.focus();
            })()
            """, in: nil, in: .defaultClient)
        fitPage()
    }

    /// A page wider than the pane shrinks to it, to a half at most; from there, and in a workbook, it scrolls sideways.
    private func fitPage() {
        guard cover == nil, let web, !web.isLoading, web.url != nil, bounds.width > 0,
              UTType(filenameExtension: (realPath(path) as NSString).pathExtension)?.conforms(to: .spreadsheet) != true else { return }
        measuredWidth = bounds.width
        if let pageWidth { web.pageZoom = Self.zoom(page: pageWidth, pane: bounds.width); return }
        web.evaluateJavaScript("[document.documentElement.scrollWidth, document.documentElement.clientWidth]", in: nil, in: .defaultClient) { [weak self] result in
            guard let self, let widths = (try? result.get()) as? [Double], widths.count == 2, widths[0] > widths[1], pageWidth == nil else { return }
            pageWidth = widths[0]
            fitPage()
        }
    }

    static func zoom(page: CGFloat, pane: CGFloat) -> CGFloat { min(1, max(0.5, pane / page)) }

    private func failed() {
        onFailed?()
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: self) == true
        stop()
        showNotice(L10n.editorDocumentUnshowable)
        if focused { window?.makeFirstResponder(self) }
    }

    private func showNotice(_ text: String) {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: realPath(path))[.size] as? NSNumber)?.int64Value ?? 0
        let view = NSHostingView(rootView: DocumentNotice(app: app, path: path, bytes: bytes, binary: text == L10n.editorBinary))
        view.sizingOptions = []
        add(view)
        notice = view
    }

    private static func find(in view: NSView, _ match: (NSView) -> Bool) -> NSView? {
        if match(view) { return view }
        for sub in view.subviews { if let found = find(in: sub, match) { return found } }
        return nil
    }
}

/// The theme's background, and a spinner once asked; takes the mouse, so nothing under it is clicked unseen.
final class LoadingCover: NSView {
    private let spinner = NSProgressIndicator()

    init() {
        super.init(frame: .zero)
        let backdrop = MediaBackdrop()
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.sizeToFit()
        addSubview(spinner)
    }

    override func layout() {
        super.layout()
        spinner.setFrameOrigin(NSPoint(x: (bounds.midX - spinner.frame.width / 2).rounded(), y: (bounds.midY - spinner.frame.height / 2).rounded()))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func spin() { spinner.startAnimation(nil) }
}

/// The wheel over slides: one slide per trackpad swipe, or per notch of a mouse wheel.
struct SlideWheel {
    private var sum: CGFloat = 0
    private var turned = false
    private var last: TimeInterval = -1

    /// 1: the next slide, -1: the previous one, 0: stay.
    mutating func step(delta: CGFloat, precise: Bool, began: Bool, momentum: Bool, at time: TimeInterval) -> Int {
        guard !momentum else { return 0 }
        guard precise else {
            // One notch may come as several events.
            guard delta != 0, time - last > 0.15 else { return 0 }
            last = time
            return delta < 0 ? 1 : -1
        }
        if began { sum = 0; turned = false }
        sum += delta
        guard !turned, abs(sum) > 30 else { return 0 }
        turned = true
        return sum < 0 ? 1 : -1
    }
}

/// The file's icon, name and size, why it isn't shown, and «Открыть в Finder».
private struct DocumentNotice: View {
    let app: AppState
    let path: String
    let bytes: Int64
    let binary: Bool

    var body: some View {
        let _ = app.language
        let name = (path as NSString).lastPathComponent
        VStack(spacing: Theme.Space.s3) {
            HStack(spacing: Theme.Space.iconGap) {
                FileIconView(name: name)
                Text(verbatim: name)
                    .font(Theme.Typography.body.font(.semibold))
                    .foregroundStyle(Theme.ui.text0)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                    .font(Theme.Typography.caption.font())
                    .foregroundStyle(Theme.ui.text3)
                    .monospacedDigit()
                    .fixedSize()
            }
            Text(verbatim: binary ? L10n.editorBinary : L10n.editorDocumentUnshowable)
                .font(Theme.Typography.body.font())
                .foregroundStyle(Theme.ui.text2)
                .multilineTextAlignment(.center)
            Button(L10n.revealInFinder) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                .buttonStyle(.hangar())
        }
        .padding(Theme.Space.s4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
