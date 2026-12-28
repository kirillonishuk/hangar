import AppKit
import Exec
import FileOps
import Foundation
import Git
import PDFKit
import SwiftUI
import Testing
@testable import HangarUI
import TestSupport
import Workspace

/// The tree's selection, keys, drop rules and rows (HD-175).
@MainActor @Suite struct ExplorerRulesTests {
    @Test func clicksChooseRows() {
        let rows = ["a", "b", "c", "d"]
        var now = treeClick("b", command: false, shift: false, rows: rows, now: TreeSelection(rows: ["d"], cursor: "d", anchor: "d"))
        #expect(now == TreeSelection(rows: ["b"], cursor: "b", anchor: "b"))
        now = treeClick("d", command: false, shift: true, rows: rows, now: now)
        #expect(now == TreeSelection(rows: ["b", "c", "d"], cursor: "d", anchor: "b"))
        now = treeClick("a", command: false, shift: true, rows: rows, now: now)
        #expect(now.rows == ["a", "b"] && now.anchor == "b")
        now = treeClick("d", command: true, shift: false, rows: rows, now: now)
        #expect(now.rows == ["a", "b", "d"])
        now = treeClick("a", command: true, shift: false, rows: rows, now: now)
        #expect(now.rows == ["b", "d"])
        // The anchor's row is gone: ⇧ is a plain click.
        #expect(treeClick("c", command: false, shift: true, rows: rows, now: TreeSelection(rows: [], cursor: nil, anchor: "x")).rows == ["c"])
    }

    @Test func keysByCode() {
        #expect(explorerKey(keyCode: 120, modifiers: []) == .rename)
        #expect(explorerKey(keyCode: 51, modifiers: .command) == .delete && explorerKey(keyCode: 51, modifiers: []) == nil)
        #expect(explorerKey(keyCode: 9, modifiers: [.command]) == .paste && explorerKey(keyCode: 9, modifiers: [.command, .option]) == nil)
        #expect(explorerKey(keyCode: 126, modifiers: [.shift, .function, .numericPad]) == .extendUp)
        // Only F2 is shared with the app's table: there it renames the chat.
        let shared = ExplorerKey.allCases.filter { shortcut(keyCode: $0.key.code, modifiers: $0.key.mods) != nil }
        #expect(shared == [.rename])
    }

    @Test func dropRules() {
        #expect(dropAction(["a.txt"], into: "d", option: false) == .move)
        #expect(dropAction(["a.txt"], into: "d", option: true) == .copy)
        #expect(dropAction(["d/a.txt"], into: "d", option: false) == nil)  // already there
        #expect(dropAction(["d/a.txt"], into: "d", option: true) == .copy)
        #expect(dropAction(["d/a.txt", "b"], into: "d", option: false) == .move)
        #expect(dropAction(["d/a.txt"], into: "", option: false) == .move)
        #expect(dropAction(["d"], into: "d", option: false) == nil)
        #expect(dropAction(["d"], into: "d/e", option: true) == nil)
        #expect(dropAction(["d"], into: "de", option: false) == .move)
        #expect(dropAction(nil, into: "d", option: false) == .copy)  // from Finder
    }

    @Test func fieldOfANewItemIsFirstInItsFolder() {
        let rows = visibleRows(FileTree(paths: ["src/a.ts", "src/b.ts", "z.txt"]), expanded: ["src"])
        let ids = { (e: ExplorerModel.Edit?) in explorerItems(rows, edit: e).map(\.id) }
        #expect(ids(nil) == ["src", "src/a.ts", "src/b.ts", "z.txt"])
        #expect(ids(.create(folder: "", isDir: true)).first == ExplorerItem.fieldId)
        #expect(ids(.create(folder: "src", isDir: false)) == ["src", ExplorerItem.fieldId, "src/a.ts", "src/b.ts", "z.txt"])
        #expect(explorerItems(rows, edit: .create(folder: "src", isDir: false))[1] == .field(depth: 1, isDir: false))
        #expect(ids(.rename("z.txt")) == ids(nil))
    }

    @Test func undoEntries() {
        let m = ExplorerModel()
        let first = m.remember([.madeFolder("a")], root: "/r"), second = m.remember([.madeFolder("b"), .madeFolder("c")], root: "/r")
        #expect(m.undoEntry(nil, root: "/other") == nil && m.undoEntry(first, root: "/r")?.steps == [.madeFolder("a")])
        m.tookBack(second, root: "/r", left: [.madeFolder("b")])  // half of it
        #expect(m.undoEntry(nil, root: "/r")?.id == second && m.undoEntry(nil, root: "/r")?.steps == [.madeFolder("b")])
        m.tookBack(second, root: "/r", left: [])
        #expect(m.undoEntry(second, root: "/r") == nil && m.undoEntry(nil, root: "/r")?.id == first)
        for _ in 0..<60 { m.remember([.madeFolder("c")], root: "/r") }
        var count = 0
        while let entry = m.undoEntry(nil, root: "/r") { m.tookBack(entry.id, root: "/r", left: []); count += 1 }
        #expect(count == ExplorerModel.undoLimit && !m.hasUndo(root: "/r"))
    }

    /// A late «exited» of the row left doesn't clear the row entered.
    @Test func dropTargetFollowsTheLastRow() {
        let m = ExplorerModel()
        m.dragOver("d", folder: "d", open: nil)
        m.dragOver("d/x", folder: "d", open: nil)
        m.dragLeft("d")
        #expect(m.dropTarget == "d")
        m.dragOver("e", folder: nil, open: nil)
        #expect(m.dropTarget == nil)
        m.dragLeft("e")
        #expect(m.dropTarget == nil)
    }
}

/// Whole operations on temporary repositories, with a Trash and a pasteboard of their own.
@MainActor @Suite struct ExplorerFlowTests {
    @MainActor fileprivate final class World {
        let repo: TempRepo
        let app: AppState
        let task: UUID
        var toasts: [String] = []
        var sheets: [(title: String, info: String)] = []
        var undo: (() -> Void)?
        var root: String { repo.repo }
        var model: InspectorModel { app.inspector }

        init(_ files: [String]) async throws {
            repo = try await TempRepo.offMain()
            for file in files {
                let url = URL(fileURLWithPath: repo.repo + "/" + file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try ("text of " + file).write(to: url, atomically: false, encoding: .utf8)
            }
            var s = WorkspaceState()
            task = s.addTask(projectId: s.addProject(name: "app", path: repo.repo), name: "a")
            s.select(taskId: task)
            let dir = URL(fileURLWithPath: repo.root + "/state"), bin = repo.root + "/trash"
            for d in [dir.path, bin] { try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true) }
            app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("c.toml"))
            app.fileTrash = { path in
                let to = bin + "/" + UUID().uuidString
                try FileManager.default.moveItem(atPath: path, toPath: to)
                return to
            }
            app.pasteboard = NSPasteboard(name: .init("hg-test-" + UUID().uuidString))
            app.showToast = { [weak self] in self?.toasts.append($0) }
            app.undoToast = { [weak self] in self?.toasts.append($0); self?.undo = $1 }
            app.confirmDestructive = { [weak self] title, info, _, then in self?.sheets.append((title, info)); then() }
            model.show(taskId: task, root: repo.repo, baseBranch: { nil })
            await model.settled()
        }

        func done() async { await model.explorer.running?.value; await model.settled() }
        func close() { app.pasteboard.releaseGlobally(); repo.cleanup() }
        func read(_ path: String) -> String? { try? String(contentsOfFile: root + "/" + path, encoding: .utf8) }
        func listed(_ path: String) -> Bool { model.tree.children(of: parentFolder(path))?.contains { $0.path == path } == true }
        var files: [String] {
            app.state.tasks.flatMap(\.tabs).flatMap(\.root.leaves).compactMap { $0.kind == .editor ? $0.openFile.map { String($0.dropFirst(root.count + 1)) } : nil }
        }
        /// As ↩ in the inline field.
        func commit(_ text: String) async {
            if let edit = model.explorer.edit { app.commitEdit(edit, text) }
            await done()
        }
    }

    @Test func createsInTheChosenFolderAndOpensTheFile() async throws {
        let w = try await World(["src/a.ts"])
        defer { w.close() }
        w.model.cursor = "src/a.ts"
        #expect(w.app.explorerFolder == "src")
        w.app.beginCreate(isDir: false)
        #expect(w.model.explorer.edit == .create(folder: "src", isDir: false) && w.model.expanded.contains("src"))
        #expect(w.app.nameProblem(.create(folder: "src", isDir: false), "a.ts") != nil)
        await w.commit("lib/b.ts")
        #expect(w.read("src/lib/b.ts") == "" && w.listed("src/lib/b.ts") && w.model.explorer.edit == nil)
        #expect(w.files == ["src/lib/b.ts"] && w.model.cursor == "src/lib/b.ts" && w.model.expanded.contains("src/lib"))
        // ⌘Z: the untouched file and folder go, its tab too.
        #expect(w.app.perform(.undo, repeated: false))
        await w.done()
        #expect(!w.listed("src/lib") && w.files.isEmpty && w.toasts.isEmpty)
    }

    /// `ls-files` doesn't know an empty folder; it shows and stays, a git-ignored one doesn't appear by itself.
    @Test func emptyFolderIsListed() async throws {
        let w = try await World(["src/a.ts", ".gitignore", "logs/x.log", "node_modules/m/i.js"])
        defer { w.close() }
        try "node_modules\n*.log\n".write(toFile: w.root + "/.gitignore", atomically: false, encoding: .utf8)
        w.model.cursor = nil
        w.app.beginCreate(isDir: true)
        await w.commit("empty")
        #expect(w.listed("empty") && w.model.tree.children(of: "empty") == [])
        try FileManager.default.createDirectory(atPath: w.root + "/src/deep/er", withIntermediateDirectories: true)
        w.model.collapse("src")  // opened by itself for the new file in it
        w.model.refresh(.all)
        await w.model.settled()
        #expect(w.listed("empty") && !w.listed("logs") && !w.listed("node_modules") && !w.listed("src/deep"))
        // Another folder is looked into when it opens; nothing polls.
        w.model.expand("src")
        #expect(await waitUntil { w.listed("src/deep") })
        w.model.expand("src/deep")
        #expect(await waitUntil { w.listed("src/deep/er") })
        w.model.refresh(.all)
        await w.model.settled()
        #expect(w.listed("src/deep/er"))
    }

    @Test func renameMovesTabsAndOpenFolders() async throws {
        let w = try await World(["src/lib/a.ts", "src/lib/b.ts"])
        defer { w.close() }
        w.app.openInEditor(path: w.root + "/src/lib/a.ts", line: 3)
        w.app.openInEditor(path: realPath(w.root) + "/src/lib/b.ts", line: nil)
        w.model.expand("src/lib")
        w.app.beginRename("src/lib")
        #expect(w.app.nameProblem(.rename("src/lib"), "LIB") == nil && w.app.nameProblem(.rename("src/lib"), "x/y") != nil)
        await w.commit("core")
        #expect(w.listed("src/core/a.ts") && !w.listed("src/lib") && w.model.expanded.contains("src/core") && w.model.cursor == "src/core")
        let paths = w.app.state.tasks[0].tabs.flatMap(\.root.leaves).compactMap(\.openFile)
        #expect(paths == [w.root + "/src/core/a.ts", realPath(w.root) + "/src/core/b.ts"])
        #expect(w.app.state.tasks[0].tabs[0].root.leaves[0].editorFileList == [EditorFile(path: w.root + "/src/core/a.ts", line: 3, column: 1)])
        w.app.undoFiles()
        await w.done()
        #expect(w.app.state.tasks[0].tabs[0].root.leaves[0].openFile == w.root + "/src/lib/a.ts" && w.listed("src/lib/b.ts"))
    }

    /// The index keeps the old name of what was moved without git: gone from the tree, and a case-only rename shows.
    @Test func trackedFilesFollowTheDisk() async throws {
        let w = try await World(["docs/a.md", "docs/in/b.md", "readme.md"])
        defer { w.close() }
        try await RemoteHostsTests.offMain { [repo = w.repo] in
            try repo.git("add", "-A", in: repo.repo)
            try repo.git("commit", "-q", "-m", "s", in: repo.repo)
        }
        w.app.beginRename("docs")
        await w.commit("papers")
        #expect(w.listed("papers/a.md") && !w.listed("docs"))
        w.app.undoFiles()
        await w.done()
        #expect(w.listed("docs/a.md") && !w.listed("papers"))
        w.app.beginRename("readme.md")
        await w.commit("README.md")
        #expect(w.listed("README.md") && !w.listed("readme.md"))
        w.app.beginRename("docs")
        await w.commit("Docs")
        #expect(w.listed("Docs") && !w.listed("docs") && w.listed("Docs/in/b.md"))
    }

    @Test func deleteAsksWarnsAndCanBeTakenBack() async throws {
        let w = try await World(["src/a.ts", "src/b.ts", "c.ts"])
        defer { w.close() }
        w.app.openInEditor(path: w.root + "/src/a.ts", line: nil)
        w.app.editorUnsaved = { [root = w.root] _ in [root + "/src/a.ts"] }
        w.model.select(["src", "src/b.ts", "c.ts"], cursor: "c.ts", anchor: "src")
        #expect(w.app.perform(.delete, repeated: false))
        await w.done()
        #expect(w.sheets.count == 1 && w.sheets[0].info.contains("a.ts"))
        #expect(w.read("src/a.ts") == nil && w.read("c.ts") == nil && w.files.isEmpty)
        w.app.editorUnsaved = { _ in [] }
        let undo = try #require(w.undo)
        undo()
        await w.done()
        #expect(w.read("src/a.ts") == "text of src/a.ts" && w.read("c.ts") != nil && w.model.selection == ["src", "c.ts"])
        #expect(!w.app.perform(.undo, repeated: false))  // taken back already
    }

    @Test func moveAsksBeforeReplacing() async throws {
        let w = try await World(["a.ts", "to/a.ts", "b.ts"])
        defer { w.close() }
        w.app.openInEditor(path: w.root + "/to/a.ts", line: nil)
        w.app.openInEditor(path: w.root + "/a.ts", line: nil)
        let confirm = w.app.confirmDestructive
        w.app.confirmDestructive = { _, _, _, _ in }  // «Отмена»
        w.app.moveFiles(["a.ts", "b.ts"], to: "to")
        await w.done()
        #expect(w.read("to/a.ts") == "text of to/a.ts" && w.read("b.ts") != nil)
        w.app.confirmDestructive = confirm
        w.app.moveFiles(["a.ts", "b.ts"], to: "to")
        await w.done()
        #expect(w.sheets.count == 1 && w.read("to/a.ts") == "text of a.ts" && w.read("a.ts") == nil)
        #expect(w.files == ["to/a.ts"])  // the replaced file's tab closed, the moved one's followed
        w.app.undoFiles()
        await w.done()
        #expect(w.read("to/a.ts") == "text of to/a.ts" && w.read("a.ts") == "text of a.ts" && w.files == ["a.ts"])
    }

    /// The sheet asked about `a.ts` only; `b.ts` appeared while it was open. Neither is touched, nor their tabs.
    @Test func aNameThatAppearsBehindTheSheetIsKept() async throws {
        let w = try await World(["a.ts", "b.ts", "to/a.ts"])
        defer { w.close() }
        w.app.confirmDestructive = { [root = w.root] _, _, _, then in
            try? "agent".write(toFile: root + "/to/b.ts", atomically: false, encoding: .utf8)
            then()
        }
        w.app.openInEditor(path: w.root + "/to/b.ts", line: nil)
        w.app.moveFiles(["a.ts", "b.ts"], to: "to")
        await w.done()
        #expect(w.read("to/a.ts") == "text of to/a.ts" && w.read("to/b.ts") == "agent" && w.read("b.ts") == "text of b.ts")
        #expect(w.files == ["to/b.ts"] && w.toasts.count == 1 && w.toasts[0].contains("b.ts"))
    }

    @Test func cutCopyPaste() async throws {
        let w = try await World(["a.ts", "d/x.ts"])
        defer { w.close() }
        #expect(!w.app.perform(.paste, repeated: false))  // nothing to paste: the key goes on
        w.model.cursor = "a.ts"
        #expect(w.app.perform(.copy, repeated: false) && w.app.filePasteboard == [w.root + "/a.ts"])
        #expect(w.app.perform(.paste, repeated: false))
        await w.done()
        #expect(w.read("a 2.ts") == "text of a.ts")
        // A folder pasted onto itself goes beside it.
        w.model.cursor = "d"
        _ = w.app.perform(.copy, repeated: false)
        _ = w.app.perform(.paste, repeated: false)
        await w.done()
        #expect(w.read("d 2/x.ts") == "text of d/x.ts")
        w.model.cursor = "a.ts"
        _ = w.app.perform(.cut, repeated: false)
        #expect(w.model.explorer.isCut("a.ts", root: w.root) && w.read("a.ts") != nil)
        w.app.pasteFiles(into: "d")
        await w.done()
        #expect(w.read("d/a.ts") == "text of a.ts" && w.read("a.ts") == nil && w.model.explorer.cut == nil)
        #expect(w.app.filePasteboard.isEmpty && !w.app.perform(.paste, repeated: false) && w.toasts.isEmpty)
        // Something else was copied since the cut (in Finder): that is pasted, the cut row stays.
        w.model.cursor = "d/a.ts"
        _ = w.app.perform(.cut, repeated: false)
        w.app.pasteboard.clearContents()
        w.app.pasteboard.writeObjects([URL(fileURLWithPath: w.root + "/a 2.ts") as NSURL])
        w.app.pasteFiles(into: "")
        await w.done()
        #expect(w.read("a 2 2.ts") != nil && w.read("d/a.ts") != nil)
    }

    /// Only a paste that worked spends the cut, and only our own files leave the pasteboard.
    @Test func cutIsKeptUntilItIsPasted() async throws {
        let w = try await World(["a.ts", "b.ts", "d/a.ts"])
        defer { w.close() }
        w.app.copyToPasteboard(["a.ts", "b.ts"], cut: true)
        let confirm = w.app.confirmDestructive
        w.app.confirmDestructive = { _, _, _, _ in }  // «Отмена»
        w.app.pasteFiles(into: "d")
        await w.done()
        #expect(w.model.explorer.isCut("a.ts", root: w.root) && w.app.filePasteboard.count == 2)
        w.app.confirmDestructive = confirm
        // `b.ts` is taken half-way: `a.ts` moved, `b.ts` is still cut and goes with the next paste.
        let trash = w.app.fileTrash
        w.app.fileTrash = { [root = w.root] path in
            try "agent".write(toFile: root + "/d/b.ts", atomically: false, encoding: .utf8)
            return try trash(path)
        }
        w.app.pasteFiles(into: "d")
        await w.done()
        #expect(w.read("d/a.ts") == "text of a.ts" && w.model.explorer.cut?.paths == ["b.ts"])
        try FileManager.default.removeItem(atPath: w.root + "/d/b.ts")
        w.app.pasteFiles(into: "d")
        // Copied elsewhere while the files move: that stays on the pasteboard.
        w.app.pasteboard.clearContents()
        w.app.pasteboard.setString("text", forType: .string)
        await w.done()
        #expect(w.read("d/b.ts") == "text of b.ts" && w.model.explorer.cut == nil && w.app.pasteboard.string(forType: .string) == "text")
    }

    @Test func undoKeepsUnsavedTyping() async throws {
        let w = try await World(["a.ts"])
        defer { w.close() }
        w.app.beginCreate(isDir: false, in: "")
        await w.commit("n.ts")
        w.app.editorUnsaved = { [root = w.root] _ in [root + "/n.ts"] }
        w.app.undoFiles()
        await w.done()
        #expect(w.read("n.ts") == "" && w.files == ["n.ts"] && w.toasts.count == 1)
        // Refused, not forgotten: the next ⌘Z is still about `n.ts`.
        w.app.editorUnsaved = { _ in [] }
        w.app.undoFiles()
        await w.done()
        #expect(w.read("n.ts") == nil && w.read("a.ts") != nil && w.files.isEmpty)
    }

    /// The disk refuses the last undo: an older operation isn't undone in its place, and it can be tried again.
    @Test func refusedUndoStaysTheNext() async throws {
        let w = try await World(["a.ts", "b.ts"])
        defer { w.close() }
        w.app.beginRename("a.ts")
        await w.commit("a1.ts")
        w.app.beginRename("b.ts")
        await w.commit("b1.ts")
        try "agent".write(toFile: w.root + "/b.ts", atomically: false, encoding: .utf8)
        for _ in 0..<2 {
            w.app.undoFiles()
            await w.done()
        }
        #expect(w.read("a1.ts") != nil && w.read("b.ts") == "agent" && w.read("b1.ts") == "text of b.ts" && w.toasts.count == 2)
        try FileManager.default.removeItem(atPath: w.root + "/b.ts")
        w.app.undoFiles()
        await w.done()
        #expect(w.read("b.ts") == "text of b.ts" && w.read("a1.ts") != nil)
        w.app.undoFiles()
        await w.done()
        #expect(w.read("a.ts") == "text of a.ts")
    }

    /// What was written since can't be undone, ever: said once, then ⌘Z goes on to the operation before.
    @Test func anUndoThatCannotWorkIsDropped() async throws {
        let w = try await World(["a.ts"])
        defer { w.close() }
        w.app.beginRename("a.ts")
        await w.commit("a1.ts")
        w.app.beginCreate(isDir: false, in: "")
        await w.commit("n.ts")
        try "typed".write(toFile: w.root + "/n.ts", atomically: false, encoding: .utf8)
        w.app.undoFiles()
        await w.done()
        #expect(w.read("n.ts") == "typed" && w.read("a1.ts") != nil && w.toasts.count == 1)
        w.app.undoFiles()
        await w.done()
        #expect(w.read("a.ts") == "text of a.ts" && w.read("n.ts") == "typed")
        // Half undone (`d.ts` came back, `c.ts` is no longer in the Trash): the rest can't be, so it goes too.
        for name in ["c.ts", "d.ts"] { try name.write(toFile: w.root + "/" + name, atomically: false, encoding: .utf8) }
        let bin = w.repo.root + "/trash"
        w.app.fileTrash = { path in
            let to = bin + "/" + lastName(path), dir = (to as NSString).deletingPathExtension
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: path, toPath: dir + "/x")
            return dir + "/x"
        }
        w.app.requestDelete(["c.ts", "d.ts"])
        await w.done()
        chmod(bin + "/c", 0)
        defer { chmod(bin + "/c", 0o755) }
        w.app.undoFiles()
        await w.done()
        #expect(w.read("d.ts") == "d.ts" && w.read("c.ts") == nil && w.toasts.last?.contains("c.ts") == true)
        #expect(!w.model.explorer.hasUndo(root: w.root))
    }

    /// `readme.md` over an open `README.md` with unsaved text: the question names it, its tab closes.
    @Test func replacingAnotherCaseWarnsAndClosesTheTab() async throws {
        let w = try await World(["readme.md", "to/README.md"])
        defer { w.close() }
        guard w.read("to/readme.md") != nil else { return }  // a case-sensitive disk
        w.app.openInEditor(path: w.root + "/to/README.md", line: nil)
        w.app.editorUnsaved = { [root = w.root] _ in [root + "/to/README.md"] }
        w.app.moveFiles(["readme.md"], to: "to")
        await w.done()
        #expect(w.sheets.count == 1 && w.sheets[0].title.contains("README.md") && w.sheets[0].info.components(separatedBy: "README.md").count > 2)
        #expect(w.files.isEmpty && w.read("to/readme.md") == "text of readme.md")
    }

    /// Tabs opened under another spelling (a link in a terminal) are the same files: the question names the unsaved one,
    /// replaced and deleted close, moved follow. A saved buffer must never land in the file that took the name.
    @Test func tabsOfAnotherSpellingAreTheSameFile() async throws {
        let w = try await World(["readme.md", "to/README.md", "Dir/a.ts", "Dir/b.ts"])
        defer { w.close() }
        guard w.read("to/readme.md") != nil else {
            // A case-sensitive disk: two files, and only the deleted one's tab closes.
            try "x".write(toFile: w.root + "/README.md", atomically: false, encoding: .utf8)
            for name in ["readme.md", "README.md"] { w.app.openInEditor(path: w.root + "/" + name, line: nil) }
            w.app.requestDelete(["README.md"])
            await w.done()
            #expect(w.files == ["readme.md"] && w.read("readme.md") == "text of readme.md")
            return
        }
        w.app.openInEditor(path: w.root + "/TO/readme.md", line: nil)
        w.app.openInEditor(path: w.root + "/README.MD", line: nil)
        w.app.editorUnsaved = { [root = w.root, app = w.app] id in
            app.state.tasks[0].tabs.flatMap(\.root.leaves).contains { $0.id == id && $0.openFile == root + "/TO/readme.md" } ? [root + "/TO/readme.md"] : []
        }
        w.app.moveFiles(["readme.md"], to: "to")
        await w.done()
        #expect(w.sheets.count == 1 && w.sheets[0].info.components(separatedBy: "readme.md").count == 2)
        #expect(w.files.count == 1 && w.files[0].hasSuffix("to/readme.md") && w.read("to/readme.md") == "text of readme.md")
        w.app.editorUnsaved = { [root = w.root] _ in [root + "/dir/A.ts"] }
        w.app.openInEditor(path: w.root + "/dir/A.ts", line: nil)
        w.app.beginRename("Dir")
        await w.commit("Lib")
        #expect(w.files.last?.hasSuffix("Lib/a.ts") == true)
        w.app.requestDelete(["to", "Lib"])
        await w.done()
        #expect(w.sheets.last?.info.contains("A.ts") == true && w.files.isEmpty)
        // The diff's unsaved text too.
        try "x".write(toFile: w.root + "/Notes.md", atomically: false, encoding: .utf8)
        w.app.diffUnsavedPaths = { [root = w.root] in [root + "/notes.md"] }
        w.app.requestDelete(["Notes.md"])
        await w.done()
        #expect(w.read("Notes.md") == "x" && w.toasts.last?.contains("notes.md") == true)
    }

    @Test func diskPathIsTheDirectoryEntry() throws {
        let dir = realPath(NSTemporaryDirectory()) + "/hg-disk-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir + "/Sub", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "x".write(toFile: dir + "/Sub/README.md", atomically: false, encoding: .utf8)
        #expect(link(dir + "/Sub/README.md", dir + "/Sub/hard.md") == 0 && symlink("README.md", dir + "/Sub/Link.md") == 0)
        #expect(diskPath(dir + "/Sub/README.md") == dir + "/Sub/README.md" && diskPath(dir + "/Sub/hard.md") == dir + "/Sub/hard.md")
        #expect(diskPath(dir + "/Sub/Link.md") == dir + "/Sub/Link.md" && diskPath(dir + "/none") == dir + "/none")
        // Links of one name in two folders: whichever the kernel saw last, each path is its own.
        try FileManager.default.createDirectory(atPath: dir + "/Other", withIntermediateDirectories: true)
        #expect(link(dir + "/Sub/README.md", dir + "/Other/README.md") == 0)
        for folder in ["Sub", "Other", "Sub"] { #expect(diskPath(dir + "/" + folder + "/README.md") == dir + "/" + folder + "/README.md") }
        guard FileManager.default.fileExists(atPath: dir + "/sub") else { return }  // a case-sensitive disk
        #expect(diskPath(dir + "/sub/readme.MD") == dir + "/Sub/README.md" && diskPath(dir + "/sub/link.md") == dir + "/Sub/Link.md")
    }

    /// ⌘Z while an operation runs: the key is the tree's but takes nothing back; a toast's «Вернуть» waits for its turn.
    @Test func undoWaitsForTheOperationInFlight() async throws {
        let w = try await World(["a.ts", "b.ts", "c.ts"])
        defer { w.close() }
        w.app.requestDelete(["c.ts"])
        await w.done()
        let undo = try #require(w.undo)
        w.app.beginRename("a.ts")
        await w.commit("a1.ts")
        w.app.duplicateFiles(["b.ts"])
        #expect(w.app.perform(.undo, repeated: false))
        undo()
        await w.done()
        #expect(await waitUntil { w.read("c.ts") != nil })
        await w.done()
        #expect(w.read("a1.ts") != nil && w.read("b 2.ts") != nil)
        #expect(w.app.perform(.undo, repeated: false))
        await w.done()
        #expect(w.read("a1.ts") != nil && w.read("b 2.ts") == nil)
    }

    @Test func diffEditsBlockAMove() async throws {
        let w = try await World(["d/a.ts", "to/b.ts"])
        defer { w.close() }
        w.app.diffUnsavedPaths = { [root = w.root] in [root + "/d/a.ts"] }
        w.app.moveFiles(["d"], to: "to")
        w.app.requestDelete(["d"])
        w.app.beginRename("d")
        await w.commit("e")
        #expect(w.read("d/a.ts") != nil && w.sheets.isEmpty && w.toasts.count == 3)
    }

    /// The owner's report: folders collapsed, another project's chat shown, back again — they were open anew (those with
    /// changed files opened by themselves on every load).
    @Test func openFoldersAreKeptPerChat() async throws {
        let w = try await World(["src/deep/a.ts", "src/b.ts", "docs/c.md"]), other = try await World(["src/deep/x.ts"])
        defer { w.close(); other.close() }
        let model = w.model
        var added: [UUID] = []
        w.app.perform { s in
            let p = s.addProject(name: "other", path: other.root)
            added = [s.addTask(projectId: p, name: "x"), s.addTask(projectId: s.projects[0].id, name: "twin")]
        }
        w.app.perform { $0.select(taskId: w.task) }
        let second = added[0], twin = added[1]
        func show(_ id: UUID, _ root: String) async {
            model.show(taskId: id, root: root, baseBranch: { nil })
            await model.settled()
        }
        #expect(model.changes?.files.isEmpty == false && model.expanded.isEmpty)  // changed files open nothing
        model.expand("docs"); model.expand("src"); model.expand("src/deep")
        model.collapse("src")
        model.cursor = "docs/c.md"
        await show(second, other.root)
        #expect(model.expanded.isEmpty && model.cursor == nil)
        model.expand("src")
        await show(w.task, w.root)
        #expect(model.expanded == ["docs", "src/deep"] && model.cursor == "docs/c.md" && model.selection == ["docs/c.md"])
        model.refresh(.all)
        await model.settled()
        #expect(!model.expanded.contains("src"))
        // «Свернуть все» is remembered too; another chat on the same folder has its own.
        model.collapseAll()
        await show(twin, w.root)
        model.expand("src")
        await show(w.task, w.root)
        #expect(model.expanded.isEmpty)
        // A folder renamed here is open under its new name there.
        w.app.beginRename("src")
        await w.commit("lib")
        await show(twin, w.root)
        #expect(model.expanded == ["lib"])
        await show(second, other.root)
        #expect(model.expanded == ["src"])
        // Saved with the state, without the click writing anything; an archived chat drops it.
        await show(w.task, w.root)
        model.expand("docs")
        func saved(_ id: UUID) -> [String]? { w.app.savedState.tasks.first { $0.id == id }?.openFolders }
        #expect(w.app.state.tasks.allSatisfy { $0.openFolders == nil } && saved(w.task) == ["docs"] && saved(twin) == ["lib"])
        w.app.perform { $0.archiveTask(id: w.task) }
        #expect(saved(w.task) == nil && saved(second) == ["src"])
        await show(second, other.root)
        w.app.perform { _ in }
        #expect(Set(model.openFolders.keys) == [second, twin])
    }

    @Test func savedOpenFoldersComeBack() async throws {
        let w = try await World(["src/a.ts"])
        defer { w.close() }
        let model = InspectorModel()
        model.show(taskId: UUID(), root: w.root, openFolders: ["src"], baseBranch: { nil })
        await model.settled()
        #expect(model.expanded == ["src"])
    }

    /// An agent writes all the time, so loads never stop: operations still finish, one after another, on a fresh tree.
    /// The bound is a number of loads, not a time: an operation waiting for quiet would see them go on for ever, and the
    /// parallel suites stretch each one to seconds.
    @Test func operationsEndWhileTheTreeKeepsReloading() async throws {
        let w = try await World(["a.ts"])
        defer { w.close() }
        var writing = true, loads = 0
        w.model.onStatusLoad = { [weak model = w.model] _ in
            loads += 1
            if loads == 500 { writing = false; Issue.record("the operation waits for the loads to stop") }
            Task { if writing { model?.refresh(.all) } }
        }
        w.model.refresh(.all)
        for name in ["b.ts", "c.ts", "d.ts"] {
            w.app.beginRename(w.model.cursor ?? "a.ts")
            if let edit = w.model.explorer.edit { w.app.commitEdit(edit, name) }
            await w.model.explorer.running?.value
            #expect(w.listed(name) && w.model.cursor == name && w.model.explorer.edit == nil && w.model.loading != nil)
        }
        writing = false
        await w.done()
    }

    @Test func ignoredResultIsExplained() async throws {
        let w = try await World(["a.ts"])
        defer { w.close() }
        try "*.log\n".write(toFile: w.root + "/.gitignore", atomically: false, encoding: .utf8)
        w.app.beginCreate(isDir: false, in: "")
        await w.commit("x.log")
        #expect(w.read("x.log") == "" && w.toasts.count == 1 && w.toasts[0].contains("x.log"))
    }

    /// A server's project has none of it.
    @Test func remoteProjectHasNoFileOperations() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hg-explorer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var s = WorkspaceState()
        let t = s.addTask(projectId: s.addRemoteProject(name: "app", host: "box", path: "/srv/app"), name: "a")
        s.select(taskId: t)
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("c.toml"))
        app.inspector.show(taskId: t, root: "/srv/app", git: { Git(repo: $0, runner: Runner { _, _ in throw CancellationError() }) }, remote: true, baseBranch: { nil })
        #expect(app.explorerRoot == nil)
        app.beginCreate(isDir: false)
        #expect(app.inspector.explorer.edit == nil && !app.perform(.paste, repeated: false) && !app.perform(.rename, repeated: false))
    }

    /// The tab on screen shows its file again after a rename, not an empty editor.
    @Test func renamedFileStaysOnScreen() async throws {
        let w = try await World(["a.ts"])
        defer { w.close() }
        w.app.openInEditor(path: w.root + "/a.ts", line: nil)
        let leaf = try #require(w.app.state.tasks[0].tabs.first?.root.leaves.first?.id)
        let host = EditorHost(minimap: false, appearance: EditorAppearance(w.app.config))
        defer { host.tearDown() }
        let pane = EditorPane(leafId: leaf, app: w.app, host: host)
        let window = OpenWindow(showing: pane)
        defer { pane.tearDown(); window.close() }
        w.app.editorPane = { $0 == leaf ? pane : nil }
        host.show(pane, page: 0)
        func shows(_ name: String) async -> Bool {
            let js = "return monaco.editor.getEditors().map((e) => e.getModel()).filter((m) => m).map((m) => m.uri.path + '|' + m.getValue()).join()"
            let text = try? await host.page(0).webView.callAsyncJavaScript(js, contentWorld: .page) as? String
            return text?.hasSuffix("/" + name + "|text of a.ts") == true
        }
        try #require(await waitUntil { await shows("a.ts") })
        w.app.beginRename("a.ts")
        await w.commit("b.ts")
        #expect(await waitUntil(polls: 500) { await shows("b.ts") })
    }

    /// An unsaved buffer goes with its renamed file: the text stays, still unsaved, and is saved to the new path.
    @Test func unsavedBufferFollowsItsFile() async throws {
        let w = try await World(["a.ts"])
        defer { w.close() }
        w.app.openInEditor(path: w.root + "/a.ts", line: nil)
        let leaf = try #require(w.app.state.tasks[0].tabs.first?.root.leaves.first?.id)
        let host = EditorHost(minimap: false, appearance: EditorAppearance(w.app.config))
        defer { host.tearDown() }
        let pane = EditorPane(leafId: leaf, app: w.app, host: host)
        defer { pane.tearDown() }
        w.app.editorPane = { $0 == leaf ? pane : nil }
        w.app.editorUnsaved = { $0 == leaf ? pane.unsaved : [] }
        let page = host.page(0), old = w.root + "/a.ts", new = w.root + "/b.txt"
        let window = OpenWindow(showing: page.webView)
        defer { window.close() }
        try #require(await waitUntil { page.isReady })
        try #require(await waitUntil { await page.text(of: leaf.uuidString) == "text of a.ts" })
        pane.session.adopt(path: old, text: "unsaved", file: EditorSession.File(stamp: pane.session.files[old]?.stamp, dirty: true), line: nil, column: nil)
        #expect(pane.unsaved == [old])
        w.app.beginRename("a.ts")
        await w.commit("b.txt")
        try #require(await waitUntil { pane.unsaved == [new] })
        #expect(await waitUntil { await page.text(of: leaf.uuidString) == "unsaved" })
        #expect(w.read("b.txt") == "text of a.ts" && w.read("a.ts") == nil)
        pane.handle(.save(file: new, text: "unsaved"))
        #expect(await waitUntil { w.read("b.txt") == "unsaved" && pane.unsaved.isEmpty })
        #expect(w.read("a.ts") == nil)
        // ⌘S at any moment of a rename, also with the pane on its way to the other page: never the old path, no question.
        for (from, to, page) in [("b.txt", "c.txt", nil), ("c.txt", "d.txt", 1)] as [(String, String, Int?)] {
            let was = w.root + "/" + from, now = w.root + "/" + to
            pane.handle(.changed(file: was, dirty: true))
            try #require(await waitUntil { pane.unsaved == [was] })
            let late = Task { while !Task.isCancelled { pane.handle(.save(file: was, text: "late")); await Task.yield() } }
            w.app.beginRename(from)
            if let edit = w.model.explorer.edit { w.app.commitEdit(edit, to) }
            if let page { await pane.rehome(to: page) }
            await w.done()
            late.cancel()
            await late.value
            #expect(await waitUntil { pane.session.files[now] != nil })
            #expect(w.read(from) == nil && w.read(to) != nil && pane.session.files[now]?.conflict == false)
        }
        // Held while an operation runs: a save would write the old path anew.
        await pane.holdSaves()
        pane.handle(.save(file: w.root + "/d.txt", text: "held"))
        pane.releaseSaves()
        #expect(w.read("d.txt") != "held")
    }

    /// A window that is key without the app being in front, off the screen.
    fileprivate final class KeyWindow: OpenWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        override var canBecomeKey: Bool { true }
        /// A text field gets the keyboard some turns after it was asked for, as after a menu.
        var lateFields = false
        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            guard lateFields, let field = responder as? NSTextField else { return super.makeFirstResponder(responder) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { _ = super.makeFirstResponder(field) }
            return true
        }
    }

    /// The panes and the tree in a key window, the keyboard in the shown pane.
    @MainActor fileprivate final class Panes {
        let window = KeyWindow(width: 1000, height: 600)
        let area: TerminalArea
        let list: NSView
        private let model: InspectorModel

        init(_ w: World) {
            model = w.model
            w.app.keepAwake = .inert()
            w.app.perform { $0.addTab(taskId: w.task, kind: .choose) }
            area = TerminalArea(app: w.app)
            list = NSHostingView(rootView: FilesList(app: w.app, model: w.model))
            area.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
            list.frame = NSRect(x: 700, y: 0, width: 300, height: 600)
            window.contentView!.addSubview(area)
            window.contentView!.addSubview(list)
            w.app.didChange = { [area] in area.sync() }
            area.sync()
            window.orderBack(nil)
        }

        func inside(_ view: NSView) -> Bool { (window.firstResponder as? NSView)?.isDescendant(of: view) == true }

        /// The keyboard comes where `there` says and stays: Monaco and SwiftUI move it some turns after they were asked, later
        /// under load, so one look after a fixed pause may see the moment in between. No request to the tree is on its way.
        func keeps(_ there: () -> Bool) async -> Bool {
            var held = 0
            return await waitUntil {
                held = model.listFocusServed == model.listFocusRequest && there() ? held + 1 : 0
                return held == 50
            }
        }
        func keeps(_ view: NSView) async -> Bool { await keeps { inside(view) } }
    }
}

extension ExplorerFlowTests {
    fileprivate func wav() -> Data {
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        let rate: UInt32 = 8000, bytes = rate * 60 * 2
        var out = Data("RIFF".utf8)
        out += le(36 + bytes)
        out += Data("WAVEfmt ".utf8)
        out += le(UInt32(16))
        for v: UInt16 in [1, 1] { out += le(v) }
        for v in [rate, rate * 2] { out += le(v) }
        for v: UInt16 in [2, 16] { out += le(v) }
        out += Data("data".utf8)
        return out + le(bytes) + Data(count: Int(bytes))
    }

    fileprivate func pdf() throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<6 { context.beginPDFPage(nil); context.endPDFPage() }
        context.closePDF()
        return data as Data
    }

    /// ⌘-click on a printed folder (HD-173): it opens in the tree though git doesn't list it (empty), and stays the chat's.
    @Test func linkedFolderIsShownAndKept() async throws {
        let w = try await World(["a.ts"]), other = try await World(["x.ts"])
        defer { w.close(); other.close() }
        try FileManager.default.createDirectory(atPath: w.root + "/new/deep/er", withIntermediateDirectories: true)
        await w.model.reload(.all)
        w.app.perform { $0.addTab(taskId: w.task, kind: .shell) }
        let leaf = try #require(w.app.state.tasks[0].tabs.first?.root.leaves.first?.id)
        w.app.openTerminalLink("new/deep", leafId: leaf)
        #expect(w.model.expanded == ["new", "new/deep"] && w.model.cursor == "new/deep")
        #expect(await waitUntil { w.listed("new/deep/er") })
        w.model.show(taskId: UUID(), root: other.root, baseBranch: { nil })
        await w.model.settled()
        w.model.show(taskId: w.task, root: w.root, baseBranch: { nil })
        await w.model.settled()
        #expect(w.model.expanded == ["new", "new/deep"] && w.model.cursor == "new/deep")
    }

    /// Where the keyboard is. One after another: SwiftUI has one focus for the app, and each of these windows claims to be key.
    @MainActor @Suite(.serialized) struct Keyboard {
        /// One click on a file while the keyboard is in a pane (then: in the tree, then in a diff): the file opens beside,
        /// Monaco loads it, and the keyboard is the tree's, so F2 names the row.
        @Test func oneClickThenF2() async throws {
            let w = try await World(["a.ts", "b.ts", "c.ts"])
            defer { w.close() }
            let p = Panes(w), window = p.window, area = p.area, list = p.list, inside = p.inside
            defer { window.close() }
            try #require(inside(area))
            for name in ["a.ts", "b.ts", "c.ts"] {
                if name == "c.ts" {
                    w.app.openDiff(path: "a.ts")
                    try #require(await waitUntil { w.app.activeDiff != nil && inside(area) })
                    try await Task.sleep(for: .seconds(1))  // SwiftUI learns later that the list lost the keyboard; no click is that fast
                }
                w.app.openTreeFile(name, double: false)  // what a click runs: SwiftUI takes no mouse events in a test process
                #expect(w.app.activeDiff == nil)
                try #require(await waitUntil { area.shownEditor?.session.files[w.root + "/" + name]?.refused == false })
                #expect(await p.keeps(list), "\(name): \(String(describing: window.firstResponder))")
                w.app.beginRename()
                #expect(await waitUntil(polls: 500) { (window.firstResponder as? NSTextView)?.string == name },
                        "\(name): \(String(describing: window.firstResponder)) \(String(describing: w.model.explorer.edit))")
                w.app.cancelEdit(.rename(name))
                #expect(await waitUntil { inside(list) && !(window.firstResponder is NSTextView) })
            }
        }

        /// The name field left by a click elsewhere: the new file opens, the keyboard stays where the click put it.
        @Test func aNameLeftByAClickKeepsTheKeyboardThere() async throws {
            let w = try await World(["a.ts"])
            defer { w.close() }
            let p = Panes(w), clicked = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
            defer { p.window.close() }
            p.window.contentView!.addSubview(clicked)
            w.app.beginCreate(isDir: false, in: "")
            try #require(await waitUntil { (p.window.firstResponder as? NSTextView)?.isDescendant(of: p.list) == true })
            (p.window.firstResponder as? NSTextView)?.insertText("n.ts", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .seconds(1))  // SwiftUI learns the text and the focus later; no click is that fast
            _ = p.window.makeFirstResponder(clicked)
            try #require(await waitUntil { p.area.shownEditor?.session.files[w.root + "/n.ts"]?.refused == false })
            try await Task.sleep(for: .seconds(1))  // Monaco's own focus call comes after the text
            #expect(p.window.firstResponder === clicked, "\(String(describing: p.window.firstResponder))")
        }

        /// The user went to a terminal while a slow delete ran: the closed tab didn't have the keyboard, so the next one doesn't get it.
        @Test func aSlowDeleteLeavesTheKeyboardWhereTheUserWent() async throws {
            let w = try await World(["a.ts", "b.ts"])
            defer { w.close() }
            let p = Panes(w), elsewhere = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20)), go = DispatchSemaphore(value: 0)
            defer { p.window.close() }
            p.window.contentView!.addSubview(elsewhere)
            w.app.openTreeFile("b.ts", double: true)
            w.app.openTreeFile("a.ts", double: true)
            try #require(await waitUntil { p.area.shownEditor?.session.files[w.root + "/a.ts"]?.refused == false })
            let trash = w.app.fileTrash
            w.app.fileTrash = { path in go.wait(); return try trash(path) }
            defer { go.signal() }
            try await Task.sleep(for: .seconds(1))  // SwiftUI learns later that the list lost the keyboard
            #expect(p.inside(p.area))
            w.app.requestDelete(["a.ts"])
            try #require(await waitUntil { p.inside(p.list) })
            try await Task.sleep(for: .seconds(1))
            _ = p.window.makeFirstResponder(elsewhere)
            go.signal()
            await w.done()
            try await Task.sleep(for: .seconds(1))
            #expect(w.files == ["b.ts"] && p.window.firstResponder === elsewhere, "\(w.files) \(String(describing: p.window.firstResponder))")
        }

        /// A player and a document (HD-174, HD-177) as the tab of a file worked on in the tree: a click leaves the keyboard
        /// there, a double click gives it to the preview; renamed — shown again under the new name; deleted — released.
        @Test func previewsFollowTheTree() async throws {
            let w = try await World(["a.wav", "b.pdf"]), tests = ExplorerFlowTests()
            defer { w.close() }
            try tests.wav().write(to: URL(fileURLWithPath: w.root + "/a.wav"))
            try tests.pdf().write(to: URL(fileURLWithPath: w.root + "/b.pdf"))
            await w.model.reload(.all)
            let p = Panes(w)
            defer { p.window.close() }
            func path(_ name: String) -> String { w.root + "/" + name }
            func inPreview() -> Bool {
                guard let pane = p.area.shownEditor, pane.keyView !== pane.webView else { return false }
                return (p.window.firstResponder as? NSView)?.isDescendant(of: pane.keyView) == true
            }
            func settled(_ there: () -> Bool) async -> Bool { await w.done(); return await p.keeps(there) }
            func inTree() -> Bool { p.inside(p.list) }

            w.app.openTreeFile("a.wav", double: false)
            try #require(await waitUntil { p.area.shownEditor?.media?.view.playerView != nil })
            try #require(await settled(inTree))
            let player = try #require(p.area.shownEditor?.media?.view.playerView?.player)
            player.isMuted = true
            player.play()
            w.app.beginRename("a.wav")
            await w.commit("c.wav")
            try #require(await waitUntil { p.area.shownEditor?.media?.path == path("c.wav") && p.area.shownEditor?.media?.view.playerView != nil })
            #expect(await settled(inTree) && player.rate == 0 && player.currentItem == nil)
            // «Вернуть» with the keyboard in the player: it goes on to the player of the old name.
            w.app.openTreeFile("c.wav", double: true)
            #expect(await waitUntil { inPreview() })
            w.app.undoFiles(w.model.explorer.undoEntry(nil, root: w.root)?.id, root: w.root)
            try #require(await waitUntil { p.area.shownEditor?.media?.path == path("a.wav") && p.area.shownEditor?.media?.view.playerView != nil })
            #expect(await settled(inPreview), "\(String(describing: p.window.firstResponder))")
            let last = try #require(p.area.shownEditor?.media?.view.playerView?.player)
            w.app.requestDelete(["a.wav"])
            #expect(await settled(inTree) && last.currentItem == nil && w.files.isEmpty)

            w.app.openTreeFile("b.pdf", double: false)
            try #require(await waitUntil { p.area.shownEditor?.document?.view.pdf?.document?.pageCount == 6 })
            try #require(await settled(inTree))
            let view = try #require(p.area.shownEditor?.document?.view.pdf), third = try #require(view.document?.page(at: 3))
            view.layoutDocumentView()
            view.go(to: PDFDestination(page: third, at: CGPoint(x: 0, y: 400)))
            let page = p.area.shownEditor?.document?.view.place?.page
            #expect((page ?? 0) > 0)
            w.app.beginRename("b.pdf")
            await w.commit("d.pdf")
            try #require(await waitUntil { p.area.shownEditor?.document?.path == path("d.pdf") })
            #expect(await settled(inTree) && p.area.shownEditor?.document?.view.place?.page == page)
            w.app.requestDelete(["d.pdf"])
            #expect(await settled(inTree) && view.document == nil && w.files.isEmpty)
        }

        /// The field selects the name before the extension however late it gets the keyboard: from the tree (F2) and from a
        /// pane (the row's menu).
        @Test func renameSelectsTheStem() async throws {
            let w = try await World(["main.swift", "d/x.ts"])
            defer { w.close() }
            let p = Panes(w)
            defer { p.window.close() }
            for (path, stem, fromTree) in [("main.swift", 4, true), ("d", 1, true), ("main.swift", 4, false)] {
                p.window.lateFields = !fromTree
                if fromTree { w.model.requestListFocus(.files) } else { p.area.focusActiveLeaf() }
                try #require(await waitUntil { p.inside(fromTree ? p.list : p.area) })
                w.app.beginRename(path)
                #expect(await waitUntil(polls: 200) { (p.window.firstResponder as? NSTextView)?.selectedRange() == NSRange(location: 0, length: stem) },
                        "\(path) \(fromTree): \(String(describing: p.window.firstResponder)) \(String(describing: (p.window.firstResponder as? NSTextView)?.selectedRange())) \(String(describing: w.model.explorer.edit))")
                w.app.cancelEdit(.rename(path))
                #expect(await waitUntil { p.inside(p.list) && !(p.window.firstResponder is NSTextView) })
            }
        }

        /// SwiftUI sometimes gives the field the keyboard twice: the stem is selected again, and ⌘A still selects everything.
        @Test func renameSelectsTheStemAgain() async throws {
            let w = try await World(["main.swift"])
            defer { w.close() }
            let p = Panes(w)
            defer { p.window.close() }
            func selected() -> NSRange? { (p.window.firstResponder as? NSTextView)?.selectedRange() }
            w.model.requestListFocus(.files)
            try #require(await waitUntil { p.inside(p.list) })
            w.app.beginRename("main.swift")
            let stem = NSRange(location: 0, length: 4), whole = NSRange(location: 0, length: 10)
            try #require(await waitUntil { selected() == stem })
            let field = try #require((p.window.firstResponder as? NSTextView)?.delegate as? NSTextField)
            _ = p.window.makeFirstResponder(field)
            #expect(selected() == whole)  // what AppKit does; narrowed a turn later
            #expect(await waitUntil { selected() == stem }, "\(String(describing: selected()))")
            (p.window.firstResponder as? NSTextView)?.selectAll(nil)
            try await Task.sleep(for: .milliseconds(300))
            #expect(selected() == whole)
        }

        /// The same row named again after Esc, a new file after a dropped one: a fresh field each time, and ↩ saves it.
        @Test func aSecondFieldInTheSameRowIsFresh() async throws {
            let w = try await World(["main.swift"])
            defer { w.close() }
            let p = Panes(w)
            defer { p.window.close() }
            func editor() -> NSTextView? { p.inside(p.list) ? p.window.firstResponder as? NSTextView : nil }
            func enter(_ text: String, _ key: Selector) async throws {
                let field = try #require(editor())
                field.insertText(text, replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
                try await Task.sleep(for: .seconds(1))  // SwiftUI learns the text later
                field.doCommand(by: key)
            }
            let esc = #selector(NSResponder.cancelOperation(_:)), enterKey = #selector(NSResponder.insertNewline(_:))
            for (key, text) in [(esc, "dropped.swift"), (enterKey, "new.swift")] {
                w.app.beginRename("main.swift")
                try #require(await waitUntil { editor()?.selectedRange() == NSRange(location: 0, length: 4) }, "\(text): \(String(describing: editor()))")
                #expect(editor()?.string == "main.swift")
                try await enter(text, key)
                #expect(await waitUntil { w.model.explorer.edit == nil && editor() == nil }, "\(text)")
                await w.done()
            }
            #expect(w.read("new.swift") == "text of main.swift" && w.read("main.swift") == nil && w.read("dropped.swift") == nil)
            for (key, text) in [(esc, "dropped.ts"), (enterKey, "new.ts")] {
                w.app.beginCreate(isDir: false, in: "")
                try #require(await waitUntil { editor() != nil }, "\(text)")
                #expect(editor()?.string == "")
                try await enter(text, key)
                #expect(await waitUntil { w.model.explorer.edit == nil }, "\(text)")
                await w.done()
                try #require(await waitUntil { editor() == nil }, "\(text)")
            }
            #expect(w.read("new.ts") != nil && w.read("dropped.ts") == nil)
        }

        /// The second click before SwiftUI has served the first one's request to the tree (a busy main thread): the editor
        /// has the keyboard for good, or ⌘⌫ meant for the text would delete the file.
        @Test func aQuickDoubleClickTakesTheKeyboardFromTheTree() async throws {
            let w = try await World(["a.ts", "c.ts"])
            defer { w.close() }
            let p = Panes(w)
            defer { p.window.close() }
            for (name, fromTree) in [("c.ts", false), ("a.ts", true)] {
                if fromTree { w.model.requestListFocus(.files) } else { p.area.focusActiveLeaf() }
                try #require(await p.keeps(fromTree ? p.list : p.area))
                w.app.openTreeFile(name, double: false)
                w.app.openTreeFile(name, double: true)
                try #require(await waitUntil { p.area.shownEditor?.session.files[w.root + "/" + name]?.refused == false })
                #expect(await p.keeps(p.area), "\(name): \(String(describing: p.window.firstResponder))")
            }
        }

        /// ↓ from the search field, then a click on a result before the list has taken the keyboard.
        @Test func aSearchResultTakesTheKeyboardFromTheList() async throws {
            let w = try await World(["a.ts"])
            defer { w.close() }
            let p = Panes(w), results = NSHostingView(rootView: SearchPanel(app: w.app))
            defer { p.window.close() }
            results.frame = p.list.frame
            p.list.isHidden = true
            p.window.contentView!.addSubview(results)
            try #require(await waitUntil { w.app.search.target != nil })
            w.app.search.text = "text"
            w.app.search.run()
            try #require(await waitUntil { !w.app.search.results.files.isEmpty })
            w.app.search.listFocusRequest += 1
            try #require(await waitUntil { p.inside(results) })
            w.app.search.listFocusRequest += 1
            w.app.openInEditor(path: w.root + "/a.ts", line: 1)
            #expect(await p.keeps(p.area), "\(String(describing: p.window.firstResponder))")
        }

        /// Closing the tab of what went away gives the keyboard to no pane, so the next ⌘Z is the tree's again. An undo from
        /// the toast leaves it in the pane it was in.
        @Test func operationsLeaveTheKeyboardAlone() async throws {
            let w = try await World(["a.ts", "b.ts", "c.ts", "to/b.ts"])
            defer { w.close() }
            let p = Panes(w)
            defer { p.window.close() }
            func settled(_ view: NSView) async throws -> Bool {
                await w.done()
                return await p.keeps(view)
            }
            func open(_ path: String) async throws {
                w.app.openTreeFile(path, double: false)
                try #require(await waitUntil { p.area.shownEditor?.session.files[w.root + "/" + path]?.refused == false }, "\(path): \(w.files)")
                try #require(await p.keeps(p.list), "\(path): \(String(describing: p.window.firstResponder))")  // before the next click asks for it elsewhere
            }
            func toTree() async throws {
                w.model.requestListFocus(.files)
                try #require(await p.keeps(p.list))
            }
            try await open("a.ts")
            #expect(w.app.perform(.delete, repeated: false))
            #expect(try await settled(p.list) && w.files.isEmpty && w.read("a.ts") == nil)
            #expect(w.app.perform(.undo, repeated: false))
            #expect(try await settled(p.list) && w.read("a.ts") != nil)
            // A new file opens with the keyboard in it; back in the tree, ⌘Z takes it away.
            w.app.beginCreate(isDir: false, in: "")
            await w.commit("n.ts")
            #expect(try await settled(p.area) && w.files == ["n.ts"])
            try await toTree()
            w.app.undoFiles()
            #expect(try await settled(p.list) && w.files.isEmpty && w.read("n.ts") == nil)
            // Replaced, with an editor left to show; then moved.
            try await open("c.ts")
            w.app.openTreeFile("c.ts", double: true)
            #expect(try await settled(p.area))
            try await toTree()
            try await open("to/b.ts")
            w.app.moveFiles(["b.ts"], to: "to")
            #expect(try await settled(p.list) && w.files == ["c.ts"] && w.read("to/b.ts") == "text of b.ts")
            w.app.moveFiles(["c.ts"], to: "to")
            #expect(try await settled(p.list) && w.files == ["to/c.ts"])
            // From the row's menu with the keyboard in a pane: the tree has it afterwards.
            func toPane() async throws {
                p.area.focusActiveLeaf()
                try #require(try await settled(p.area))
            }
            try await toPane()
            w.app.requestDelete(["to/c.ts"])
            #expect(try await settled(p.list) && w.files.isEmpty)
            try await toPane()
            let undo = try #require(w.undo)
            undo()
            #expect(try await settled(p.area) && w.read("to/c.ts") != nil)
        }
    }
}

/// Where the page (HD-176) meets the tree, the documents and the players.
extension ExplorerFlowTests.Keyboard {
    private func put(_ w: ExplorerFlowTests.World, _ name: String, in folder: String? = nil) throws {
        let tests = ExplorerFlowTests()
        let data: Data = switch (name as NSString).pathExtension {
        case "wav": tests.wav()
        case "pdf": try tests.pdf()
        case "rtf": Data(#"{\rtf1\ansi text}"#.utf8)
        case "html": Data("<p id=a>\(folder == nil ? "old" : "new")</p>".utf8)
        default: Data("text of \(name)\n".utf8)
        }
        try data.write(to: URL(fileURLWithPath: (folder ?? w.root) + "/" + name))
    }

    /// The pane's top view is the one that takes the keys, and has them.
    private func shows(_ p: ExplorerFlowTests.Panes, _ is: (EditorPane) -> Bool) -> Bool {
        guard let pane = p.area.shownEditor, `is`(pane), let top = pane.subviews.last(where: { !$0.isHidden }) else { return false }
        return pane.keyView.isDescendant(of: top) && p.inside(pane.keyView)
    }

    private func type(_ pane: EditorPane, _ text: String) async throws {
        for _ in 0..<200 where pane.unsaved.isEmpty {  // Monaco gets the model a moment after the session has the file
            pane.host.page(pane.page).run("(() => { const e = monaco.editor.getEditors().find(x => !x.getOption(monaco.editor.EditorOption.readOnly)); if (e?.getModel() && !e.getValue().includes('\(text)')) e.trigger('t', 'type', { text: '\(text)' }) })()")
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(!pane.unsaved.isEmpty)
    }

    private func shell(_ w: ExplorerFlowTests.World) throws -> UUID { try #require(w.app.state.tasks[0].tabs.first?.root.leaves.first?.id) }

    /// ⌘-click on each kind of file: its own view, over Monaco, with the keyboard. Outside the chat's folder only a page opens here.
    @Test func eachLinkOpensInItsOwnView() async throws {
        let names = ["p.html", "r.rtf", "d.pdf", "m.wav", "t.ts"], w = try await ExplorerFlowTests.World(names)
        defer { w.close() }
        let away = w.repo.root + "/away"
        try FileManager.default.createDirectory(atPath: away, withIntermediateDirectories: true)
        for name in names { try put(w, name); try put(w, name, in: away) }
        let p = ExplorerFlowTests.Panes(w), leaf = try shell(w)
        defer { p.window.close() }
        let views: [String: (EditorPane) -> Bool] = [
            "p.html": { $0.pageShown }, "r.rtf": { $0.keyView !== $0.webView && $0.document == nil && $0.media == nil && !$0.pageShown },
            "d.pdf": { $0.document?.view.pdf != nil }, "m.wav": { $0.media?.view.playerView != nil }, "t.ts": { $0.keyView === $0.webView },
        ]
        for name in names {
            w.app.openTerminalLink(name, leafId: leaf)
            #expect(await waitUntil { w.app.editorLeaf(p.area.shownEditor?.leafId ?? leaf)?.openFile == w.root + "/" + name && shows(p, views[name]!) },
                    "\(name): \(String(describing: p.window.firstResponder))")
        }
        for name in names.dropFirst() {
            #expect(terminalLinkTarget(away + "/" + name, folders: [], root: w.root) == .reveal(URL(fileURLWithPath: away + "/" + name)), "\(name)")
        }
        w.app.openTerminalLink(away + "/p.html", leafId: leaf)
        #expect(await waitUntil { p.area.shownEditor?.browser?.status.file == realPath(away + "/p.html") && shows(p) { $0.pageShown } })
    }

    /// A page with unsaved text in its «Код»: renamed, moved, taken back and deleted in the tree.
    @Test func pageAndItsTextFollowTheTree() async throws {
        let w = try await ExplorerFlowTests.World(["p.html", "sub/x.ts"])
        defer { w.close() }
        try put(w, "p.html")
        let p = ExplorerFlowTests.Panes(w)
        defer { p.window.close() }
        w.app.openTreeFile("p.html", double: true)
        try #require(await waitUntil { shows(p) { $0.pageShown && $0.session.files[w.root + "/p.html"] != nil } })
        let pane = try #require(p.area.shownEditor), id = pane.leafId, page = try #require(pane.browser)
        w.app.setHTMLAsCode(try #require(w.app.editorLeaf(id)), true)
        try #require(await waitUntil { !pane.pageShown && p.inside(pane.webView) })
        try await type(pane, "UNSAVED")
        func follows(_ name: String) async throws {
            await w.done()
            #expect(await waitUntil { pane.unsaved == [w.root + "/" + name] && pane.session.files[w.root + "/" + name]?.conflict == false }, "\(name)")
            #expect(await waitUntil { await pane.host.page(pane.page).text(of: id.uuidString)?.contains("UNSAVED") == true }, "\(name)")
            w.app.setHTMLAsCode(try #require(w.app.editorLeaf(id)), false)
            #expect(await waitUntil { pane.pageShown && page.status.file.map(realPath) == realPath(w.root + "/" + name) }, "\(name)")
            #expect(await waitUntil { (try? await page.debugWebView.evaluateJavaScript("document.getElementById('a').textContent")) as? String == "old" }, "\(name)")
            #expect(w.read(name)?.contains("UNSAVED") == false && w.files == [name])
        }
        w.app.beginRename("p.html")
        await w.commit("q.html")
        try await follows("q.html")  // shown as the page now: the next moves find it so
        w.app.moveFiles(["q.html"], to: "sub")
        try await follows("sub/q.html")
        w.app.undoFiles(w.model.explorer.undoEntry(nil, root: w.root)?.id, root: w.root)
        try await follows("q.html")
        w.app.requestDelete(["q.html"])
        await w.done()
        #expect(await waitUntil { w.files.isEmpty && w.app.pages.isEmpty && page.debugWebView.superview == nil })
        #expect(w.sheets.last?.info.contains("q.html") == true)  // the question names the unsaved file
    }

    /// The chat takes another copy with everything open: each tab shows that copy's file, unsaved text goes along.
    @Test func openViewsFollowTheChat() async throws {
        let names = ["t.ts", "p.html", "d.pdf", "m.wav"], w = try await ExplorerFlowTests.World(names)
        defer { w.close() }
        let copy = w.repo.root + "/copy"
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        for name in names { try put(w, name); try put(w, name, in: copy) }
        let p = ExplorerFlowTests.Panes(w)
        defer { p.window.close() }
        var panes: [String: EditorPane] = [:]
        for name in names {
            w.app.openTreeFile(name, double: true)
            try #require(await waitUntil { p.area.shownEditor?.session.files[w.root + "/" + name] != nil })
            panes[name] = p.area.shownEditor
            if name == "t.ts" { try await type(p.area.shownEditor!, "UNSAVED") }
        }
        let text = panes["t.ts"]!, sound = panes["m.wav"]!
        try #require(await waitUntil { sound.media?.view.playerView?.player != nil })
        let player = try #require(sound.media?.view.playerView?.player)
        player.isMuted = true
        player.play()
        w.app.perform { $0.adoptWorktree(taskId: w.task, path: copy, branch: "b", base: "main") }
        w.app.editorsFollow(w.task)
        #expect(await waitUntil { sound.media?.path == copy + "/m.wav" && player.currentItem == nil })  // the old copy's sound is gone
        for name in names {
            w.app.activate(tabId: try #require(w.app.location(ofLeaf: panes[name]!.leafId)?.tab))
            let pane = panes[name]!
            #expect(await waitUntil {
                switch name {
                case "p.html": pane.browser?.status.file.map(realPath) == realPath(copy + "/p.html") && shows(p) { $0.pageShown }
                case "d.pdf": pane.document?.path == copy + "/d.pdf" && shows(p) { $0.document != nil }
                case "m.wav": shows(p) { $0.media?.path == copy + "/m.wav" }
                default: pane.unsaved == [copy + "/t.ts"]
                }
            }, "\(name)")
        }
        #expect(await waitUntil { text.session.files[copy + "/t.ts"]?.conflict == true })  // another file there: the text asks first
        #expect(try String(contentsOfFile: copy + "/t.ts", encoding: .utf8) == "text of t.ts\n" && w.read("t.ts") == "text of t.ts\n")
    }

    /// An agent runs `open` while the user types a name in the tree.
    @Test func programsPageLeavesTheNameField() async throws {
        let w = try await ExplorerFlowTests.World(["a.ts", "p.html"])
        defer { w.close() }
        try put(w, "p.html")
        let p = ExplorerFlowTests.Panes(w), leaf = try shell(w)
        defer { p.window.close() }
        w.app.beginRename("a.ts")
        try #require(await waitUntil { (p.window.firstResponder as? NSTextView)?.isDescendant(of: p.list) == true })
        let field = try #require(p.window.firstResponder as? NSTextView)
        field.insertText("new", replacementRange: NSRange(location: 0, length: 1))
        try await Task.sleep(for: .seconds(1))  // SwiftUI learns the text later
        guard case .success = await w.app.respond(1, .pagesOpen(page: w.root + "/p.html", caller: leaf)).body else { Issue.record("refused"); return }
        try #require(await waitUntil { p.area.shownEditor?.pageShown == true && p.area.shownEditor?.browser?.debugWebView.isLoading == false })
        try await Task.sleep(for: .seconds(1))  // Monaco's own focus call comes after the source
        #expect(p.window.firstResponder === field && field.string == "new.ts" && w.model.explorer.edit == .rename("a.ts"))
        #expect(w.app.quietPages == [p.area.shownEditor!.leafId])
        await w.commit("new.ts")
        #expect(w.read("new.ts") == "text of a.ts")
    }

    /// A new HTML file is there to be written: its source, not an empty page.
    @Test func newHTMLFileOpensAsCode() async throws {
        let w = try await ExplorerFlowTests.World(["a.ts"])
        defer { w.close() }
        let p = ExplorerFlowTests.Panes(w)
        defer { p.window.close() }
        w.app.beginCreate(isDir: false, in: "")
        await w.commit("n.html")
        #expect(await waitUntil { shows(p) { $0.keyView === $0.webView } && w.files == ["n.html"] })
        #expect(w.app.pages.isEmpty && !w.app.state.htmlAsCode)
    }

    /// «Просмотр» chosen for a README (HD-151) lays nothing over an HTML file's or an .rtf's source: it can be read and edited.
    @Test func sourceIsNotCoveredByTheOldPreview() async throws {
        let w = try await ExplorerFlowTests.World(["p.html", "r.rtf", "README.md"])
        defer { w.close() }
        for name in ["p.html", "r.rtf"] { try put(w, name) }
        w.app.perform { $0.renderPreview = true; $0.richTextSource = true }
        let p = ExplorerFlowTests.Panes(w), leaf = try shell(w)
        defer { p.window.close() }
        w.app.openTerminalLink("README.md", leafId: leaf)
        #expect(await waitUntil { w.app.editorRendered.count == 1 })  // as before
        for name in ["p.html:1", "r.rtf"] {
            w.app.openTerminalLink(name, leafId: leaf)
            try #require(await waitUntil { w.app.editorLeaf(p.area.shownEditor?.leafId ?? leaf)?.openFile?.hasSuffix(name.split(separator: ":")[0]) == true && shows(p) { $0.keyView === $0.webView } }, "\(name)")
            let pane = try #require(p.area.shownEditor)
            try await type(pane, "UNSAVED")
            pane.syncRendered()
            try await Task.sleep(for: .milliseconds(500))
            #expect(w.app.editorRendered.isEmpty && shows(p) { $0.keyView === $0.webView }, "\(name)")
        }
    }

    /// HTML that isn't UTF-8 is a binary file to the editor: its notice comes after the page and stays under it, for «Код».
    @Test func binaryNoticeStaysUnderThePage() async throws {
        let w = try await ExplorerFlowTests.World(["cp.html", "u16.html"]), html = "<p id=a>Привет</p>"
        defer { w.close() }
        try #require(html.data(using: .windowsCP1251)).write(to: URL(fileURLWithPath: w.root + "/cp.html"))
        try #require(html.data(using: .utf16)).write(to: URL(fileURLWithPath: w.root + "/u16.html"))
        let p = ExplorerFlowTests.Panes(w), leaf = try shell(w)
        defer { p.window.close() }
        for name in ["cp.html", "u16.html"] {
            w.app.openTerminalLink(name, leafId: leaf)
            try #require(await waitUntil { p.area.shownEditor?.document?.path == w.root + "/" + name }, "\(name)")
            let pane = try #require(p.area.shownEditor)
            #expect(shows(p) { $0.pageShown }, "\(name): \(pane.subviews.map(\.className)) \(String(describing: p.window.firstResponder))")
            w.app.setHTMLAsCode(try #require(w.app.editorLeaf(pane.leafId)), true)
            #expect(await waitUntil(polls: 200) { !pane.pageShown && shows(p) { $0.document != nil } }, "\(name)")
            w.app.setHTMLAsCode(try #require(w.app.editorLeaf(pane.leafId)), false)
            #expect(await waitUntil(polls: 200) { shows(p) { $0.pageShown } }, "\(name)")
        }
    }
}
