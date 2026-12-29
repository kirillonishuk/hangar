---
name: hangar-release
description: PR → merge → release checklist for Hangar (daily batched release, version from PR titles/labels, release-now for urgent fixes, automated DMG verification). Use when opening a PR, when CI is red or stuck, when preparing or performing a merge to main, or checking a release.
---

# Hangar PR and release flow

Source of truth: `docs/RELEASING.md`. This is the order of work plus the guard rails.

**Needs the owner's explicit OK each time:** merging any PR, editing/deleting releases or tags, changing repo rulesets or workflow permissions. Prepare everything, then ask. The owner may give the merge OK in advance («вливай, когда зелёное»): valid for that PR, if after it came only fixes for CI or review.

## 1. Open the PR
Small change: open the PR when it is reviewed. Work over several days: a draft PR early; drafts get only the quick Linux checks. Run the full CI on a branch when a usable part is done: `gh workflow run ci.yml --ref <branch>`. It does not count for the merge; the run after «Ready for review» does. Collect review fixes into one push: each push to a ready PR cancels the current run and starts a new one.
- [ ] Branch pushed; `scripts/check-commits.sh origin/main..HEAD` passes (`hangar-commit` skill).
- [ ] Title is a conventional commit in English — it sets the bump: `type!:` major, `feat:` minor, anything else patch.
- [ ] Body: short English summary, what was verified (commands + results), screenshots for UI changes.
- [ ] Label: docs/CI/chore-only → `no-release`; title bump wrong → `major` / `minor` / `patch`; must ship today (urgent fix) → `release-now` (owner's call).
  `gh pr create --title "<title>" --body-file <file> --label no-release`

## 2. Before merge
Go through `docs/RELEASING.md` «Before merge»; the PR body holds the evidence for each line. Then:
- [ ] `gh pr checks <N>`: both required checks, `Build & test` and `Commit authorship`, are green («CI is red», 5).
- [ ] The branch adds a decision: its number is still free on `origin/main` (`docs/decisions.md`; CI sees only the branch itself).

## CI is red
1. Read the failed step and the annotations first (`gh run view <id>`, then with `--log-failed`): no machine, build, or test.
2. No machine ("not acquired by runner", cancelled while queued): nothing is wrong with the code, so don't change it and don't push. Check githubstatus.com, wait 30 minutes, `gh run rerun <id> --failed` once. Again: tell the owner and stop; propose a workflow change only if one runner label fails while others work.
3. A test failed: don't rerun everything. Run that suite alone: `gh workflow run ci.yml --ref <branch> -f filter=<Suite>`. Temporary prints go to a `diag/<slug>` branch. Fix, then one full run.
4. Fails only in CI: suspect the product too (CI: macOS 26, 3 cores).
5. Green = `Build & test` finished with `success` on the PR's last commit. `skipped` and `cancelled` are not green. Read the "retrying once" warnings: they hide a flaky test.
6. `Commit authorship` failed on the title or body: fix it with `gh pr edit`, then rerun the failed job when the run is over.

## 3. Merge (owner's OK first)
- Merge commit (GitHub allows nothing else): `gh pr merge <N> --merge --subject "Merge #<N>: <summary>" --body "<PR title>"`.
- Merging does not release: the Release workflow runs once a day and batches every PR merged since the last tag. It is scheduled for 06:00 UTC, but GitHub starts it hours late (usually 12:00–15:30 UTC): don't promise the owner a morning release. Plain PRs can be merged back to back.
- **`release-now` PRs: one at a time.** The merge releases immediately. Before the next one: `gh run list -w Release -L 3` and wait until the previous run is `completed` (`gh run watch <id>`). Runs share one concurrency group; a queued run replaces the waiting one.
- Release now without a label (owner's OK): `gh workflow run release.yml -f bump=auto` (or `patch` / `minor` / `major`).

## 4. Check the release (after the daily / `release-now` / manual run)
```sh
gh run list -w Release -L 3                         # green: the run verified its own DMG before publishing
gh release view vX.Y.Z -R kirillonishuk/hangar      # assets: Hangar-X.Y.Z.dmg and .dmg.sha256; Changes list the PRs
```
Report the version. A red run, a check by hand, a broken release: `docs/RELEASING.md` («Failed run», «After a release», «Broken release»); never delete or move tags.

**Never launch the released Hangar.app** (or `open` the DMG's app): it rewrites the owner's real `state.json`. The owner launches it by hand.
