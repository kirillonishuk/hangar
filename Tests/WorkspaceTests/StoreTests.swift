import Foundation
import Testing
@testable import Workspace

@MainActor @Suite struct StoreTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("hangar-store-\(UUID().uuidString)")
    }

    private func sample(_ name: String = "a") -> WorkspaceState {
        var s = WorkspaceState()
        let p = s.addProject(name: "app", path: "/repo/app")
        _ = s.addTask(projectId: p, name: name)
        return s
    }

    private struct Boom: Error {}

    @Test func missingFileLoadsEmpty() {
        let store = StateStore(directory: tempDir())
        guard case .empty = store.load() else { Issue.record("expected .empty"); return }
    }

    @Test func saveThenLoadRoundTrips() throws {
        let dir = tempDir()
        let state = sample()
        try StateStore(directory: dir).saveNow(state)
        guard case .loaded(let loaded) = StateStore(directory: dir).load() else {
            Issue.record("expected .loaded"); return
        }
        #expect(loaded == state)
    }

    @Test func savedStateHasNoChooser() throws {
        let dir = tempDir()
        var s = sample()
        let t = s.tasks[0].id
        let tab = s.addTab(taskId: t, kind: .claude)
        let a = s.tasks[0].tabs[0].root.leaves[0].id
        _ = s.split(taskId: t, tabId: tab, leafId: a, axis: .horizontal, kind: nil)
        try StateStore(directory: dir).saveNow(s)
        let data = try Data(contentsOf: dir.appendingPathComponent("state.json"))
        #expect(!String(decoding: data, as: UTF8.self).contains("choose"))
        guard case .loaded(let loaded) = StateStore(directory: dir).load() else { Issue.record("expected .loaded"); return }
        #expect(loaded.tasks[0].tabs[0].root.leaves.map(\.id) == [a])
    }

    @Test func loadPrunesChooserOnlyTab() throws {
        let dir = tempDir()
        var s = sample()
        let t = s.tasks[0].id
        s.addTab(taskId: t, kind: .claude)
        try StateStore(directory: dir).saveNow(s)
        let file = dir.appendingPathComponent("state.json")
        let json = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"kind\" : \"claude\"", with: "\"kind\" : \"choose\"")
        #expect(json.contains("choose"))
        try json.write(to: file, atomically: true, encoding: .utf8)
        guard case .loaded(let loaded) = StateStore(directory: dir).load() else { Issue.record("expected .loaded"); return }
        #expect(loaded.tasks.count == 1 && loaded.tasks[0].tabs.isEmpty && loaded.tasks[0].activeTabId == nil)
    }

    @Test func saveIsAtomic() throws {
        let dir = tempDir()
        let store = StateStore(directory: dir)
        let old = sample("old")
        try store.saveNow(old)
        try store.saveNow(sample("new"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["state.json"])
        let data = try Data(contentsOf: dir.appendingPathComponent("state.json"))
        _ = try JSONDecoder().decode(WorkspaceState.self, from: data)

        // Encoding failure leaves the previous file untouched.
        let before = data
        store.encode = { _ in throw Boom() }
        #expect(throws: Boom.self) { try store.saveNow(sample("third")) }
        #expect(try Data(contentsOf: dir.appendingPathComponent("state.json")) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["state.json"])
    }

    @Test func corruptFileIsBackedUp() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("state.json")
        try Data("{not json".utf8).write(to: file)
        let store = StateStore(directory: dir)
        guard case .recoveredFromCorrupt(let backup) = store.load() else {
            Issue.record("expected .recoveredFromCorrupt"); return
        }
        #expect(backup.lastPathComponent == "state.json.bak")
        #expect(try Data(contentsOf: backup) == Data("{not json".utf8))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try store.saveNow(sample())
        guard case .loaded = store.load() else { Issue.record("expected .loaded"); return }
    }

    @Test func danglingSymlinkIsBackedUpLikeCorrupt() throws {
        let dir = tempDir()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("state.json")
        let target = dir.appendingPathComponent("gone.json").path
        try fm.createSymbolicLink(atPath: file.path, withDestinationPath: target)
        let store = StateStore(directory: dir)
        guard case .recoveredFromCorrupt(let backup) = store.load() else {
            Issue.record("expected .recoveredFromCorrupt"); return
        }
        // The link itself is moved aside, never deleted.
        #expect(try fm.destinationOfSymbolicLink(atPath: backup.path) == target)
        #expect((try? fm.attributesOfItem(atPath: file.path)) == nil)
        try store.saveNow(sample())
        guard case .loaded = store.load() else { Issue.record("expected .loaded"); return }
    }

    @Test func danglingSymlinkReplacesOlderBackup() throws {
        let dir = tempDir()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("old bak".utf8).write(to: dir.appendingPathComponent("state.json.bak"))
        let file = dir.appendingPathComponent("state.json")
        try fm.createSymbolicLink(atPath: file.path, withDestinationPath: "/nonexistent/hangar-state.json")
        guard case .recoveredFromCorrupt(let backup) = StateStore(directory: dir).load() else {
            Issue.record("expected .recoveredFromCorrupt"); return
        }
        #expect(try fm.destinationOfSymbolicLink(atPath: backup.path) == "/nonexistent/hangar-state.json")
        #expect((try? fm.attributesOfItem(atPath: file.path)) == nil)
    }

    @Test func debouncedSavesCoalesce() async throws {
        let dir = tempDir()
        let store = StateStore(directory: dir, debounce: .milliseconds(50))
        var writes = 0
        store.writeHook = { _ in writes += 1 }
        var tasks: [Task<Void, Never>] = []
        for name in ["1", "2"] {
            store.scheduleSave(sample(name))
            tasks.append(try #require(store.pending))
        }
        let last = sample("3")
        store.scheduleSave(last)
        tasks.append(try #require(store.pending))
        // Every scheduled save has run to its end (cancelled or written): no clock involved.
        for task in tasks { await task.value }
        #expect(writes == 1)
        #expect(store.pending == nil)
        guard case .loaded(let loaded) = store.load() else { Issue.record("expected .loaded"); return }
        #expect(loaded == last)
    }

    @Test func incompatibleSchemaIsBackedUp() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("state.json"))
        guard case .recoveredFromCorrupt(let backup) = StateStore(directory: dir).load() else {
            Issue.record("expected .recoveredFromCorrupt"); return
        }
        #expect(try Data(contentsOf: backup) == Data("{}".utf8))
    }

    @Test func saveNowDiscardsPendingSave() async throws {
        let dir = tempDir()
        let store = StateStore(directory: dir, debounce: .milliseconds(50))
        var writes = 0
        store.writeHook = { _ in writes += 1 }
        store.scheduleSave(sample("pending"))
        let final = sample("final")
        try store.saveNow(final)
        try await Task.sleep(for: .milliseconds(200))
        #expect(writes == 1)
        guard case .loaded(let loaded) = store.load() else { Issue.record("expected .loaded"); return }
        #expect(loaded == final)
    }

    @Test func olderBackupIsReplaced() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("old bak".utf8).write(to: dir.appendingPathComponent("state.json.bak"))
        try Data("{new bad".utf8).write(to: dir.appendingPathComponent("state.json"))
        guard case .recoveredFromCorrupt(let backup) = StateStore(directory: dir).load() else {
            Issue.record("expected .recoveredFromCorrupt"); return
        }
        #expect(try Data(contentsOf: backup) == Data("{new bad".utf8))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("state.json").path))
    }

    @Test func unreadableFileIsNeverOverwritten() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("state.json")
        try Data("{\"keep\":1}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let store = StateStore(directory: dir, debounce: .milliseconds(10))
        guard case .unreadable(let url) = store.load() else { Issue.record("expected .unreadable"); return }
        #expect(url == file)
        #expect(throws: ReadOnlyStore.self) { try store.saveNow(sample()) }
        store.scheduleSave(sample())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == Data("{\"keep\":1}".utf8))
    }

    private func savedVersion(_ dir: URL) throws -> Int? {
        let data = try Data(contentsOf: dir.appendingPathComponent("state.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])["version"] as? Int
    }

    @Test func fileWithoutVersionLoadsUnchangedAndGetsItOnSave() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("state.json")
        let state = sample()
        let old = try JSONEncoder().encode(state)  // the model alone: what apps before HD-179 wrote
        try old.write(to: file)
        #expect(try savedVersion(dir) == nil)
        let store = StateStore(directory: dir)
        guard case .loaded(let loaded) = store.load() else { Issue.record("expected .loaded"); return }
        #expect(loaded == state)
        #expect(try Data(contentsOf: file) == old)
        try store.saveNow(loaded)
        #expect(try savedVersion(dir) == stateVersion)
        #expect(StateStore(directory: dir).load() == .loaded(state))
    }

    /// Both a newer file this app could decode and one it could not.
    @Test(arguments: [true, false]) func newerFileIsNeverOverwrittenOrMoved(decodable: Bool) async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("state.json")
        try StateStore(directory: dir).saveNow(sample())
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["version"] = stateVersion + 1
        if !decodable { json["projects"] = "moved elsewhere" }
        let newer = try JSONSerialization.data(withJSONObject: json)
        try newer.write(to: file)
        let store = StateStore(directory: dir, debounce: .milliseconds(1))
        #expect(store.load() == .newer(file))
        #expect(throws: NewerStateFile.self) { try store.saveNow(sample("other")) }
        store.scheduleSave(sample("other"))
        await store.pending?.value
        #expect(try Data(contentsOf: file) == newer)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["state.json"])
    }

    @Test func fileThatBecameNewerAfterLoadIsNotOverwrittenAndIsReported() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("state.json")
        let store = StateStore(directory: dir, debounce: .milliseconds(1))
        try store.saveNow(sample())
        guard case .loaded = store.load() else { Issue.record("expected .loaded"); return }
        var reported: [URL] = []
        store.onNewer = { reported.append($0) }
        let newer = Data("{\"version\":\(stateVersion + 1)}".utf8)
        try newer.write(to: file)
        store.scheduleSave(sample("mine"))
        await store.pending?.value
        #expect(reported == [file])
        #expect(throws: NewerStateFile.self) { try store.saveNow(sample("mine")) }
        #expect(reported == [file, file])  // every refused save: never a silent read-only
        #expect(try Data(contentsOf: file) == newer)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["state.json"])
    }

    @Test func failedWriteKeepsTheOldFile() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("state.json")
        let store = StateStore(directory: dir)
        try store.saveNow(sample("old"))
        let before = try Data(contentsOf: file)
        var flushedSize: off_t = 0
        store.flush = { fd in
            // Flushed whole, and before the rename.
            var st = stat()
            fstat(fd, &st)
            flushedSize = st.st_size
            #expect(try Data(contentsOf: file) == before)
            throw Boom()
        }
        #expect(throws: Boom.self) { try store.saveNow(sample("a longer new name")) }
        #expect(flushedSize > before.count)
        #expect(try Data(contentsOf: file) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["state.json"])
        store.flush = { try flushToDisk($0) }
        try store.saveNow(sample("new"))
        #expect(try Data(contentsOf: file) != before)
    }

    @Test func unwritableDirectoryKeepsTheOldFile() throws {
        let dir = tempDir()
        let fm = FileManager.default
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path); try? fm.removeItem(at: dir) }
        let store = StateStore(directory: dir)
        try store.saveNow(sample("old"))
        let before = try Data(contentsOf: dir.appendingPathComponent("state.json"))
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        #expect(throws: POSIXError.self) { try store.saveNow(sample("new")) }
        #expect(try Data(contentsOf: dir.appendingPathComponent("state.json")) == before)
    }

    @Test func saveKeepsTheFilePermissions() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("state.json")
        try StateStore(directory: dir).saveNow(sample())
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)  // wider than the umask lets `open` create
        try StateStore(directory: dir).saveNow(sample("new"))
        #expect(mode(file) == 0o666)
    }

    @Test func flushReportsABadDescriptor() {
        #expect(throws: POSIXError.self) { try flushToDisk(-1) }
    }

    /// `fsync` would succeed on this descriptor, so a throw means it was not tried.
    @Test func onlyAnUnsupportedBarrierFallsBackToFsync() throws {
        let file = tempDir()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("x".utf8).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        for code in [ENOTSUP, EINVAL, ENOTTY] {
            try flushToDisk(handle.fileDescriptor) { _ in errno = code; return -1 }
        }
        for code in [EIO, ENOSPC] {
            #expect(throws: POSIXError.self) { try flushToDisk(handle.fileDescriptor) { _ in errno = code; return -1 } }
        }
    }

    private func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int ?? -1) & 0o777
    }

    @Test func newStateDirectoryIs0700() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try StateStore(directory: dir).saveNow(sample())
        #expect(mode(dir) == 0o700)
    }

    @Test func existingOpenStateDirectoryIsTightenedOnlyWhenAsked() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try StateStore(directory: dir).saveNow(sample())  // not the default path: someone else's directory
        #expect(mode(dir) == 0o755)
        ensurePrivateDirectory(dir, tightenExisting: true)
        #expect(mode(dir) == 0o700)
    }

    @Test func intermediateDirectoriesKeepDefaultPermissions() throws {
        let parent = tempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let dir = parent.appendingPathComponent("child")
        ensurePrivateDirectory(dir, tightenExisting: false)
        #expect(mode(dir) == 0o700)
        #expect(mode(parent) != 0o700)
    }

    @Test func stricterStateDirectoryIsLeftAlone() throws {
        let dir = tempDir()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path); try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
        ensurePrivateDirectory(dir, tightenExisting: true)
        #expect(mode(dir) == 0o500)
    }
}
