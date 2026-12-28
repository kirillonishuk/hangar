import Foundation
import os

public enum LoadResult: Equatable, Sendable {
    case empty
    case loaded(WorkspaceState)
    case recoveredFromCorrupt(backup: URL)
    case unreadable(URL)
    /// Written by a newer Hangar in a format this one does not know; left as it is.
    case newer(URL)
}

/// Format of state.json. Raise only when an app that knows the previous one would damage the file (fail to decode it, or
/// lose or misread data on its next save); a new optional key with a default does not need it (HD-179).
let stateVersion = 1

/// The state with the format version beside its keys. Files from before HD-179 have none and are read as version 1.
private struct StateFile: Encodable {
    enum Key: CodingKey { case version }
    let state: WorkspaceState

    func encode(to encoder: Encoder) throws {
        try state.encode(to: encoder)
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(stateVersion, forKey: .version)
    }
}

/// The file's format when it is newer than this app's, else nil. Read on its own: a newer format may not decode at all.
private func newerVersion(in data: Data) -> Int? {
    struct Header: Decodable { let version: Int? }
    guard let version = (try? JSONDecoder().decode(Header.self, from: data))?.version, version > stateVersion else { return nil }
    return version
}

/// A save refused: state.json now has a newer format than this app knows.
struct NewerStateFile: LocalizedError {
    let version: Int
    var errorDescription: String? { "state.json was written by a newer Hangar (format \(version)), nothing is saved" }
}

/// A save refused: the user's state.json could not be read or backed up, so it is never overwritten.
struct ReadOnlyStore: LocalizedError { var errorDescription: String? { "state.json could not be read, nothing is saved" } }

/// Persists `WorkspaceState` to `directory/state.json`: durable atomic writes, debounced saves,
/// corrupt files (and a dangling symlink) moved to `state.json.bak`. Main-actor isolated; no timers (a sleeping Task only while a save is pending).
@MainActor
public final class StateStore {
    /// The state folder: its socket and backups live next to `state.json`.
    public let directory: URL
    private let debounce: Duration
    /// The debounced save waiting to run; nil when none (test seam: tests await it).
    private(set) var pending: Task<Void, Never>?
    private var readOnly = false
    /// A save was refused because state.json became newer than this app; called on every such save.
    public var onNewer: ((URL) -> Void)?
    private static let log = Logger(subsystem: "dev.hangar", category: "StateStore")

    /// Test seams.
    var writeHook: ((Data) -> Void)?
    var encode: (WorkspaceState) throws -> Data = { state in
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(StateFile(state: state))
    }
    var flush: (Int32) throws -> Void = { try flushToDisk($0) }

    public init(directory: URL, debounce: Duration = .milliseconds(500)) {
        self.directory = directory
        self.debounce = debounce
    }

    private var fileURL: URL { directory.appendingPathComponent("state.json") }
    private var backupURL: URL { directory.appendingPathComponent("state.json.bak") }

    public func load() -> LoadResult {
        readOnly = false
        let fm = FileManager.default
        // attributesOfItem does not follow a final symlink: a dangling state.json is "there" but corrupt.
        guard (try? fm.attributesOfItem(atPath: fileURL.path)) != nil else { return .empty }
        if fm.fileExists(atPath: fileURL.path) {
            let data: Data
            do { data = try Data(contentsOf: fileURL) } catch {
                return lockDown("cannot read state.json: \(error)")
            }
            if let version = newerVersion(in: data) {
                Self.log.error("state.json has format \(version), this app knows \(stateVersion)")
                return .newer(fileURL)  // not read-only: every save checks the file again and reports
            }
            if let state = try? JSONDecoder().decode(WorkspaceState.self, from: data) {
                return .loaded(state.prunedChoosers())
            }
        }
        // rename(2) moves the item itself (a symlink stays a link) and atomically replaces an older .bak.
        guard rename(fileURL.path, backupURL.path) == 0 else {
            return lockDown("cannot back up corrupt state.json: \(String(cString: strerror(errno)))")
        }
        return .recoveredFromCorrupt(backup: backupURL)
    }

    /// Existing file can't be read or backed up: never write, so the user's file is not overwritten.
    private func lockDown(_ message: String) -> LoadResult {
        readOnly = true
        Self.log.error("\(message, privacy: .public); state store is read-only")
        return .unreadable(fileURL)
    }

    /// Replaces any pending debounced save; writes after `debounce` of quiet.
    public func scheduleSave(_ state: WorkspaceState) {
        pending?.cancel()
        let delay = debounce
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            do { try self.write(state) } catch {
                Self.log.error("state save failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Writes immediately (cancels any pending debounced save).
    public func saveNow(_ state: WorkspaceState) throws {
        pending?.cancel()
        pending = nil
        try write(state)
    }

    private func write(_ state: WorkspaceState) throws {
        guard !readOnly else {
            throw ReadOnlyStore()  // callers log it; one that must not go on without a save (HD-178) stops
        }
        let data = try encode(state.prunedChoosers())
        ensurePrivateDirectory(directory, tightenExisting: directory.standardizedFileURL.path == defaultStateDirectoryPath())
        // A newer app may have written it since `load`. shortcut: one written between this check and the rename is lost; a lock both apps take if it ever happens.
        if let current = try? Data(contentsOf: fileURL), let version = newerVersion(in: current) {
            onNewer?(fileURL)
            throw NewerStateFile(version: version)
        }
        try writeDurably(data, to: fileURL, flush: flush)
        writeHook?(data)
    }
}

/// The default state directory (release path); only this one may be chmod-ed when it already exists.
public func defaultStateDirectoryPath() -> String { NSHomeDirectory() + "/Library/Application Support/Hangar" }

/// The state directory holds the control socket and the session ids: owner-only (0700).
/// A pre-existing directory is tightened only when `tightenExisting` (the default state dir), it is ours,
/// and group/other can access it; intermediate directories get default permissions.
public func ensurePrivateDirectory(_ url: URL, tightenExisting: Bool) {
    let fm = FileManager.default
    var st = stat()
    if lstat(url.path, &st) == 0 {
        if tightenExisting, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(), st.st_mode & 0o077 != 0 {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        return
    }
    try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
}
