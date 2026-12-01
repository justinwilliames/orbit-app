# Cycle 3 — Nova (UX/product lens), commit 762069e

## Confirmed findings (ranked)

**1. The persona disclaimer is placed exactly where it won't be read.**
Evidence: `Sources/Views/Popover/RosterView.swift:63-74`; screenshots
`popover1.png` → `popover5.png` (live popover, Team tab, default on open).
Team is the default tab (`PopoverRootView.swift:58`), so a new user's first
screen is the roster — but the disclaimer sits *after* all 9 cast cards
(Pulsar + 8 drones), reachable only after ~3 scroll actions, and is rendered
in `.tertiary` + `.caption2` — the smallest, lowest-contrast text style used
anywhere in this view (every other label in the popover is `.secondary` or
`.primary`). Zoomed crop (`disclaimer_zoom.png`) confirms it reads as faint
grey-on-grey. Consequence: the one piece of copy whose entire job is telling
every user "these characters are invented, not real people" is the single
least-likely string in the app to actually be seen. Fix: move it directly
under the "MEET THE TEAM" header (above the cast list, not below), and bump
to `.secondary` — informational copy that only works if read shouldn't use
the app's most easily-skipped style.

## Plausible (not chased further)

- `Sources/Views/Popover/HistoryPanelView.swift`, `QueuePanelView.swift`,
  `NowPlayingView.swift` are never instantiated anywhere (`grep -rn
  "HistoryPanelView(|QueuePanelView(|NowPlayingView("` → zero hits outside
  their own file); only a stray comment in `PortraitView.swift:20` still
  names them. No user-visible harm today, but likely dead weight from before
  the Missions excision — worth a follow-up prune.

## What looked right