import Foundation

public enum ChatFilesError: Error, Equatable {
    /// A symbolic link where Claude keeps a plain file or folder: what it leads to is not the chat's.
    case symlink(String)
    case unreadable(String)
    /// Not as it was looked at: someone wrote to it.
    case changed(String)
    case otherVolume(String)
    case noPermission(String)
    /// Something is at its old place again; it is never replaced.
    case occupied(String)
    case system(String, code: Int32)
    /// DEBUG: a path inside the owner's real files.
    case protected(String)
}

/// A file or folder as it was looked at. The same inode, size and time: nobody wrote to it since.
struct FileStamp: Equatable, Sendable {
    var device: Int32, inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int, isFolder: Bool

    init(_ st: stat) {
        (device, inode, size) = (st.st_dev, st.st_ino, st.st_size)
        (seconds, nanoseconds) = (st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec)
        isFolder = st.st_mode & S_IFMT == S_IFDIR
    }

    init?(at path: String) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        self.init(st)
    }

    var time: timespec { timespec(tv_sec: seconds, tv_nsec: nanoseconds) }

    /// The same file, given `date` and not written to.
    func dated(_ date: timespec) -> FileStamp {
        var out = self
        (out.seconds, out.nanoseconds) = (date.tv_sec, date.tv_nsec)
        return out
    }

    /// A folder is the same by itself; what is in it has its own stamps.
    func same(as other: FileStamp) -> Bool {
        isFolder && other.isFolder ? device == other.device && inode == other.inode : self == other
    }
}

/// One of a conversation's files or folders, by its path in Claude's folder.
public struct ChatItem: Equatable, Sendable {
    public let path: String
    /// By path inside the item; "" is the item itself.
    let entries: [String: FileStamp]
    public var bytes: Int64 { entries.values.reduce(0) { $0 + ($1.isFolder ? 0 : $1.size) } }
    public var newest: Date {
        Date(timeIntervalSince1970: entries.values.map { Double($0.seconds) + Double($0.nanoseconds) / 1e9 }.max() ?? .infinity)
    }
    /// Moved last, so History shows the conversation until the very end.
    var isTranscript: Bool { path.hasSuffix(".jsonl") }
}

public enum ChatRemovalStep: Equatable, Sendable { case folder, state, moved(Int), verified, dated }

/// Files of Claude conversations on this Mac (HD-192): finds them and moves them to a folder of their own for the Trash.
/// Nothing is ever deleted or replaced; any doubt is an error. Blocking: call off the main thread.
public struct ChatFiles: Sendable {
    /// Claude's config folder.
    public let claude: String
    let protected: [String]

    public init(claude: String) { self.init(claude: claude, protected: realFolders) }

    init(claude: String, protected: [String]) {
        self.claude = claude
        self.protected = protected
    }

    // MARK: Looking

    /// Everything of the full-UUID `ids`; an empty list — nothing on disk. One folder that can't be read makes every id
    /// unreadable: a second copy may be in it.
    public func find(_ ids: Set<String>) -> [String: Result<[ChatItem], ChatFilesError>] {
        do {
            try refuse(claude)
            for folder in ["projects", "file-history"] { try refuse(full(folder)) }
            var paths: [String: [String]] = [:], linked: [String: String] = [:]
            for name in try names("projects") {
                let folder = "projects/" + name
                guard let st = try info(folder) else { continue }
                let isLink = st.st_mode & S_IFMT == S_IFLNK
                guard isLink || st.st_mode & S_IFMT == S_IFDIR else { continue }
                for file in try names(folder) {
                    guard let id = ids.first(where: { belongs(file, to: $0) }) else { continue }
                    if isLink { linked[id] = folder } else { paths[id, default: []].append(folder + "/" + file) }
                }
            }
            for id in ids where try info("file-history/" + id) != nil { paths[id, default: []].append("file-history/" + id) }
            return Dictionary(uniqueKeysWithValues: ids.map { id in
                if let link = linked[id] { return (id, .failure(.symlink(link))) }
                do { return (id, .success(try (paths[id] ?? []).sorted().map(item))) }
                catch let e as ChatFilesError { return (id, .failure(e)) }
                catch { return (id, .failure(.unreadable(claude))) }
            })
        } catch {
            let e = error as? ChatFilesError ?? .unreadable(claude)
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, .failure(e)) })
        }
    }

    /// The transcript, its folder (subagents, long outputs), Hangar's note on a copy (HD-122), and what Claude set aside.
    private func belongs(_ name: String, to id: String) -> Bool {
        name == id + ".jsonl" || name == id || name == ".\(id).hangar-copy"
            || name.hasPrefix(id + ".orphaned-") && name.hasSuffix(".jsonl") || name.hasPrefix(id + ".jsonl.superseded-")
    }

    private func item(_ path: String) throws -> ChatItem { ChatItem(path: path, entries: try entries(full(path), shown: path)) }

    /// Never through a link: one at the top is refused, one deeper is an entry of its own and moves as a link.
    private func entries(_ top: String, shown: String) throws -> [String: FileStamp] {
        var out: [String: FileStamp] = [:]
        func walk(_ inside: String) throws {
            let path = inside.isEmpty ? top : top + "/" + inside
            var st = stat()
            guard lstat(path, &st) == 0 else { throw ChatFilesError.unreadable(shown) }
            let type = st.st_mode & S_IFMT
            if inside.isEmpty {
                if type == S_IFLNK { throw ChatFilesError.symlink(shown) }
                guard type == S_IFREG || type == S_IFDIR else { throw ChatFilesError.unreadable(shown) }
            }
            out[inside] = FileStamp(st)
            guard type == S_IFDIR else { return }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { throw ChatFilesError.unreadable(shown) }
            for name in names { try walk(inside.isEmpty ? name : inside + "/" + name) }
        }
        try walk("")
        return out
    }

    private func full(_ path: String) -> String { claude + "/" + path }

    /// nil: nothing there.
    private func info(_ path: String) throws -> stat? {
        var st = stat()
        if lstat(full(path), &st) == 0 { return st }
        guard errno == ENOENT || errno == ENOTDIR else { throw ChatFilesError.unreadable(path) }
        return nil
    }

    private func names(_ path: String) throws -> [String] {
        var st = stat()
        if stat(full(path), &st) != 0 {
            guard errno == ENOENT else { throw ChatFilesError.unreadable(path) }
            return []  // also a link to nowhere
        }
        guard st.st_mode & S_IFMT == S_IFDIR else { return [] }
        do { return try FileManager.default.contentsOfDirectory(atPath: full(path)) } catch { throw ChatFilesError.unreadable(path) }
    }

    // MARK: Moving

    /// A new folder in `<state>/Removing` with the note in it. All that can be known to fail does so here, with every
    /// conversation still in place: a full disk, another volume, permissions, a locked file.
    public func prepare(_ items: [ChatItem], state: String, title: String, note: (name: String, text: String)) throws -> ChatMove {
        try refuse(state)
        for item in items { try refuse(full(item.path)) }
        let parent = state + "/Removing"
        if mkdir(parent, 0o700) != 0, errno != EEXIST { throw ChatFilesError.system(parent, code: errno) }
        var st = stat()
        guard lstat(parent, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { throw ChatFilesError.symlink(parent) }
        var folder = parent + "/" + title, n = 2
        while mkdir(folder, 0o700) != 0 {
            guard errno == EEXIST, n < 1000 else { throw ChatFilesError.system(folder, code: errno) }
            folder = parent + "/" + title + " \(n)"
            n += 1
        }
        let move = ChatMove(files: self, items: items.filter { !$0.isTranscript } + items.filter(\.isTranscript).sorted { a, b in
            // `<id>.jsonl` itself after what Claude set aside from it.
            (a.isMain ? 1 : 0, a.path) < (b.isMain ? 1 : 0, b.path)
        }, folder: folder, note: folder + "/" + note.name, date: Date())
        do {
            for item in items { try checkMovable(item, to: st.st_dev) }
            try writeDurably(Data(note.text.utf8), to: URL(fileURLWithPath: move.note))
        } catch {
            move.discard()
            throw error
        }
        return move
    }

    func checkMovable(_ item: ChatItem, to device: Int32) throws {
        let path = full(item.path), parent = (path as NSString).deletingLastPathComponent
        for (inside, stamp) in item.entries {
            let entry = inside.isEmpty ? path : path + "/" + inside
            var st = stat()
            guard lstat(entry, &st) == 0, FileStamp(st).same(as: stamp) else { throw ChatFilesError.changed(item.path) }
            guard st.st_dev == device else { throw ChatFilesError.otherVolume(item.path) }
            // Its owner alone may set its time; a locked file doesn't move at all.
            guard st.st_uid == geteuid(), st.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0 else {
                throw ChatFilesError.noPermission(item.path)
            }
        }
        guard access(parent, W_OK | X_OK) == 0, item.entries[""]?.isFolder != true || access(path, W_OK | X_OK) == 0 else {
            throw ChatFilesError.noPermission(item.path)
        }
    }

    fileprivate func stamps(_ path: String, of item: ChatItem) throws -> [String: FileStamp] { try entries(path, shown: item.path) }

    func refuse(_ path: String) throws {
        let real = nearestRealPath(path)
        for folder in protected {
            let own = nearestRealPath(folder)
            if [path, real].contains(where: { p in [folder, own].contains { isWithin(p, $0) } }) { throw ChatFilesError.protected(path) }
            if isInsideByIdentity(path, folder) || isInsideByIdentity(real, folder) { throw ChatFilesError.protected(path) }
        }
    }
}

extension ChatItem {
    /// `<id>.jsonl`, not a copy Claude set aside.
    fileprivate var isMain: Bool { UUID(uuidString: ((path as NSString).lastPathComponent as NSString).deletingPathExtension) != nil }

    fileprivate func matches(_ now: [String: FileStamp]) -> Bool {
        now.count == entries.count && now.allSatisfy { key, stamp in entries[key].map(stamp.same) == true }
    }
}

/// One chat's conversations on their way to the Trash, at their own relative paths: two copies of an id never meet.
public struct ChatMove: Sendable {
    let files: ChatFiles
    let items: [ChatItem]
    public let folder: String
    let note: String
    /// What `run` dates the files with: any other time on one means somebody wrote to it.
    let date: timespec

    init(files: ChatFiles, items: [ChatItem], folder: String, note: String, date: Date) {
        (self.files, self.items, self.folder, self.note) = (files, items, folder, note)
        let seconds = date.timeIntervalSince1970
        self.date = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - seconds.rounded(.down)) * 1e9))
    }

    /// Moves everything, checks it is what was looked at, and gives it today's date. After an error: `putBack`.
    public func run(step: (ChatRemovalStep) throws -> Void = { _ in }) throws {
        for (n, item) in items.enumerated() {
            let from = files.claude + "/" + item.path, to = folder + "/" + item.path
            guard item.matches(try files.stamps(from, of: item)) else { throw ChatFilesError.changed(item.path) }
            try FileManager.default.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            // The kernel refuses another volume and a taken name; there is no copying.
            guard renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EXDEV ? ChatFilesError.otherVolume(item.path) : .system(item.path, code: errno)
            }
            try step(.moved(n))
        }
        // Whoever still had one open wrote into it here.
        for item in items where !item.matches(try files.stamps(folder + "/" + item.path, of: item)) { throw ChatFilesError.changed(item.path) }
        try step(.verified)
        // Claude deletes conversations by age: one brought back should not look old. Not a promise (HD-192).
        for item in items {
            for (path, stamp) in entries(item) {
                guard let now = FileStamp(at: path), stamp.isFolder || now == stamp else { throw ChatFilesError.changed(item.path) }
                guard setTime(path, date) else { throw ChatFilesError.system(item.path, code: errno) }
            }
        }
        try step(.dated)
    }

    /// Something at an old place, or written into the folder since `run`, means the conversation is in use again: it must not
    /// go to the Trash.
    public func checkUnused() throws {
        for item in items {
            var st = stat()
            if lstat(files.claude + "/" + item.path, &st) == 0 { throw ChatFilesError.occupied(item.path) }
        }
        for item in items {
            let now = try files.stamps(folder + "/" + item.path, of: item)
            guard now.count == item.entries.count, now.allSatisfy({ inside, stamp in
                item.entries[inside].map { stamp.isFolder && $0.isFolder || stamp == $0.dated(date) } == true
            }) else { throw ChatFilesError.changed(item.path) }
        }
    }

    /// Everything still in the folder goes back, never over anything: with its own time, or with the time somebody wrote to it
    /// during the move, so that the next look finds it recent. Returns what could not: it stays in
    /// the folder with the note. Goes by what is on disk, so it is right after a stop at any point.
    public func putBack() -> [String] {
        var left: [String] = []
        for item in items.reversed() {
            let from = folder + "/" + item.path, to = files.claude + "/" + item.path
            var st = stat()
            if lstat(from, &st) != 0 {
                if lstat(to, &st) != 0 { left.append(item.path) }
                continue
            }
            for (path, stamp) in entries(item) {
                if let now = FileStamp(at: path), now == stamp.dated(date) { _ = setTime(path, stamp.time) }
            }
            try? FileManager.default.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            if renamex_np(from, to, UInt32(RENAME_EXCL)) != 0 { left.append(item.path) }
        }
        if left.isEmpty { discard() }
        return left
    }

    /// The note and the empty folders; anything else in them keeps them (`rmdir`).
    public func discard() {
        unlink(note)
        for item in items {
            var path = (item.path as NSString).deletingLastPathComponent
            while !path.isEmpty {
                rmdir(folder + "/" + path)
                path = (path as NSString).deletingLastPathComponent
            }
        }
        rmdir(folder)
        rmdir((folder as NSString).deletingLastPathComponent)  // `Removing`, once nothing else is in it
    }

    /// Where each entry is in the folder, deepest first: a folder's own time last.
    private func entries(_ item: ChatItem) -> [(path: String, stamp: FileStamp)] {
        item.entries.sorted { $0.key.count > $1.key.count }.map { (folder + "/" + item.path + ($0.key.isEmpty ? "" : "/" + $0.key), $0.value) }
    }

    private func setTime(_ path: String, _ time: timespec) -> Bool {
        utimensat(AT_FDCWD, path, [time, time], AT_SYMLINK_NOFOLLOW) == 0
    }
}

/// Folders a removal cut short left with real files in them, for the «Удаление прервано» row (HD-192). A note alone means
/// nothing had moved. Only looked at: Hangar never brings them back or finishes the removal by itself.
public func interruptedRemovals(state: String) -> [String] {
    let parent = state + "/Removing"
    func holdsFiles(_ folder: String, top: Bool) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return true }  // better shown than missed
        return names.contains { name in
            var st = stat()
            guard lstat(folder + "/" + name, &st) == 0 else { return false }
            return st.st_mode & S_IFMT == S_IFDIR ? holdsFiles(folder + "/" + name, top: false) : !top  // the note is at the top
        }
    }
    return ((try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []).sorted().map { parent + "/" + $0 }.filter { path in
        var st = stat()
        return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR && holdsFiles(path, top: true)
    }
}

/// A chat's name inside a folder's name: no path, no control or direction marks, short enough for any disk.
public func removalTitle(_ name: String) -> String {
    let safe = name.precomposedStringWithCanonicalMapping.unicodeScalars.map { u -> Character in
        let hidden = [.control, .format, .lineSeparator, .paragraphSeparator].contains(u.properties.generalCategory) && u.value != 0x200D  // joins emoji
        return u == "/" || u == ":" || u == "\\" || hidden ? " " : Character(u)
    }
    var out = String(safe)
    while out.contains("..") { out = out.replacingOccurrences(of: "..", with: ".") }
    out = String(out.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60))
    while out.utf8.count > 120 { out.removeLast() }
    return out.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
}

/// DEBUG builds never touch the owner's real agent files or Hangar state, whatever they were pointed at.
let realFolders: [String] = {
    #if DEBUG
    let env = ProcessInfo.processInfo.environment
    let homes = Set([NSHomeDirectory(), getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } }].compactMap { $0 })
    return homes.flatMap { [$0 + "/.claude", $0 + "/.codex", $0 + "/Library/Application Support/Hangar"] }
        + [env["CLAUDE_CONFIG_DIR"], env["CODEX_HOME"]].compactMap { $0 }.filter { $0.hasPrefix("/") }
    #else
    return []
    #endif
}()

private func isWithin(_ path: String, _ folder: String) -> Bool {
    let (path, folder) = (path.lowercased(), folder.lowercased())  // the disk usually ignores case
    return path == folder || path.hasPrefix(folder + "/")
}

/// The same by device and inode: `realpath` leaves firmlinks as they are (`/System/Volumes/Data/Users/…`).
func isInsideByIdentity(_ path: String, _ folder: String) -> Bool {
    guard let own = stamp(folder) else { return false }
    var head = path
    while !head.isEmpty {
        if let here = stamp(head), here.device == own.device, here.inode == own.inode { return true }
        if head == "/" { return false }
        head = (head as NSString).deletingLastPathComponent
    }
    return false

    func stamp(_ path: String) -> FileStamp? {
        var st = stat()
        return stat(path, &st) == 0 ? FileStamp(st) : nil
    }
}

/// `path` with every link resolved, also when its last parts don't exist yet.
private func nearestRealPath(_ path: String) -> String {
    var head = path, tail = ""
    while head != "/", !head.isEmpty {
        if let real = realpath(head, nil) {
            defer { free(real) }
            return String(cString: real) + tail
        }
        tail = "/" + (head as NSString).lastPathComponent + tail
        head = (head as NSString).deletingLastPathComponent
    }
    return path
}
