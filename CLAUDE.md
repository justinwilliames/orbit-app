# CLAUDE.md

Pulsar — local-voice TTS skill for Claude Code. Agents speak aloud via a shared audio queue backed by an HTTP daemon. Voice is 100% local on-device neural TTS (Kokoro-82M); no API key, no cost, nothing leaves the machine.

## Running

The Pulsar menu-bar app (`macos/Pulsar`) serves the HTTP API on
`127.0.0.1:7865`. It *is* the daemon — there is no separate process to start.

```bash
# Install the app and register it to auto-launch at login
scripts/install-pulsar-app.sh            # build + copy to /Applications
scripts/install-pulsar-app-launchd.sh    # register the LaunchAgent

# Speak (the Pulsar app must be running)
scripts/say.sh "<fresh line about current work>"
scripts/say.sh "<fresh line about current work>" --agent nova        # tag the line to a drone voice
```

## Environment

No API key required. Optional shell overrides:

- `SPEAK_PORT` — HTTP port (default: 7865)
- `SPEAK_CACHE_DIR` — Audio cache directory (default: ./cache)

## Architecture

1. **`scripts/say.sh`** — Bash CLI. Parses args, POSTs to the app's HTTP server on 7865. No fallback — stays silent if the app is down (voice fires only when the app is running).
2. **`macos/Pulsar/`** — the SwiftUI menu-bar app and sole listener on 7865. Embedded HTTP server (`Sources/HTTPServer/`), local TTS via `KokoroVoiceClient` (on-device Kokoro-82M, plays via `afplay`; `NativeVoiceClient` survives only for voice-name/rate resolution, not synthesis), audio queue (`Sources/Engine/`), SSE, and the popover dashboard. All queue logic lives here.
3. **`cache/phrases/`** — retired phrase cache; old files can be listed or cleared but never played. **`cache/history/`** — per-history-item audio keyed by entry id so every history line is replayable via `/history/replay`.

## Voice — on-device Kokoro, free, no key

Every spoken line is freshly written by the agent about its current work, with no canned pools or stock fallback. There is no length cap beyond say.sh's existing 200-character hard cap, which the speaking strip relies on. Seats are never announced; never speak a seat title or a title followed by a completion announcement. The Command Centre seat does not speak; only the Orchestrator and named drones speak, within the existing Orchestrator-only session channel. Each drone speaks in its own register.

`VoiceEngine` has ONE case: `.kokoro`. TTS synthesises to WAV via the bundled Kokoro-82M weights and plays via `afplay`. Free, unlimited, no network. If the weights are absent the app says so and offers the download — it never substitutes a voice nobody cast.

- Default voice: **Daniel** (en-GB), Pulsar's character voice.
- **Do not pass `--voice`** — voice is resolved per drone character, not per call.
- `--agent <category>` tags the line to a drone; the app picks the drone's voice automatically.

## Drone Characters

Ten characters with fixed roles and voices. `DroneRegistry.swift` is the source of truth —
if a doc disagrees with it, the doc is stale. The **role** is printed in the app's subtitle
bubble beside the name on every spoken line, so `--agent` must match the work.

| Category  | Role                      | Voice    | Owns |
|-----------|---------------------------|----------|------|
| pulsar    | Orchestrator              | Daniel   | orchestration / synthesis |
| vector    | Product Manager           | Kore     | scope, PRD/spec, roadmap, ranking, prioritisation |
| voyager   | Data & Analytics          | Fred     | explore / search / data pulls |
| sentinel  | QA & Security             | Karen    | review / QA / audit / security |
| nova      | Software Engineer         | Samantha | build / implement / refactor |
| nebula    | Product Designer          | Moira    | design, visual, image — and all creative incl. docs |
| echo      | Product Marketing & Docs  | Junior   | defined character; retired as an auto-category |
| iris      | Growth & Lifecycle        | Tessa    | marketing — brand, paid, SEO, content, lifecycle/CRM |
| meridian  | General Counsel           | Ralph    | legal / compliance / licensing |
| atlas     | Platform & SRE            | Rishi    | platform, infra, ops — and the fallback of last resort |

## Session Attribution

Every spoken line carries the session it came from. `say.sh` resolves it with no
caller involvement (override with `--session NAME` / `--session-ref ID`):

- **Name** — `$CLAUDE_JOB_DIR/state.json` → the desktop app's own session record
  (`~/Library/Application Support/Claude/claude-code-sessions/*/*/local_<host-id>.json`,
  where the title lives when Claude Code runs inside the desktop app) → the last
  `aiTitle`/`agentName` record in the CLI transcript.
- **Ref** — `CLAUDE_CODE_HOST_SESSION_ID` minus its `local_` prefix, else
  `CLAUDE_CODE_SESSION_ID`.

The daemon carries both through the queue into `voice_active`, `/queue` and
`/history`. On the floating panel the name is a **hover reveal**: point at the
speaking drone's face and a nameplate fades in on its lower edge. Clicking the
face or the plate routes its session through `SessionLink` inside Pulsar. Sub-agents
inherit the env, so a drone attributes to — and clicks through to — its parent session.

Hover uses an explicit `.activeAlways` `NSTrackingArea` (`HoverTracker`), not
SwiftUI's `.onHover`: Pulsar is a background app with a non-activating panel, so
hover has to work while another app is frontmost.

## Command Centre

Open stays in Pulsar; the arrow icon is the only way out to the Claude app.
Chat and Accept put session context into the Orchestrator composer for review; they never send.
Remote Control sessions open inside the panel with Back to Orchestrator.
The first-run “Opens Claude once to create your seats” setup is the exception.

Menu bar → **Open Command Centre** opens a resizable window (`Sources/CommandCentre/`).
The app switches to a regular activation policy while it is open (Dock, ⌘-Tab,
native full screen) and back to menu-bar-only when it closes.

- `AgentMapStore` reads `~/Library/Application Support/Claude/claude-code-sessions/<scope>/local_*.json`
  plus `claude_desktop_config.json` → `epitaxyPrefs` (`dframe-group-scopes`, `dframe-code-sections`)
  every 5s, read-only. Rules match the Orbit Chief of Staff mod's `data.js`: running = record
  written in the last 90s; blocked / waiting (needs_input, review_ready, needs_action) / done / idle.
  Rows open inside Pulsar through `SessionLink`.
- Personal settings come from `~/.claude/command-centre.json` (shared with that mod). Never
  commit user data: the repo is public.
- State transitions (→ blocked, → waiting, running → done) are spoken via `POST /speak`
  with the orchestrator's drone; at most once a minute per session.
- **Workload → Waiting on you** is the single inbox for questions, blocks, proposals and PRs, with Chat and Accept.
- **Home** is gated by `feature.home` (default false); its readers and watchers stay off while hidden.
- **Command Centre** (⌘3) shows readable real sessions that are running now or whose own transcript writes / `lastActivityAt` fall within ten minutes. A routing hop alone never activates a session. Only delivered/queued SendMessage results create outbound hops; unresolved ids are dropped. All scheduled routine runs, retired, archived and tucked sessions are excluded.
- The command layer is Orchestrator → transparent Orbit core, with one centred straight link and an Orchestrator keep-out circle. There is no You node or core text label; the core retains its accessibility label. Both core and toolbar use the original transparent 1024px `orbit-icon-white.png`, template-tinted to `textPrimary` in light mode and white as-is in dark, without a plate or clip.
- Screenshot fixtures: `PULSAR_CC_TAB="Command Centre"`, `PULSAR_CC_FIXTURE=8x3`; legacy `PULSAR_MAP_FIXTURE` remains supported. Fixture data is public and never persisted.
- The Orchestrator and Slack panels stay mounted across tab changes; refresh or ⌘R reloads the visible panel.
Slack and claude.ai appear as their normal web apps; for dark mode in Slack, turn on Slack → Preferences → Themes → Sync with OS setting.

- `SlackPanel` is a top-level WKWebView (Slack sends `X-Frame-Options: SAMEORIGIN`, so no iframe).
- There is no "Arrange with Claude": Pulsar never tiles or docks the Claude app (removed
  30 Nov 2026; the point is not to need Claude in the foreground).

## Sub-agent Drone Swarm

When Claude Code spawns sub-agents, each in-flight agent renders as a colour-coded drone orbiting Pulsar in the UI. Wired via Claude Code hooks:

- `SubagentStart` → `scripts/subagent-start.sh` (POST `/subagent/start`)
- `SubagentStop` → `scripts/subagent-stop.sh` (fades the drone out)

Install all hooks (7 total) with `scripts/install-hooks.sh`.

## Hooks

`scripts/install-hooks.sh` wires seven Claude Code hooks:

| Hook             | Script                    | Purpose                          |
|------------------|---------------------------|----------------------------------|
| Stop             | stop-hook.sh              | Silent compatibility hook        |
| Stop             | chime.sh                  | Turn-end sound                   |
| SessionStart     | session-start-voice.sh    | Bespoke voice directive          |
| UserPromptSubmit | turn-start.sh             | Turn-start audio                 |
| SubagentStart    | subagent-start.sh         | Register drone                   |
| SubagentStop     | subagent-stop.sh          | Fade drone                       |
| statusLine       | statusline.sh             | Menu-bar status text             |

## Key Design Decisions

- `say.sh` has no external deps — `curl` plus `python3` (JSON serialisation) only.
- macOS-only — uses `afplay` for playback, `afinfo` for duration.
- Single shared queue — all agents enqueue to one AudioQueue. Channel-based filtering prevents overlap.
- SSE, not WebSocket — simpler. Initial state on connect, then incremental events.
- Canned phrase selection and warming are retired; `--cacheable` is a compatibility no-op.
- Requires macOS 26 (Tahoe)+, Apple Silicon.
