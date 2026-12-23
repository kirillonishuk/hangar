import Foundation

/// Paths of the shown folder are relative to its root, `/`-separated; "" is the root itself.
public func parentFolder(_ path: String) -> String {
    path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
}

public func lastName(_ path: String) -> String {
    path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
}

public func joined(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }

/// `path` is `folder` or lies below it.
public func isInside(_ path: String, _ folder: String) -> Bool {
    folder.isEmpty || path == folder || path.hasPrefix(folder + "/")
}

/// `path` after `move`: it and everything below it follow; nil — not affected.
public func followed(_ path: String, _ move: FileMove) -> String? {
    guard path == move.from || path.hasPrefix(move.from + "/") else { return nil }
    return move.to + path.dropFirst(move.from.count)
}

/// Without the paths that lie inside another chosen one (it takes them along), sorted.
public func topmost(_ paths: some Sequence<String>) -> [String] {
    let all = Set(paths)
    return all.sorted().filter { path in
        var up = parentFolder(path)
        while !up.isEmpty {
            if all.contains(up) { return false }
            up = parentFolder(up)
        }
        return true
    }
}

/// A free name for a copy: «report.pdf», then «report 2.pdf», «report 3.pdf»… A folder's dot is no extension.
public func freeName(_ name: String, isDir: Bool = false, taken: (String) -> Bool) -> String {
    guard taken(name) else { return name }
    let ext = isDir ? "" : (name as NSString).pathExtension
    let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
    var n = 2
    while true {
        let candidate = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
        if !taken(candidate) { return candidate }
        n += 1
    }
}

/// How much of `name` an inline rename selects (UTF-16): up to the extension; a folder and `.env` — all of it.
public func renameSelection(_ name: String, isDir: Bool) -> Int {
    let length = (name as NSString).length
    let ext = ((name as NSString).pathExtension as NSString).length
    return isDir || ext == 0 ? length : length - ext - 1
}

/// The typed name's components: `a/b/c.ts` is three. Spaces around the whole name are dropped.
func nameComponents(_ typed: String) throws(FileOpError) -> [String] {
    let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw .emptyName }
    let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    for part in parts { try checkComponent(part, of: name) }
    return parts
}

func checkComponent(_ part: String, of name: String) throws(FileOpError) {
    guard !part.isEmpty, part != ".", part != "..", !part.contains("\0"), part.utf8.count <= 255 else { throw .badName(name) }
    // Any case: APFS usually ignores it.
    guard part.lowercased() != ".git" else { throw .protected(part) }
}
