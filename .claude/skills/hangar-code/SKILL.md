---
name: hangar-code
description: How to write Swift code in Hangar — simplicity order, module boundaries, Theme/L10n/keyCode rules, energy, dependencies and user-file safety. Use before writing or changing any code under Sources/ or Tests/.
---

# Writing code in Hangar

Rules are in `AGENTS.md` («Простота», «Инженерные правила»); module map in spec §2 (`docs/superpowers/specs/2026-10-18-hangar-design.md`); UI per `hangar-design`. Below is how to apply them.

## Before writing
1. Check the decisions: `rg -n '<topic>' docs/decisions/`.
2. Walk the «Простота» order; `rg` for an existing helper and copy the surrounding style.

## Module boundaries (`Package.swift`)
- Only `GhosttyBridge` imports `GhosttyKit` / calls `ghostty_*`.
- `Workspace`, `Git`, `AgentStatus` (and other non-UI modules: `Exec`, `Usage`, `History`, `Integration`, `Power`, `ControlServer`, `FileOps`, `Update`) import no AppKit/SwiftUI and have unit tests.
- UI lives in `HangarUI`; `HangarApp` is the thin launcher; `hangar` is the CLI.
- A new target or dependency → `Package.swift` + a decision file (`docs/decisions.md`).

## UI
- Colors, sizes, radii, fonts only from `Theme` (`Sources/HangarUI/Theme*.swift`). Colors are per-theme (`ThemePalette`, decision HD-085): add a token to every palette, never a literal. AppKit layers must react to `hangarThemeDidChange`.
- Every user-visible string through `L10n` (`Sources/HangarUI/L10n.swift`): add the `Key` case and the string in **both** `Sources/HangarUI/Resources/ru.lproj/Localizable.strings` and `…/en.lproj/…` (a test checks completeness). ru is the source language.
- Hotkeys match `keyCode` (works in the Russian layout), via the `Shortcut` table; tooltips via `L10n.help`.
- No layout jumps (constant heights, reserved space), hand cursor on clickables.

## Beyond `AGENTS.md`
- Energy: no `Timer` / `asyncAfter` loops for state; one-shot work items are fine.
- User files are also `~/.config/hangar` and `~/Library/Application Support/Hangar`. Code that writes any of them is covered by tests using temp paths.
