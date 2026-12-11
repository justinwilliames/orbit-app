> Personas are fictional cognitive frames — see the disclaimer at the top of the orbit-team SKILL.md. Nothing here is a statement by or about a real person.

# R1 Nebula (design lead): Command Centre window, 11 Dec 2026

Lean run, Round 1 only. Lead lens: design. Child lenses: product (Vector) and engineering (Nova), written by the same seat from the same captures.

## Evidence

Captured from `origin/main` at a3adc1f with the offscreen harness (`UISnapshotHarness/testLoopShots`, fixture `8x3`, Slack hidden, light). Nothing was launched or installed.

- `visual/toolbar-labels-before-default-1280.png`, `visual/toolbar-labels-before-default-480.png`
- `visual/narrow-view-before-map-focus-1280.png`, `visual/narrow-view-before-map-focus-480.png`

The default window is 1280 x 800 (`DesignTokens.Layout.windowWidth`). The minimum is 480 (`ModuleGeometry.minimumWindowWidth`). The narrow layout starts below 900 (`ModuleGeometry.narrowBreakpoint`).

## What a stranger sees at 1280 (Default view)

- Toolbar, 52 px tall: the Orbit mark, six unlabelled glyphs in a segmented control, then Voice, Save view, the view picker and Settings. The glyphs are a people icon, a flag, a speech bubble, a map, a document and a hash. Nothing says these are modules or what each one is. Labels appear only at 1380 and wider (`ModuleToggleBar.labelWidth`), so a new window never shows them.
- On and off read only by a light grey fill. Five are on and Slack is off; the difference is a grey pill against no pill.
- Agents module, top left, 24% width: a green "8 sessions · 24 agents" chip, then "No spoken lines yet", then about 250 px of empty panel. It holds the best-placed slot in the window and shows nothing.
- Live map, top right, about 340 px wide: 32 nodes with labels about 5 px tall. It reads as texture, not information. A List button exists but is not the default at this width.
- Every module header carries three or four icon buttons (Reload, Expand, Shrink, Hide). Five modules make 16 glyph buttons at rest.
- System Health shows a spinner and "Measuring Orbit and the Mac…" (fixture; the real app measures within seconds).

## What a stranger sees at 480 (narrow)

- Toolbar: mark, the six glyphs, then a `>>` overflow. Voice, Save view, the view picker and Settings are all inside the overflow. Settings is two clicks away and has no visible entry point.
- Modules stack in one column: Missions (open, about 400 px), then Pulsar (open). Agents, Live map and System Health sit below the fold, collapsed.
- Picking Map focus changes nothing here. The Default and Map focus captures at 480 are byte-identical (60,935 bytes each). Every built-in view stores the same narrow order (`ModuleNarrowLayout.standard`).

## Top findings (design)

1. **Module toggles are unnamed at the default size.** Six glyphs with no labels at 1280, where every new window opens. Spec principle 5 says labels over icons. The labelled control fits at 1280 with 12 pt to spare before Voice with Map focus picked (the longest built-in name) and 31 pt with Default, measured by a pixel scan of the toolbar row.
2. **The narrow window ignores the view.** Map focus at 480 shows Missions first and the map collapsed below the fold. A person who picks Map focus on a small window gets Default.
3. **The narrow toolbar hides Voice and Settings.** Both go to the overflow at 480. Folding the six toggles into one Modules menu below 900 would keep them on the bar.
4. **The Agents slot is empty most of the time.** About 250 px of blank panel in the top-left slot of Default.
5. **The map is unreadable at a quarter width.** Default the map to its List mode when the module is under about 420 px wide.
6. **Header chrome repeats.** 16 glyph buttons at rest across five headers. Show Expand and Hide on hover or focus; keep them in the keyboard and VoiceOver order.

## Dissent

- **PR #2's left nav rail in Default.** At the 480 minimum a rail of about 64 px takes 13% of the width, and `design/navigation-research.md` concluded against a sidebar or icon rail for five peer areas. Keep the toolbar control, or use #2's top-strip placement at every width. I would not merge the rail as the Default placement.
- **Hover-only header buttons (my own finding 6).** Nova is right that hover-only hides Hide from new users. Ship it only with a visible focus state and the existing context menu.
