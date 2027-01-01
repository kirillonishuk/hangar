import Foundation
import Testing
import ControlServer

@Suite struct CLICommandsTests {
    @Test func parsesEveryCommand() {
        let table: [([String], CLIParse)] = [
            (["sessions", "create", "--project", "p", "--name", "N", "--worktree", "--base", "origin/main", "--prompt", "do it"],
             .call(.tasksCreate(project: "p", name: "N", worktree: true, base: "origin/main", prompt: "do it"), json: false)),
            (["sessions", "create", "--project", "p", "--name", "N", "--worktree", "--branch", "feat/x"],
             .call(.tasksCreate(project: "p", name: "N", worktree: true, base: nil, branch: "feat/x", prompt: nil), json: false)),
            (["sessions", "create", "--name", "N", "--project", "p"],
             .call(.tasksCreate(project: "p", name: "N", worktree: false, base: nil, prompt: nil), json: false)),
            (["tabs", "send", "--tab", "ab12", "hello", "world", "--enter"],
             .call(.tabsSend(tab: "ab12", text: "hello world", keys: [.enter]), json: false)),
            (["tabs", "send", "hi", "--enter", "--tab", "ab12", "--key", "ctrl-c"],
             .call(.tabsSend(tab: "ab12", text: "hi", keys: [.ctrlC, .enter]), json: false)),
            (["tabs", "send", "--tab", "x", "--key", "escape", "--key", "down"],
             .call(.tabsSend(tab: "x", text: nil, keys: [.escape, .down]), json: false)),
            (["tabs", "send", "--tab", "x", "go", "--enter", "--wait"],
             .call(.tabsSend(tab: "x", text: "go", keys: [.enter], wait: true), json: false)),
            (["tabs", "send", "--tab", "x", "--key", "interrupt"],
             .call(.tabsSend(tab: "x", text: nil, keys: [.interrupt]), json: false)),
            (["tabs", "read", "--tab", "x", "--lines", "20", "--json"], .call(.tabsRead(tab: "x", lines: 20), json: true)),
            (["tabs", "read", "--tab", "x"], .call(.tabsRead(tab: "x", lines: 100), json: false)),
            // A drawer leaf id is a plain `--tab` ref.
            (["tabs", "read", "--tab", "55556666"], .call(.tabsRead(tab: "55556666", lines: 100), json: false)),
            (["tabs", "open", "--kind", "codex", "--session", "t", "--prompt", "go"], .call(.tabsOpen(task: "t", kind: .codex, prompt: "go"), json: false)),
            (["projects", "add", "../x"], .call(.projectsAdd(path: "/tmp/a/x"), json: false)),
            (["projects", "add", "/abs/./y/"], .call(.projectsAdd(path: "/abs/y"), json: false)),
            // A server path stays as typed: no local cwd, `~` is the server's home.
            (["projects", "add", "--host", "dev", "~/app"], .call(.projectsAdd(path: "~/app", host: "dev"), json: false)),
            (["projects", "add", "rel", "--host", "u@h", "--json"], .call(.projectsAdd(path: "rel", host: "u@h"), json: true)),
            (["projects", "list", "--json"], .call(.projectsList, json: true)),
            (["sessions", "list", "--project", "p"], .call(.tasksList(project: "p"), json: false)),
            (["sessions", "list"], .call(.tasksList(project: nil), json: false)),
            (["sessions", "archive", "--yes", "--session", "t"], .call(.tasksArchive(task: "t"), json: false)),
            (["sessions", "archive", "--yes", "--force", "--session", "t"], .call(.tasksArchive(task: "t", force: true), json: false)),
            (["sessions", "restore", "--session", "t"], .call(.tasksRestore(task: "t"), json: false)),
            (["sessions", "restore", "--session", "t", "--json"], .call(.tasksRestore(task: "t"), json: true)),
            (["sessions", "list", "--git"], .call(.tasksList(project: nil, git: true), json: false)),
            (["sessions", "list", "--project", "p", "--git", "--json"], .call(.tasksList(project: "p", git: true), json: true)),
            // `hangar ssh <host>` only opens the tab in the app (HD-064).
            (["ssh", "box"], .call(.sshOpen(host: "box"), json: false)),
            (["ssh", "--json", "u@h"], .call(.sshOpen(host: "u@h"), json: true)),
            (["ssh"], .usage("missing argument")),
            (["ssh", "a", "b"], .usage("unexpected argument \"b\"")),
        ]
        for (args, expected) in table {
            #expect(parseCLI(args, cwd: "/tmp/a/b") == expected, "\(args)")
        }
    }

    /// `hangar tasks …` and `--task` are silent aliases from before the rename to sessions (HD-073).
    @Test func legacyTaskAliases() {
        let table: [([String], CLIParse)] = [
            (["tasks", "list", "--project", "p", "--git"], .call(.tasksList(project: "p", git: true), json: false)),
            (["tasks", "create", "--project", "p", "--name", "N"], .call(.tasksCreate(project: "p", name: "N", worktree: false, base: nil, prompt: nil), json: false)),
            (["tasks", "archive", "--yes", "--task", "t"], .call(.tasksArchive(task: "t"), json: false)),
            (["tasks", "restore", "--task", "t", "--json"], .call(.tasksRestore(task: "t"), json: true)),
            (["sessions", "restore", "--task", "t"], .call(.tasksRestore(task: "t"), json: false)),
            (["tasks", "archive", "--yes", "--session", "t"], .call(.tasksArchive(task: "t"), json: false)),
            (["tabs", "open", "--task", "t", "--kind", "shell"], .call(.tabsOpen(task: "t", kind: .shell, prompt: nil), json: false)),
            (["sessions", "restore", "--task", "a", "--session", "b"], .usage("--session given twice")),
            (["sessions", "restore"], .usage("missing --session")),
        ]
        for (args, expected) in table {
            #expect(parseCLI(args, cwd: "/") == expected, "\(args)")
        }
        #expect(parseCLI(["tasks", "archive", "--task", "t"], cwd: "/") == .confirmRequired("refusing to archive without --yes"))
        #expect(!jsonRequested(["tabs", "open", "--task", "--json"]))  // still the value of the alias
        #expect(jsonRequested(["tasks", "list", "--frob", "--json"]))
        #expect(cliUsage.contains("hangar sessions list") && !cliUsage.contains("hangar tasks"))
    }

    @Test func textAfterDoubleDash() {
        #expect(parseCLI(["tabs", "send", "--tab", "x", "--", "--enter"], cwd: "/") == .call(.tabsSend(tab: "x", text: "--enter", keys: []), json: false))
    }

    @Test func usageErrors() {
        let table: [[String]] = [
            ["sessions", "create", "--project", "p", "--name", "N", "--base", "main"],
            ["sessions", "create", "--project", "p", "--name", "N", "--branch", "feat/x"],
            ["sessions", "list", "--frob"],
            ["sessions", "create", "--project", "p"],
            ["tabs", "read", "--tab", "x", "--lines", "abc"],
            ["tabs", "read", "--tab", "x", "--lines", "0"],
            ["tabs", "open", "--session", "t", "--kind", "diff"],
            ["tabs", "send", "--tab", "x"],
            ["tabs", "send", "--tab", "x", "--key", "home"],
            ["tabs", "send", "hi"],
            ["tabs", "read", "--tab"],
            ["projects", "add"],
            ["projects", "add", ""],
            ["projects", "add", "a", "b"],
            ["projects", "add", "a", "--host"],
            ["projects", "list", "extra"],
            ["projects", "frob"],
            ["sessions", "create", "--project", "p", "--project", "q", "--name", "N"],
            ["sessions"],
            [],
        ]
        for args in table {
            if case .usage = parseCLI(args, cwd: "/") {} else { Issue.record("\(args) → \(parseCLI(args, cwd: "/"))") }
        }
        #expect(parseCLI(["sessions", "archive", "--session", "t"], cwd: "/") == .confirmRequired("refusing to archive without --yes"))
    }

    @Test func jsonModeFollowsTheGrammar() {
        #expect(jsonRequested(["sessions", "list", "--frob", "--json"]))
        #expect(jsonRequested(["sessions", "archive", "--json", "--session", "t"]))
        #expect(jsonRequested(["frob", "x", "--json"]))  // unknown command: raw argv fallback
        #expect(!jsonRequested(["tabs", "open", "--session", "--json"]))  // the value of --session
        #expect(!jsonRequested(["tabs", "send", "--tab", "x", "--key", "--json"]))
        #expect(!jsonRequested(["tabs", "send", "--tab", "x", "--", "--json"]))
        #expect(!jsonRequested(["frob", "--", "--json"]))
        #expect(!jsonRequested(["sessions", "list"]))
    }

    @Test func timeoutsPerCommand() {
        #expect(requestTimeout(.tasksCreate(project: "p", name: "n", worktree: true, base: nil, prompt: nil)) == 300)
        #expect(requestTimeout(.tabsRead(tab: "x", lines: 1)) == 10)
        #expect(requestTimeout(.projectsList) == 10)
    }

    @Test func humanFormat() throws {
        let taskId = UUID(uuidString: "ABCDEF12-0000-0000-0000-000000000001")!
        let t1 = UUID(uuidString: "11112222-0000-0000-0000-000000000002")!
        let t2 = UUID(uuidString: "33334444-0000-0000-0000-000000000003")!
        let task = TaskInfo(id: taskId, name: "Fix login", project: UUID(), projectName: "web", status: "working", mode: "worktree",
                            path: "/w", branch: "fix-login", base: "main", tabs: [
                                TabInfo(id: t1, kind: .claude, title: "Claude", status: "working", leaves: []),
                                TabInfo(id: t2, kind: .shell, title: "zsh", status: "idle", leaves: []),
                            ])
        var withDrawer = task
        withDrawer.drawer = LeafInfo(id: UUID(uuidString: "55556666-0000-0000-0000-000000000004")!, kind: .shell, status: "idle")
        let data = try JSONEncoder().encode(TasksResult(tasks: [withDrawer]))
        #expect(formatHuman(.tasksList(project: nil), result: data) == """
        abcdef12  working  web/Fix login  ⎇ fix-login
            11112222  claude  working  Claude
            33334444  shell  idle  zsh
            55556666  drawer  idle  TERMINAL
        """)
        // No drawer shell yet: no key in the JSON, no line.
        #expect(!String(decoding: try JSONEncoder().encode(task), as: UTF8.self).contains("drawer"))

        let main = TaskInfo(id: taskId, name: "N", project: UUID(), projectName: "web", status: "idle", mode: "main-folder",
                            path: "/w", branch: nil, base: nil, tabs: [TabInfo(id: t1, kind: .claude, title: "C", status: "idle", leaves: [])])
        #expect(formatHuman(.tasksList(project: nil), result: try JSONEncoder().encode(TasksResult(tasks: [main])))
                == "abcdef12  idle  web/N\n    11112222  claude  idle  C")
        // `--git`: changes, dirty and ahead/behind on the task line; absent from JSON without it.
        #expect(!String(decoding: try JSONEncoder().encode(main), as: UTF8.self).contains("changes"))
        var withGit = task
        withGit.changes = ChangesInfo(added: 12, removed: 3, files: 4)
        withGit.dirty = true
        withGit.ahead = 2
        withGit.behind = 0
        #expect(formatHuman(.tasksList(project: nil, git: true), result: try JSONEncoder().encode(TasksResult(tasks: [withGit])))
                .hasPrefix("abcdef12  working  web/Fix login  ⎇ fix-login  +12 −3 in 4 files  dirty  ↑2 ↓0\n"))
        #expect(formatHuman(.tasksRestore(task: "t"), result: try JSONEncoder().encode(TaskResult(task: main)))
                == "restored abcdef12-0000-0000-0000-000000000001")
        #expect(requestTimeout(.tasksRestore(task: "t")) >= 60)
        #expect(requestTimeout(.tasksList(project: nil, git: true)) >= 30)
        #expect(requestTimeout(.tasksList(project: nil)) == 10)
        let create = ControlCall.tasksCreate(project: "p", name: "N", worktree: false, base: nil, prompt: nil)
        #expect(formatHuman(create, result: try JSONEncoder().encode(TaskResult(task: main)))
                == "session abcdef12-0000-0000-0000-000000000001 tab 11112222-0000-0000-0000-000000000002")

        let p = ProjectInfo(id: taskId, name: "web", path: "/src/web", exists: true)
        #expect(formatHuman(.projectsList, result: try JSONEncoder().encode(ProjectsResult(projects: [p]))) == "abcdef12  web  /src/web")
        let remote = ProjectInfo(id: taskId, name: "app", path: "/srv/app", exists: true, host: "dev")
        #expect(formatHuman(.projectsList, result: try JSONEncoder().encode(ProjectsResult(projects: [remote]))) == "abcdef12  app  dev:/srv/app")
        #expect(formatHuman(.projectsAdd(path: "/src/web"), result: try JSONEncoder().encode(ProjectAddResult(project: p, added: false)))
                == "abcdef12-0000-0000-0000-000000000001  /src/web  (already added)")
        #expect(formatHuman(.projectsAdd(path: "/src/web"), result: try JSONEncoder().encode(ProjectAddResult(project: p, added: true)))
                == "abcdef12-0000-0000-0000-000000000001  /src/web")
        let onHost = ProjectAddResult(project: remote, added: true, warnings: ["tmux missing on server; open Hangar → Server to install"])
        #expect(formatHuman(.projectsAdd(path: "~/app", host: "dev"), result: try JSONEncoder().encode(onHost))
                == "abcdef12-0000-0000-0000-000000000001  dev:/srv/app\nwarning: tmux missing on server; open Hangar → Server to install")
        #expect(requestTimeout(.projectsAdd(path: "~/app", host: "dev")) >= 60)
        #expect(requestTimeout(.projectsAdd(path: "/a")) == 10)
        #expect(requestTimeout(.tasksArchive(task: "t")) >= 60)
        let tab = TabInfo(id: t1, kind: .shell, title: "zsh", status: "idle", leaves: [])
        #expect(formatHuman(.tabsOpen(task: "t", kind: .shell, prompt: nil), result: try JSONEncoder().encode(TabResult(task: taskId, tab: tab)))
                == "tab 11112222-0000-0000-0000-000000000002")
        #expect(formatHuman(.tabsSend(tab: "x", text: "a", keys: []), result: try JSONEncoder().encode(SendResult(tab: t1, leaf: t2))) == "")
        #expect(formatHuman(.tabsSend(tab: "x", text: "a", keys: [], wait: true),
                            result: try JSONEncoder().encode(SendResult(tab: t1, leaf: t2, status: "not-started-yet", hint: "h"))) == "not-started-yet: h")
        #expect(requestTimeout(.tabsSend(tab: "x", text: "a", keys: [], wait: true)) > 10)
        #expect(formatHuman(.tabsRead(tab: "x", lines: 5), result: try JSONEncoder().encode(ScreenResult(tab: t1, leaf: t2, text: "$ ls\nfoo", lines: 2, truncated: false)))
                == "$ ls\nfoo")
        #expect(formatHuman(.tasksArchive(task: "t"), result: try JSONEncoder().encode(ArchiveResult(task: taskId, archived: true)))
                == "archived abcdef12-0000-0000-0000-000000000001")
        #expect(formatHuman(.tasksArchive(task: "t"), result: try JSONEncoder().encode(ArchiveResult(task: taskId, archived: true, worktreeRemoved: true)))
                == "archived abcdef12-0000-0000-0000-000000000001; its worktree is removed in 2 minutes (restore before that keeps every file), branch kept unless unused")
    }

    @Test func archivePassesTheCallingTab() {
        #expect(parseCLI(["sessions", "archive", "--yes", "--session", "t"], cwd: "/", callerLeaf: "ab12") == .call(.tasksArchive(task: "t", caller: "ab12"), json: false))
    }
}
