import Foundation
import UniformTypeIdentifiers
import WebKit
import Workspace

/// Scheme of the chat's HTML files in a browser pane (HD-176): `hangar-page://<token>/<path in the chat's folder>`.
/// Not file://: there WebKit runs any file of the disk as a script (`.env` included) and follows links out of the folder.
let pageScheme = "hangar-page"

func pageURL(token: String, path: String) -> URL? {
    var c = URLComponents()
    c.scheme = pageScheme
    c.host = token
    c.path = "/" + path
    return c.url
}

/// The path in the chat's folder a page address names; nil for another scheme, another pane's token or `..`.
func pageFilePath(_ url: URL, token: String) -> String? {
    guard url.scheme == pageScheme, url.host == token else { return nil }
    let parts = url.path.split(separator: "/", omittingEmptySubsequences: true)
    guard !parts.isEmpty, !parts.contains(where: { $0 == ".." || $0 == "." || $0.contains("\0") }) else { return nil }
    return parts.joined(separator: "/")
}

/// What a page may load, by the real file's extension: pages, scripts, styles, images, media, fonts. Everything else is refused —
/// a `.env` or JSON file run as a script would hand its values to the page.
func pageMIME(_ path: String) -> String? {
    let ext = (path as NSString).pathExtension.lowercased()
    switch ext {
    case "html", "htm": return "text/html"
    case "xhtml": return "application/xhtml+xml"
    case "css": return "text/css"
    case "js", "mjs", "cjs": return "text/javascript"
    case "ts", "mts", "cts", "tsx": return nil  // TypeScript; macOS says MPEG
    case "woff", "woff2", "ttf", "otf": return "font/" + ext
    case "webm": return "video/webm"  // unknown to macOS
    case "weba": return "audio/webm"
    default:
        guard let type = UTType(filenameExtension: ext), type.conforms(to: .image) || type.conforms(to: .audiovisualContent) else { return nil }
        return type.preferredMIMEType
    }
}

/// On every answer. `sandbox` without `allow-same-origin` gives each page an origin of its own: no fetch, XHR, frame, canvas or
/// module import reads another file. `nosniff`: only a script file runs as a script.
let pageHeaders = [
    "Content-Security-Policy": "sandbox allow-scripts allow-forms allow-modals allow-popups allow-popups-to-escape-sandbox",
    "X-Content-Type-Options": "nosniff", "Cache-Control": "no-store", "Accept-Ranges": "bytes",
]

/// A regular file opened inside `root`; the check is on the open file itself, so a link swapped meanwhile changes nothing.
func openPageFile(_ path: String, root: String) -> (file: FileHandle, mime: String, size: Int)? {
    func real(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(fd, F_GETPATH, &buffer) == 0 ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : nil
    }
    let dir = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard dir >= 0 else { return nil }
    defer { close(dir) }
    let fd = open(root + "/" + path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)  // a FIFO must not block
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, let base = real(dir), let actual = real(fd),
          actual.hasPrefix(base == "/" ? base : base + "/"), let mime = pageMIME(actual) else { return nil }
    return (file, mime, Int(st.st_size))
}

/// `Range: bytes=a-b` of a `size`-byte file (media asks for parts); nil — the whole file.
func byteRange(_ header: String?, size: Int) -> Range<Int>? {
    guard let m = header?.wholeMatch(of: /bytes=(\d{1,18})-(\d{0,18})/), let from = Int(m.1), from < size else { return nil }
    let to = min(Int(m.2) ?? size - 1, size - 1)
    return to >= from ? from..<(to + 1) : nil
}

/// Text without a charset would be read as Latin-1: valid UTF-8 (its first bytes) is said to be that.
func pageContentType(_ mime: String, head: Data) -> String {
    guard mime.hasPrefix("text/") || mime.hasSuffix("+xml") else { return mime }
    let utf8 = (0...3).contains { String(data: head.dropLast($0), encoding: .utf8) != nil }  // the cut may split a character
    return utf8 ? mime + "; charset=utf-8" : mime
}

/// Serves one pane's files, read off the main thread in parts; only to a page of the pane that is itself such a file.
@MainActor final class PageFiles: NSObject, WKURLSchemeHandler {
    let token = UUID().uuidString.lowercased()
    /// The chat's folder, or the file's own (`PageScope`); nil for a pane opened on a server.
    var root: String?
    /// The one file served when `root` is too broad to be the page's.
    var only: String?
    private var live: Set<ObjectIdentifier> = []
    private static let chunk = 1 << 20

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let request = task.request
        guard let url = request.url, let root, let path = pageFilePath(url, token: token), request.mainDocumentURL?.scheme == pageScheme,
              only == nil || path == only else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        let id = ObjectIdentifier(task), range = request.value(forHTTPHeaderField: "Range")
        live.insert(id)
        Task {
            defer { live.remove(id) }
            guard let (file, mime, size) = await Task.detached(operation: { openPageFile(path, root: root) }).value else {
                if live.contains(id) { task.didFailWithError(URLError(.fileDoesNotExist)) }
                return
            }
            let part = byteRange(range, size: size), wanted = part ?? 0..<size
            var at = wanted.lowerBound, answered = false
            repeat {
                let offset = UInt64(at), count = min(Self.chunk, wanted.upperBound - at)
                let data = await Task.detached { () -> Data? in
                    guard (try? file.seek(toOffset: offset)) != nil else { return nil }
                    return count == 0 ? Data() : try? file.read(upToCount: count) ?? Data()
                }.value
                guard live.contains(id) else { return }  // stopped: the task must not be touched
                guard let data, !data.isEmpty || count == 0 else { return task.didFailWithError(URLError(.cannotOpenFile)) }  // cut meanwhile
                if !answered {
                    answered = true
                    var headers = pageHeaders
                    headers["Content-Type"] = pageContentType(mime, head: data)
                    headers["Content-Length"] = String(wanted.count)
                    if let part { headers["Content-Range"] = "bytes \(part.lowerBound)-\(part.upperBound - 1)/\(size)" }
                    guard let response = HTTPURLResponse(url: url, statusCode: part == nil ? 200 : 206, httpVersion: "HTTP/1.1", headerFields: headers) else {
                        return task.didFailWithError(URLError(.badServerResponse))
                    }
                    task.didReceive(response)
                }
                task.didReceive(data)
                at += data.count
            } while at < wanted.upperBound
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { live.remove(ObjectIdentifier(task)) }
}

// MARK: Navigation

/// Where a page's navigation goes (HD-176).
enum PageNavigation: Equatable {
    case allow
    /// Cancelled and loaded in the pane: a new-window link, or 0.0.0.0 as localhost.
    case load(URL)
    /// A link to a file of the chat that is not a page: its own file tab, on a real click only.
    case file(String)
    /// Not a local address: the default browser, on a real click only.
    case external(URL)
    case block
}

/// `from`: the page shown now (nil — nothing yet); `own`: Hangar's own load, Back or Reload; `newWindow`: `target=_blank`, `window.open`.
func pageNavigation(to url: URL, from: URL?, mainFrame: Bool, newWindow: Bool = false, own: Bool = false, token: String, root: String?,
                    only: String? = nil) -> PageNavigation {
    let scheme = url.scheme?.lowercased() ?? ""
    guard mainFrame || newWindow else {
        // Frames may show the web, as in any browser; never file://, `hangar://` or another app's scheme.
        if scheme == pageScheme { return url.host == token && from?.scheme == pageScheme ? .allow : .block }
        return ["http", "https", "about", "data", "blob"].contains(scheme) ? .allow : .block
    }
    let fromFile = from?.scheme == pageScheme
    switch scheme {
    case "http", "https":
        guard let local = LocalPage.serverURL(url) else { return .external(url) }
        return local == url && !newWindow ? .allow : .load(local)
    case pageScheme, "file":
        guard own || fromFile, let root else { return .block }  // a server's page never reaches the files
        let path = scheme == "file" ? pagePath(url.path, in: root) : pageFilePath(url, token: token)
        guard let path, only == nil || path == only else { return .block }
        guard LocalPage.isHTML(path) else { return .file(path) }
        if scheme == pageScheme { return newWindow ? .load(url) : .allow }
        return pageURL(token: token, path: path).map { .load($0) } ?? .block
    default: return .block
    }
}
