#!/usr/bin/env bash
# Limits for the files agents load: lines, bytes (Cyrillic is 2 bytes a letter), and what each agent gets at start.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0
err() { echo "::error::check-agent-docs: $*" >&2; fail=1; }
size() { wc -c < "$1" | tr -d ' '; }
limit() { # <file> <max lines> <max bytes>
  local l b; l=$(wc -l < "$1" | tr -d ' '); b=$(size "$1")
  [ "$l" -le "$2" ] && [ "$b" -le "$3" ] || err "$1: $l lines, $b bytes; limit $2 lines, $3 bytes"
}
limit AGENTS.md 80 11264
limit CLAUDE.md 5 512
for f in .claude/agents/*.md; do limit "$f" 35 3584; done
for f in .claude/skills/*/SKILL.md; do limit "$f" 70 10240; done
for f in .claude/agents/*.md .claude/skills/*/SKILL.md; do
  d=$(sed -n 's/^description: //p' "$f" | head -1 | wc -c | tr -d ' ')
  [ "$d" -gt 1 ] && [ "$d" -le 500 ] || err "$f: description is $d bytes; needs 1-500"
done
for f in .claude/agents/*.md; do  # AGENTS.md + the agent + its preloaded skills
  sum=$(( $(size AGENTS.md) + $(size "$f") ))
  for s in $(sed -n 's/^  - //p' "$f"); do
    [ -f ".claude/skills/$s/SKILL.md" ] || { err "$f: no skill $s"; continue; }
    sum=$(( sum + $(size ".claude/skills/$s/SKILL.md") ))
  done
  echo "$f: $sum bytes at start"
  [ "$sum" -le 38912 ] || err "$f loads $sum bytes at start; limit 38912"
done
[ "$fail" = 0 ] || echo "Full? Remove or merge an old rule, turn it into a script, or move details to docs/. Only the owner raises a limit." >&2
exit "$fail"
