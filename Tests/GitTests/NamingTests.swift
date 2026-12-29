import Foundation
import Testing
@testable import Git

@Suite struct NamingTests {
    @Test(arguments: [
        ("Починить логин", "pochinit-login"),
        ("Rate limit / login", "rate-limit-login"),
        ("Щука  Ёж", "shchuka-ezh"),
        ("Объявления: Хабр", "obyavleniya-khabr"),
        ("fix: API v2.1", "fix-api-v2.1"),
        ("--Café--", "cafe"),
        ("!!!", "task"),
        ("feat/oauth", "feat-oauth"),
        ("", "task"),
        ("Привет", "privet"),
        ("ъь", "task"),
        ("😀", "task"),
        ("a😀b", "a-b"),
        ("a..b", "a.b"),
        ("release.lock", "release"),
        ("a.lock.lock", "a"),
        ("HEAD", "head"),
    ])
    func slugCases(input: String, expected: String) {
        #expect(branchSlug(input) == expected)
    }

    @Test(arguments: [
        ("worktree-1", 1), ("worktree-12", 12), ("Worktree-3", 3), ("worktree-3/x", 3), ("worktree-3.hangar-removing", 3),
        ("worktree-3.8f0c.hangar-removing", 3), ("worktree-", nil), ("worktree", nil), ("worktree-3x", nil), ("worktree-3-old", nil),
        ("my-worktree-3", nil), ("worktree-x", nil), ("worktree--3", nil), ("worktree-99999999999999999999", nil), ("", nil),
    ] as [(String, Int?)])
    func copyNumbers(name: String, expected: Int?) { #expect(copyNumber(name) == expected) }

    @Test func nextNumberIsTheSmallestFree() {
        #expect(nextCopyNumber(taken: []) == 1)
        #expect(nextCopyNumber(taken: [1, 2, 4]) == 3)
        #expect(nextCopyNumber(taken: [2, 7]) == 1)
        #expect(copyName(3) == "worktree-3")
    }

    @Test func copiesFolderOfAProject() {
        #expect(copiesFolder(projectPath: "/u/dev/shop-api/", root: nil) == "/u/dev/shop-api.worktrees")
        #expect(copiesFolder(projectPath: "/u/dev/shop-api", root: "/tmp/wt/") == "/tmp/wt")
        #expect(copyPath(in: "/tmp/wt", name: "worktree-1") == "/tmp/wt/worktree-1")
        #expect(copyPath(in: copiesFolder(projectPath: "/u/app", root: "/"), name: "worktree-1") == "/worktree-1")
    }

    @Test func slugIsAlwaysValidBranchName() async throws {
        let inputs = ["", "-x", "..", "a..b", "a...b", "release.lock", "a.lock.lock", "a_.lock", "😀", "Привет", "日本語",
                      "fix/login", "Fix login", " . ", "@{-1}", "a@{b", "HEAD"]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-naming-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for input in inputs {
            let slug = branchSlug(input)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git", "check-ref-format", "--branch", slug]
            p.currentDirectoryURL = dir
            p.standardOutput = Pipe(); p.standardError = Pipe()
            try p.run(); p.waitUntilExit()
            #expect(p.terminationStatus == 0, "\(input.debugDescription) -> \(slug.debugDescription)")
        }
    }

    @Test func defaultRootIsNextToTheProject() {
        #expect(defaultWorktreeRoot(projectPath: "/u/dev/frontend-cd") == "/u/dev/frontend-cd.worktrees")
        #expect(defaultWorktreeRoot(projectPath: "/u/dev/frontend-cd///") == "/u/dev/frontend-cd.worktrees")
        // A symlinked project path is kept as given (no stat: it may be a server's path).
        #expect(defaultWorktreeRoot(projectPath: "/u/link-to-app") == "/u/link-to-app.worktrees")
        #expect(defaultWorktreeRoot(projectPath: "/Users") == "/Users.worktrees")
        #expect(defaultWorktreeRoot(projectPath: "/Users/me") == "/Users/me.worktrees")
        #expect(defaultWorktreeRoot(projectPath: "/") == "/.worktrees")
        #expect(defaultWorktreeRoot(projectPath: "//") == "/.worktrees")
        for path in ["/u/dev/app", "/u/dev/app/", "/Users", "/Users/me"] {
            #expect(!worktreeRootInsideProject(defaultWorktreeRoot(projectPath: path), project: path, local: false), "\(path)")
        }
    }

    @Test func insideRootLexical() {
        #expect(worktreeRootInsideProject("/p/app/wt", project: "/p/app", local: false))
        #expect(worktreeRootInsideProject("/p/app", project: "/p/app/", local: false))
        #expect(worktreeRootInsideProject("/p/app/.claude/worktrees/", project: "/p/app", local: false))
        #expect(!worktreeRootInsideProject("/p/app.worktrees", project: "/p/app", local: false))
        #expect(!worktreeRootInsideProject("/p/application", project: "/p/app", local: false))
        #expect(!worktreeRootInsideProject("/p", project: "/p/app", local: false))
        #expect(!worktreeRootInsideProject("/P/APP/wt", project: "/p/app", local: false))  // a server: case-sensitive
        #expect(!worktreeRootInsideProject("~/app/wt", project: "/home/me/app", local: false))  // `~` is the server's, not expanded
        #expect(worktreeRootInsideProject("~/app/wt", project: NSHomeDirectory() + "/app"))
        #expect(worktreeRootInsideProject(" /p/app/wt ", project: " /p/app "))
        #expect(!worktreeRootInsideProject("", project: "/p/app"))
        // `.` / `..` folded as text, also on a server.
        #expect(worktreeRootInsideProject("/p/nonexistent/../app/wt", project: "/p/app", local: false))
        #expect(!worktreeRootInsideProject("/p/app/new/../../x", project: "/p/app", local: false))
        #expect(worktreeRootInsideProject("/p/./app//wt/", project: "/p/app/.", local: false))
        #expect(lexicalPath("/a/../../b/./c//") == "/b/c")
        #expect(lexicalPath("a/../../b") == "../b")
    }

    @Test func insideRootResolvesSymlinksAndCase() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("hangar wt-root \(UUID().uuidString)")  // /var → /private/var too
        defer { try? fm.removeItem(at: dir) }
        let project = dir.appendingPathComponent("Проект")
        try fm.createDirectory(at: project.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: project)
        // Through a symlink, to a folder that doesn't exist yet.
        #expect(worktreeRootInsideProject(link.path + "/.claude/worktrees", project: project.path))
        #expect(worktreeRootInsideProject(dir.path + "/nonexistent/../Проект/wt", project: project.path))
        #expect(!worktreeRootInsideProject(project.path + "/new/../../x", project: project.path))
        #expect(worktreeRootInsideProject(project.path + "/.claude/worktrees", project: link.path + "/"))
        #expect(!worktreeRootInsideProject(defaultWorktreeRoot(projectPath: link.path), project: link.path))
        #expect(!worktreeRootInsideProject(dir.appendingPathComponent("Проект.worktrees").path, project: project.path))
        let caseSensitive = try project.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames ?? true
        #expect(worktreeRootInsideProject(dir.path.uppercased() + "/ПРОЕКТ/wt", project: project.path) == !caseSensitive)
    }
}
