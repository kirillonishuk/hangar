import Foundation

/// Where a ⌘-click on a terminal link goes (Ghostty's `open_url`: a URL or a bare path as printed by the program).
public enum TerminalLinkTarget: Equatable, Sendable {
    /// An existing file or folder inside the session's root: shown in the inspector's tree. `relative` is from the root.
    case tree(relative: String, isDir: Bool, line: Int?, column: Int?)
    /// An http(s) or mailto link: opened by the system.
    case system(URL)
    /// An existing file or folder outside the root: only selected in Finder, never opened (an `.app` or `.command`
    /// printed by the program must not launch on a click).
    case reveal(URL)
    /// A path that does not exist (or an unparsable link): nothing happens.
    case none
}

/// `text` is untrusted terminal output: nothing it names is ever launched, only shown. A path may be `file://`-prefixed, `~`-based, relative to `cwd`, and end in
/// `:line[:column]`; `root` is the session's folder (nil — no tree, files go to the system).
public func terminalLinkTarget(_ text: String, cwd: String?, root: String?, home: String = NSHomeDirectory(),
                               fileManager: FileManager = .default) -> TerminalLinkTarget {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty, !s.contains("\0") else { return .none }
    var line: Int?, column: Int?
    if let m = s.firstMatch(of: /:(\d{1,9})(?::(\d{1,9}))?$/) {
        line = Int(m.1)
        column = m.2.flatMap { Int($0) }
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
    if !s.hasPrefix("/") {
        guard let base = cwd ?? root else { return .none }
        s = base + "/" + s
    }
    var path = URL(fileURLWithPath: s).standardized.path
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    var isDir: ObjCBool = false
    guard fileManager.fileExists(atPath: path, isDirectory: &isDir) else { return .none }
    if let root, let relative = relativePath(path, in: root) {
        return .tree(relative: relative, isDir: isDir.boolValue, line: line, column: column)
    }
    return .reveal(URL(fileURLWithPath: path))
}

/// Only schemes that open a browser or a mail draft: other handlers (app schemes, `smb`, `vnc`…) are untrusted output's reach.
private func webLink(_ raw: String, scheme: String) -> TerminalLinkTarget {
    guard ["http", "https", "mailto"].contains(scheme) else { return .none }
    let url = URL(string: raw) ?? raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap { URL(string: $0) }
    return url.map { .system($0) } ?? .none
}

/// `path` from `root` when strictly inside it (the root itself is not), also through symlinks (`/tmp` → `/private/tmp`).
private func relativePath(_ path: String, in root: String) -> String? {
    func inside(_ p: String, _ r: String) -> String? {
        let r = r.hasSuffix("/") ? String(r.dropLast()) : r
        return p.hasPrefix(r + "/") && p.count > r.count + 1 ? String(p.dropFirst(r.count + 1)) : nil
    }
    let root = URL(fileURLWithPath: root).standardized.path
    if let rel = inside(path, root) { return rel }
    return inside(URL(fileURLWithPath: path).resolvingSymlinksInPath().path, URL(fileURLWithPath: root).resolvingSymlinksInPath().path)
}
