import Foundation
import Testing
@testable import Workspace

/// The files behind «Удалить навсегда» (HD-192). Temporary folders only.
@Suite struct ChatFilesTests {
    private let id = "0b9e6c55-1f0e-4c1a-9d65-3f1f2d7a8b90"
    private let other = "1b9e6c55-1f0e-4c1a-9d65-3f1f2d7a8b91"

    private final class World {
        let root: String
        var claude: String { root + "/claude" }
        var state: String { root + "/state" }
        var files: ChatFiles { ChatFiles(claude: claude) }

        init() throws {
            root = NSTemporaryDirectory() + "hangar-chatfiles-\(UUID())"
            for d in ["claude/projects", "claude/file-history", "state"] {
                try FileManager.default.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true)
            }
        }
        deinit { try? FileManager.default.removeItem(atPath: root) }

        func write(_ path: String, _ text: String = "x", age: TimeInterval = 3600) throws {
            let full = claude + "/" + path
            try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: full, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: full)
        }

        /// Every file under `folder`, relative, with its text.
        func tree(_ folder: String) -> [String: String] {
            var out: [String: String] = [:]
            for case let path as String in FileManager.default.enumerator(atPath: folder) ?? .init() {
                if let text = try? String(contentsOfFile: folder + "/" + path, encoding: .utf8) { out[path] = text }
            }
            return out
        }
    }

    private func full(_ w: World) throws {
        try w.write("projects/-a/\(id).jsonl", "one")
        try w.write("projects/-b/\(id).jsonl", "two")
        try w.write("projects/-b/.\(id).hangar-copy", "3 3")
        try w.write("projects/-a/\(id)/subagents/agent-1.jsonl", "sub")
        try w.write("projects/-a/\(id).orphaned-1.jsonl", "orphan")
        try w.write("projects/-a/\(id).jsonl.superseded-2", "old")
        try w.write("file-history/\(id)/v1", "history")
        // Not its own:
        try w.write("projects/-a/\(other).jsonl", "other")
        try w.write("projects/-a/\(id)-extra.jsonl", "other")
        try w.write("projects/-a/memory/MEMORY.md", "memory")
        try w.write("file-history/\(other)/v1", "other")
        try w.write("history.jsonl", "typed")
    }

    private func prepared(_ w: World, title: String = "Hangar — t") throws -> ChatMove {
        let items = try #require(w.files.find([id])[id]).get()
        return try w.files.prepare(items, state: w.state, title: title, note: ("note.txt", "how"))
    }

    @Test func findsEverythingOfTheIdAndNothingElse() throws {
        let w = try World()
        try full(w)
        let items = try #require(w.files.find([id])[id]).get()
        #expect(Set(items.map(\.path)) == ["projects/-a/\(id).jsonl", "projects/-b/\(id).jsonl", "projects/-b/.\(id).hangar-copy", "projects/-a/\(id)",
                                           "projects/-a/\(id).orphaned-1.jsonl", "projects/-a/\(id).jsonl.superseded-2", "file-history/\(id)"])
        #expect(items.first { $0.path == "projects/-a/\(id)" }?.bytes == 3)
        #expect(try w.files.find([UUID().uuidString.lowercased()]).values.first?.get().isEmpty == true)
    }

    /// Two copies of one id keep their own paths; the other files stay; the transcripts go last, the dates are new.
    @Test func movesWithRelativePaths() throws {
        let w = try World()
        try full(w)
        let before = w.tree(w.claude)
        let move = try prepared(w)
        #expect(move.items.map(\.isTranscript) == [false, false, false, false, true, true, true])
        #expect(move.items.suffix(2).allSatisfy { $0.path.hasSuffix("/\(id).jsonl") })
        try move.run()
        #expect(w.tree(w.claude) == before.filter { !$0.key.contains(id) || $0.key.contains("-extra") })
        var moved = w.tree(move.folder)
        #expect(moved.removeValue(forKey: "note.txt") == "how")
        #expect(moved == before.filter { $0.key.contains(id) && !$0.key.contains("-extra") })
        for path in moved.keys {
            let date = try #require(FileManager.default.attributesOfItem(atPath: move.folder + "/" + path)[.modificationDate] as? Date)
            #expect(date.timeIntervalSinceNow > -300, "\(path)")
        }
    }

    @Test func putBackRestoresFilesAndTimes() throws {
        let w = try World()
        try full(w)
        let before = w.tree(w.claude), found = try w.files.find([id])[id]?.get()
        let move = try prepared(w)
        try move.run()
        #expect(move.putBack().isEmpty)
        let after = try w.files.find([id])[id]?.get()
        #expect(w.tree(w.claude) == before && after == found)
        #expect(!FileManager.default.fileExists(atPath: w.state + "/Removing"))
    }

    /// Claude wrote a new file at the old place: it is not replaced, ours waits in the folder with the note.
    @Test func putBackNeverReplaces() throws {
        let w = try World()
        try full(w)
        let move = try prepared(w)
        try move.run()
        try w.write("projects/-a/\(id).jsonl", "new")
        #expect(throws: ChatFilesError.occupied("projects/-a/\(id).jsonl")) { try move.checkOldPlaces() }
        #expect(move.putBack() == ["projects/-a/\(id).jsonl"])
        #expect(w.tree(w.claude)["projects/-a/\(id).jsonl"] == "new")
        #expect(w.tree(move.folder) == ["note.txt": "how", "projects/-a/\(id).jsonl": "one"])
        #expect(interruptedRemovals(state: w.state) == [move.folder])
    }

    /// Written to after it was looked at, before its move and after it: an error, and everything returns with what was written.
    @Test func writeMeanwhileIsNoticed() throws {
        let path = "projects/-a/\(id).jsonl"
        let w = try World()
        try full(w)
        let early = try prepared(w)
        try w.write(path, "one more", age: 0)
        #expect(throws: ChatFilesError.changed(path)) { try early.run() }
        #expect(early.putBack().isEmpty && w.tree(w.claude)[path] == "one more")
        let late = try prepared(w)
        let writer = try #require(FileHandle(forWritingAtPath: w.claude + "/" + path))
        #expect(throws: ChatFilesError.changed(path)) {
            try late.run { step in if step == .moved(late.items.count - 1) { try writer.seekToEnd(); try writer.write(contentsOf: Data("!".utf8)) } }
        }
        #expect(late.putBack().isEmpty && w.tree(w.claude)[path] == "one more!")
    }

    /// A new file inside the conversation's folder counts too.
    @Test func newFileInsideTheFolderIsNoticed() throws {
        let w = try World()
        try full(w)
        let move = try prepared(w)
        try w.write("projects/-a/\(id)/subagents/agent-2.jsonl", "late")
        #expect(throws: ChatFilesError.changed("projects/-a/\(id)")) { try move.run() }
        #expect(move.putBack().isEmpty && w.tree(w.claude)["projects/-a/\(id)/subagents/agent-2.jsonl"] == "late")
    }

    @Test func linksAreRefusedButProjectsItselfMayBeOne() throws {
        let fm = FileManager.default
        // The project folder.
        var w = try World()
        try w.write("elsewhere/\(id).jsonl")
        try fm.createSymbolicLink(atPath: w.claude + "/projects/-l", withDestinationPath: w.claude + "/elsewhere")
        #expect(w.files.find([id])[id] == .failure(.symlink("projects/-l")))
        #expect(try w.files.find([other])[other]?.get().isEmpty == true)
        // The transcript, and the folder beside it.
        for name in ["\(id).jsonl", id] {
            w = try World()
            try w.write("elsewhere/f")
            try w.write("projects/-a/x")
            try fm.createSymbolicLink(atPath: w.claude + "/projects/-a/" + name, withDestinationPath: w.claude + "/elsewhere")
            #expect(w.files.find([id])[id] == .failure(.symlink("projects/-a/" + name)))
        }
        // `projects` kept elsewhere is fine.
        w = try World()
        try full(w)
        try fm.moveItem(atPath: w.claude + "/projects", toPath: w.root + "/kept")
        try fm.createSymbolicLink(atPath: w.claude + "/projects", withDestinationPath: w.root + "/kept")
        let move = try prepared(w)
        try move.run()
        #expect(w.tree(move.folder)["projects/-a/\(id).jsonl"] == "one" && !fm.fileExists(atPath: w.root + "/kept/-a/\(id).jsonl"))
    }

    /// «Can't read» is never «not there», for any id: a copy may be in that folder.
    @Test func unreadableIsNotMissing() throws {
        let w = try World()
        try full(w)
        for path in ["projects", "projects/-b", "file-history", "projects/-a/\(id)/subagents"] {
            chmod(w.claude + "/" + path, 0)
            defer { chmod(w.claude + "/" + path, 0o700) }
            guard case .failure(.unreadable) = w.files.find([id])[id] else { Issue.record("\(path) was read"); continue }
        }
        #expect(try w.files.find([id])[id]?.get().isEmpty == false)
    }

    /// Everything that can be known to fail fails before anything moves, and leaves no folder.
    @Test func preparationFindsWhatWouldFail() throws {
        let w = try World()
        try full(w)
        let before = w.tree(w.claude), items = try #require(w.files.find([id])[id]).get()
        let folder = w.claude + "/projects/-a"
        chmod(folder, 0o500)
        #expect(throws: ChatFilesError.noPermission("projects/-a/\(id)")) { _ = try prepared(w) }
        chmod(folder, 0o700)
        chflags(folder + "/\(id).jsonl", UInt32(UF_IMMUTABLE))
        #expect(throws: ChatFilesError.noPermission("projects/-a/\(id).jsonl")) { _ = try prepared(w) }
        chflags(folder + "/\(id).jsonl", 0)
        #expect(throws: ChatFilesError.otherVolume(items[0].path)) { try w.files.checkMovable(items[0], to: -1) }
        chmod(w.state, 0o500)
        #expect(throws: ChatFilesError.system(w.state + "/Removing", code: EACCES)) { _ = try prepared(w) }
        chmod(w.state, 0o700)
        #expect(w.tree(w.claude) == before && !FileManager.default.fileExists(atPath: w.state + "/Removing"))
    }

    @Test func aFolderPerRemoval() throws {
        let w = try World()
        try full(w)
        let first = try prepared(w), second = try prepared(w)
        #expect(first.folder.hasSuffix("/Removing/Hangar — t") && second.folder.hasSuffix("/Removing/Hangar — t 2"))
        // Notes alone: nothing was moved, no row.
        #expect(interruptedRemovals(state: w.state).isEmpty)
        try second.run()
        #expect(interruptedRemovals(state: w.state) == [second.folder])
        first.discard()
        #expect(FileManager.default.fileExists(atPath: second.folder))
        #expect(interruptedRemovals(state: w.root + "/none").isEmpty)
    }

    @Test func titlesAreSafe() {
        #expect(removalTitle("Чат 1") == "Чат 1")
        #expect(removalTitle("../../etc/passwd") == "etc passwd")
        #expect(removalTitle("a\u{0}\n\t\u{202E}b:c\\d") == "a b c d")
        #expect(removalTitle("..") == "" && removalTitle(".hidden") == "hidden")
        #expect(removalTitle(String(repeating: "щ", count: 500)).count == 60)
        #expect(removalTitle(String(repeating: "👨‍👩‍👧‍👦", count: 100)).utf8.count <= 120)
    }

    /// A DEBUG build refuses the owner's real folders before it reads anything there, also through a link.
    @Test func realFoldersAreRefused() throws {
        for path in ["/.claude", "/.codex", "/Library/Application Support/Hangar"] { #expect(realFolders.contains(NSHomeDirectory() + path)) }
        #expect(ChatFiles(claude: "/x").protected == realFolders)
        let w = try World()
        try full(w)
        let items = try #require(w.files.find([id])[id]).get()
        for path in ["/.claude", "/.codex/a", "/.CLAUDE/projects", "/Library/Application Support/Hangar"] {
            #expect(throws: ChatFilesError.protected(NSHomeDirectory() + path)) { try ChatFiles(claude: "/x").refuse(NSHomeDirectory() + path) }
        }
        // The same guard on every way in, with a stand-in for the real folder.
        let guarded = ChatFiles(claude: w.claude, protected: [w.claude])
        #expect(guarded.find([id])[id] == .failure(.protected(w.claude)))
        #expect(throws: ChatFilesError.protected(w.state)) {
            _ = try ChatFiles(claude: w.claude, protected: [w.state]).prepare(items, state: w.state, title: "t", note: ("n", "n"))
        }
        #expect(throws: ChatFilesError.protected(w.claude + "/" + items[0].path)) {
            _ = try guarded.prepare(items, state: w.state, title: "t", note: ("n", "n"))
        }
        try FileManager.default.createSymbolicLink(atPath: w.root + "/link", withDestinationPath: w.claude)
        #expect(ChatFiles(claude: w.root + "/link", protected: [w.claude]).find([id])[id] == .failure(.protected(w.root + "/link")))
        try FileManager.default.createDirectory(atPath: w.root + "/half", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: w.root + "/half/projects", withDestinationPath: w.claude + "/projects")
        #expect(ChatFiles(claude: w.root + "/half", protected: [w.claude]).find([id])[id] == .failure(.protected(w.root + "/half/projects")))
    }
}
