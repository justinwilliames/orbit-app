# UX loop synthesis: Command Centre window, 11 Dec 2026

Lean orbit-team run: Round 1 only. Lead lens design (`R1-nebula.md`), child lenses product (`R1-vector.md`) and engineering (`R1-nova.md`). All three were written by one seat from the same captures of `origin/main` at a3adc1f; no lens disagreed on a fact, so no full run was needed.

## Force-ranked improvements

1. **Name the module toggles at the default window size.** Every new window opens at 1280 and shows six unlabelled glyphs; labels start at 1380. Built: `nebula/loop-toolbar-labels`.
2. **Make the narrow window follow the chosen view.** At 480, Default and Map focus render byte-identical; Map focus there shows Missions first and the map collapsed. Built: `nebula/loop-narrow-follows-view`.
3. **Keep Voice and Settings on the narrow toolbar.** At 480 both sit in the `>>` overflow. Fold the six toggles into one Modules menu below 900. Held: it edits the file PR #2 deletes.
4. **Give the empty Agents slot back.** About 250 px of blank panel in the top-left slot of Default until an agent speaks. One-line empty state, then shrink to the chip row.
5. **Default the Live map to List when it is narrow.** At about 340 px wide the map's labels are about 5 px tall.
6. **Quiet the module header chrome.** 16 glyph buttons at rest across five headers. Merge Shrink and Hide into one menu rather than hiding them on hover (Nova's dissent accepted).
7. **Pull requests module.** Agents' open PRs with CI state. Highest-value new module; needs a data reader.
8. **Usage and limits module.** Slot already reserved in the Default layout; a branch is in flight.

Not ranked, to verify on a live install: Missions "Needs you · 1" against the map's "0 waiting" in the same frame. It may be fixture data.

## Dissent recorded

- **PR #2's left nav rail as the Default placement: wrong for this window.** At the 480 minimum a rail takes about 13% of the width, and `design/navigation-research.md` concluded against a sidebar or icon rail for five peer areas. Keep a toolbar control or #2's top strip. If #2 lands, its nav must carry module labels, or finding 1 regresses.
- **No new module before findings 1 and 2.** More modules make an unnamed control worse (Vector).
- **Hover-only header buttons: rejected** in favour of one merged menu (Nova).

## Built in this loop

| Rank | Branch | What changes |
|---|---|---|
| 1 | `nebula/loop-toolbar-labels` | `ModuleToggleBar.labelWidth` 1380 to 1280, with a test that the default window width shows labels |
| 2 | `nebula/loop-narrow-follows-view` | Comms and Map focus get their own narrow order; a stored view from before is not marked edited |

Screenshots for both are under `visual/`. The capture test is `UISnapshotHarness/testLoopShots` (`PULSAR_LOOP_SHOTS=1 PULSAR_UI_SNAPSHOTS=<dir>`).
