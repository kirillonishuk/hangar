import AppKit
import Foundation
import PDFKit
import Testing
import TestSupport
@testable import HangarUI
import WebKit
import Workspace

/// Documents in the editor tab (HD-177): which files, what «Открыть в приложении» may open, released with the tab.
@MainActor @Suite final class DocumentPreviewTests {
    private var windows: [NSWindow] = []

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hg документы \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func document(_ type: NSAttributedString.DocumentType) throws -> Data {
        let text = NSAttributedString(string: "Тайм-коды\n" + String(repeating: "00:00 строка\n", count: 50))
        return try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: type])
    }

    private func pdf(pages: Int = 4, password: String? = nil) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        let consumer = try #require(CGDataConsumer(data: data))
        let info = password.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0 + "o"] as CFDictionary }
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, info))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 10, y: 10, width: 50, height: 50))
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    /// A zip with these files, uncompressed (`method` only marks them otherwise).
    private func zip(_ files: [(name: String, data: Data)], method: UInt16 = 0) -> Data {
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var out = Data(), list = Data()
        for (name, data) in files {
            let n = Data(name.utf8), offset = UInt32(out.count)
            let info = le(method) + Data(count: 8) + le(UInt32(data.count)) + le(UInt32(data.count)) + le(UInt16(n.count)) + le(UInt16(0))
            out += Data("PK\u{3}\u{4}".utf8) + Data(count: 4) + info + n + data
            list += Data("PK\u{1}\u{2}".utf8) + Data(count: 6) + info + Data(count: 10) + le(offset) + n
        }
        let start = UInt32(out.count)
        return out + list + Data("PK\u{5}\u{6}".utf8) + Data(count: 4) + le(UInt16(files.count)) + le(UInt16(files.count))
            + le(UInt32(list.count)) + le(start) + le(UInt16(0))
    }

    private func zip(_ names: [String]) -> Data { zip(names.map { ($0, Data()) }) }

    /// An editor pane with `file` open, in a window that is never shown (Quick Look needs one).
    private func open(_ file: URL, in dir: URL) throws -> (pane: EditorPane, app: AppState, host: EditorHost) {
        var s = WorkspaceState()
        let t = s.addTask(projectId: s.addProject(name: "app", path: dir.path), name: "a")
        let tab = s.addTab(taskId: t, kind: .editor, openFile: file.path)
        let leaf = try #require(s.tasks[0].tabs.first { $0.id == tab }?.root.leaves.first?.id)
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("c.toml"))
        let host = EditorHost(minimap: false, appearance: EditorAppearance(app.config))
        let pane = EditorPane(leafId: leaf, app: app, host: host)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        windows.append(window)
        pane.setVisible(true)
        pane.load()
        return (pane, app, host)
    }

    @Test func typeDecision() {
        for name in ["a.docx", "a.DOC", "a.xlsx", "a.xls", "a.pptx", "a.ppt", "a.pps", "a.pot", "a.dot", "a.rtf", "a.odt", "a.pages", "a.numbers", "a.key", "Тайм - коды.pdf"] {
            #expect(DocumentPreview.isDocumentType("/r/" + name), "\(name)")
        }
        for name in ["a.app", "a.command", "a.terminal", "a.webloc", "a.url", "a.fileloc", "a.shortcut", "a.workflow", "a.sh", "a.py", "a.scpt",
                     "a.jar", "a.zip", "a.dmg", "a.pkg", "a.docm", "a.xlsm", "a.xlsb", "a.pptm", "a.rtfd", "a.html", "a.svg", "a.png", "a.mp4", "a.dylib", "docx", "a"] {
            #expect(!DocumentPreview.isDocumentType("/r/" + name), "\(name)")
        }
    }

    @Test func contentDecision() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        func check(_ ext: String, _ data: Data) throws -> DocumentPreview.Bytes? {
            let file = dir.appendingPathComponent("f." + ext)
            try data.write(to: file)
            return DocumentPreview.bytes(file.path)
        }
        let docx = try document(.officeOpenXML), doc = try document(.docFormat), rtf = try document(.rtf), pdf = try pdf()
        let xlsx = zip(["[Content_Types].xml", "xl/workbook.xml"])
        for (ext, data) in [("docx", docx), ("odt", try document(.openDocument)), ("doc", doc), ("dot", doc), ("xls", doc), ("ppt", doc), ("pps", doc), ("pot", doc), ("rtf", rtf), ("pdf", pdf),
                            ("xlsx", xlsx), ("pptx", zip(["[Content_Types].xml", "ppt/presentation.xml"])), ("pages", zip(["Index/Document.iwa"]))] {
            #expect(try check(ext, data) == .document, "\(ext)")
        }
        // Mac Excel names the root storage "R", not "Root Entry".
        var macExcel = doc
        let root = try #require(macExcel.range(of: Data("Root Entry".utf16.flatMap { [UInt8($0), 0] }))).lowerBound
        macExcel.replaceSubrange(root..<root + 20, with: [0, 0x52] + Data(count: 18))
        #expect(try check("xls", macExcel) == .document)
        // Another format's bytes, or a format's first line before an archive.
        let macros = zip(["[Content_Types].xml", "xl/workbook.xml", "xl/vbaProject.bin"])
        for (ext, data) in [("docx", pdf), ("docx", rtf), ("docx", doc), ("pages", pdf), ("pdf", doc), ("pdf", xlsx), ("rtf", pdf), ("doc", pdf), ("doc", rtf),
                            ("xlsx", Data("%PDF-1.4\n".utf8) + macros), ("xlsx", Data("{\\rtf1}".utf8) + macros), ("xls", Data("%PDF-1.4\n".utf8) + macros),
                            ("docx", Data("#!/bin/sh\n".utf8) + docx)] {
            #expect(try check(ext, data) == nil, "\(ext) \(data.prefix(8) as NSData)")
        }
        let machO = Data([0xCF, 0xFA, 0xED, 0xFE]) + Data(count: 100), ole = Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
        for data in [Data(), ole, ole + Data(repeating: 0x41, count: 9000), doc.prefix(512), doc.prefix(512) + Data(count: 40_000), docx.prefix(docx.count / 2), zip(["a.txt"]), zip(["META-INF/MANIFEST.MF", "Main.class"]), machO,
                     Data("#!/bin/sh\n%PDF-1.4".utf8), Data("%!PS".utf8), Data("bplist00".utf8)] {
            for ext in ["docx", "doc", "pdf", "rtf"] { #expect(try check(ext, Data(data)) == nil) }
        }
    }

    /// «Открыть в приложении»: the document behind a symlink, by its type's app; anything else named or linked as one — never.
    @Test func openTargetNeverLaunches() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Отчёт за май.pdf")
        try pdf().write(to: file)
        let target = try #require(DocumentPreview.openTarget(file.path))
        #expect(target.file.path == realPath(file.path))
        #expect(target.app == NSWorkspace.shared.urlForApplication(toOpen: .pdf))
        // The file's own «open with» isn't asked.
        let terminal = "/System/Applications/Utilities/Terminal.app"
        let binding = try PropertyListSerialization.data(fromPropertyList: ["version": 0, "path": terminal, "bundleidentifier": "com.apple.Terminal"], format: .binary, options: 0)
        #expect(binding.withUnsafeBytes { setxattr(file.path, "com.apple.LaunchServices.OpenWith", $0.baseAddress, $0.count, 0, 0) } == 0)
        #expect(DocumentPreview.openTarget(file.path)?.app == target.app)

        func write(_ name: String, _ data: Data) throws -> String {
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            return url.path
        }
        func link(_ name: String, to path: String) throws -> String {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: path)
            return url.path
        }
        let script = try write("run.command", Data("#!/bin/sh\necho hi\n".utf8))
        #expect(try DocumentPreview.openTarget(link("report.pdf", to: file.path))?.file.path == realPath(file.path))
        let app = dir.appendingPathComponent("Evil.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let bad = [script, app.path,
                   try write("a.docx", Data("#!/bin/sh\necho hi\n".utf8)),
                   try write("b.docx", zip(["a.txt"])),
                   try write("c.pdf", Data([0xCF, 0xFA, 0xED, 0xFE]) + Data(count: 64)),
                   try write("d.command", pdf()), try write("e.terminal", pdf()), try write("f", pdf()), try write("g.pdf.app", pdf()),
                   try write("h.docm", zip(["[Content_Types].xml", "word/document.xml"])),
                   try link("i.pdf", to: script), try link("j.docx", to: app.path), try link("k.pdf", to: "/usr/bin/true"),
                   try link("l.pdf", to: dir.appendingPathComponent("gone.pdf").path), dir.appendingPathComponent("gone.docx").path]
        for path in bad { #expect(DocumentPreview.openTarget(path) == nil, "\(path)") }
        let fifo = dir.appendingPathComponent("m.pdf").path
        try #require(mkfifo(fifo, 0o600) == 0)
        #expect(DocumentPreview.openTarget(fifo) == nil)
    }

    /// A macro file under a macro-free name is shown, but never handed to its app.
    @Test func macrosAreNotOpened() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.docx")
        let plain = ["[Content_Types].xml", "word/document.xml"]
        try zip(plain).write(to: file)
        #expect(DocumentPreview.bytes(file.path) == .document && DocumentPreview.openTarget(file.path) != nil)
        for part in ["word/vbaProject.bin", "xl/VBAPROJECT.BIN", "xl/macrosheets/sheet1.xml", "XL/MacroSheets/s.xml", "xl\\macrosheets\\s.xml"] {
            try zip([part] + plain).write(to: file)
            #expect(DocumentPreview.bytes(file.path) == .macros, "\(part)")
            #expect(DocumentPreview.openTarget(file.path) == nil, "\(part)")
        }
        for start in ["%PDF-1.4\n", "{\\rtf1}"] {
            let workbook = dir.appendingPathComponent("report.xlsx")
            try (Data(start.utf8) + zip(["[Content_Types].xml", "xl/workbook.xml", "xl/vbaProject.bin"])).write(to: workbook)
            #expect(DocumentPreview.openTarget(workbook.path) == nil)
        }
        // A list that can't be read whole can't vouch for what's in it.
        try (zip([plain[0], "word/vbaProject.bin"]) + Data([0])).write(to: file)
        #expect(DocumentPreview.openTarget(file.path) == nil)
    }

    /// 16 MB of tiny entries with one declared: refused at the second.
    @Test func zipListLongerThanDeclared() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.docx")
        func le(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        let entry = Data("PK\u{1}\u{2}".utf8) + Data(count: 42)
        func write(_ entries: Int) throws {
            var list = Data(capacity: entries * entry.count)
            for _ in 0..<entries { list += entry }
            try (list + Data("PK\u{5}\u{6}".utf8) + Data([0, 0, 0, 0, 1, 0, 1, 0]) + le(list.count) + le(0) + Data(count: 2)).write(to: file)
        }
        try write(1)
        #expect(ZipDirectory(path: file.path)?.entries.count == 1)
        for count in [2, (16 << 20) / 46] {
            try write(count)
            #expect(ZipDirectory(path: file.path) == nil, "\(count)")
        }
    }

    @Test func linkDecision() throws {
        for link in ["https://example.com/a", "HTTP://example.com", "mailto:a@example.com"] {
            #expect(DocumentPreview.opensLink(try #require(URL(string: link))), "\(link)")
        }
        for link in ["file:///tmp/x.command", "shortcuts://run-shortcut?name=x", "smb://h/x", "ssh://h", "x-apple.systempreferences:x", "javascript:1", "x.command"] {
            #expect(!DocumentPreview.opensLink(try #require(URL(string: link))), "\(link)")
        }
    }

    /// Clicks stay off Quick Look's text view (it follows links of any scheme); a web view gets them, its scroller too.
    @Test func quickLookClicks() {
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView!, web = WKWebView(), inWeb = NSView(), scroller = NSScroller(), unknown = NSView()
        web.addSubview(inWeb)
        scroll.addSubview(scroller)
        #expect(!DocumentPreviewView.reachesQuickLook(text, event: .leftMouseDown, control: false))
        #expect(!DocumentPreviewView.reachesQuickLook(text, event: .leftMouseUp, control: false))
        #expect(DocumentPreviewView.reachesQuickLook(text, event: .scrollWheel, control: false))
        #expect(DocumentPreviewView.reachesQuickLook(scroller, event: .leftMouseDown, control: false))
        #expect(DocumentPreviewView.reachesQuickLook(inWeb, event: .leftMouseDown, control: false))
        #expect(!DocumentPreviewView.reachesQuickLook(unknown, event: .leftMouseDown, control: false))
        #expect(!DocumentPreviewView.reachesQuickLook(unknown, event: .leftMouseUp, control: false))
        #expect(DocumentPreviewView.reachesQuickLook(unknown, event: .scrollWheel, control: false))
        #expect(DocumentPreviewView.reachesQuickLook(web, event: .leftMouseDown, control: false))
        #expect(!DocumentPreviewView.reachesQuickLook(web, event: .leftMouseDown, control: true))
        #expect(!DocumentPreviewView.reachesQuickLook(web, event: .rightMouseDown, control: false))
    }

    @Test func officeFileByQuickLook() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Тайм - коды.docx")
        try document(.officeOpenXML).write(to: file)
        let (pane, app, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        try #require(await waitUntil { pane.document != nil })
        let view = try #require(pane.document?.view)
        #expect(view.quickLook != nil)
        #expect(view.quickLook?.previewItem?.previewItemURL?.path == realPath(file.path))
        #expect(app.editorImage.contains(pane.leafId) && app.editorOpenable.contains(pane.leafId))
        let released = { [weak quickLook = view.quickLook] in quickLook == nil }
        pane.setVisible(false)
        #expect(await waitUntil(released))
        #expect(pane.document == nil && view.quickLook == nil && view.superview == nil)
        #expect(app.editorOpenable.contains(pane.leafId))  // the header doesn't change under a hidden tab
        pane.setVisible(true)
        #expect(await waitUntil { pane.document?.view.quickLook != nil })
        pane.tearDown()
        #expect(pane.document == nil && !app.editorImage.contains(pane.leafId) && !app.editorOpenable.contains(pane.leafId))
    }

    /// iWork's own PDF preview is shown by PDFKit, never by Quick Look's other process; one that can't be read → the notice.
    @Test func iWorkPreviewStaysInTheApp() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for ext in ["pages", "numbers", "key"] {
            let file = dir.appendingPathComponent("Смета.\(ext)")
            let files = [("Index/Document.iwa", Data([1])), ("QuickLook/Preview.pdf", try pdf(pages: 3))]
            try zip(files).write(to: file)
            let (pane, _, host) = try open(file, in: dir)
            defer { pane.tearDown(); host.tearDown() }
            try #require(await waitUntil { pane.document != nil })
            #expect(pane.document?.view.pdf?.document?.pageCount == 3 && pane.document?.view.quickLook == nil)
            try zip(files, method: 8).write(to: file)
            #expect(await waitUntil { pane.document?.view.notice != nil })
        }
    }

    /// Whatever Quick Look hosts from another process is taken down.
    @Test func shownByQuickLook() throws {
        let view = NSView()
        #expect(DocumentPreviewView.shown(in: view) == .icon)
        view.addSubview(NSProgressIndicator())
        #expect(DocumentPreviewView.shown(in: view) == .loading)
        view.addSubview(NSScrollView())
        #expect(DocumentPreviewView.shown(in: view) == .document)
        let remote = try #require(NSClassFromString("NSRemoteView") as? NSView.Type)
        view.addSubview(remote.init(frame: .zero))
        #expect(DocumentPreviewView.shown(in: view) == .foreign)
    }

    /// An icon isn't the end: a late document still gets the keys, a late foreign view is still taken down.
    @Test func quickLookIsWatchedPastTheIcon() {
        func next(_ shown: DocumentPreviewView.Shown, _ seconds: Double, _ thumbnail: Bool? = nil) -> DocumentPreviewView.Next {
            DocumentPreviewView.next(shown, waited: .seconds(seconds), thumbnail: thumbnail)
        }
        for seconds in [0.1, 1.6] { #expect(next(.icon, seconds) == .wait) }  // slow, not damaged
        #expect(next(.icon, 3) == .askThumbnail && next(.icon, 61) == .fail)
        #expect(next(.icon, 9, false) == .wait && next(.icon, 11, false) == .fail)
        #expect(next(.icon, 3, true) == .picture && next(.icon, 61, true) == .stop)
        for seconds in [0.1, 1.6, 30, 90] {
            #expect(next(.document, seconds, true) == .appeared && next(.document, seconds, false) == .appeared)
            #expect(next(.foreign, seconds, true) == .fail)
            #expect(next(.loading, seconds, false) == .wait)
        }
    }

    @Test func wheelTurnsSlides() {
        var swipe = SlideWheel()
        #expect(swipe.step(delta: -10, precise: true, began: true, momentum: false, at: 0) == 0)
        #expect(swipe.step(delta: -30, precise: true, began: false, momentum: false, at: 0.1) == 1)
        #expect(swipe.step(delta: -200, precise: true, began: false, momentum: false, at: 0.2) == 0)  // the same swipe
        #expect(swipe.step(delta: -200, precise: true, began: false, momentum: true, at: 0.3) == 0)
        #expect(swipe.step(delta: 40, precise: true, began: true, momentum: false, at: 1) == -1)
        var notches = SlideWheel()
        #expect(notches.step(delta: -1, precise: false, began: false, momentum: false, at: 5) == 1)
        #expect(notches.step(delta: -3, precise: false, began: false, momentum: false, at: 5.05) == 0)
        #expect(notches.step(delta: 1, precise: false, began: false, momentum: false, at: 6) == -1)
    }

    @Test func pageFitsTheNarrowPane() {
        #expect(DocumentPreviewView.zoom(page: 600, pane: 900) == 1)
        #expect(DocumentPreviewView.zoom(page: 600, pane: 450) == 0.75)
        #expect(DocumentPreviewView.zoom(page: 6000, pane: 450) == 0.5)  // scrolls sideways
    }

    /// The scrolling keys work in Quick Look's text view (odt), which doesn't take them itself.
    @Test func textScrollsByKeys() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.odt")
        try document(.openDocument).write(to: file)
        let (pane, _, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        func scroll(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scroll).first }
        try #require(await waitUntil { pane.document?.view.quickLook.flatMap(scroll)?.documentView.map { $0.frame.height > 600 } == true })
        let view = try #require(pane.document?.view), clip = try #require(view.quickLook.flatMap(scroll)?.contentView)
        #expect(view.keyView === view)
        func press(_ code: UInt16) throws -> CGFloat {
            view.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                             context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)))
            return clip.bounds.origin.y
        }
        let top = clip.bounds.origin.y, line = try press(125)
        #expect(line > top)
        let page = try press(121)
        #expect(page > line)
        #expect(try press(116) < page)
        #expect(try press(119) > page || page == clip.bounds.origin.y)
        #expect(try press(115) <= top)
    }

    /// PDF: released when hidden or closed; a rewrite and a return keep the place.
    @Test func pdfKeepsItsPlace() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.pdf")
        try pdf().write(to: file)
        let (pane, _, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        try #require(await waitUntil { pane.document?.view.pdf != nil })
        let first = try #require(pane.document?.view)
        weak var held: PDFDocument?
        do {
            let view = try #require(first.pdf), document = try #require(view.document), page = try #require(document.page(at: 2))
            held = document
            first.layoutSubtreeIfNeeded()
            view.go(to: PDFDestination(page: page, at: CGPoint(x: 0, y: 400)))
        }
        #expect(first.place?.page == 2)
        let rewritten = try pdf(pages: 6)
        try rewritten.prefix(20).write(to: file)  // in two steps: a notice in between
        try #require(await waitUntil { pane.document?.view.notice != nil })  // by the watcher
        try rewritten.write(to: file)
        try #require(await waitUntil { pane.document?.view.pdf != nil })
        #expect(first.pdf == nil)
        #expect(await waitUntil { held == nil })
        let second = try #require(pane.document?.view)
        second.layoutSubtreeIfNeeded()
        #expect(second.pdf?.document?.pageCount == 6 && second.place?.page == 2)
        pane.setVisible(false)
        #expect(pane.document == nil && second.pdf == nil)
        pane.setVisible(true)
        try #require(await waitUntil { pane.document != nil })
        #expect(pane.document?.view.place?.page == 2)
    }

    /// An all-ASCII PDF is no text file; one with a password says why nothing shows.
    @Test func asciiAndLockedPDF() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ascii = dir.appendingPathComponent("ascii.pdf")
        try Data("""
        %PDF-1.1
        1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj
        2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj
        3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>endobj
        trailer<</Root 1 0 R>>
        %%EOF
        """.utf8).write(to: ascii)
        let (pane, _, host) = try open(ascii, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        #expect(await waitUntil { pane.document?.view.pdf != nil })

        let locked = dir.appendingPathComponent("locked.pdf")
        try pdf(password: "x").write(to: locked)
        let (other, app, otherHost) = try open(locked, in: dir)
        defer { other.tearDown(); otherHost.tearDown() }
        #expect(await waitUntil { other.document?.view.notice != nil })
        #expect(app.editorOpenable.contains(other.leafId))  // its app asks for the password

        // A PDF by its first line only: damaged, and no app to offer.
        let damaged = dir.appendingPathComponent("damaged.pdf")
        try Data("%PDF-1.4\nnothing more".utf8).write(to: damaged)
        let (third, thirdApp, thirdHost) = try open(damaged, in: dir)
        defer { third.tearDown(); thirdHost.tearDown() }
        #expect(await waitUntil { third.document?.view.notice != nil })
        #expect(!thirdApp.editorOpenable.contains(third.leafId))
    }

    /// Damaged, a plain archive, a program: the centred notice, only «Открыть в Finder»; finished later → the document.
    @Test func otherBinariesShowTheNotice() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let docx = try document(.officeOpenXML)
        for (name, data) in [("cut.docx", docx.prefix(docx.count / 2)), ("a.zip", zip(["a.txt"])), ("tool", Data([0xCF, 0xFA, 0xED, 0xFE, 0, 0]))] {
            let file = dir.appendingPathComponent(name)
            try data.write(to: file)
            let (pane, app, host) = try open(file, in: dir)
            defer { pane.tearDown(); host.tearDown() }
            #expect(await waitUntil { pane.document?.view.notice != nil }, "\(name)")
            #expect(app.editorImage.contains(pane.leafId) && !app.editorOpenable.contains(pane.leafId), "\(name)")
            guard name == "cut.docx" else { continue }
            try docx.write(to: file)
            #expect(await waitUntil { pane.document?.view.quickLook != nil && app.editorOpenable.contains(pane.leafId) })
            try FileManager.default.removeItem(at: file)
            #expect(await waitUntil { pane.media != nil && pane.document == nil && !app.editorOpenable.contains(pane.leafId) })
            try docx.write(to: file)
            #expect(await waitUntil { pane.media == nil && pane.document?.view.quickLook != nil })
        }
    }

    /// An .rtf is text by its bytes and opens as a document; «Код» shows its source, «Просмотр» brings the document back.
    @Test func richTextOpensAsDocument() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.rtf")
        try Data("{\\rtf1\\ansi \\u1057 ? text}".utf8).write(to: file)
        let (pane, app, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        #expect(await waitUntil { pane.richText != nil })
        #expect(app.editorRendered.contains(pane.leafId) && !app.editorImage.contains(pane.leafId))
        #expect(pane.session.files[file.path]?.refused == false)  // the source is loaded under it

        // Monaco under it takes the focus on opening: the keys go back to the document.
        pane.window?.makeFirstResponder(pane.webView)
        pane.handle(.focus)
        #expect(pane.window?.firstResponder === pane.richText?.view)
        // The same message, late: the keyboard is elsewhere by now and stays there.
        let window = try #require(pane.window), terminal = NSTextView()
        pane.addSubview(terminal)
        window.makeFirstResponder(terminal)
        pane.handle(.focus)
        #expect(window.firstResponder === terminal)
        terminal.removeFromSuperview()

        app.perform { $0.richTextSource = true }
        pane.syncRendered()
        #expect(pane.richText == nil && !app.editorRendered.contains(pane.leafId) && !app.editorOpenable.contains(pane.leafId))
        app.perform { $0.richTextSource = false }
        pane.syncRendered()
        #expect(await waitUntil { pane.richText != nil })
        pane.setVisible(false)
        #expect(pane.richText == nil)

        // Not RTF inside: plain text to edit.
        let plain = dir.appendingPathComponent("b.rtf")
        try Data("just text".utf8).write(to: plain)
        let (other, _, otherHost) = try open(plain, in: dir)
        defer { other.tearDown(); otherHost.tearDown() }
        #expect(await waitUntil { other.session.files[plain.path]?.refused == false })
        try await Task.sleep(for: .milliseconds(300))
        #expect(other.richText == nil && other.document == nil)
    }

    /// An empty document isn't an empty text file to type in.
    @Test func emptyDocumentShowsTheNotice() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["a.docx", "a.pdf"] {
            let file = dir.appendingPathComponent(name)
            try Data().write(to: file)
            let (pane, app, host) = try open(file, in: dir)
            defer { pane.tearDown(); host.tearDown() }
            #expect(await waitUntil { pane.document?.view.notice != nil }, "\(name)")
            #expect(pane.session.files[file.path]?.refused == true && !app.editorOpenable.contains(pane.leafId), "\(name)")
        }
    }

    /// Names of text files too: empty, they open as text; an .rtf shows as a document once it has something in it.
    @Test func emptyTextUnderADocumentsName() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["a.key", "a.dot", "a.POT", "a.rtf"] {
            let file = dir.appendingPathComponent(name)
            try Data().write(to: file)
            let (pane, app, host) = try open(file, in: dir)
            defer { pane.tearDown(); host.tearDown() }
            #expect(await waitUntil { pane.session.files[file.path]?.refused == false }, "\(name)")
            #expect(pane.document == nil && pane.richText == nil && !app.editorImage.contains(pane.leafId), "\(name)")
            guard name == "a.rtf" else { continue }
            try Data("{\\rtf1\\ansi text}".utf8).write(to: file)
            #expect(await waitUntil { pane.richText != nil && pane.document == nil })
        }
    }

    /// Text over the editor's limit keeps the page's own notice; a binary rewritten as text opens as text.
    @Test func textIsNotBinary() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.dat")
        try Data([0, 1, 2]).write(to: file)
        let (pane, app, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        try #require(await waitUntil { pane.document?.view.notice != nil })
        try Data("text\n".utf8).write(to: file)
        #expect(await waitUntil { pane.document == nil && pane.session.files[file.path]?.refused == false })

        let large = dir.appendingPathComponent("large.txt")
        try Data(repeating: 0x61, count: pane.session.limits.refuse + 1).write(to: large)
        let (other, _, otherHost) = try open(large, in: dir)
        defer { other.tearDown(); otherHost.tearDown() }
        try #require(await waitUntil { other.session.files[large.path] != nil })
        for _ in 0..<5 { _ = await DocumentPreview.load(large.path) }
        #expect(other.document == nil && !app.editorImage.contains(other.leafId))
    }

    /// Closed while the document is still loading: nothing appears afterwards.
    @Test func closedWhileLoading() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.pdf")
        try pdf().write(to: file)
        let (pane, _, host) = try open(file, in: dir)
        defer { host.tearDown() }
        try #require(await waitUntil { pane.session.files[file.path] != nil })
        pane.tearDown()
        for _ in 0..<5 { _ = await DocumentPreview.load(file.path) }
        #expect(pane.document == nil)
    }
}
