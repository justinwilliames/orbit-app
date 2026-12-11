# Orbit loop, 11 December 2026

One line per item, with its pull request. Three workstreams ran in parallel:
Codex compatibility (A), layout and modules (B) and chat parity with the Claude Code CLI (C).
Nothing here is merged: every merge to main still publishes a build to users until the
release pull request (#16) lands.

| Item | Stream | Pull request | State |
|---|---|---|---|
| This log, the Codex parity matrix and the chat gap list | lead | #14 | draft |
| Codex chat backend on `codex exec --json`, with thread resume | A | #17 | ready |
| Find Codex from a Finder-launched app, name Codex sessions, Codex setup steps | A | #18 | ready |
| Name the module toggles at 1280 wide, plus the lean UX review | B | #19 | ready |
| The narrow window follows the chosen view | B | #20 | ready |

## Codex parity

The full matrix is in `CODEX-PARITY.md`: 28 rows, 7 with no gap, 21 gaps. #17 and #18 fix 13.
Eight are left:

- The Pulsar plugin is not installed for Codex on this Mac. One press of Install Codex integration in Setup.
- Hook trust and needs-you alerts for Codex approvals need a check in a live Codex session first.
- Nothing in chat selects the Codex backend yet.
- Past Codex sessions are not read for titles and history.
- Orbit's status line cannot show in Codex. Codex's external status line is experimental and off.
- A Codex-only user cannot finish setup or start a Codex seat. That needs SessionLauncher and SeatRotation, which belong to the security pull request (#15).

## Dissent

- The left nav rail in #2 is wrong as the default. It takes about 13% of the width at 480 points, and `design/navigation-research.md` argues against a rail. See `ux/SYNTHESIS.md` in #19.
