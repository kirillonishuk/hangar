import Foundation

/// Where a ⌘-click on a terminal link goes (Ghostty's `open_url`: a URL or a bare path as printed by the program).
public enum TerminalLinkTarget: Equatable, Sendable {
    /// An existing file or folder inside the session's root: shown in the inspector's tree. `relative` is from the root.
    case tree(relative: String, isDir: Bool, line: Int?, column: Int?)
    /// An http(s) or mailto link: opened by the system.
    case system(URL)
    /// An existing file or folder outside the root: only selected in Finder, never opened (an `.app` or `.command`
    /// printed by the program must not launch on a click). The line is for an HTML file, which Hangar shows itself (HD-176).
    case reveal(URL, line: Int? = nil, column: Int? = nil)
    /// A path that exists in none of the folders: its last component, for the notice (HD-173).
    case missing(name: String)
    /// Nothing to resolve: an empty or unparsable link, a scheme that is not opened.
    case none
}

/// `text` is untrusted terminal output: nothing it names is ever launched, only shown. A path may be `file://`-prefixed, `~`-based or relative, and end in
/// `:line[:column]` or `#L<line>` (agents' markdown links, which may also be percent-encoded); a relative one is looked up in `folders` in order, then in `root`: the first existing wins (HD-173).
/// `root` is the session's folder (nil — no tree, files go to the system).
public func terminalLinkTarget(_ text: String, folders: [String], root: String?, home: String = NSHomeDirectory(),
                               fileManager: FileManager = .default) -> TerminalLinkTarget {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty, !s.contains("\0") else { return .none }
    var line: Int?, column: Int?
    if let m = s.firstMatch(of: /:(\d{1,9})(?::(\d{1,9}))?$/) {
        line = Int(m.1)
        column = m.2.flatMap { Int($0) }
        s.removeSubrange(m.range)
    } else if let m = s.firstMatch(of: /#L(\d{1,9})(?:-L?\d{1,9})?$/) {
        line = Int(m.1)
        s.removeSubrange(m.range)
    }
    if let scheme = s.firstMatch(of: /^([A-Za-z][A-Za-z0-9+.\-]*):/)?.1.lowercased(), line == nil || scheme == "file" {
        guard scheme == "file" else {
            // A web link keeps its port etc.: the original text, not the one with a `:N` suffix cut off.
            return webLink(text.trimmingCharacters(in: .whitespacesAndNewlines), scheme: scheme)
        }
        guard let path = URL(string: s)?.path ?? s.replacing(/^[A-Za-z]+:(\/\/[^\/]*)?/, with: "").removingPercentEncoding,
              !path.isEmpty else { return .none }
        s = path
    } else if line != nil, s.firstMatch(of: /^[A-Za-z][A-Za-z0-9+.\-]*:\/\//) != nil {
        // `http://host:8080`: the "line" was a port.
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return webLink(raw, scheme: raw.prefix { $0 != ":" }.lowercased())
    }
    if s == "~" { s = home } else if s.hasPrefix("~/") { s = home + s.dropFirst(1) }
    // As written first: a name may really contain `%20` or `#`. Last, without a markdown link's `#heading`.
    func decoded(_ s: String) -> String? { s.removingPercentEncoding.flatMap { $0 == s || $0.contains("\0") ? nil : $0 } }
    func spellings(_ s: String) -> [String] { [s] + [decoded(s)].compactMap { $0 } }
    let noAnchor = s.lastIndex(of: "#").map { String(s[..<$0]) }.flatMap { $0.isEmpty ? nil : $0 }
    let bases = s.hasPrefix("/") ? [""] : (folders + [root].compactMap { $0 }).map { $0 + "/" }
    let candidates = [s, noAnchor].compactMap { $0 }.flatMap { s in bases.flatMap { base in spellings(s).map { base + $0 } } }.map {
        var path = URL(fileURLWithPath: $0).standardized.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
    var isDir: ObjCBool = false
    guard let path = candidates.first(where: { fileManager.fileExists(atPath: $0, isDirectory: &isDir) }) else {
        return .missing(name: ((decoded(s) ?? s) as NSString).lastPathComponent)
    }
    if let root, let relative = relativePath(path, in: root) {
        return .tree(relative: relative, isDir: isDir.boolValue, line: line, column: column)
    }
    return .reveal(URL(fileURLWithPath: path), line: line, column: column)
}

/// The top of the git checkout `folder` is in: the nearest folder up with a `.git` (a file in a worktree); nil — none.
public func checkoutRoot(of folder: String, fileManager: FileManager = .default) -> String? {
    // By NSString: `/..` (a hook's `cwd` may be that) never gets shorter through URL's deleteLastPathComponent.
    var path = URL(fileURLWithPath: folder).standardized.path
    while true {
        if fileManager.fileExists(atPath: (path as NSString).appendingPathComponent(".git")) { return path }
        let parent = (path as NSString).deletingLastPathComponent
        if parent == path { return nil }
        path = parent
    }
}

/// Only schemes that open a browser or a mail draft: other handlers (app schemes, `smb`, `vnc`…) are untrusted output's reach.
private func webLink(_ raw: String, scheme: String) -> TerminalLinkTarget {
    guard ["http", "https", "mailto"].contains(scheme) else { return .none }
    let url = URL(string: raw) ?? raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap { URL(string: $0) }
    return url.map { .system($0) } ?? .none
}

/// `path` from `root` when strictly inside it (the root itself is not), also through symlinks (`/tmp` → `/private/tmp`).
func relativePath(_ path: String, in root: String) -> String? {
    func inside(_ p: String, _ r: String) -> String? {
        let r = r.hasSuffix("/") ? String(r.dropLast()) : r
        return p.hasPrefix(r + "/") && p.count > r.count + 1 ? String(p.dropFirst(r.count + 1)) : nil
    }
    let root = URL(fileURLWithPath: root).standardized.path
    if let rel = inside(path, root) { return rel }
    return inside(URL(fileURLWithPath: path).resolvingSymlinksInPath().path, URL(fileURLWithPath: root).resolvingSymlinksInPath().path)
}
