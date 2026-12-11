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
| Chat: Claude Code's slash commands and skills, command output, compaction line | C | #21 | ready |
| Chat: context window meter in the composer | C | #22 | ready |
| Read Codex session files for titles and last activity (stacked on #18) | A | #23 | ready |
| Live map: straight edges when two nodes line up | B | pending | in progress |
| Agents tab, live map and pop-over: one portrait ring width; Agents portraits about 15% bigger | B | pending | in progress |
| Live map: a state for every kind of work, so only an idle agent is grey | B | pending | in progress |
| Chat: answer Claude's multiple-choice questions in the chat | C | pending | in progress |
| Chat: choose Codex or Claude Code from the chat header (stacked on #17) | C | #24 | ready |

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

## Chat parity

The full gap list is in `CHAT-PARITY.md`: 20 gaps, and 12 more features already at parity.
#21 and #22 close three of them. The biggest gaps left are plan mode and permission modes,
choosing Codex in chat (now in progress), answering `AskUserQuestion`, and a cost readout.
#21 and #22 both edit the same lines of `ChatComposerCaptureTests`. Whichever merges second needs a one-line rename.

## Codex gaps after #23

The matrix row on past Codex sessions is closed by #23. Of the other seven, none can be fixed by code in this repo today:

- The Pulsar plugin install for Codex is one press in Setup.
- Hook trust and Codex approval alerts need a live Codex session with the plugin trusted, in Justin's own Codex setup. That would change his Codex config, so it was not done without him.
- The status line depends on an experimental Codex setting.
- Codex workspace sessions wait on the security pull request (#15), which owns SessionLauncher and SeatRotation.
- Choosing Codex in chat is in progress.

## Direction

Justin, 11 December: "at some point I think we make CLI the only option so that we can route better to the right logged-in CLIs."

This is a future decision, not current scope. Both chat modules stay for now. The claude.ai chat is removed only when all four of these hold:

- The Orchestrator (Pulsar) chat passes the full scenario list in `CHAT-BUGS.md` on both Claude Code and Codex.
- The Orchestrator seat runs in the background, with no Claude Desktop prompt (the `atlas/seat-background` pull request).
- A phone or remote path replaces what claude.ai gives today.
- Account routing exists: a picker or rules that send a chat to the right signed-in CLI, whatever its vendor. That covers each Claude Code account, Codex and future CLIs such as Gemini, all behind the chat provider adapter.

Justin added "regardless of which platform": the routing is not limited to Claude accounts.
