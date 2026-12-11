> Personas are fictional cognitive frames — see the disclaimer at the top of the orbit-team SKILL.md. Nothing here is a statement by or about a real person.

# R1 Nova (engineering lens): Command Centre window, 11 Dec 2026

Written by the design lead seat from the source on `origin/main` (a3adc1f); no separate agent ran. Engineering question: which fixes are small, safe and clear of open work?

## Findings

1. **Toggle labels are one constant.** `ModuleToggleBar.labelWidth` (1380) in `Sources/CommandCentre/ModuleToolbar.swift` decides labels against the window width. Lowering it to the default window width is a one-line change. Risk: the bar is centred, so it must not collide with Voice. Measured by a pixel scan of the toolbar row in the captures: 31 pt clear at 1280 with Default picked, 12 pt with Map focus, 8 pt at 1260 with Map focus. Use the default window width as the threshold; going lower buys little and eats the margin. A saved view with a long name widens the view picker and could still push an item into the overflow; the overflow already handles that.
2. **Narrow order is per layout but every preset passes `.standard`.** `ModuleLayout.preset(_:)` in `ModuleLayout.swift` sets `narrow: .standard` for all three. Giving Comms and Map focus their own `ModuleNarrowLayout` is data only. One trap: `isEdited` compares the stored layout with the preset, so a stored Map focus saved before the change would read "Map focus · edited". Treat a stored `.standard` narrow order as the preset's own in that comparison.
3. **Collision with PR #2.** #2 deletes `ModuleToolbar.swift` and `UnifiedToolbar.swift` and rewrites `ModuleWorkspace.swift`. It does not touch `ModuleLayout.swift`. Finding 2 is clear of it. Finding 1 is a one-line conflict that disappears if #2 lands; its nav must then carry labels itself.
4. **Narrow toolbar folding (design finding 3) touches the same file as #2.** Hold it until #2's direction is settled, or build it inside #2.

## Verification plan

- `swift build` and the full `swift test` from `macos/Pulsar`, with summary lines quoted.
- Before and after captures from `UISnapshotHarness/testLoopShots` (added in these PRs, opt-in, `PULSAR_LOOP_SHOTS=1 PULSAR_UI_SNAPSHOTS=<dir>`).

## Dissent

- Hover-only header buttons hide the Hide action from new users and from anyone on a trackpad who never hovers headers. I would rather merge Shrink and Hide into one overflow menu than hide both.
