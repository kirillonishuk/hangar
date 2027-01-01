<div align="center">

<img src="docs/assets/icon-256.png" width="128" height="128" alt="Hangar app icon">

# Hangar

A native macOS app for running Claude Code and Codex side by side: one chat per piece of work, each in Ghostty terminal tabs, with its branch, changes, Git history and an editor next to it.

[![Release](https://img.shields.io/github/v/release/kirillonishuk/hangar?sort=semver&filter=v*&color=4c8dff)](https://github.com/kirillonishuk/hangar/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/kirillonishuk/hangar/ci.yml?label=CI)](https://github.com/kirillonishuk/hangar/actions/workflows/ci.yml)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-1f2430?logo=apple)](#install)
[![License: MIT](https://img.shields.io/badge/license-MIT-2ea44f)](LICENSE)

<a href="docs/assets/hangar-demo.mp4">
  <img src="docs/assets/hangar-demo.gif" width="900" alt="Hangar demo: switching project tabs, a new chat created at once, an agent at work with subagents in the next chat, then a diff, the branch switcher and History">
</a>

</div>

## What it is

Hangar is a workspace for coding agents. You add projects (local folders or folders on an SSH server); each project holds chats. Questions that don't belong to a repository go to chats without a project. A chat is one piece of work for one or more agents: its own terminal tabs and splits, and either the project folder or a separate copy of it (a git worktree on its own branch). Every project is a tab at the top of the window with the state of its most urgent chat; the sidebar lists the chats of the selected tab and, below them, the ones that wait in other tabs. So you can run several agents at once and see which one needs you.

It is a Swift/AppKit app, not Electron. Terminals are [libghostty](https://github.com/ghostty-org/ghostty) and use your Ghostty config. Hangar does not replace the agents: it runs the `claude` and `codex` you already have.

## Screenshots

<table>
  <tr>
    <td width="50%"><img src="docs/assets/screenshots/main.png" alt="Project tabs at the top, the chats of one project with their states, subagents and background work, a chat waiting in another tab, a Claude Code transcript, the Changes tab"><br><sub>Project tabs, one project's chats, who waits in other tabs, Changes</sub></td>
    <td width="50%"><img src="docs/assets/screenshots/branch.png" alt="Branch switcher, opened from the button to the right of the chat's tabs"><br><sub>Branch switcher</sub></td>
  </tr>
  <tr>
    <td><img src="docs/assets/screenshots/new-chat.png" alt="New Chat sheet: project, agent, project folder or a separate copy on the branch worktree-3"><br><sub>New Chat with options (⇧⌘N)</sub></td>
    <td><img src="docs/assets/screenshots/history.png" alt="History with closed chats and past conversations; a sheet asks before a closed chat is deleted, with or without its conversations"><br><sub>History (⌘Y), deleting a closed chat</sub></td>
  </tr>
  <tr>
    <td><img src="docs/assets/screenshots/diff.png" alt="Side-by-side diff in the VS Code Dark+ theme"><br><sub>Diff, VS Code Dark+ theme</sub></td>
    <td><img src="docs/assets/screenshots/remote.png" alt="The Servers tab: a terminal on an SSH server with its Files panel"><br><sub>Servers tab: the server's files follow its folder</sub></td>
  </tr>
  <tr>
    <td><img src="docs/assets/screenshots/settings.png" alt="Settings, Appearance: three themes, each with its editor theme"><br><sub>Settings → Appearance</sub></td>
    <td><img src="docs/assets/screenshots/main-ru.png" alt="Russian interface: a Codex chat waiting for approval"><br><sub>Russian UI, a Codex chat waiting for approval</sub></td>
  </tr>
</table>

## Features

- **Project tabs.** Every project is a tab at the top of the window; ⌘O adds one. Closing a tab only hides it: the chats go on, and «+» or the list at the end of the tabs brings it back. Chats without a project and servers have icon tabs of their own.
- **Chats.** One row per chat in the sidebar of its project's tab. ⌘N starts one at once in the current project with your default agent, in its own separate copy (turn «New chats in a separate copy» off in Project Settings to work in the project folder); ⇧⌘N opens the full sheet: agent, separate copy, first message. A chat works in the project folder or in a separate copy (a git worktree with its own branch, both named `worktree-N` unless you type a branch, created next to the project, not inside it), optionally prepared with `pnpm install` / `yarn` / `bun`. If an agent renames the copy's branch or moves its folder (`git worktree move`), the chat follows; when it is not certain which copy is the chat's, «Update Path» asks. A deleted copy is said so instead of showing the project's files. A project with no open chats shows «+ New Chat» and «Archive · N».
- **Chats without a project.** ⌥⌘N (or «+» in the Chats tab, the speech bubble) starts your default agent in one shared Chats folder, for questions that aren't about a repository. Closing such a chat puts it to sleep; a click wakes it with its own conversation. Files dropped on its Files panel are copied into the folder and mentioned in the agent's input.
- **Agent states.** Working, waiting, done, error, at-limit and unknown (a server went out of reach), from Claude Code and Codex hooks: a dot in the sidebar, a word when a chat needs you, the bell's inbox, the Dock badge and notifications.
- **Subagents and background work.** Under a chat: the subagents its Claude started, and what it left running after its answer (commands, subagents, scheduled prompts). A click on a subagent opens its log.
- **Archive and delete.** Archiving (⇧⌘W) can be undone: a separate copy stays whole for 2 minutes, uncommitted files included. Hangar asks first when something would be lost, or when an agent or a program in a terminal would stop. A closed chat can be deleted for good, its Claude conversations moved to the Trash if you tick that. Settings → General can delete closed chats by themselves after 7, 14 or 30 days: off by default, announced a day ahead.
- **Branch beside the tabs.** Each chat shows its live branch at the right end of its tab strip. The switcher checks out a local or remote branch or creates a new one, and refuses when uncommitted changes or ignored files would be lost.
- **Project actions.** Named commands like «Dev server» → `pnpm dev`, «Test», «Lint», defined in Project Settings (optionally in a sub-folder such as `apps/cms`; «Add Action» suggests the `package.json` scripts of the root and every workspace package, plus Makefile and justfile targets) or shared with your team in `.hangar/actions.json` (entries you don't want can be hidden). ▶ beside the chat's tabs (⌘R), the chat's menu or the command palette runs one in the chat's folder or copy, in its own tab with the chat's `HANGAR_PORT`; running it again stops the old run (⌃C) and restarts it in the same tab. A command from the repository file runs only after you confirm it once (and again whenever it changes).
- **Inspector.** Files, Changes (not committed or the whole branch), Git (branches, graph, history with filters) and Search in files.
- **Editor and diff.** [Monaco](https://github.com/microsoft/monaco-editor), side-by-side or inline diff. TypeScript/JavaScript go to definition, references, hover and rename via the project's `tsserver`; Python, Swift, Go and Rust via `pyright`/`pylsp`, `sourcekit-lsp`, `gopls`, `rust-analyzer` when installed.
- **History (⌘Y).** Closed chats and past Claude and Codex conversations, searchable, with Continue. The Chats scope lists chats without a project by day and searches the text of their conversations.
- **Restore.** After a restart every chat reopens its tabs, splits and its own agent conversation (by id, never "the latest one in this folder").
- **SSH servers.** Remote projects run in `tmux` on the host and survive disconnects; statuses and limits come back over the SSH connection. Any host from `~/.ssh/config` also opens as a plain terminal in the Servers tab: its Files panel follows the terminal's current folder and uploads files and folders dropped from Finder (Skip / Replace, or Merge for a folder), over the terminal's SSH connection without a second login. When the host's config or shell doesn't allow that, the tab falls back to a plain `ssh` login.
- **Keep screen on.** The cup at the top of the window keeps the display on until you switch it off or quit. Separately, the Mac stays awake while agents work (Settings → General).
- **Usage limits.** Claude and Codex subscription limits (5 hours and week) in the sidebar.
- **Claude status line.** Hangar's own line under Claude's prompt: model, context, 5-hour and weekly limits (the freshest of all your chats, not just this one's last reply), optionally branch and effort; or keep yours. Only inside Hangar: in Terminal or iTerm you see your own line as before.
- **Appearance.** Hangar Navy, VS Code Dark+ and Graphite; each theme brings a matching editor theme, which you can customise color by color.
- **Quick open (⌘P), command palette (⇧⌘P),** `hangar` CLI and MCP server.
- English and Russian UI (follows the system by default). Shortcuts work in any keyboard layout.

## Install

Requires macOS 14 or later on Apple silicon (the app is arm64-only).

1. Download `Hangar-x.y.z.dmg` from [Releases](https://github.com/kirillonishuk/hangar/releases/latest) and drag Hangar to Applications.
2. The app is self-signed, not notarized. Allow the first launch with right-click → Open, or:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Hangar.app
   ```

Permissions you grant Hangar (screen recording, files and folders…) persist across updates: every release is signed
with the same certificate. Updating from an older ad-hoc signed build (before this change) asks for them one last time.

Hangar checks GitHub Releases once a day and shows «Update to X» at the top of the window: one click downloads the DMG, verifies its SHA-256 and replaces the app (Settings → General).

Install [Claude Code](https://docs.anthropic.com/en/docs/claude-code) and/or [Codex CLI](https://github.com/openai/codex) separately.

## Integrations

The first time an agent tab starts, Hangar asks once whether to connect to that agent and shows the exact diff of what it will write. Settings → Integrations has a switch per function:

| Agent | What Hangar adds | Gives you |
|---|---|---|
| Claude Code | hooks in `~/.claude/settings.json` | working / waiting / done / error states, inbox and notifications |
| Claude Code | a `statusLine` wrapper | usage limits in the sidebar, Hangar's status line (or your own line, unchanged) |
| Codex | `notify` in `~/.codex/config.toml` | done state and notifications |
| both | the `hangar` MCP server (`claude mcp add` / `codex mcp add`) | agents can list chats, open tabs and read them |
| both | the Hangar skill in `~/.claude/skills/hangar/` / `~/.codex/skills/hangar/` — **off by default**, only when you turn it on | agents know when and how to run sub-chats in parallel |

Changes are additive: Hangar only adds and removes its own entries, leaves yours as they are, refuses to write a file that changed under it, and keeps a backup of the previous file. The same functions are applied on SSH servers you connect (via a small `~/.hangar/bin/hangar-remote` script); MCP and the skill are on this Mac only.

## Keyboard shortcuts

| Keys | Action |
|---|---|
| ⌘N | New chat, at once in the current project, in its own copy |
| ⇧⌘N | New chat with options: agent, separate copy, first message |
| ⌘O | Add project (folder or server) |
| ⌥⌘N | New chat without a project |
| ⇧⌥⌘N | New sub-chat of the selected chat |
| ⌘T / ⌘W | New tab / close tab (in a split: the focused pane) |
| ⇧⌘W | Archive chat |
| ⌘D / ⇧⌘D | Split right / split down |
| ⌥⌘← → ↑ ↓ | Focus the split pane on that side |
| ⌘1 … ⌘9 | Go to tab 1…9 |
| ⌃Tab / ⌃⇧Tab | Next / previous tab |
| ⇧⌘] / ⇧⌘[ | Next / previous chat |
| ⌃⌘1 … ⌃⌘8 / ⌃⌘9 | Go to project 1…8 / the last project |
| ⌃⌘[ / ⌃⌘] | Previous / next tab at the top |
| ⌃⌘0 | Go to chats without a project |
| ⌃⌘P | All projects |
| ⌥⌘A | Go to the next chat that is waiting |
| ⌥⌘F | All waiting chats, whatever the tab |
| ⌘J | Toggle the terminal drawer |
| ⌘0 | Toggle sidebar |
| ⌥⌘I | Toggle inspector |
| ⇧⌘0 | Chat only: no inspector, narrow sidebar |
| ⌥⌘1 / ⌥⌘2 / ⌥⌘3 | Files / Changes / Git |
| ⇧⌘F | Find in files |
| ⌘P | Go to chat or file |
| ⇧⌘P | Command palette |
| ⌘Y | History |
| ⇧⌘L | Subscription limits |
| ⌘R | Run the chat's last project action |
| ⌥⌘R / ⌥⌘C | Reveal in Finder / copy path |
| F2 | Rename |
| ⌘/ | All shortcuts |
| ⌘, | Settings |

## CLI and MCP

The `hangar` CLI ships at `Hangar.app/Contents/Helpers/hangar` and talks to the running app over a local socket.

```sh
hangar sessions create --project acme-web --name discount-codes --worktree --prompt "Add a discount code field"
hangar tabs read --tab <id> --lines 40
hangar doctor
```

A chat is a `session` in the CLI and MCP (`hangar sessions …`, `sessions_list`); those names are the API and stay. They cover project chats only (plus sub-chats): chats without a project and server terminals aren't visible there. `hangar mcp` runs the MCP server over stdio (`--read-only` for the safe subset). Destructive calls require `--yes` / `yes: true`.

A new copy (`--worktree`) gets the branch and folder `worktree-N`; `--branch NAME` picks the branch, new or existing. `sessions archive` refuses, with the full list, when files would be lost or an agent or a program in a terminal would stop: `--force` / `force: true` archives anyway, but never over unsaved editor text or a git worktree lock.

MCP tools: `projects_list`, `projects_add`, `sessions_list`, `sessions_create`, `sessions_archive`, `sessions_restore`, `sessions_spawn`, `sessions_wait`, `sessions_note`, `tabs_open`, `tabs_send`, `tabs_read`, `tabs_wait`, `ssh_open`, `links_create`, `actions_list`, `actions_run`, `doctor`.

**Sub-chats.** A sub-chat is a way to do something in parallel: a full chat with its own terminal and agent, shown under its parent in the sidebar. Start one yourself — «New Sub-chat…» in a chat's menu, or ⇧⌥⌘N — or let an agent do it with `sessions_spawn` (CLI `hangar sessions spawn --name N --prompt TEXT`). By default it works in the parent's own folder — the same worktree (or main folder), so both chats share one checkout; pick «In a separate copy» (`worktree: true` / `--worktree`) for a new worktree instead. A sub-chat never touches its parent: nothing is typed into the parent's terminal. When it has fully finished — its agent stopped and no background task it started is still running — you get a notification and the sidebar shows its status. An agent that wants the result asks for it: `sessions_wait` blocks until the sub-chats are done, need input or failed, and returns each one's compact final message (capped at ~1500 characters; `still-running` on timeout: call again). Archiving a sub-chat never removes a worktree its parent still uses; archiving the parent takes its sub-chats along.

```sh
hangar sessions spawn --name release --prompt "Release 1.2 and wait until it is live"
hangar sessions wait          # all open sub-chats of this chat
hangar sessions note "Task 3/7 · review round 2"   # this chat's progress line ("" clears it)
hangar tabs wait --tab <id> --for idle --next      # until that tab's agent ends its next turn
```

An agent reports its progress with `sessions_note`: one short line (up to 100 characters) on its own chat, shown in the chat's tooltip in the sidebar and in `sessions_list` / `sessions_wait`; it stays until the agent replaces or clears it. `tabs_wait` blocks until a tab's agent ends its turn (`idle`), asks for input (`waiting`) or either (`any`), and returns its status and last message (`still-running` on timeout: call again); with `next: true` / `--next` the current state does not count — use it right after `tabs_send`.

**Hangar skill.** Settings → Integrations → «Hangar skill» (Claude Code and Codex, this Mac, off by default) installs a short skill at `~/.claude/skills/hangar/SKILL.md` / `~/.codex/skills/hangar/SKILL.md` that teaches the agent when and how to split work into sub-chats with these tools. Nothing is installed until you turn it on; turning it off removes Hangar's own file (a backup is kept), and someone else's `skills/hangar` is never touched.

**Project actions.** `hangar actions list` / `actions_list` shows the chat's actions and which are running; `hangar actions run --name "Dev server"` / `actions_run` starts one like the ▶ button (an agent can start the dev server it needs). Both default to the calling chat. A command from `.hangar/actions.json` that you haven't approved in Hangar is refused.

## Build from source

Requires an Apple silicon Mac, Xcode 26 with the Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`) and Zig 0.15 (`brew install zig@0.15` or [ziglang.org](https://ziglang.org/download/); only needed to build GhosttyKit, which is not in the repository).

```sh
git clone https://github.com/kirillonishuk/hangar.git && cd hangar
scripts/build-ghosttykit.sh   # vendor/GhosttyKit.xcframework at vendor/GHOSTTY_COMMIT
swift build && scripts/test.sh
scripts/bundle.sh             # build/Hangar.app (release; ad-hoc signed without the "Hangar Self-Signed" certificate)
scripts/make-dmg.sh           # build/Hangar.dmg
```

If Zig fails to link its build runner against the macOS 26 SDK, build GhosttyKit with Xcode 16 selected (`sudo xcode-select -s /Applications/Xcode_16.app`), as CI does, then switch back.

`swift run HangarApp` starts a debug build; `HANGAR_STATE_DIR` and `HANGAR_CONFIG` point it at separate state. Releases are cut once a day from what was merged into `main` ([`release.yml`](.github/workflows/release.yml)).

## Credits

- [Ghostty](https://github.com/ghostty-org/ghostty) by Mitchell Hashimoto and contributors (libghostty / GhosttyKit), MIT: terminal emulation and rendering.
- [Monaco Editor](https://github.com/microsoft/monaco-editor) 0.57.0, MIT: editor and diff view. Vendored in `Sources/HangarUI/Monaco` with its license and third-party notices.
- [TypeScript](https://github.com/microsoft/TypeScript) `tsserver`, Apache-2.0, and the language servers above: run from your project or `PATH`, not bundled.
- [Icons – Maintained](https://github.com/yusifaliyevpro/vscode-icons) by Yusif Aliyev, a fork of "Icons" by Mhammed Talhaouy, MIT: file icons. Vendored in `Sources/HangarUI/FileIcons`.
- [tmux](https://github.com/tmux/tmux) on SSH servers (not bundled).
- Simplicity rules in `AGENTS.md` are adapted from ponytail by DietrichGebert (MIT).

## License

[MIT](LICENSE) © Kirill Onishuk
