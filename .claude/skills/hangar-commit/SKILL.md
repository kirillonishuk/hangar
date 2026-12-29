---
name: hangar-commit
description: Branching, commit messages and authorship rules for Hangar. Use before creating a branch, committing, amending or pushing in this repo.
---

# Committing in Hangar

Policy lives in `AGENTS.md` («Не ходить по кругу», «Готово, когда») and `docs/RELEASING.md` («Branches and PRs»). This is the operational part.

## Branch
- Never commit on `main`. Branch from fresh `origin/main`: `git fetch origin && git switch -c <type>/<short-kebab> origin/main`.
- `<type>` is one of `feat/`, `fix/`, `docs/`, `ci/`, `chore/`.
- Parallel work goes in its own worktree beside the main checkout, never in `/tmp` or a session scratchpad (a reboot wipes them):
  ```sh
  root=$(cd "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd)   # the main checkout, from any worktree
  git worktree add -b <type>/<slug> "$root.worktrees/<slug>" origin/main
  ```
- Commit and push your branch after every finished step and before any long wait. Unfinished: a `wip: …` commit, amended before review. After the merge remove your own worktree with `git worktree remove` (no `--force`: a refusal means unsaved work); each holds over 1 GB of `.build`.
- Plans, release notes, screenshots for the owner: `.superpowers/<task>/` in the main checkout (gitignored) or the PR body. `/tmp` only for what a command can recreate.

## Message
- Conventional commit, English, imperative, lower-case summary, no trailing period: `feat(editor): …`, `fix(git): …`, `docs: …`, `ci: …`, `chore: …`. Scope is optional and names the area (`ui`, `editor`, `git`, `remote`, `cli`, …).
- `!` after the type (`feat!:`) only for a deliberate breaking change: on a PR title it cuts a major release.
- Body only when the "why" isn't obvious; one short paragraph.

## Authorship (CI enforces it)
- Commit as the configured git user. Never pass `--author`, never set `GIT_AUTHOR_*` / `GIT_COMMITTER_*`, never `-c user.*`.
- No `Co-Authored-By`, no "Generated with …", no AI attribution of any kind in messages, PR titles or bodies.
- Test fixtures that need a fake author set it inside the temp repo only (see `scripts/readme-media/setup.sh`), never on this repo.

## Content
- Small, focused commits: one logical change each; no drive-by refactors.
- Behaviour or scope changed → update `docs/superpowers/specs/2026-10-18-hangar-design.md` or add a decision **in the same commit**:
  - new file `docs/decisions/HD-NNN-<slug>.md` (NNN = next free number, 3 digits; slug = 1–5 lowercase ASCII words joined by `-`), first line `# HD-NNN — <date> — <title>`;
  - nothing else to edit: there is no hand-kept index (`scripts/decisions-index.sh` prints one);
  - right before push: `git fetch` and `git ls-tree --name-only origin/main docs/decisions/ | grep -o 'HD-[0-9]*' | sort | tail -1` — if your number is taken, rename to the next free one (file, heading, your references). Never renumber or edit others' decisions; amend one with a new decision that references it;
  - `scripts/check-decisions.sh` passes (CI runs it). Cite decisions as `HD-NNN`, never `#N` (GitHub turns that into a PR/issue link).
- Before committing: `git diff --cached` contains no secrets, real hostnames, usernames or home paths (`/Users/...`); fixtures use neutral names.
- `swift build` passes for code commits; tests per the `hangar-test` skill.

## Before push
```sh
scripts/check-commits.sh origin/main..HEAD   # authorship, no attribution trailers
```
If it fails: fix with `git commit --amend --reset-author` / reword. `git push --force-with-lease` is fine on your own feature branch before others use it. Never force-push `main` or a shared branch without the owner's OK.
