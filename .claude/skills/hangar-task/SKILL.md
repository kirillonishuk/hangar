---
name: hangar-task
description: How to research, write, split and close Hangar tasks (GitHub issues). Use when the owner says "заведи задачу", "запиши, чтобы не забыть", "распиши задачу", asks what to do next, or before starting or closing an issue.
---

# Hangar tasks

A task is a GitHub issue in plain English; the repo is public. A small request made in chat is done at once, without an issue.

## Research first (read-only)
1. Duplicate? `gh issue list --state all --search "<words>"`: extend it instead.
2. What exists: code (`rg`), `docs/decisions/`, spec §1 «Вне рамок». Half of a wish is often built but hard to find. A task that contradicts a decision names it and the new fact that reopens it.
3. A bug: reproduce it in an isolated run, or write "not reproduced".
4. A command that can lose data: try it in a throwaway repository and write "checked with version N".
5. Ask the owner only what changes the result, with a recommendation.

## Template
Title: what the user gets, not what we build.
1. **Goal**: who gains what, 1–2 sentences.
2. **Today**: what the code does now (file and type names), what was decided or rejected (HD-NNN). Every sentence checked in the current `main`.
3. **User flows**: numbered steps, exact labels (ru and en), keys, place in the window.
4. **States**: empty, loading, error, offline, agent working, server, separate copy, huge.
5. **Rules**: exact commands and their order, what is refused and in which words, which input is untrusted, what can't be lost (stopped halfway, run twice, agent writing at the same moment).
6. **Data**: what, where, limits, removal, what an older version does with it.
7. **Steps**: each S (one small change) or M (one module plus UI, up to ~40 files) with its dependencies, usable by itself, never "model, then UI".
8. **Acceptance**: checks that can fail, by a test or by a person (which macOS). "Works well" is not one.
9. **Out of scope**: what a reader could expect but won't get.
10. **Decisions for the owner**: at most three, each with a recommendation, or "none".

- Bug or small change: only 1, 2 (steps to repeat, expected, actual, version), 5 if there is a risk, and 8.
- Unclear look: step 1 is a mockup with two variants; code starts after the owner chooses.
- Umbrella issue: layout, order and shared rules; the parts are linked issues.
- Length follows risk: 20 lines for a small fix, up to 180 for a new area. Skip a section that has nothing to say. No time estimates.

## Publish
- "Заведи задачу" is the OK to publish: publish, then give the title and link. Your own idea: ask first.
- Never in an issue: the owner's projects, other products as a model, hostnames, home paths, private screenshots, chat quotes, promised dates, links to files a reader can't open.
- `gh issue create --title "…" --body-file <file> --label bug` (or `enhancement`)

## Work
- Ready: a fresh person can name the first file to open, the first test and the words on the button; the owner's decisions for this step are answered; nothing contradicts a decision (else the new decision comes first).
- Brief for the implementer: issue number, step, files, spec sections; not a retelling.
- Scope changed: edit the issue. Found something else: tell the owner or a new issue, not a bigger PR.

## Close
- PR body: `Part of #N` for a step, `Closes #N` only for the last one, with the evidence for each acceptance line.
- Not doing it: close as not planned with one sentence why.
