import Foundation

public enum FileOpError: Error, Equatable, Sendable {
    case emptyName
    /// `.`, `..`, an empty part, NUL, too long.
    case badName(String)
    /// The path leaves the shown folder (through a symlink).
    case outsideRoot(String)
    /// The root itself or `.git`.
    case protected(String)
    case missing(String)
    case notFolder(String)
    /// These names are taken; a move asks before it replaces them.
    case exists([String])
    /// Two moved items have one name.
    case sameNames(String)
    case intoItself(String)
    /// Replacing this folder would throw away what is being moved out of it.
    case containsMoved(String)
    /// Undo: what the operation made was changed since, so it isn't taken away.
    case changedSince(String)
    /// Undo: the item couldn't be brought back (macOS may keep apps out of the Trash) and is still in the Trash.
    case stillInTrash(String)
    case system(String)
}

public struct FileMove: Equatable, Sendable {
    public var from: String
    public var to: String
    public init(from: String, to: String) { self.from = from; self.to = to }
}

/// The item right after its move, to know it again.
public struct MovedItem: Equatable, Sendable {
    var id: ItemID?
    var at = timespec()

    init(_ item: stat?) {
        id = item?.id
        clock_gettime(CLOCK_REALTIME, &at)
    }

    /// The same item, or one written anew in its place: editors and agents save through a new file. An older item was put
    /// there instead of ours.
    /// shortcut: one made after our move and then moved there looks like a save; tell them apart if it ever matters.
    func isSame(_ item: stat?) -> Bool {
        guard let item, let id else { return false }
        let born = item.st_birthtimespec
        return item.id == id || (born.tv_sec, born.tv_nsec) >= (at.tv_sec, at.tv_nsec)
    }

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.at.tv_sec == b.at.tv_sec && a.at.tv_nsec == b.at.tv_nsec }
}

/// What an operation did, in order; `undo` walks it backwards.
public enum FileOpStep: Equatable, Sendable {
    case madeFolder(String)
    /// A new or copied item and its fingerprint right after.
    case made(String, print: Int)
    case moved(FileMove, MovedItem)
    case trashed(String, at: String)
}

public struct FileOpResult: Equatable, Sendable {
    public var steps: [FileOpStep] = []
    /// The items to select afterwards.
    public var paths: [String] = []
    /// What open files follow.
    public var moves: [FileMove] = []
    /// What is gone (in the Trash).
    public var removed: [String] = []
    /// It stopped half-way: `steps` were done, the rest was not.
    public var error: FileOpError?
    /// An undo that stopped half-way: the steps not taken back yet, for the next try.
    public var left: [FileOpStep] = []
    public init() {}
}

/// File operations of the «Файлы» tree under one local folder (HD-175). Plain file operations: git is never run, nothing
/// is overwritten or removed for good (a replaced or deleted item goes to the Trash), symlinks are moved as links.
/// Blocking: call off the main thread. A thrown error means nothing was changed.
public struct FileOps: Sendable {
    public let root: String
    private let trashItem: @Sendable (String) throws -> String

    /// `trash`: moves an absolute path to the Trash and returns where it is there.
    public init(root: String, trash: @escaping @Sendable (String) throws -> String = FileOps.systemTrash) {
        self.root = root
        trashItem = trash
    }

    public static let systemTrash: @Sendable (String) throws -> String = { path in
        var out: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &out)
        return out?.path ?? ""
    }

    // MARK: Operations

    /// A new empty file or folder `name` in `folder`; `a/b/c.ts` makes the folders on the way.
    public func create(_ name: String, in folder: String, isDir: Bool) throws(FileOpError) -> FileOpResult {
        let parts = try nameComponents(name)
        let target = joined(folder, parts.joined(separator: "/"))
        try checkFolder(folder)
        try check(target)
        guard !exists(target) else { throw .exists([lastName(target)]) }
        var r = FileOpResult()
        do throws(FileOpError) {
            var dir = folder
            for part in parts.dropLast() {
                dir = joined(dir, part)
                if exists(dir) {
                    guard isFolder(full(dir)) else { throw .notFolder(part) }
                } else {
                    guard mkdir(full(dir), 0o777) == 0 else { throw .system(errnoText()) }
                    r.steps.append(.madeFolder(dir))
                }
            }
            if isDir {
                guard mkdir(full(target), 0o777) == 0 else { throw errno == EEXIST ? .exists([lastName(target)]) : .system(errnoText()) }
                r.steps.append(.madeFolder(target))
            } else {
                let fd = open(full(target), O_CREAT | O_EXCL | O_WRONLY, 0o666)
                guard fd >= 0 else { throw errno == EEXIST ? .exists([lastName(target)]) : .system(errnoText()) }
                close(fd)
                r.steps.append(.made(target, print: fingerprint(target)))
            }
        } catch {
            for case .madeFolder(let dir) in r.steps.reversed() { rmdir(full(dir)) }  // only an empty one goes
            throw error
        }
        r.paths = [target]
        return r
    }

    /// `name` alone (no folders); another case of the same name is fine on a case-insensitive disk.
    public func rename(_ path: String, to name: String) throws(FileOpError) -> FileOpResult {
        let target = try renameTarget(path, name)
        var r = FileOpResult()
        r.paths = [target]
        guard Array(target.utf8) != Array(path.utf8) else { return r }
        try moveItem(full(path), full(target))
        r.moves = [FileMove(from: path, to: target)]
        r.steps = [.moved(r.moves[0], MovedItem(info(full(target))))]
        return r
    }

    /// Items of the folder `moving` would replace there, by their names on disk; throws when the move can't be done at all.
    public func conflicts(moving sources: [String], to folder: String) throws(FileOpError) -> [String] {
        var names: [String] = []
        for m in try plan(sources, folder) { if let there = present(m.to).map(lastName), !names.contains(there) { names.append(there) } }
        return names
    }

    /// Moves into `folder`; an item already there stays. `replacing`: the names (of `conflicts`) the user agreed to lose to
    /// the Trash; any other taken name, also one that appears on the way, throws `.exists` and stays as it is.
    public func move(_ sources: [String], to folder: String, replacing: Set<String> = []) throws(FileOpError) -> FileOpResult {
        let moves = try plan(sources, folder)
        let taken = moves.compactMap { present($0.to).map(lastName) }.filter { !replacing.contains($0) }
        guard taken.isEmpty else { throw .exists(taken) }
        var r = FileOpResult()
        // What this move has put there: two chosen names may be one to the disk (`ς`, `σ`), and that isn't what was agreed to.
        var placed = Set<ItemID>()
        do throws(FileOpError) {
            for m in moves {
                var replaced: String?, there = m.to
                if let item = info(full(m.to)), !placed.contains(item.id), let path = present(m.to), replacing.contains(lastName(path)) {
                    there = path
                    replaced = try trash(there)
                }
                do throws(FileOpError) { try moveItem(full(m.from), full(m.to)) } catch {
                    // The replaced item comes back rather than staying in the Trash for nothing; if it can't, undo still can.
                    if let replaced, (try? moveItem(replaced, full(there))) == nil {
                        r.steps.append(.trashed(there, at: replaced))
                        r.removed.append(there)
                    }
                    throw error
                }
                if let replaced {
                    r.steps.append(.trashed(there, at: replaced))
                    r.removed.append(there)
                }
                let moved = info(full(m.to))
                if let moved { placed.insert(moved.id) }
                r.steps.append(.moved(m, MovedItem(moved)))
                r.moves.append(m)
                r.paths.append(m.to)
            }
        } catch {
            if r.steps.isEmpty { throw error }
            r.error = error
        }
        return r
    }

    /// Copies absolute `sources` (from here, Finder, another project) into `folder`; a taken name gets a free one.
    public func copy(_ sources: [String], to folder: String) throws(FileOpError) -> FileOpResult {
        try checkFolder(folder)
        guard let into = real(full(folder)) else { throw .missing(folder) }
        for source in sources {
            let name = lastName(source)
            guard let st = info(source) else { throw .missing(name) }
            try checkComponent(name, of: name)
            try check(joined(folder, name))
            if st.isDir, let from = real(source), isInside(into, from) { throw .intoItself(name) }
        }
        var r = FileOpResult()
        do throws(FileOpError) {
            for source in sources {
                let target = try copyOne(source, to: folder)
                r.steps.append(.made(target, print: fingerprint(target)))
                r.paths.append(target)
            }
        } catch {
            if r.steps.isEmpty { throw error }
            r.error = error
        }
        return r
    }

    /// One item under a free name there. Under a hidden name first: the tree never shows half a copy, and a failed one leaves nothing.
    private func copyOne(_ source: String, to folder: String) throws(FileOpError) -> String {
        let temp = full(joined(folder, ".hangar-copy-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(atPath: temp) }  // nothing is there after the move
        do { try FileManager.default.copyItem(atPath: source, toPath: temp) } catch { throw .system(error.localizedDescription) }
        let isDir = info(source)?.isDir == true
        while true {
            let target = joined(folder, freeName(lastName(source), isDir: isDir) { exists(joined(folder, $0)) })
            // No `catch FileOpError.exists where …`: Swift 6.3 crashes on a pattern catch over a typed error.
            do throws(FileOpError) {
                try moveItem(temp, full(target))
                return target
            } catch {
                guard case .exists = error, exists(target) else { throw error }  // taken meanwhile: the next name
            }
        }
    }

    /// Copies next to the originals.
    public func duplicate(_ paths: [String]) throws(FileOpError) -> FileOpResult {
        let paths = topmost(paths)
        for path in paths { try checkSource(path) }
        var r = FileOpResult()
        for path in paths {
            do throws(FileOpError) {
                let one = try copy([full(path)], to: parentFolder(path))
                r.steps += one.steps
                r.paths += one.paths
            } catch {
                if r.steps.isEmpty { throw error }
                r.error = error
                break
            }
        }
        return r
    }

    /// Moves to the Trash; there is no removal for good.
    public func trash(_ paths: [String]) throws(FileOpError) -> FileOpResult {
        let paths = topmost(paths)
        for path in paths { try checkSource(path) }
        var r = FileOpResult()
        do throws(FileOpError) {
            for path in paths {
                r.steps.append(.trashed(path, at: try trash(path)))
                r.removed.append(path)
            }
        } catch {
            if r.steps.isEmpty { throw error }
            r.error = error
        }
        return r
    }

    /// Takes `steps` back, last first. Everything is checked before anything is touched: what was made must be as it was
    /// left (then it goes to the Trash), a moved item must still be that item (edited is fine), a moved or deleted item's old place must be free. Stopped half-way: `left`.
    public func undo(_ steps: [FileOpStep]) throws(FileOpError) -> FileOpResult {
        var freed = Set<ItemID>()  // by identity: an old name may be another spelling of one that goes
        for (i, step) in steps.reversed().enumerated() {
            switch step {
            case .madeFolder(let path):
                guard exists(path) else { if i == 0 { throw .missing(lastName(path)) } else { continue } }
                try check(path)
                // The folder asked for must still be empty; one made on the way just stays when it is in use.
                if i == 0, !contents(path).isEmpty { throw .changedSince(lastName(path)) }
                freed.formUnion(id(path))
            case .made(let path, let print):
                try checkSource(path)
                guard fingerprint(path) == print else { throw .changedSince(lastName(path)) }
                freed.formUnion(id(path))
            case .moved(let m, let item):
                try checkSource(m.to)
                guard item.isSame(info(full(m.to))) else { throw .changedSince(lastName(m.to)) }
                try checkFree(m.from, freed, unless: m.to)
                freed.formUnion(id(m.to))
            case .trashed(let path, let at):
                guard info(at) != nil || errno == EPERM || errno == EACCES else { throw .missing(lastName(path)) }
                try checkFree(path, freed, unless: nil)
            }
        }
        var r = FileOpResult()
        r.left = steps
        do throws(FileOpError) {
            for step in steps.reversed() {
                try takeBack(step, &r)
                r.left.removeLast()
            }
        } catch {
            if r.moves.isEmpty, r.removed.isEmpty, r.paths.isEmpty { throw error }
            r.error = error
        }
        return r
    }

    private func takeBack(_ step: FileOpStep, _ r: inout FileOpResult) throws(FileOpError) {
        switch step {
        case .madeFolder(let path):
            // `rmdir` takes only an empty one: something put there this very moment stays.
            guard exists(path), contents(path).isEmpty else { return }
            if rmdir(full(path)) != 0 {
                unlink(full(path) + "/.DS_Store")
                if rmdir(full(path)) != 0 {
                    if errno == ENOTEMPTY { return }
                    throw .system(errnoText())
                }
            }
            r.removed.append(path)
        case .made(let path, let print):
            guard fingerprint(path) == print else { throw .changedSince(lastName(path)) }  // written while the later steps went back
            _ = try trash(path)
            r.removed.append(path)
        case .moved(let m, let item):
            guard item.isSame(info(full(m.to))) else { throw .changedSince(lastName(m.to)) }
            try moveItem(full(m.to), full(m.from))
            r.moves.append(FileMove(from: m.to, to: m.from))
            r.paths.append(m.from)
        case .trashed(let path, let at):
            do throws(FileOpError) { try moveItem(at, full(path)) } catch {
                if case .system = error { throw .stillInTrash(lastName(path)) }
                throw error
            }
            r.paths.append(path)
        }
    }

    // MARK: Checks for the inline field

    /// Why `name` can't be created in `folder`, or can't be the new name of `renaming`; nil — it can. Cheap (a few `lstat`).
    public func problem(_ name: String, in folder: String, renaming: String? = nil) -> FileOpError? {
        do throws(FileOpError) {
            if let renaming { _ = try renameTarget(renaming, name); return nil }
            let parts = try nameComponents(name)
            var dir = folder
            for part in parts.dropLast() {
                dir = joined(dir, part)
                if exists(dir), !isFolder(full(dir)) { throw .notFolder(part) }
            }
            let target = joined(folder, parts.joined(separator: "/"))
            try check(target)
            if exists(target) { throw .exists([lastName(target)]) }
            return nil
        } catch { return error }
    }

    private func renameTarget(_ path: String, _ name: String) throws(FileOpError) -> String {
        let parts = try nameComponents(name)
        guard parts.count == 1 else { throw .badName(name) }
        try checkSource(path)
        let target = joined(parentFolder(path), parts[0])
        try check(target)
        if exists(target), !sameItem(full(path), full(target)) { throw .exists([parts[0]]) }
        return target
    }

    // MARK: Checks

    private func plan(_ sources: [String], _ folder: String) throws(FileOpError) -> [FileMove] {
        try checkFolder(folder)
        let sources = topmost(sources)
        var moves: [FileMove] = [], names = Set<String>()
        for source in sources {
            try checkSource(source)
            guard parentFolder(source) != folder else { continue }
            let name = lastName(source)
            if isInside(folder, source) { throw .intoItself(name) }
            // Names that differ only for us and not for the disk are the disk's to refuse (`moveItem`).
            guard names.insert(name).inserted else { throw .sameNames(name) }
            let target = joined(folder, name)
            try check(target)
            moves.append(FileMove(from: source, to: target))
        }
        let parents = Set(moves.flatMap { m in
            sequence(first: parentFolder(m.from)) { $0.isEmpty ? nil : parentFolder($0) }.compactMap { info(full($0))?.id }
        })
        for m in moves { if let there = info(full(m.to)), parents.contains(there.id) { throw .containsMoved(lastName(m.to)) } }
        return moves
    }

    /// An existing item that may be changed: not the root, not `.git` or inside it.
    private func checkSource(_ path: String) throws(FileOpError) {
        guard !path.isEmpty else { throw .protected(lastName(root)) }
        try check(path)
        guard exists(path) else { throw .missing(lastName(path)) }
    }

    private func checkFolder(_ path: String) throws(FileOpError) {
        if !path.isEmpty { try check(path) }
        guard let st = info(full(path)) else { throw .missing(path.isEmpty ? lastName(root) : lastName(path)) }
        guard st.isDir || (path.isEmpty && isFolder(root)) else { throw .notFolder(lastName(path)) }
    }

    private func checkFree(_ path: String, _ freed: Set<ItemID>, unless same: String?) throws(FileOpError) {
        try check(path)
        if exists(path), freed.isDisjoint(with: id(path)), same.map({ sameItem(full($0), full(path)) }) != true { throw .exists([lastName(path)]) }
        let parent = parentFolder(path)
        guard isFolder(full(parent)) else { throw .missing(lastName(parent)) }
    }

    /// Valid components, none of them `.git`, and the nearest existing folder really lies in the root (no way out through
    /// a symlink, nor into `.git`).
    private func check(_ path: String) throws(FileOpError) {
        for part in path.split(separator: "/", omittingEmptySubsequences: false) { try checkComponent(String(part), of: path) }
        guard let base = real(root) else { throw .missing(lastName(root)) }
        var dir = parentFolder(path)
        while !dir.isEmpty, !exists(dir) { dir = parentFolder(dir) }
        guard let at = real(full(dir)), at == base || at.hasPrefix(base == "/" ? base : base + "/") else { throw .outsideRoot(lastName(path)) }
        if at.dropFirst(base.count).lowercased().split(separator: "/").contains(".git") { throw .protected(".git") }
    }

    // MARK: Disk

    private func full(_ path: String) -> String { path.isEmpty ? root : root + "/" + path }
    /// Something is there, a dangling symlink included.
    private func exists(_ path: String) -> Bool { info(full(path)) != nil }
    private func id(_ path: String) -> [ItemID] { info(full(path)).map { [$0.id] } ?? [] }

    /// What is at `path` as the disk spells it (`README.md` for `readme.md`); nil — nothing.
    private func present(_ path: String) -> String? {
        guard let there = info(full(path)) else { return nil }
        let folder = parentFolder(path), names = (try? FileManager.default.contentsOfDirectory(atPath: full(folder))) ?? []
        if names.contains(lastName(path)) { return path }
        return names.map { joined(folder, $0) }.first { info(full($0))?.id == there.id } ?? path
    }

    /// Not followed: a symlink is itself.
    private func info(_ full: String) -> stat? {
        var st = stat()
        return lstat(full, &st) == 0 ? st : nil
    }

    private func isFolder(_ full: String) -> Bool {
        var st = stat()
        return stat(full, &st) == 0 && st.isDir
    }

    private func real(_ full: String) -> String? {
        guard let p = realpath(full, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// Two spellings of one directory entry (`a.txt` / `A.txt` on a case-insensitive disk), not two hard links: the folder
    /// lists one of them only.
    private func sameItem(_ a: String, _ b: String) -> Bool {
        let folder = parentFolder(a)
        guard folder == parentFolder(b), let x = info(a), let y = info(b), x.id == y.id,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return false }
        return names.count { $0 == lastName(a) || $0 == lastName(b) } == 1
    }

    private func trash(_ path: String) throws(FileOpError) -> String {
        do { return try trashItem(full(path)) } catch { throw .system(error.localizedDescription) }
    }

    /// Never over an existing item: the kernel checks (`RENAME_EXCL`), so one that appears meanwhile isn't lost either.
    private func moveItem(_ from: String, _ to: String) throws(FileOpError) {
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return }
        switch errno {
        case EEXIST: throw .exists([lastName(to)])
        case EXDEV, ENOTSUP:  // another volume, or a disk without RENAME_EXCL: Foundation checks and copies
            if sameItem(from, to) {
                guard Darwin.rename(from, to) == 0 else { throw .system(errnoText()) }
                return
            }
            guard info(to) == nil else { throw .exists([lastName(to)]) }
            do { try FileManager.default.moveItem(atPath: from, toPath: to) } catch { throw .system(error.localizedDescription) }
        default: throw .system(errnoText())
        }
    }

    private func contents(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: full(path))) ?? [""]).filter { $0 != ".DS_Store" }
    }

    /// Size, time, inode and mode of the item and of everything in it.
    private func fingerprint(_ path: String) -> Int {
        func one(_ full: String, _ name: String) -> Int {
            guard let st = info(full) else { return 0 }
            var h = Hasher()
            h.combine(name)
            h.combine(st.st_ino)
            h.combine(st.st_mode)
            // A folder's own time changes with a `.DS_Store`; what is in it is counted below.
            if !st.isDir { h.combine(st.st_size); h.combine(st.st_mtimespec.tv_sec); h.combine(st.st_mtimespec.tv_nsec) }
            return h.finalize()
        }
        let top = full(path)
        var sum = one(top, "")
        guard info(top)?.isDir == true, let all = FileManager.default.enumerator(atPath: top) else { return sum }
        for case let sub as String in all where lastName(sub) != ".DS_Store" { sum ^= one(top + "/" + sub, sub) }
        return sum
    }

    private func errnoText() -> String { String(cString: strerror(errno)) }
}

struct ItemID: Hashable, Sendable { var device: dev_t, inode: ino_t }

private extension stat {
    var id: ItemID { ItemID(device: st_dev, inode: st_ino) }
    var isDir: Bool { st_mode & S_IFMT == S_IFDIR }
}
