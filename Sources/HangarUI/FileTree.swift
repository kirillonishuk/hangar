import Foundation

/// Directory index of the inspector's Files view: git builds it from one `ls-files` at once, a plain folder
/// fills it a directory at a time (`setChildren`). Dirs first, then `localizedStandardCompare`.
struct FileTree: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var name: String
        /// From the root, `/`-separated.
        var path: String
        var isDir: Bool
        /// A symlink to a directory: shown, but neither expandable (loops) nor an editor file.
        var isDirLink = false
        var opensInEditor: Bool { !isDir && !isDirLink }
    }

    /// Loaded directories ("" = root) → sorted children.
    private var dirs: [String: [Entry]] = [:]

    init() {}

    /// Runs off the main thread (up to 200 000 paths). `dirLinks`: paths that are symlinks to a directory.
    init(paths: [String], dirLinks: Set<String> = []) {
        var children: [String: [String: Bool]] = [:]  // dir → name → isDir
        for path in paths {
            var parent = ""
            let parts = path.split(separator: "/", omittingEmptySubsequences: true)
            for (i, part) in parts.enumerated() {
                let isDir = i < parts.count - 1
                let name = String(part)
                if isDir || children[parent]?[name] == nil { children[parent, default: [:]][name] = isDir }
                if !isDir { break }
                parent = parent.isEmpty ? name : parent + "/" + name
            }
        }
        for (dir, names) in children {
            dirs[dir] = Self.sorted(names.map { name, isDir in
                let path = dir.isEmpty ? name : dir + "/" + name
                return Entry(name: name, path: path, isDir: isDir, isDirLink: !isDir && dirLinks.contains(path))
            })
        }
    }

    /// nil — the directory is not loaded (or is not a directory).
    func children(of dir: String) -> [Entry]? { dirs[dir] }

    /// Plain folders: `entries` from `listDirectory`; their paths are rebased under `dir`.
    mutating func setChildren(_ entries: [Entry], of dir: String) {
        dirs[dir] = Self.sorted(entries.map { Entry(name: $0.name, path: dir.isEmpty ? $0.name : dir + "/" + $0.name, isDir: $0.isDir, isDirLink: $0.isDirLink) })
    }

    /// A folder git doesn't list (it holds no files), under a loaded folder; already there — nothing.
    mutating func addFolder(_ path: String) {
        let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        guard let kids = dirs[dir] ?? (dir.isEmpty ? [] : nil), !kids.contains(where: { $0.name == name }) else { return }
        dirs[dir] = Self.sorted(kids + [Entry(name: name, path: path, isDir: true)])
        if dirs[path] == nil { dirs[path] = [] }
    }

    mutating func rename(_ path: String, to name: String) {
        let dir = (path as NSString).deletingLastPathComponent, new = dir.isEmpty ? name : dir + "/" + name
        guard var kids = dirs[dir], let i = kids.firstIndex(where: { $0.path == path }) else { return }
        kids[i].name = name
        kids[i].path = new
        dirs[dir] = Self.sorted(kids)
        for old in dirs.keys.filter({ $0 == path || $0.hasPrefix(path + "/") }) {
            let to = new + old.dropFirst(path.count)
            dirs[to] = dirs.removeValue(forKey: old)?.map {
                var e = $0
                e.path = to + "/" + e.name
                return e
            }
        }
    }

    /// Entries in all loaded directories.
    var count: Int { dirs.values.reduce(0) { $0 + $1.count } }

    /// shortcut: `localizedStandardCompare` is slow-ish (ICU); fine for one directory, a 200 000-path listing sorts in well under a second off-main.
    private static func sorted(_ entries: [Entry]) -> [Entry] {
        entries.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

struct TreeRow: Identifiable, Equatable {
    /// The deepest folder of a compact chain (or the file): its path is the row's id.
    var entry: FileTree.Entry
    var depth: Int
    var expanded: Bool
    /// Compact folders (HD-163): `apps/web/src` when `apps` and `web` hold one folder each; else the entry's name.
    var name: String
    /// Paths of the folders the row stands for, top first (one for a plain folder, empty for a file).
    var chain: [String] = []
    var id: String { entry.path }
}

/// Rows of the root plus every expanded directory whose children are loaded. A folder whose only child is a folder
/// is one row with it (VS Code's compact folders); that row is open when its deepest folder is.
/// shortcut: a chain goes only through loaded folders, so a plain folder compacts as it is opened; fine for non-git.
func visibleRows(_ tree: FileTree, expanded: Set<String>) -> [TreeRow] {
    var rows: [TreeRow] = []
    func walk(_ dir: String, _ depth: Int) {
        for first in tree.children(of: dir) ?? [] {
            var entry = first, name = first.name, chain = first.isDir ? [first.path] : []
            while entry.isDir, let kids = tree.children(of: entry.path), kids.count == 1, kids[0].isDir,
                  tree.children(of: kids[0].path) != nil {
                entry = kids[0]
                name += "/" + entry.name
                chain.append(entry.path)
            }
            let open = entry.isDir && expanded.contains(entry.path)
            rows.append(TreeRow(entry: entry, depth: depth, expanded: open, name: name, chain: chain))
            if open { walk(entry.path, depth + 1) }
        }
    }
    walk("", 0)
    return rows
}

/// What `ls-files` gets wrong (HD-175), from one listing of each of `folders` (the root and what is open — never a crawl):
/// subfolders left out because they hold no files (ignored ones stay hidden; `ignored`: absolute real paths), and a name
/// that changed only its case, which the index keeps in the old one.
nonisolated func matchDisk(_ tree: inout FileTree, root: String, in folders: some Sequence<String>, ignored: Set<String>) {
    let base = realPath(root)
    for folder in folders.sorted() {  // a parent before its children: an empty folder in an empty one is found too
        guard let known = tree.children(of: folder) ?? (folder.isEmpty ? [] : nil) else { continue }
        var names = Set(known.map(\.name))
        let at = URL(fileURLWithPath: folder.isEmpty ? root : root + "/" + folder)
        let disk = listDirectory(at), onDisk = Set(disk.map(\.name))
        let stale = Dictionary(known.filter { !onDisk.contains($0.name) }.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        if !stale.isEmpty {
            for entry in disk where !names.contains(entry.name) {
                guard let old = stale[entry.name.lowercased()], old.isDir == entry.isDir else { continue }
                tree.rename(old.path, to: entry.name)
                names.insert(entry.name)
            }
        }
        for entry in disk where entry.isDir && !names.contains(entry.name) {
            let path = folder.isEmpty ? entry.name : folder + "/" + entry.name
            // With files in it, git left it out for a reason: they are all ignored.
            guard !isIgnored(base + "/" + path, root: base, ignored: ignored),
                  listDirectory(at.appendingPathComponent(entry.name)).allSatisfy(\.isDir) else { continue }
            tree.addFolder(path)
        }
    }
}

/// Ancestors of the first 50 changed paths; a huge tree (≥ 50 000 paths) opens nothing by itself.
func autoExpanded(for changes: [String], fileCount: Int) -> Set<String> {
    guard fileCount < 50_000 else { return [] }
    var dirs = Set<String>()
    for path in changes.prefix(50) {
        var parts = path.split(separator: "/").dropLast()
        while !parts.isEmpty {
            dirs.insert(parts.joined(separator: "/"))
            parts.removeLast()
        }
    }
    return dirs
}

/// One directory of a plain (non-git) folder; paths are names (`setChildren` rebases them).
/// shortcut: local FileManager, stage 6 goes through Exec.
nonisolated func listDirectory(_ url: URL) -> [FileTree.Entry] {
    let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
    return urls.compactMap { u in
        let name = u.lastPathComponent
        guard name != ".git", name != ".DS_Store" else { return nil }
        let values = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if values?.isSymbolicLink == true {
            // Never followed (a link to a parent would loop); a link to a directory is a dead-end row.
            var target: ObjCBool = false
            let toDir = FileManager.default.fileExists(atPath: u.path, isDirectory: &target) && target.boolValue
            return FileTree.Entry(name: name, path: name, isDir: false, isDirLink: toDir)
        }
        return FileTree.Entry(name: name, path: name, isDir: values?.isDirectory == true)
    }
}
