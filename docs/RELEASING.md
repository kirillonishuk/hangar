# Releasing Hangar

Releases are cut by `.github/workflows/release.yml` once a day from what was merged into `main`, not on every merge
(decision HD-145). CI (`.github/workflows/ci.yml`) runs `swift build` and `scripts/test.sh` on every PR that
is not a draft; a draft gets only the quick Linux checks, «Ready for review» starts the full run (HD-199). A warning of
ours in the debug or release build fails it (`scripts/check-warnings.sh`). The `main` ruleset requires two checks:
`Build & test` and `Commit authorship`. The second fails on commits by anyone but the owner, on attribution trailers
(`scripts/check-commits.sh`), on a PR title without a type or in Russian, on a broken decision file and on an agent rule
file over its limit. CI also runs on every push to `main`, only to refresh the caches PRs
read (GhosttyKit, SwiftPM `.build`). In CI and Release a Linux job takes GhosttyKit from the cache; the `macos-15` job
runs only when its inputs changed (cache miss). With neither, `Build & test` fails rather than being skipped.

## When a release is cut

- **Daily, scheduled for 06:00 UTC** (GitHub starts it hours late, usually between 12:00 and 15:30 UTC), if
  `main` has PRs merged since the last `v*` tag that are not labelled `no-release`. One release covers all of them.
- **Urgent:** label the PR `release-now` before merging; the merge releases `main` immediately (that PR and everything
  merged before it).
- **Manual:** Actions → Release → Run workflow (`workflow_dispatch`), see «Manual releases».
- A merge without `release-now` cuts nothing by itself.

## Branches and PRs

- `main` changes only through PRs. No direct pushes and no force pushes to `main` (the ruleset blocks both).
- Branch names, commit messages, authorship: `.claude/skills/hangar-commit/SKILL.md`.

## Version

Each PR's title is a conventional commit and sets that PR's bump; a release takes the highest bump among the PRs
since the last `v*` tag (major > minor > patch), ignoring `no-release` PRs (`scripts/release-bump.sh`):

| PR title | Bump |
| --- | --- |
| `type!: …` or `type(scope)!: …` | major |
| `feat: …` or `feat(scope): …` | minor |
| anything else | patch |

Overrides, highest priority first:

1. Raise `CFBundleShortVersionString` in `Resources/Info.plist` above the last tag: that exact version is released.
2. Label `major`, `minor` or `patch` on the PR (sets that PR's bump).

PRs that only touch docs, CI or chores get the `no-release` label: they never cause a release and are left out of the
bump and the release notes.

## Before merge

- [ ] CI is green: `Build & test` finished with `success` on the last commit.
- [ ] Independent review done, findings resolved; the reviewer's full `scripts/test.sh` run is shown (final commit or only
      small fixes after it), or "docs-only: none".
- [ ] UI changes: screenshots from an isolated DEBUG build (`.claude/skills/hangar-test/SKILL.md`, «Live UI check»)
      are in the PR body, and the owner has looked at them.
- [ ] A decision in `docs/decisions/` or the spec is updated if behaviour changed.
- [ ] PR title, PR body and release notes are in English.
- [ ] `Commit authorship` is green: authors, no attribution, PR title, decision files, limits of agent rule files.
- [ ] No secrets, real hostnames, usernames or home paths in the diff or screenshots.
- [ ] Bump label or `no-release` set if the title alone is not right; `release-now` only if it must ship today.

## Merge

- Merge commit; GitHub allows no squash or rebase. Commit title: `Merge #N: <summary>`, body: the PR title.
- PRs without `release-now` can be merged back to back: nothing is released until the daily run.
- `release-now` PRs: one at a time. Wait for the previous Release run to finish before merging the next one: release
  runs share one concurrency group, a second waiting run replaces the first, and every run builds the current `main`.

## After a release: verification

The Release run publishes only after verifying: it creates a draft release, its step «Verify the draft release»
downloads `Hangar-X.Y.Z.dmg` and its `.sha256` from the draft and fails the run unless the checksum matches,
`CFBundleShortVersionString` is the tag's version, `codesign --verify --deep --strict` passes and the signature's
authority is `Hangar Self-Signed`; only then «Publish the verified release» turns the draft into the release. So:

1. The Release run is green (a red run leaves a draft that users cannot see, see «Broken release»).
2. The owner launches the new version by hand.

The same check by hand, if ever needed:

   ```sh
   V=X.Y.Z; dir=$(mktemp -d); cd "$dir"
   gh release download "v$V" -R kirillonishuk/hangar -p "Hangar-$V.dmg*"
   shasum -a 256 -c "Hangar-$V.dmg.sha256"
   mnt=$(hdiutil attach -nobrowse -readonly "Hangar-$V.dmg" | awk -F'\t' '/\/Volumes\//{print $NF}')
   /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$mnt/Hangar.app/Contents/Info.plist"  # must be $V
   codesign --verify --deep --strict "$mnt/Hangar.app"
   codesign -dvv "$mnt/Hangar.app" 2>&1 | grep Authority   # must be Authority=Hangar Self-Signed
   hdiutil detach "$mnt"
   ```

Do not launch the app from automation: a release build ignores `HANGAR_STATE_DIR` and rewrites the real
`state.json`.

## Signing

Releases are signed with the self-signed "Hangar Self-Signed" certificate (SHA-1
`2BC32E9E59D0A3BB47BA27D3E2410F0A86F16768`, valid to 2046) so macOS keeps users' permissions across updates
(decision HD-129, `docs/decisions/HD-129-*.md`). The Release workflow imports it from the secrets `HANGAR_SIGN_P12` (base64 of the .p12)
and `HANGAR_SIGN_P12_PASSWORD` into a temporary keychain and fails without them. Never replace the certificate: a new
one resets every user's permissions. CI on PRs signs ad-hoc.

## Release notes

English. The workflow writes the Install steps and a «Changes» list: one line per PR in the release (title and
number, `no-release` PRs left out) and a full-changelog link. Edit the release if the list needs a short human summary
of the changes.

## Failed run (draft or tag left behind)

The tag `vX.Y.Z` is pushed before the release is created, so the daily «last tag» is already `vX.Y.Z` and a rerun
cannot start from scratch (it fails on `git tag -a`, and a rerun of «Create draft» on an existing release).

- **Verification failed** (draft exists, not public): fix the cause as a `fix:` PR; it ships as the next patch. To
  publish this very draft anyway after checking it by hand (block above), run `gh release edit vX.Y.Z --draft=false`;
  otherwise `gh release delete vX.Y.Z` (the draft only, never the tag).
- **Tag ok, release creation or publish failed** (no draft or a good draft): do not rerun the job. If a verified draft
  exists, publish it with `gh release edit vX.Y.Z --draft=false`. Otherwise push no new tag: run Release by hand
  (`workflow_dispatch`) after the fix, which cuts the next patch; or, to release exactly that tag, build it from the
  tag by hand and `gh release create` it.

## Broken release

- Never delete or move tags.
- Mark the release as pre-release (`gh release edit vX.Y.Z --prerelease`) or edit its notes to describe the problem.
- Ship the fix as a `fix:` PR; it becomes the next patch release.

## Manual releases

- **Actions → Release → Run workflow** (`workflow_dispatch`): releases `main` now. Bump `auto` (default) is the
  highest among the PRs since the last tag (patch if all are `no-release`); `patch`, `minor`, `major` force it. A raised
  `Info.plist` version still wins. Nothing new on `main` since the last tag → nothing is released.
- Pushing a `v*` tag releases that tag as is: the version is the tag name and no new tag is created. The push must
  come from a person (a tag pushed with `GITHUB_TOKEN` triggers nothing), and the tag must not have a release yet.
