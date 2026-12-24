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
    @MainActor private final class World {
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
            s.selectedTaskId = task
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
        w.app.perform { $0.selectedTaskId = w.task }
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
    @Test(.timeLimit(.minutes(1))) func operationsEndWhileTheTreeKeepsReloading() async throws {
        let w = try await World(["a.ts"])
        defer { w.close() }
        var writing = true
        w.model.onStatusLoad = { [weak model = w.model] _ in Task { if writing { model?.refresh(.all) } } }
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
        s.selectedTaskId = t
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
        defer { pane.tearDown() }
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
    private final class KeyWindow: NSWindow {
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
    @MainActor private final class Panes {
        let window = KeyWindow(contentRect: NSRect(x: -3000, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        let area: TerminalArea
        let list: NSView

        init(_ w: World) {
            w.app.keepAwake = .inert()
            w.app.perform { $0.addTab(taskId: w.task, kind: .choose) }
            window.isReleasedWhenClosed = false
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
    }
}

extension ExplorerFlowTests {
    private func wav() -> Data {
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

    private func pdf() throws -> Data {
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
                try await Task.sleep(for: .milliseconds(300))  // Monaco's own focus call comes after the text
                #expect(await waitUntil(polls: 250) { inside(list) }, "\(name): \(String(describing: window.firstResponder))")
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
            func settled() async throws { await w.done(); try await Task.sleep(for: .milliseconds(300)) }

            w.app.openTreeFile("a.wav", double: false)
            try #require(await waitUntil { p.area.shownEditor?.media?.view.playerView != nil })
            try await settled()
            #expect(p.inside(p.list))
            let player = try #require(p.area.shownEditor?.media?.view.playerView?.player)
            player.isMuted = true
            player.play()
            w.app.beginRename("a.wav")
            await w.commit("c.wav")
            try #require(await waitUntil { p.area.shownEditor?.media?.path == path("c.wav") && p.area.shownEditor?.media?.view.playerView != nil })
            try await settled()
            #expect(player.rate == 0 && player.currentItem == nil && p.inside(p.list))
            // «Вернуть» with the keyboard in the player: it goes on to the player of the old name.
            w.app.openTreeFile("c.wav", double: true)
            #expect(await waitUntil { inPreview() })
            w.app.undoFiles(w.model.explorer.undoEntry(nil, root: w.root)?.id, root: w.root)
            try #require(await waitUntil { p.area.shownEditor?.media?.path == path("a.wav") && p.area.shownEditor?.media?.view.playerView != nil })
            try await settled()
            #expect(inPreview(), "\(String(describing: p.window.firstResponder))")
            let last = try #require(p.area.shownEditor?.media?.view.playerView?.player)
            w.app.requestDelete(["a.wav"])
            try await settled()
            #expect(last.currentItem == nil && w.files.isEmpty && p.inside(p.list))

            w.app.openTreeFile("b.pdf", double: false)
            try #require(await waitUntil { p.area.shownEditor?.document?.view.pdf?.document?.pageCount == 6 })
            try await settled()
            #expect(p.inside(p.list))
            let view = try #require(p.area.shownEditor?.document?.view.pdf), third = try #require(view.document?.page(at: 3))
            view.layoutDocumentView()
            view.go(to: PDFDestination(page: third, at: CGPoint(x: 0, y: 400)))
            let page = p.area.shownEditor?.document?.view.place?.page
            #expect((page ?? 0) > 0)
            w.app.beginRename("b.pdf")
            await w.commit("d.pdf")
            try #require(await waitUntil { p.area.shownEditor?.document?.path == path("d.pdf") })
            try await settled()
            #expect(p.area.shownEditor?.document?.view.place?.page == page && p.inside(p.list))
            w.app.requestDelete(["d.pdf"])
            try await settled()
            #expect(view.document == nil && w.files.isEmpty && p.inside(p.list))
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

        /// Closing the tab of what went away gives the keyboard to no pane, so the next ⌘Z is the tree's again. An undo from
        /// the toast leaves it in the pane it was in.
        @Test func operationsLeaveTheKeyboardAlone() async throws {
            let w = try await World(["a.ts", "b.ts", "c.ts", "to/b.ts"])
            defer { w.close() }
            let p = Panes(w)
            defer { p.window.close() }
            /// Monaco and the list take the keyboard a moment later: `view` has it, and still has it after a while.
            func settled(_ view: NSView) async throws -> Bool {
                await w.done()
                _ = await waitUntil(polls: 250) { p.inside(view) }
                try await Task.sleep(for: .seconds(1))
                return p.inside(view)
            }
            func open(_ path: String) async throws {
                w.app.openTreeFile(path, double: false)
                try #require(await waitUntil { p.area.shownEditor?.session.files[w.root + "/" + path]?.refused == false && p.inside(p.list) }, "\(path): \(w.files), \(String(describing: p.window.firstResponder))")
            }
            func toTree() async throws {
                w.model.requestListFocus(.files)
                try #require(await waitUntil { p.inside(p.list) })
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
