---
name: hangar-test
description: Building, testing and live UI verification for Hangar — swift build/test, filtered suites, flakiness lessons, isolated DEBUG app runs driven by the debug channel, README media. Use before running tests, writing tests, or launching the app to check UI.
---

# Testing Hangar

## Build and unit tests
- The owner works on this Mac (16 GB). One full run at a time on the whole machine (`scripts/test.sh` refuses a second one: wait, don't work around it), no live UI check beside it. Never generate CPU or memory load to provoke a flake.
- A fresh worktree has no `vendor/GhosttyKit.xcframework` (gitignored). Clone it from the main checkout instead of rebuilding: `cp -cR "$(git rev-parse --path-format=absolute --git-common-dir)/../vendor/GhosttyKit.xcframework" vendor/` (APFS clone, instant). Building it (`scripts/build-ghosttykit.sh`) needs Zig — an install, so ask first.
- `swift build` — debug build (needed for live checks too).
- `scripts/test.sh` — full suite (Swift Testing only: `@Suite`, `@Test`, `#expect`; there are no XCTest tests). It runs `swift test --disable-xctest` and also fails when a test process ended early with exit code 0, which SwiftPM reports as passed. It keeps tests in flight to twice the cores (HD-198); plain `swift test` starts all of them at once.
- Who runs what: implementer — the suites of the touched targets; reviewer — one full run on the final commit; CI — the full run before merge. A docs-only change needs none.
- While iterating: `scripts/test.sh --filter <SuiteOrTarget>` (options go through to `swift test`; e.g. `--filter TaskArchiveTests`, `--filter GitTests`). Report it as filtered, not as the full run.
- CI (`.github/workflows/ci.yml`, step «Test») builds with `swift build --build-tests` (zero warnings: `scripts/check-warnings.sh`), then runs `scripts/test.sh --skip-build --filter "^<Target>\."` per test target in parallel and the SERIAL suites alone with `--no-parallel`, under `AppleLanguages ru en`. CI retries a failed target once: a green run with the warning "retrying once" hides a flaky test. A test that passes only alone or only in one language is broken.

## Writing tests that don't flake
- Executable scripts (fake `ssh`, fake agents, hooks): create with `writeScript(_:to:)` (`Tests/Support/WriteScript.swift`, target `TestSupport`), never `write` + `chmod`. Each new executable gets an XProtect scan on first exec; fresh per-test scripts queue for minutes in a full run. Never write to a linked script in place.
- Git fixtures: `TempRepo` (`Tests/GitTests`, `Tests/HangarUITests`) — temp dir with a space and Cyrillic in the path; keep that.
- Never block the main actor: `@MainActor` UI suites keep it busy. Blocking waits (`waitUntilExit`, synchronous socket requests, git processes) run on a dedicated thread via `onThread` (`Tests/Support/Waits.swift`, target `TestSupport`), not the cooperative pool or `Task.detached`. Their timeouts are `offMainBound` (60 s), measured inside the off-main work, and a timeout fails with a message (e.g. `RawClient.read`).
- Waiting for a condition: `waitUntil { … }` from `TestSupport`, never a private wall-clock loop. It counts polls (≥ 60 s by default), so a main actor stalled for seconds by other suites can't use up the budget. After a wait use `try #require`, never `!`; cleanup in `defer`. Product timeouts that a stalled test main actor would trip get a test seam (`ControlServer.idleTimeout`, `HANGAR_MIN_TIMEOUT` for the CLI).
- A test that waits for a web page (Monaco, HTML) shows it in an `OpenWindow` (`Tests/HangarUITests/OpenWindow.swift`). WebKit takes any other page of a test for hidden: 30 s after the load began its process drops to background priority and on a busy Mac never finishes. Evidence: `/usr/bin/log show --info --predicate 'subsystem == "com.apple.WebKit"'`.
- A sleeping Mac breaks time limits: keep the lid open and run `caffeinate -i scripts/test.sh` (stops idle sleep, not the lid). In tests, bounds use `SuspendingClock`, never `ContinuousClock` or `Date`. Better no bound at all: check that the event itself woke the waiter, or count steps instead of seconds. `pmset -g log` shows sleeps.
- Keyboard focus moves some turns late: `Panes.keeps(view)` in `ExplorerTests`, not a pause and one look.
- A child process a test starts ends by itself in a bounded time and calls `detachOutput()`: one that outlives a killed run would hold the pipe of `swift test` and hang it for hours.
- Reproduce a load flake by blocking the main actor (a throwaway `@MainActor` test that `usleep`s 12 s in a loop, run alongside the suite).
- Tests never touch real user files: temp dirs only, explicit URLs for Claude/Codex settings, fixture ssh config.

## Live UI check (DEBUG build only)
Never run a release build or `/Applications/Hangar.app`; never `swift run` without isolation. Copy the pattern from `scripts/readme-media/common.sh` (`launch`, `cap`, `stop_app`):
- Env: `HANGAR_STATE_DIR` and `HANGAR_CONFIG` under `/tmp/<name>`, `HANGAR_DEBUG_NO_ACTIVATE=1`, `HANGAR_DEBUG_CHANNEL=<name>` (parallel instances don't cross-talk), `HANGAR_DEBUG_PROJECT=<fixture repo>` (enables the debug channel), `HANGAR_CLAUDE_SETTINGS` / `HANGAR_CODEX_CONFIG` under `/tmp`, `HANGAR_SSH` / `HANGAR_SSH_CONFIG` pointing at a fake ssh + fixture config. Fake `claude` / `codex` via `[agents]` in the temp config (see `scripts/readme-media/setup.sh`).
- Window chrome (titlebar, toolbar, corners): the SDK the binary records decides how macOS draws the window. The default `swift build` (swiftbuild backend, `.build/out/Products/Debug`) records SDK 14: old window (corners 12, titlebar 52); native-layout builds (`.build/arm64-apple-macosx/debug`) and the release record the real SDK (26.x). Check `otool -l <bin> | grep -A4 LC_BUILD_VERSION`; if it says 14, build `swift build --build-system native --scratch-path .build-native --product HangarApp` for chrome checks and delete `.build-native` afterwards (HD-120).
- Start `.build/debug/HangarApp` in the background with `env -i` + those vars, save the pid.
- Drive it with distributed notifications `dev.hangar.debug.<channel>`, object = command (`scripts/readme-media/hgcmd.swift`; commands are the `case`s in `Sources/HangarUI/MainWindow+Debug.swift`, e.g. `task`, `select`, `key`, `settings`, `theme`, `dump <file>`, `snap <file>`). Pause between commands.
- Capture by window id of that pid (`scripts/readme-media/wid.swift`, `comp.swift`, or `screencapture -l <id>`) — never full-screen grabs (they leak the owner's desktop). If terminal layers come out blank, use `snap <file>`. Screenshots for the owner: `.superpowers/<task>/shots/` of the main checkout.
- CLI / MCP / hook calls: an agent running inside Hangar inherits `HANGAR_SOCKET` of the owner's real app. Unset every `HANGAR_*` first (`env -i … HANGAR_SOCKET=<test state dir>/hangar.sock .build/debug/hangar …`) and check that `projects list` shows only the fixtures before any write.
- Don't use the `activate` debug command or `osascript … activate`: it steals the owner's focus.
- Always stop afterwards: `kill -TERM <pid>`, then the fake agents/ssh and the app's `tmux -L hangar` servers you started: write their pids down while the app runs, never `pkill` by name (`record` and `stop_app` show how). Leave nothing running.

## Never
- Real `claude mcp add` / `codex mcp add`, or anything writing `~/.claude`, `~/.codex`, Ghostty config, real Hangar state — without the owner's consent.
- Dialing real ssh hosts from tests or debug runs.

## README media
`scripts/readme-media/{shots,video,social}.sh` (usage in `common.sh`): fixture world under `/tmp/hg-media`, output in `/tmp/hg-media-out`; copy into `docs/assets/` only after the owner has looked. Needs Screen Recording permission for the terminal. Built from `.build-native/debug` (the window gets the real SDK's chrome, see above; `BIN=` for another dir); PNGs are quantized with `ffmpeg`. The window comes to the front only while capturing or recording.
