import Foundation
import Testing
@testable import FileOps

/// A temp folder `root` with its own Trash beside it: the user's Trash is never touched.
private final class Fixture {
    let base: String
    var root: String { base + "/проект с пробелом" }
    var outside: String { base + "/outside" }
    var bin: String { base + "/trash" }
    let ops: FileOps

    init(_ files: [String] = []) throws {
        base = realpath(NSTemporaryDirectory(), nil).map { p in defer { free(p) }; return String(cString: p) }! + "/hg-fileops-" + UUID().uuidString
        let bin = base + "/trash"
        ops = FileOps(root: base + "/проект с пробелом") { path in
            let to = bin + "/" + UUID().uuidString
            try FileManager.default.moveItem(atPath: path, toPath: to)
            return to
        }
        for dir in [root, outside, bin] { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        for file in files { try write(file, "text of " + file) }
    }

    deinit { try? FileManager.default.removeItem(atPath: base) }

    func write(_ path: String, _ text: String) throws {
        let full = root + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: full, atomically: false, encoding: .utf8)
    }

    func read(_ path: String) -> String? { try? String(contentsOfFile: root + "/" + path, encoding: .utf8) }
    func link(_ path: String, to target: String) throws { try FileManager.default.createSymbolicLink(atPath: root + "/" + path, withDestinationPath: target) }
    func isLink(_ path: String) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: root + "/" + path)) != nil }
    /// Every item under the root.
    var all: [String] { FileManager.default.enumerator(atPath: root)!.compactMap { $0 as? String }.sorted() }
    var trashed: Int { try! FileManager.default.contentsOfDirectory(atPath: bin).count }
}

@Suite struct FileNamesTests {
    @Test func paths() {
        #expect(parentFolder("a/b/c.ts") == "a/b" && parentFolder("c.ts") == "")
        #expect(lastName("a/b/c.ts") == "c.ts" && lastName("c.ts") == "c.ts")
        #expect(isInside("a/b", "a") && isInside("a", "a") && !isInside("ab", "a") && isInside("x", ""))
        #expect(topmost(["a/b/c", "a/b", "ab", "x/y", "a/b/d/e"]) == ["a/b", "ab", "x/y"])
        let move = FileMove(from: "a", to: "z/a")
        #expect(followed("a/b.ts", move) == "z/a/b.ts" && followed("a", move) == "z/a" && followed("ab", move) == nil)
    }

    @Test func freeNames() {
        #expect(freeName("a.txt") { _ in false } == "a.txt")
        #expect(freeName("a.txt") { ["a.txt", "a 2.txt"].contains($0) } == "a 3.txt")
        #expect(freeName("v1.2", isDir: true) { $0 == "v1.2" } == "v1.2 2")
        #expect(freeName("notes") { $0 == "notes" || $0 == "notes 2" } == "notes 3")
        #expect(freeName(".env") { $0 == ".env" } == ".env 2")
    }

    @Test func renameSelectsTheNameBeforeTheExtension() {
        #expect(renameSelection("main.swift", isDir: false) == 4)
        #expect(renameSelection("v1.2", isDir: true) == 4)
        #expect(renameSelection(".env", isDir: false) == 4)
        #expect(renameSelection("Makefile", isDir: false) == 8)
    }
}

@Suite struct FileOpsTests {
    @Test func createsFileWithFolders() throws {
        let f = try Fixture(["src/x.ts"])
        let r = try f.ops.create(" a/b/c.ts ", in: "src", isDir: false)
        #expect(r.paths == ["src/a/b/c.ts"] && f.read("src/a/b/c.ts") == "")
        #expect(try f.ops.create("новая папка", in: "", isDir: true).paths == ["новая папка"])
        #expect(f.all == ["src", "src/a", "src/a/b", "src/a/b/c.ts", "src/x.ts", "новая папка"])
        let undone = try f.ops.undo(r.steps)
        #expect(undone.removed == ["src/a/b/c.ts", "src/a/b", "src/a"])
        #expect(f.all == ["src", "src/x.ts", "новая папка"])
        #expect(f.trashed == 1)
    }

    @Test func createNeverOverwrites() throws {
        let f = try Fixture(["a.txt"])
        #expect(throws: FileOpError.exists(["a.txt"])) { try f.ops.create("a.txt", in: "", isDir: false) }
        #expect(throws: FileOpError.exists(["a.txt"])) { try f.ops.create("a.txt", in: "", isDir: true) }
        #expect(throws: FileOpError.notFolder("a.txt")) { try f.ops.create("a.txt/b", in: "", isDir: false) }
        #expect(f.read("a.txt") == "text of a.txt")
        try f.link("dangling", to: "nowhere")
        #expect(throws: FileOpError.exists(["dangling"])) { try f.ops.create("dangling", in: "", isDir: false) }
    }

    @Test(arguments: ["..", ".", "a/../b", "/etc/x", "a//b", "a/", "a\0b", String(repeating: "я", count: 200)])
    func badNames(_ name: String) throws {
        let f = try Fixture(["f.txt"])
        #expect(f.ops.problem(name, in: "") != nil)
        #expect(throws: FileOpError.badName(name)) { try f.ops.create(name, in: "", isDir: false) }
        #expect(throws: FileOpError.badName(name)) { try f.ops.rename("f.txt", to: name) }
        #expect(f.all == ["f.txt"])
    }

    @Test func emptyNameAndFoldersInARename() throws {
        let f = try Fixture(["f.txt"])
        #expect(throws: FileOpError.emptyName) { try f.ops.create("  ", in: "", isDir: false) }
        #expect(throws: FileOpError.badName("a/b")) { try f.ops.rename("f.txt", to: "a/b") }
        #expect(f.ops.problem("g.txt", in: "", renaming: "f.txt") == nil && f.ops.problem("a/b.txt", in: "") == nil)
    }

    @Test func rootEscapeIsRefused() throws {
        let f = try Fixture(["in.txt"])
        try "o".write(toFile: f.outside + "/o.txt", atomically: false, encoding: .utf8)
        try f.link("out", to: f.outside)
        #expect(throws: FileOpError.outsideRoot("new.txt")) { try f.ops.create("out/new.txt", in: "", isDir: false) }
        #expect(throws: FileOpError.outsideRoot("o.txt")) { try f.ops.trash(["out/o.txt"]) }
        #expect(throws: FileOpError.outsideRoot("o.txt")) { try f.ops.rename("out/o.txt", to: "p.txt") }
        #expect(throws: FileOpError.self) { try f.ops.move(["in.txt"], to: "out") }
        #expect(throws: FileOpError.self) { try f.ops.copy([f.root + "/in.txt"], to: "out") }
        #expect(throws: FileOpError.badName("../outside/o.txt")) { try f.ops.trash(["../outside/o.txt"]) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside) == ["o.txt"])
    }

    @Test func gitFolderAndRootAreProtected() throws {
        let f = try Fixture([".git/HEAD", "a.txt", "sub/b.txt"])
        for path in [".git", ".git/HEAD", ".GIT"] {
            #expect(throws: FileOpError.protected(path == ".git/HEAD" ? ".git" : path)) { try f.ops.trash([path]) }
            #expect(throws: FileOpError.self) { try f.ops.rename(path, to: "x") }
            #expect(throws: FileOpError.self) { try f.ops.move([path], to: "sub") }
        }
        #expect(throws: FileOpError.protected(".git")) { try f.ops.move(["a.txt"], to: ".git") }
        #expect(throws: FileOpError.protected(".git")) { try f.ops.rename("sub", to: ".git") }
        #expect(throws: FileOpError.protected(".git")) { try f.ops.create(".git/hooks/x", in: "", isDir: false) }
        try f.link("g", to: ".git")
        #expect(throws: FileOpError.protected(".git")) { try f.ops.create("g/x", in: "", isDir: false) }
        #expect(throws: FileOpError.protected("проект с пробелом")) { try f.ops.trash([""]) }
        #expect(throws: FileOpError.self) { try f.ops.move([""], to: "sub") }
        #expect(try f.ops.create(".gitignore", in: "", isDir: false).paths == [".gitignore"])
    }

    @Test func renamesAndUndoes() throws {
        let f = try Fixture(["a.txt", "b.txt", "d/x.txt"])
        #expect(throws: FileOpError.exists(["b.txt"])) { try f.ops.rename("a.txt", to: "b.txt") }
        let r = try f.ops.rename("d", to: "e")
        #expect(r.moves == [FileMove(from: "d", to: "e")] && f.read("e/x.txt") == "text of d/x.txt")
        // Written after the rename: it goes back with the folder, nothing is lost.
        try f.write("e/new.txt", "agent")
        #expect(try f.ops.undo(r.steps).moves == [FileMove(from: "e", to: "d")])
        #expect(f.read("d/new.txt") == "agent" && f.all == ["a.txt", "b.txt", "d", "d/new.txt", "d/x.txt"])
        #expect(try f.ops.rename("a.txt", to: "a.txt").steps.isEmpty)
    }

    @Test func caseOnlyRename() throws {
        let f = try Fixture(["readme.md", "dir/x"])
        let r = try f.ops.rename("readme.md", to: "README.md")
        _ = try f.ops.rename("dir", to: "Dir")
        #expect(f.all == ["Dir", "Dir/x", "README.md"])
        #expect(f.read("README.md") == "text of readme.md")
        _ = try f.ops.undo(r.steps)
        #expect(f.all == ["Dir", "Dir/x", "readme.md"])
    }

    @Test func undoOfARenameNeverOverwrites() throws {
        let f = try Fixture(["a.txt"])
        let r = try f.ops.rename("a.txt", to: "b.txt")
        try f.write("a.txt", "agent")
        #expect(throws: FileOpError.exists(["a.txt"])) { try f.ops.undo(r.steps) }
        #expect(f.read("a.txt") == "agent" && f.read("b.txt") == "text of a.txt")
    }

    @Test func movesSeveral() throws {
        let f = try Fixture(["a.txt", "d/x.txt", "d/y.txt", "to/z.txt"])
        // `d/x.txt` goes with `d`; `to/z.txt` is already there.
        let r = try f.ops.move(["a.txt", "d", "d/x.txt", "to/z.txt"], to: "to")
        #expect(r.paths == ["to/a.txt", "to/d"])
        #expect(f.all == ["to", "to/a.txt", "to/d", "to/d/x.txt", "to/d/y.txt", "to/z.txt"])
        _ = try f.ops.undo(r.steps)
        #expect(f.all == ["a.txt", "d", "d/x.txt", "d/y.txt", "to", "to/z.txt"])
    }

    @Test func movesIntoTheRootButNotIntoItself() throws {
        let f = try Fixture(["d/e/x.txt"])
        #expect(throws: FileOpError.intoItself("d")) { try f.ops.move(["d"], to: "d") }
        #expect(throws: FileOpError.intoItself("d")) { try f.ops.move(["d"], to: "d/e") }
        #expect(throws: FileOpError.intoItself("d")) { try f.ops.copy([f.root + "/d"], to: "d/e") }
        #expect(throws: FileOpError.intoItself("проект с пробелом")) { try f.ops.copy([f.root], to: "d") }
        #expect(try f.ops.move(["d/e/x.txt"], to: "").paths == ["x.txt"])
    }

    @Test func moveConflictAsksThenReplacesThroughTheTrash() throws {
        let f = try Fixture(["a.txt", "to/a.txt", "to/keep.txt", "b.txt"])
        #expect(try f.ops.conflicts(moving: ["a.txt", "b.txt"], to: "to") == ["a.txt"])
        #expect(throws: FileOpError.exists(["a.txt"])) { try f.ops.move(["a.txt", "b.txt"], to: "to") }
        #expect(f.all == ["a.txt", "b.txt", "to", "to/a.txt", "to/keep.txt"])
        let r = try f.ops.move(["a.txt", "b.txt"], to: "to", replacing: ["a.txt"])
        #expect(f.read("to/a.txt") == "text of a.txt" && f.trashed == 1 && r.removed == ["to/a.txt"])
        _ = try f.ops.undo(r.steps)
        #expect(f.read("to/a.txt") == "text of to/a.txt" && f.read("a.txt") == "text of a.txt" && f.read("b.txt") != nil)
    }

    @Test func dangerousReplacesAreRefused() throws {
        let f = try Fixture(["a/b/a/x.txt", "p/n.txt", "q/n.txt"])
        #expect(throws: FileOpError.containsMoved("a")) { try f.ops.move(["a/b/a"], to: "", replacing: ["a"]) }
        #expect(throws: FileOpError.sameNames("n.txt")) { try f.ops.move(["p/n.txt", "q/n.txt"], to: "", replacing: ["n.txt"]) }
        #expect(f.all.filter { $0.hasSuffix(".txt") } == ["a/b/a/x.txt", "p/n.txt", "q/n.txt"])
    }

    /// The folder in the way is the one the item lies in, whatever its case.
    @Test func aFolderAroundTheMovedItemIsNeverReplaced() throws {
        let f = try Fixture(["A/b/a/x.txt"])
        #expect(throws: FileOpError.containsMoved("a")) { try f.ops.move(["A/b/a"], to: "", replacing: ["a"]) }
        #expect(f.read("A/b/a/x.txt") != nil && f.trashed == 0)
    }

    /// Only names the user agreed to are replaced: `b.txt` appeared while the sheet was open.
    @Test func anUnconfirmedNameIsNotReplaced() throws {
        let f = try Fixture(["a.txt", "b.txt", "to/a.txt", "to/b.txt"])
        #expect(throws: FileOpError.exists(["b.txt"])) { try f.ops.move(["a.txt", "b.txt"], to: "to", replacing: ["a.txt"]) }
        #expect(f.read("to/a.txt") == "text of to/a.txt" && f.read("to/b.txt") == "text of to/b.txt" && f.trashed == 0)
    }

    /// `b.txt` appears in the middle of the batch (as the replaced `a.txt` goes to the Trash): it stays, the move stops there.
    @Test func aNameTakenDuringTheBatchIsNotReplaced() throws {
        let f = try Fixture(["a.txt", "b.txt", "to/a.txt"])
        let bin = f.bin, root = f.root
        let ops = FileOps(root: root) { path in
            try FileManager.default.moveItem(atPath: path, toPath: bin + "/a")
            try "agent".write(toFile: root + "/to/b.txt", atomically: false, encoding: .utf8)
            return bin + "/a"
        }
        let r = try ops.move(["a.txt", "b.txt"], to: "to", replacing: ["a.txt"])
        #expect(r.error == .exists(["b.txt"]) && r.paths == ["to/a.txt"] && r.removed == ["to/a.txt"])
        #expect(f.read("to/b.txt") == "agent" && f.read("b.txt") == "text of b.txt" && f.trashed == 1)
        _ = try ops.undo(r.steps)
        #expect(f.read("a.txt") == "text of a.txt" && f.read("to/a.txt") == "text of to/a.txt" && f.read("to/b.txt") == "agent")
    }

    /// Names that are one to APFS but not to `lowercased()`: the second stays where it was, also when it was agreed to.
    @Test(arguments: [("ς.txt", "σ.txt"), ("ß.txt", "ss.txt"), ("ﬁ.txt", "fi.txt"), ("N.txt", "n.txt")])
    func namesTheDiskFoldsAreNotLost(_ one: String, _ two: String) throws {
        let f = try Fixture(["p/" + one, "q/" + two, "to/z.txt"])
        try f.write("probe/" + one, "")
        guard f.read("probe/" + two) != nil else { return }  // a case-sensitive disk: two files
        for replaced in [[], [one, two]] as [Set<String>] {
            if !replaced.isEmpty { try f.write("to/" + two, "old") }
            let r = try f.ops.move(["p/" + one, "q/" + two], to: "to", replacing: replaced)
            #expect(r.error == .exists([two]) && r.moves.count == 1 && f.trashed == (replaced.isEmpty ? 0 : 1))
            #expect(f.read("to/" + one) == "text of p/" + one && f.read("q/" + two) == "text of q/" + two)
            _ = try f.ops.undo(r.steps)
            #expect(f.read("p/" + one) == "text of p/" + one && f.read("to/" + two) == (replaced.isEmpty ? nil : "old"))
        }
        // Copies get a free name, a rename to the other spelling is only that.
        #expect(try f.ops.copy([f.root + "/p/" + one, f.root + "/q/" + two], to: "").paths.count == 2)
        #expect(f.ops.problem(two, in: "p", renaming: "p/" + one) == nil)
        _ = try f.ops.rename("p/" + one, to: two)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root + "/p") == [two])
    }

    /// The replaced item is named as the disk spells it, for the question and for its open tab, and comes back so.
    @Test func replacesAnotherCaseByItsOwnName() throws {
        let f = try Fixture(["readme.md", "to/README.md"])
        guard f.read("to/readme.md") != nil else { return }  // a case-sensitive disk: two files
        #expect(try f.ops.conflicts(moving: ["readme.md"], to: "to") == ["README.md"])
        let r = try f.ops.move(["readme.md"], to: "to", replacing: ["README.md"])
        #expect(r.removed == ["to/README.md"] && f.all == ["to", "to/readme.md"] && f.read("to/readme.md") == "text of readme.md")
        _ = try f.ops.undo(r.steps)
        #expect(f.all == ["readme.md", "to", "to/README.md"] && f.read("to/README.md") == "text of to/README.md")
    }

    /// Two hard links are two items, however alike.
    @Test func aRenameOntoAHardLinkIsRefused() throws {
        let f = try Fixture(["a.txt"])
        try FileManager.default.linkItem(atPath: f.root + "/a.txt", toPath: f.root + "/b.txt")
        #expect(throws: FileOpError.exists(["b.txt"])) { try f.ops.rename("a.txt", to: "b.txt") }
        #expect(f.all == ["a.txt", "b.txt"])
    }

    @Test func copiesGetFreeNames() throws {
        let f = try Fixture(["a.txt", "d/x.txt"])
        try "finder".write(toFile: f.outside + "/a.txt", atomically: false, encoding: .utf8)
        let r = try f.ops.copy([f.outside + "/a.txt", f.root + "/d"], to: "")
        #expect(r.paths == ["a 2.txt", "d 2"] && f.read("a 2.txt") == "finder" && f.read("d 2/x.txt") == "text of d/x.txt")
        #expect(try f.ops.duplicate(["a.txt", "d", "d/x.txt"]).paths == ["a 3.txt", "d 3"])
        #expect(f.read("a.txt") == "text of a.txt" && FileManager.default.fileExists(atPath: f.outside + "/a.txt"))
        _ = try f.ops.undo(r.steps)
        #expect(f.read("a 2.txt") == nil && f.read("a 3.txt") != nil && f.trashed == 2)
        #expect(!f.all.contains { $0.contains("hangar-copy") })
    }

    /// Half taken back: `left` holds the rest, and undoing that ends where it began.
    @Test func undoStoppedHalfWayGoesOn() throws {
        let f = try Fixture(["a.txt", "b.txt", "c.txt", "to/z.txt"])
        let bin = f.bin
        let r = try f.ops.trash(["a.txt", "b.txt", "c.txt"])
        guard case .trashed("b.txt", let at)? = r.steps.dropFirst().first else { Issue.record("no step"); return }
        // As macOS keeping the app out: the check can't look, the move isn't allowed.
        let locked = bin + "/locked"
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: at, toPath: locked + "/b.txt")
        var steps = r.steps
        steps[1] = .trashed("b.txt", at: locked + "/b.txt")
        chmod(locked, 0)
        let half = try f.ops.undo(steps)
        #expect(half.error == .stillInTrash("b.txt") && half.paths == ["c.txt"] && half.left == Array(steps.prefix(2)))
        #expect(throws: FileOpError.stillInTrash("b.txt")) { try f.ops.undo(half.left) }
        chmod(locked, 0o755)
        let rest = try f.ops.undo(half.left)
        #expect(rest.error == nil && rest.left.isEmpty && f.all == ["a.txt", "b.txt", "c.txt", "to", "to/z.txt"])
    }

    /// `dir/a.txt` is another file by now: it isn't moved to `a.txt`'s old place. Saved or edited is still the same.
    @Test func undoOfAMoveKnowsItsFile() throws {
        let f = try Fixture(["a.txt", "b/a.txt", "dir/x", "c.txt"])
        let first = try f.ops.move(["a.txt"], to: "dir")
        let second = try f.ops.move(["b/a.txt"], to: "dir", replacing: ["a.txt"])
        for item in try FileManager.default.contentsOfDirectory(atPath: f.bin) { try FileManager.default.removeItem(atPath: f.bin + "/" + item) }
        #expect(throws: FileOpError.missing("a.txt")) { try f.ops.undo(second.steps) }
        #expect(throws: FileOpError.changedSince("a.txt")) { try f.ops.undo(first.steps) }
        #expect(f.read("dir/a.txt") == "text of b/a.txt" && f.read("a.txt") == nil)
        let edited = try f.ops.move(["c.txt"], to: "dir")
        try f.write("dir/c.txt", "in place")
        try "saved".write(toFile: f.root + "/dir/tmp", atomically: false, encoding: .utf8)
        #expect(rename(f.root + "/dir/tmp", f.root + "/dir/c.txt") == 0)
        _ = try f.ops.undo(edited.steps)
        #expect(f.read("c.txt") == "saved")
    }

    @Test func undoKeepsWhatWasWrittenSince() throws {
        let f = try Fixture(["d/x.txt"])
        let file = try f.ops.create("n.txt", in: "", isDir: false)
        try f.write("n.txt", "work")
        #expect(throws: FileOpError.changedSince("n.txt")) { try f.ops.undo(file.steps) }
        let folder = try f.ops.create("new", in: "", isDir: true)
        try f.write("new/y.txt", "work")
        #expect(throws: FileOpError.changedSince("new")) { try f.ops.undo(folder.steps) }
        let copy = try f.ops.duplicate(["d"])
        try f.write("d 2/x.txt", "work")
        #expect(throws: FileOpError.changedSince("d 2")) { try f.ops.undo(copy.steps) }
        #expect(f.read("n.txt") == "work" && f.read("new/y.txt") == "work" && f.read("d 2/x.txt") == "work" && f.trashed == 0)
    }

    @Test func trashesAndRestores() throws {
        let f = try Fixture(["a.txt", "d/x.txt", "d/y.txt"])
        let r = try f.ops.trash(["a.txt", "d", "d/x.txt"])
        #expect(f.all.isEmpty && f.trashed == 2 && r.removed == ["a.txt", "d"])
        _ = try f.ops.undo(r.steps)
        #expect(f.all == ["a.txt", "d", "d/x.txt", "d/y.txt"])
        let again = try f.ops.trash(["a.txt"])
        try f.write("a.txt", "agent")
        #expect(throws: FileOpError.exists(["a.txt"])) { try f.ops.undo(again.steps) }
        #expect(f.read("a.txt") == "agent")
    }

    @Test func symlinksAreNotFollowed() throws {
        let f = try Fixture(["real/x.txt", "to/z.txt"])
        try "o".write(toFile: f.outside + "/o.txt", atomically: false, encoding: .utf8)
        try f.link("out", to: f.outside)
        try f.link("in", to: "real")
        _ = try f.ops.move(["out"], to: "to")
        #expect(f.isLink("to/out"))
        _ = try f.ops.rename("in", to: "in2")
        #expect(f.isLink("in2"))
        #expect(try f.ops.duplicate(["to/out"]).paths == ["to/out 2"])
        #expect(f.isLink("to/out 2"))
        _ = try f.ops.trash(["to/out", "in2"])
        #expect(f.read("real/x.txt") != nil && FileManager.default.fileExists(atPath: f.outside + "/o.txt"))
    }

    /// The Trash refuses the second item: the first stays recorded, so it can be undone.
    @Test func partialFailureKeepsItsSteps() throws {
        let f = try Fixture(["a.txt", "b.txt"])
        let bin = f.bin
        let ops = FileOps(root: f.root) { path in
            if path.hasSuffix("b.txt") { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(atPath: path, toPath: bin + "/a")
            return bin + "/a"
        }
        let r = try ops.trash(["a.txt", "b.txt"])
        #expect(r.removed == ["a.txt"] && r.error != nil)
        _ = try ops.undo(r.steps)
        #expect(f.all == ["a.txt", "b.txt"])
    }
}
