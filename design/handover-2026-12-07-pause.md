# Handover: Command Centre pass paused (7 Dec 2026)

Paused on request to save usage. The merged work on `map/live-and-pings` is tested and installed. The CLI chat parity work is committed as WIP on its own branches and is not merged.

## Done (on map/live-and-pings, c728b20)

- Map labels: the live map mirrors the Agents list (b9d5145).
- Fan-out chunks, each merged:
  - `fan/chat` 305a7ab: the CLI chat no longer exits when the permission helper is missing; header "CLI chat · <account>"; image attach by paste, drop and picker.
  - `fan/accounts` cd00204: the add-account sheet, one "Account for usage" picker, account folders with links and a probe.
  - `fan/ui` 64b18b7: toolbar theme recolour and the Agents portrait hover.
  - `fan/usage` bcc766c: usage recorder around any status line, per-account usage files, System health lines, and "◆ Orbit" in the status line.
  - `fan/setup` 808c981: built-in intelligent-delegation and subagent-brief skills, the SessionStart primer and the SubagentStart hook (merged into settings, idempotent, and uninstall removes only Orbit's entries).
  - `fan/review` 5329df2: an opt-in design-review capture test (`PULSAR_UI_SNAPSHOTS=1 PULSAR_REVIEW_CAPTURE_DIR=...`).
- Integration c728b20:
  - account folders follow "Set up Claude Code";
  - one Undo for the links and the status line;
  - `ChatLaunchOptions` (model, effort, fork, permission route, extra system prompt, allowed tools).

- Pause fixes (the commit after c728b20): four integration failures from the merges.
  - The image-remove button uses the shared icon style.
  - Launcher tests install a permission helper, because no helper now means no flags.
  - The status-line test expects the usage wrapper, with the original kept in `statusline-usage.orig.json`.
  - Full suite after the fixes: 1086 tests, 56 skipped, 0 failures.

## Paused

1. **CLI chat parity, 7 chunks.**
   - Spec: `parity.brief` in the fan-out workspace, with per-chunk sections and the review findings assigned to each.
   - Each chunk is committed as WIP on its own branch. None was tested as a whole, and none is merged.

   | Chunk | Branch | WIP commit | State when stopped |
   |---|---|---|---|
   | composer | `par/composer` | 19b561b | debugging a crash in the trailing-button test |
   | history | `par/history` | a8c2836 | its test run was in progress |
   | rendering | `par/rendering` | 2881ff2 | about to run the filtered tests and proof renders |
   | preview (per-account artifact sign-in) | `par/preview` | 1b8ff7f | its build was in progress |
   | permissions | `par/permissions` | 09f4466 | writing the workspace CLAUDE.md |
   | controls | `par/controls` | 22f168a | compiled; tests running |
   | branch | `par/branch` | 8a67a0f | its test run was in progress |

2. **Per-account artifact preview.** This is the `par/preview` work: a persistent WebKit store per account, with Main reusing the claude.ai panel's store. It has not been checked live.
3. **Design review "after" pass.** The before pass found 84 renders and 41 findings, including 3 blockers:
   - QA-01: Tab is trapped;
   - QA-02: a permission request is invisible;
   - QA-03: the error preview is blank.

   Fixes for these are in the parity chunks, so they are not merged yet.

## How to resume

1. Each `par/<chunk>` branch has its own worktree, `wp-<chunk>`, next to the map worktree. Continue each chunk from its brief section. Run its filtered tests with the two-slot runner (`tw.sh <worktree> '<filter>' <log>`).
2. Merge the chunks into `map/live-and-pings` one at a time. Expect conflicts in `NativeChatModel`/`NativeChatView` and in the `Package.swift` test sources list. Union the test lists.
3. Run the full suite once. Then run the review capture again with `PULSAR_REVIEW_CAPTURE_DIR=.../review/after`, and fix or reason every finding.
4. Install with `scripts/install-pulsar-app.sh`, and check `curl 127.0.0.1:7865/health` (its `git` field).
5. Live checks after install:
   - a two-turn chat with an image;
   - restart, then resume;
   - the model picker;
   - a code block with Copy;
   - the artifact preview signed in. Report the sign-in state; never sign in for the user.

## Known side-findings

- About 20 tests construct `DashboardViewModel()`, which can reach the live daemon.
- `RoutingFlowSnapshot.countLabel` is unused.
- SessionLauncher and OverflowSource rely on an installed `pulsar-permissions` helper.
- The toolbar recolour is not visible in the offscreen proof renders, so confirm it in the real app. Save view and Settings may need `.prominent`.
