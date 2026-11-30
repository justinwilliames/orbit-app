# Handover: Pulsar Command Centre (30 Nov 2026)

Who's handing over: the session that built the Command Centre. The next owner is the new
Command Centre build session. Only one session edits `~/code/pulsar` at a time.

## Where main is

See `git log` on main. This note is committed on top of the work below. Every item was built
and then checked in the running app (`/Applications/Pulsar.app`) before it was pushed.

| Commit | What | How it was checked |
|---|---|---|
| `4cb1fc2` | Command Centre window, Slack panel, Arrange with Claude, data layer | Live window with 58 sessions; AX placement read back `(575,33,937,949)` |
| `c00ca6f` | Window comes to the front; no Accessibility prompt when it opens | Button press logs "opening Command Centre" |
| `b725259` | Orbit logo, black and white, full `.icns`, 18pt menu-bar template | Dock-size comparison render |
| `7d07887` | Needs you, Programs, Map, drone chips, `GET /drones`, coloured borders, 400pt Slack | Window-only screenshots of each tab |
| `d757335` | Setup tab and the grouped, previewable installer | Sandbox HOME test: preview writes nothing; idempotent; uninstall restores `settings.json` exactly |
| `8790514` | `install-hooks.sh` treats a status line as Pulsar's only by realpath | Temp profiles: the Caveman status line survives; malformed JSON exits 1 untouched |
| `1cd7670` | "Other sessions" / "Sessions" section for unsectioned sessions (20 most recent in 7 days) | 74 → 97 sessions; heading found in the accessibility tree |
| `953d58d` | Adaptive header: one row, icon-only row, or two rows | Running app at 820pt (two rows, all tabs and controls) and 1280pt |

## Queue, in order (nothing below is built yet)

1. ~~Header that adapts to width~~: landed (see the table).
2. **Agents per session (real signals only).** Remove the hash-assigned "lead drone" in
   `AgentMapReader.drone(for:config:)`. Each session shows only the agents actually in use:
   - a **"Claude"** chip for the session's own turn (no drone identity; never invent one);
   - one chip per **sub-agent drone** from the hook, keeping the hook's category;
   - a **"Codex"** chip per live Codex run.
   A parent rolls up its children's chips; the Chief of Staff rolls up everything. Show nothing
   for agents that can't be seen. Agreed with the orchestrator on 30 Nov.
3. **Search and Recent.** A ⌘K quick switcher (title, project folder, branch; Return opens),
   a Recent list, and a Show archived filter.
4. **Slack.** A real 400pt side column that content never scrolls under. An icon-only button
   that uses the installed Slack app's icon (`NSWorkspace` → `icon(forFile:)`, never bundled),
   with an SF chat glyph as fallback, a selected state, and a "Show Slack" / "Hide Slack" tooltip.
5. **Side-by-side docking.** It replaces the Arrange button:
   - Every "Open in Claude" opens the session (`claude://claude.ai/epitaxy/<local_id>`) and
     docks Claude beside Pulsar.
   - Collapse Claude's sidebar through AX **only on the first dock**. If the user re-opens it,
     respect that and never re-collapse until they undock and re-dock. If the toggle can't be
     found, show the notice "Couldn't hide Claude's sidebar; hide it in Claude for a cleaner fit."
   - Clicking another session only switches it; don't re-tile.
   - Remember the split, handle a display change, and leave full-screen Claude alone.
   - AX order is size → position → size. Claude animates moves, so read the frame back after
     about 1.2s and retry once.

The R4 plan (`design/team-review-2026-11-30/R4-orchestrator-action-plan.md`, gitignored, kept
locally) also holds items 2–8, 9a (setup gate: hooks and Chief of Staff are required, voice is
optional), 11 (generic vocabulary: tabs "Needs you" / "Sessions" / "Agent map", with no
"Programs") and 12 (slimmer menu bar). The new session's `/pulsar-team` UX review is meant to
fold all of this into one plan.

## Agent signals and where they come from

| Signal | Source | Live? |
|---|---|---|
| Sub-agents | SubagentStart/Stop hooks → `GET /drones` gives `{agent_id, category, session_id}`; the CLI id maps to a desktop session via `cliSessionId` | yes |
| Sub-agent history | `<transcript>/subagents/agent-<id>.meta.json` | history only |
| Tools, skills, MCP | `tool_use` names in `~/.claude/projects/*/<cliSessionId>.jsonl` (names only, never content) | near-live |
| Codex runs | `codex exec` processes inherit `CLAUDE_CODE_HOST_SESSION_ID`; read it with `ps -E` as the same user | yes |
| Sessions started | the session file's `spawnedFrom` and `startChain` | yes |
| The session's own turn | the session file was written in the last 90s (files only; the plugin's `isRunning` comes from the app tool) | heuristic |

Not detectable: Codex Cloud or ChatGPT-app runs, cloud or remote Claude sessions, sub-agents in
sessions without Pulsar's hooks (transcript history only).

## Waiting on Justin

- **Accessibility:** re-allow Pulsar (every ad-hoc rebuild drops the grant), or decide on a free
  self-signed code-signing certificate so the grant survives rebuilds.
- **Slack:** sign in once in the Slack panel.
- **Remote Control:** decide on it for the Chief of Staff chat (R4 item 9, on hold).
- **Plugin repo:** `justinwilliames/pulsar-chief-of-staff` is private, so other users' one-click
  installs fail.
- Whether `design/team-review-*` should be committed. It's gitignored on purpose, so it stays
  local for now.

## Working rules

- Codex builds (`~/.claude/skills/intelligent-delegation/codex/scripts/codex.sh run "<brief>"
  --dir <repo> --model gpt-6.1-sol --effort medium --sandbox workspace-write`). Claude reviews
  the diff and verifies it in the running app. Push to main as each item passes.
- Build with `scripts/install-pulsar-app.sh`. It falls back to `--build-system native` when
  Xcode's Metal Toolchain is missing. There's no `swift test` target.
- Don't drive Justin's screen while he works. Open the window with the distributed notification
  `team.yourorbit.Pulsar.openCommandCentre` (object `noarrange,nofocus`), switch tabs with
  AXPress, and capture with `screencapture -l <windowid>`.
- The repo is public. Keep it generic for any user; never commit personal data, Everlab names or
  session content. The chrome stays black and white, with the Orbit mark; drone colours are the
  only accents.

## The proposed hand-off card (task_b0b0d926)

This card was proposed in the old build session and not started. The new session supersedes it.
Its brief carried items 1–5 above, the R4 items, the rules, and the Side by side sidebar rule
(also in `handoff-addenda.md` in the shared side-session notes folder).
