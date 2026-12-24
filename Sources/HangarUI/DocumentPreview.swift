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
    /// macOS and stay out; other composite types (web archive, epub, PostScript) fall at `hasDocumentContent`.
    static func isDocumentType(_ path: String) -> Bool {
        guard let type = UTType(filenameExtension: (path as NSString).pathExtension) else { return false }
        if type.conforms(to: .rtf) { return true }
        return type.conforms(to: .compositeContent) && type.conforms(to: .data)
            && !type.conforms(to: .executable) && !type.conforms(to: .archive)
    }

    /// The bytes are a whole document of a known format, whatever the name says: a script, a program or a plain archive
    /// named `.docx` isn't, nor is a file cut short. Off the main thread.
    static func hasDocumentContent(_ path: String) -> Bool {
        guard let head = try? EditorIO.header(path) else { return false }
        if [Data("%PDF-".utf8), Data("{\\rtf".utf8), Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])].contains(where: head.starts) { return true }
        guard let zip = ZipDirectory(path: path) else { return false }
        func has(_ folder: String) -> Bool { zip.entries.contains { $0.name.hasPrefix(folder) } }
        return zip.contains("[content_types].xml") && (has("word/") || has("xl/") || has("ppt/"))
            || zip.contains("meta-inf/manifest.xml") && zip.contains("content.xml")
            || zip.contains("index/document.iwa") || zip.contains("index.zip")
    }

    /// An office file with macros, also under a macro-free name (`.xlsx`): VBA or Excel 4 macro sheets.
    static func hasMacros(_ path: String) -> Bool {
        ZipDirectory(path: path)?.entries.contains { $0.name.hasSuffix("vbaproject.bin") || $0.name.contains("xl/macrosheets/") } == true
    }

    /// What «Открыть в приложении» opens: the file behind any symlink, when both its name and its bytes are a document's,
    /// no macros
    /// (an old .doc / .xls / .ppt can't be told: its app guards them), and its type's default app. The app is found by the type, never by the file: a file can carry its own «open with»,
    /// and one swapped after this check still reaches a document app. nil → only Finder. Off the main thread.
    static func openTarget(_ path: String) -> (file: URL, app: URL)? {
        let real = realPath(path)
        guard isDocumentType(real), hasDocumentContent(real), !hasMacros(real), let type = UTType(filenameExtension: (real as NSString).pathExtension),
              let app = NSWorkspace.shared.urlForApplication(toOpen: type) else { return nil }
        return (URL(fileURLWithPath: real), app)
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
            guard isDocumentType(real), hasDocumentContent(real) else { return nil }
            return Loaded(content: content(real), openable: openTarget(path) != nil)
        }.value
    }

    private static func content(_ path: String) -> Content {
        let url = URL(fileURLWithPath: path)
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true else { return .quickLook(url) }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxPDFBytes, let data = try? Data(contentsOf: url), let document = PDFDocument(data: data),
              !document.isLocked, document.pageCount > 0 else { return .unshowable }
        return .pdf(document)
    }

    /// Quick Look has no error callback; a file it can't read has no thumbnail either (one it can read may have none, too).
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
    var keyView: NSView { pdf ?? quickLook.flatMap { Self.find(in: $0) { $0 is WKWebView } } ?? self }
    override var acceptsFirstResponder: Bool { true }

    var place: Place? {
        guard let pdf, let document = pdf.document, let at = pdf.currentDestination, let page = at.page else { return pending }
        return pending ?? Place(page: document.index(for: page), point: at.point)
    }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(keyView) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard let event = NSApp?.currentEvent else { return hit }
        // The document's own views take the click and tell nobody.
        if event.type == .leftMouseDown { DispatchQueue.main.async { [weak self] in self?.onFocus?() } }
        guard let quickLook, hit.isDescendant(of: quickLook) else { return hit }
        return Self.reachesQuickLook(hit, event: event.type, control: event.modifierFlags.contains(.control)) ? hit : self
    }

    /// Quick Look opens only web links of office files, but its text view (odt, rtf) follows a link of any scheme: clicks
    /// don't get there (its text can't be selected anyway). Nor is there a context menu with «Open Link».
    static func reachesQuickLook(_ hit: NSView, event: NSEvent.EventType, control: Bool) -> Bool {
        switch event {
        case .rightMouseDown, .rightMouseUp: return false
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            var view: NSView? = hit
            while let v = view {
                if v is NSTextView { return false }
                view = v.superview
            }
            return !control
        default: return true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let file else { return }
        self.file = nil
        showQuickLook(file)
    }

    override func layout() {
        super.layout()
        guard let pdf, let place = pending, pdf.bounds.height > 0 else { return }
        pending = nil
        pdf.layoutDocumentView()
        // The rewritten file may be shorter.
        if let page = pdf.document?.page(at: min(place.page, (pdf.document?.pageCount ?? 1) - 1)) { pdf.go(to: PDFDestination(page: page, at: place.point)) }
    }

    func stop() {
        check?.cancel()
        check = nil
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
        add(view)
        view.previewItem = url as NSURL
        quickLook = view
        check = Task { [weak self] in
            guard await !DocumentPreview.hasThumbnail(url) else { return }
            // Maybe unreadable: Quick Look then stays at the type's bare icon. Still loading → its spinner; look again later.
            for delay in [1, 2, 4, 8, 16] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let quickLook = self?.quickLook else { return }
                if Self.find(in: quickLook, { $0 is WKWebView || $0 is NSScrollView }) != nil { return }
                if Self.find(in: quickLook, { $0 is NSProgressIndicator }) == nil { break }
            }
            self?.failed()
        }
    }

    private func failed() {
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
