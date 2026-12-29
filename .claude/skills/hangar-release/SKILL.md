---
name: hangar-release
description: PR → merge → release checklist for Hangar (daily batched release, version from PR titles/labels, release-now for urgent fixes, automated DMG verification). Use when opening a PR, when CI is red or stuck, when preparing or performing a merge to main, or checking a release.
---

# Hangar PR and release flow

Source of truth: `docs/RELEASING.md`. Read it; this is the checklist form plus the guard rails.

**Needs the owner's explicit OK each time:** merging any PR, editing/deleting releases or tags, changing repo rulesets or workflow permissions. Prepare everything, then ask.

## 1. Open the PR
Small change: open the PR when it is reviewed. Work over several days: a draft PR early; drafts get only the quick Linux checks. Run the full CI on a branch when a usable part is done: `gh workflow run ci.yml --ref <branch>`. It does not count for the merge; the run after «Ready for review» does. Collect review fixes into one push: each push to a ready PR cancels the current run and starts a new one.
- [ ] Branch pushed; `scripts/check-commits.sh origin/main..HEAD` passes (`hangar-commit` skill).
- [ ] Title is a conventional commit in English — it sets the bump: `type!:` major, `feat:` minor, anything else patch.
- [ ] Body: short English summary, what was verified (commands + results), screenshots for UI changes (isolated DEBUG build, see `hangar-test`).
- [ ] Label: docs/CI/chore-only → `no-release`; title bump wrong → `major` / `minor` / `patch`; must ship today (urgent fix) → `release-now` (owner's call).
  `gh pr create --title "<title>" --body-file <file> --label no-release`

## 2. Before merge (all of `docs/RELEASING.md` «Before merge»)
- [ ] `gh pr checks <N>` green (`Build & test` is required).
- [ ] Full local `scripts/test.sh` run shown, not assumed.
- [ ] Independent review done (`reviewer` agent), findings resolved.
- [ ] UI changes: owner has looked at the screenshots.
- [ ] Spec / decisions (`docs/decisions/`, `scripts/check-decisions.sh` passes) updated if behaviour changed.
- [ ] No secrets, hostnames, usernames, home paths in diff or screenshots.

## CI is red
1. Read the failed step and the annotations first (`gh run view <id> --log-failed`): no machine, build, or test.
2. No machine ("not acquired by runner", cancelled while queued): nothing is wrong with the code, so don't change it and don't push. Check githubstatus.com, wait 30 minutes, `gh run rerun <id> --failed` once. Again: tell the owner and stop; propose a workflow change only if one runner label fails while others work.
3. A test failed: don't rerun everything. Run that suite alone: `gh workflow run ci.yml --ref <branch> -f filter=<Suite>`. Temporary prints go to a `diag/<slug>` branch. Fix, then one full run.
4. Fails only in CI: suspect the product too (CI: macOS 26, 3 cores).
5. Green = `Build & test` finished with `success` on the PR's last commit. `skipped` and `cancelled` are not green. Read the "retrying once" warnings: they hide a flaky test.
6. `Commit authorship` failed on the title or body: fix it with `gh pr edit`, then rerun the failed job when the run is over.

## 3. Merge (owner's OK first)
- Merge commit only: `gh pr merge <N> --merge --subject "Merge #<N>: <summary>" --body "<PR title>"`.
- Merging does not release: the Release workflow runs daily at 06:00 UTC and batches every PR merged since the last tag (bump = highest among them, `no-release` ignored). Plain PRs can be merged back to back.
- **`release-now` PRs: one at a time.** The merge releases immediately. Before the next one: `gh run list -w Release -L 3` and wait until the previous run is `completed` (`gh run watch <id>`). Runs share one concurrency group; a queued run replaces the waiting one.
- Release now without a label (owner's OK): `gh workflow run release.yml -f bump=auto` (or `patch` / `minor` / `major`).

## 4. Check the release (after the daily / `release-now` / manual run)
The Release run creates a draft, verifies its DMG itself (step «Verify the draft release»: sha256, `CFBundleShortVersionString` == tag, `codesign --verify --deep --strict`, `Authority=Hangar Self-Signed`) and publishes the draft only if every check passes; a failure leaves an unpublished draft (recovery: `docs/RELEASING.md` «Failed run»).
```sh
gh run list -w Release -L 3                         # the run is green
gh release view vX.Y.Z -R kirillonishuk/hangar      # assets: Hangar-X.Y.Z.dmg and .dmg.sha256; Changes list the PRs
```
Report the run and the version; the owner launches the app by hand. Manual re-check if needed: the block in `docs/RELEASING.md` «After a release».

**Never launch the released Hangar.app** (or `open` the DMG's app): a release build ignores `HANGAR_STATE_DIR` and rewrites the owner's real `state.json`. The owner launches it by hand.

## Broken release
Never delete or move tags. `gh release edit vX.Y.Z --prerelease` (owner's OK) and ship a `fix:` PR.
