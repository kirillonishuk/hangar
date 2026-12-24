import Foundation

/// The only pages Hangar shows itself (HD-176): HTML files of the chat's folder and servers on this Mac.
/// Everything else belongs to the default browser.
public enum LocalPage: Equatable, Sendable {
    /// An HTML file, absolute; the app still checks that it is inside the chat's folder.
    case file(String)
    case server(URL)

    /// Untrusted text (a terminal link, the argument of `open`): nil on any doubt.
    /// `cwd`: where a relative path starts; nil — only addresses and absolute paths count.
    public init?(_ text: String, cwd: String?) {
        guard !text.isEmpty, text.utf8.count <= 4096, !text.hasPrefix("-"),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        if let scheme = text.firstMatch(of: /^([A-Za-z][A-Za-z0-9+.\-]*):/)?.1.lowercased() {
            switch scheme {
            case "http", "https":
                guard let url = Self.typedServerURL(text) else { return nil }
                self = .server(url)
            case "file":
                // `#` and `?` in a file URL: the system's `open` decides what they mean.
                guard let c = URLComponents(string: text), c.host == nil || c.host == "" || c.host?.lowercased() == "localhost",
                      c.user == nil, c.port == nil, c.query == nil, c.fragment == nil, Self.isHTML(c.path), c.path.hasPrefix("/"),
                      !c.path.contains("\0") else { return nil }
                self = .file(URL(fileURLWithPath: c.path).standardized.path)
            default: return nil
            }
            return
        }
        guard Self.isHTML(text), let base = text.hasPrefix("/") ? "" : cwd.map({ $0 + "/" }) else { return nil }
        self = .file(URL(fileURLWithPath: base + text).standardized.path)
    }

    public static func isHTML(_ path: String) -> Bool {
        ["html", "htm", "xhtml"].contains((path as NSString).pathExtension.lowercased())
    }

    /// `localhost`, `*.localhost`, 127.0.0.0/8, `::1`; 0.0.0.0 counts too: dev servers print it for «this Mac».
    public static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h == "::1" || h == "0.0.0.0" { return true }
        // Only letters, digits, `-` and `.`: nothing two URL parsers could read differently.
        if h.hasSuffix(".localhost") { return h.wholeMatch(of: /([a-z0-9]([a-z0-9\-]*[a-z0-9])?\.)+localhost/) != nil }
        var v4 = in_addr()  // `inet_pton` takes only four full decimal parts
        return inet_pton(AF_INET, h, &v4) == 1 && UInt32(bigEndian: v4.s_addr) >> 24 == 127
    }

    /// The address to load for `url` when it is a server on this Mac (0.0.0.0, which WebKit refuses, becomes localhost); else nil.
    public static func serverURL(_ url: URL) -> URL? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), var c = URLComponents(url: url, resolvingAgainstBaseURL: true),
              c.user == nil, c.password == nil, let host = c.host, isLocalHost(host) else { return nil }
        guard host == "0.0.0.0" else { return url }
        c.host = "localhost"
        return c.url
    }

    /// Typed or printed text: also refuses what URL parsers are known to disagree on (`\`, spaces, non-ASCII).
    private static func typedServerURL(_ text: String) -> URL? {
        guard text.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F && $0 != 0x5C }), let url = URL(string: text), var c = URLComponents(string: text),
              let local = serverURL(url) else { return nil }
        guard c.path.isEmpty else { return local }
        c = URLComponents(url: local, resolvingAgainstBaseURL: true) ?? c
        c.path = "/"  // `:5173` and `:5173/` are one page
        return c.url
    }

    /// `localhost:5173/about`: a tab's name and address.
    public static func label(_ url: URL) -> String {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: true), let host = c.host else { return url.absoluteString }
        let rest = (c.path == "/" ? "" : c.path) + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
        return host + (c.port.map { ":\($0)" } ?? "") + rest
    }
}

/// What the `open` of Hangar's tabs hands to the app; nil — the arguments go to /usr/bin/open untouched (HD-176).
/// Only a lone argument that is an existing HTML file or a local address: options, several files, other types are the system's.
public func openShimPage(_ args: [String], cwd: String, fileManager: FileManager = .default) -> LocalPage? {
    guard args.count == 1, let page = LocalPage(args[0], cwd: cwd) else { return nil }
    if case .file(let path) = page {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return nil }
    }
    return page
}

/// `path` relative to `root` when the file itself — links resolved — is inside it; nil otherwise. As written when that is inside too.
public func pagePath(_ path: String, in root: String) -> String? {
    let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path, realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
    guard let resolved = relativePath(real, in: realRoot) else { return nil }
    return relativePath(path, in: root) ?? resolved
}
