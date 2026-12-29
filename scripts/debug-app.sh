#!/bin/bash
# One isolated DEBUG Hangar for a live check: own state, config, fake agents and project in /tmp/hangar-debug-<name>, a clean
# environment, windows behind the owner's. Never touches the owner's app, files or servers.
#   scripts/debug-app.sh start <name>                   # after `swift build`; BIN=<dir> for another debug build
#   scripts/debug-app.sh cmd   <name> "<command>" …     # debug channel: the `case`s in Sources/HangarUI/MainWindow+Debug.swift
#   scripts/debug-app.sh shot  <name> <file.png>        # the main window with its sheets and menus, by window id
#   scripts/debug-app.sh cli   <name> projects list     # the `hangar` CLI against this app, never the owner's
#   scripts/debug-app.sh stop  <name>                   # the app and what it started; the folder stays for a restart
# Remote servers and chats in every state: the richer world of scripts/readme-media.
set -uo pipefail
die() { echo "debug-app: $*" >&2; exit 1; }
D=$(cd "$(dirname "$0")/.." && pwd)
BIN=${BIN:-$D/.build/debug}
verb=${1:-} name=${2:-}
[[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || die "usage: debug-app.sh start|cmd|shot|cli|stop <name> …, a name of a-z, 0-9 and '-'"
shift 2
R=/tmp/hangar-debug-$name T=/tmp/hangar-debug-tools

# The pid file may outlive its process: only a HangarApp that runs from this build counts.
pid() { local p; p=$(cat "$R/app.pid" 2>/dev/null) && ps -o command= -p "$p" | grep -qF "$(cat "$R/app.bin")" && echo "$p"; }
kids() { local c; for c in $(pgrep -P "$1"); do echo "$c"; kids "$c"; done; }
tool() { mkdir -p "$T"; [ "$T/$1" -nt "$D/scripts/readme-media/$1.swift" ] || swiftc -O "$D/scripts/readme-media/$1.swift" -o "$T/$1" || die "$1 did not build"; }
send() { tool hgcmd; HANGAR_DEBUG_CHANNEL=$name "$T/hgcmd" "$@"; }

world() {
  mkdir -p "$R"/{state,home,bin,claude,codex,project}
  echo '{}' > "$R/claude/settings.json"; : > "$R/codex/config.toml"; : > "$R/ssh_config"
  cat > "$R/config.toml" <<TOML
language = "ru"
theme = "navy"
notifications = false
keep_awake = false
dock_badge = false
check_updates = false
claude_integration = true
claude_mcp = false
codex_integration = true
codex_mcp = false

[agents]
claude = "$R/bin/claude"
codex = "$R/bin/codex"
TOML
  printf 'export HOME=%s PATH=%s/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin\n' "$R/home" "$R" > "$R/home/.zshenv"
  printf 'HISTFILE=/dev/null\n' > "$R/home/.zshrc"
  printf '#!/bin/sh\ncase "$1" in --version) echo "2.1.358 (Claude Code)"; exit ;; mcp) exit ;; agents) echo "[]"; exit ;; esac\necho "fake agent: $*"; exec sleep 100000\n' > "$R/bin/claude"
  sed 's/2.1.358 (Claude Code)/codex-cli 0.50.0/' "$R/bin/claude" > "$R/bin/codex"
  printf '#!/bin/sh\necho "debug-app: no servers here" >&2; exit 255\n' > "$R/bin/ssh"
  chmod +x "$R"/bin/*
  ( cd "$R/project" && export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=Ada GIT_AUTHOR_EMAIL=ada@example.com GIT_COMMITTER_NAME=Ada GIT_COMMITTER_EMAIL=ada@example.com
    git init -q -b main && echo '# demo' > README.md && git add . && git commit -qm "Initial" && echo 'changed' >> README.md ) || die "no fixture project"
}

case "$verb" in
start)
  [ -z "$(pid)" ] || die "$name already runs: stop it first"
  # The string exists only in DEBUG builds; a release build would open the owner's real state.
  grep -aq HANGAR_DEBUG_PROJECT "$BIN/HangarApp" 2>/dev/null || die "no DEBUG build in $BIN: run swift build"
  lockf -k -s -t 0 /tmp/hangar-full-test.lock true || die "a full test run is going: wait for it"
  BIN=$(cd "$BIN" && pwd); [ -d "$R/state" ] || world
  rm -f "$R/state/hangar.sock"  # left by a killed run; waited for below
  echo "$BIN/HangarApp" > "$R/app.bin"
  ( cd /tmp; exec env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin USER="$USER" LOGNAME="$USER" HOME="$HOME" TMPDIR="$TMPDIR" \
    LANG=en_US.UTF-8 SHELL=/bin/zsh TERM=xterm-256color ZDOTDIR="$R/home" HANGAR_STATE_DIR="$R/state" HANGAR_CONFIG="$R/config.toml" \
    HANGAR_DEBUG_NO_ACTIVATE=1 HANGAR_DEBUG_BEHIND=1 HANGAR_DEBUG_CHANNEL="$name" HANGAR_DEBUG_PROJECT="$R/project" HANGAR_CLAUDE_JSON="$R/claude.json" \
    HANGAR_CLAUDE_SETTINGS="$R/claude/settings.json" HANGAR_CODEX_CONFIG="$R/codex/config.toml" HANGAR_SSH="$R/bin/ssh" HANGAR_SSH_CONFIG="$R/ssh_config" \
    "$BIN/HangarApp" > "$R/app.log" 2>&1 ) & echo $! > "$R/app.pid"
  for _ in $(seq 40); do sleep 0.5; [ -S "$R/state/hangar.sock" ] && break; done
  [ -n "$(pid)" ] && [ -S "$R/state/hangar.sock" ] || die "did not start, see $R/app.log"
  echo "$name runs, pid $(pid), files in $R" ;;
stop)
  app=$(pid); [ -z "$app" ] || { all=$(kids "$app"); kill -TERM "$app"
    for _ in $(seq 20); do kill -0 "$app" 2>/dev/null || break; sleep 0.5; done
    kill -0 "$app" 2>/dev/null && kill -KILL "$app"; }  # an open menu can hold the quit
  # What it started: its children, and orphans (parent 1) that still stand in this folder. Never by name.
  for p in ${all:-} $(lsof -a -d cwd -u "$USER" -Fpn 2>/dev/null | awk -v r="$R/" '/^p/{p=substr($0,2)} /^n/ && index($0 "/", r){print p}'); do
    [[ " ${all//$'\n'/ } " == *" $p "* || "$(ps -o ppid= -p "$p" | tr -d ' ')" = 1 ]] && kill -TERM "$p" 2>/dev/null
  done
  rm -f "$R/app.pid"; echo "$name stopped" ;;
cmd|shot|cli)
  app=$(pid); [ -n "$app" ] || die "$name does not run"
  [ $# -gt 0 ] || die "$verb needs an argument"
  case "$verb" in
  cmd) send "$@" ;;
  shot) tool comp; mkdir -p "$(dirname "$1")"
    send "window front"; sleep 1.2; "$T/comp" "$app" "$1" 2>> "$R/comp.log"; rc=$?; send "window back"
    [ $rc = 0 ] && [ -s "$1" ] || die "no capture, see $R/comp.log (Screen Recording allowed? else cmd $name \"snap <file>\")" ;;
  cli) exec env -i PATH=/usr/bin:/bin HOME="$R/home" HANGAR_SOCKET="$R/state/hangar.sock" "$(dirname "$(cat "$R/app.bin")")/hangar" "$@" ;;
  esac ;;
*) die "start, cmd, shot, cli or stop" ;;
esac
