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

Every spoken line is freshly written by the agent about its current work, with no canned pools or stock fallback. There is no length cap beyond say.sh's existing 200-character hard cap, which the agent bar relies on. Seats are never announced; never speak a seat title or a title followed by a completion announcement. Voices follow the user’s Pulsar setting: All sessions by default, Orchestrator only, or Mute. No seat is special-cased for playback. Session titles are plain words: no emoji or emoji prefixes. Each drone speaks in its own register.

`VoiceEngine` has ONE case: `.kokoro`. TTS synthesises to WAV via the bundled Kokoro-82M weights and plays via `afplay`. Free, unlimited, no network. If the weights are absent the app says so and offers the download — it never substitutes a voice nobody cast.

- Default voice: **Daniel** (en-GB), Pulsar's character voice.
- Settings → Voice → **Voice volume** (`PULSAR_VOICE_VOLUME`, 0 to 1, default 1) scales every spoken line in `ClockedAudioPlayer`. It is separate from mute and never touches the Mac's volume.
- **Do not pass `--voice`** — voice is resolved per drone character, not per call.
- `--agent <category>` tags the line to a drone; the app picks the drone's voice automatically.

## Drone Characters

Ten speakers: Pulsar and nine drones. `macos/Pulsar/Sources/Resources/cast.json`
is the single source of truth for identity, assets, colour variants, voices,
area ownership and personalities. `DroneRegistry.swift` is its typed Swift view.
This table is a documentation snapshot of that file; update it when the cast changes.

| Category | Role | Kokoro | Native fallback | Areas |
|---|---|---|---|---|
| pulsar | Orchestrator | bm_daniel | Daniel | orchestration, synthesis |
| voyager | Data & Analytics | am_onyx | Fred | data, analytics, research, search |
| sentinel | QA & Security | af_sarah | Karen | qa, security, review, audit |
| nova | Software Engineer | bf_emma | Samantha | engineering, build, implement, refactor |
| nebula | Product Designer | bf_alice | Moira | design, creative, visual, image |
| echo | Product Marketing & Docs | am_puck | Junior | docs, documentation, copy, release notes |
| atlas | Platform & SRE | am_michael | Rishi | platform, infrastructure, infra, ops, sre |
| iris | Growth & Lifecycle | af_heart | Tessa | growth, marketing, lifecycle, crm, seo |
| meridian | General Counsel | bm_george | Ralph | legal, compliance, licensing |
| vector | Product Manager | af_kore | Victoria | product, roadmap, prioritisation, scope, spec |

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
`/history`. The permanent left agent bar shows the speaker, the last 50 spoken
lines, and live local sessions. Session and sub-agent rows route through
`SessionLink` to Ask Orchestrator, staging their context in its composer without
sending. Collapse or expand with ⌘⇧A.

Speech animates the head and lip sync only inside the visible, expanded Agents
module (Agent log). With the window minimised/hidden or that module removed or
collapsed, speech is audio only. There is no floating speaking panel, hover
nameplate, click-through tracker, panel-position setting or environment override.
The menu bar glyph stays static (and may indicate mute). Voice controls follow
the daemon's live `settings` event, including `say.sh --mute` / `--unmute`.

## Command Centre

Every session, task and recovery card uses Ask Orchestrator: reveal the chat
module and prefill a short context line without sending. Native CLI chat is
the default when connected; the opt-in claude.ai fallback also stages a draft. The web adapter checks a
known composer version and preserves existing draft text; unknown pages copy
the line to the clipboard and show a notice. Session-opening tools appear only
with Settings → Advanced → Show developer actions, off by default.
The first-run “Opens Claude once to create your seats” setup is the exception.

Menu bar → **Open Command Centre** opens a resizable window (`Sources/CommandCentre/`).
The app switches to a regular activation policy while it is open (Dock, ⌘-Tab,
native full screen) and back to menu-bar-only when it closes.

- `AgentMapStore` reads `~/Library/Application Support/Claude/claude-code-sessions/<scope>/local_*.json`
  plus `claude_desktop_config.json` → `epitaxyPrefs` (`dframe-group-scopes`, `dframe-code-sections`)
  every 5s, read-only. Rules match the Orbit Chief of Staff mod's `data.js`: running = record
  written in the last 90s; blocked / waiting (needs_input, review_ready, needs_action) / done / idle.
  Rows stage context in the Orchestrator through `SessionLink`.
- Personal settings come from `~/.claude/command-centre.json` (shared with that mod). Never
  commit user data: the repo is public.
- State transitions (→ blocked, → waiting, running → done) are spoken via `POST /speak`
  with the orchestrator's drone; at most once a minute per session.
- **Missions** (`WorkLogView`) shows only `~/.claude/pulsar/work-log.json`, which the Orchestrator rewrites about every 30 minutes (`docs/work-log.md`). It never fills from sessions, asks or prompts.
- **Menu bar → Needs you** shows only user actions explicitly pushed by the Orchestrator with `pulsar-needs`. Permission, recovery and health evidence stay in feeds.
  Its Send uses a desktop session's recorded Remote Control bridge in an isolated, offscreen
  WKWebView and the owning account's web store (Default retains the existing claude.ai login;
  named accounts have separate stores). Only a UI tap can authorize delivery. A versioned DOM
  shape check gates composer insertion/submission; an exact new user turn must appear before
  “Sent to” is shown. Unknown pages, existing drafts, and missing confirmation offer Copy answer;
  no automatic retry or concurrent headless resume occurs. Offline composer fixtures run in an
  in-process WebKit DOM in restricted runners; `PULSAR_WEBKIT_TESTS=1` uses WKWebView itself.
- Three built-in layouts use ⌘1–⌘3: **Default** (Agents above Missions, chat, map above Health; Slack hidden), **Comms**, and **Map focus**. Saved custom layouts remain available.
- Needs you cards use plain, concise user-facing lines without raw evidence; counts share singular/plural labels. Refreshes are coalesced to one second, FSEvents normalizes `/private` aliases, mission reconciliation is incremental, and routing/inbox rows are cached.
- Web panels support downloads through the native download lane. The local event log records stable action ids, uncaught exceptions and hang samples; inspect it with `pulsar-events` (see `docs/local-events.md`).
- The single toolbar **Voice** toggle means **Agents speak** and follows daemon mute settings. Push-to-talk is an optional Settings → Voice hotkey, off by default, and inserts text into the composer for review.
- **Home** is gated by `feature.home` (default false); its readers and watchers stay off while hidden.
- **Map focus** (⌘3): the session reader retains recent transcript metadata for discovery, but the Live map shows mid-turn sessions, a five-minute completed-turn grace, and sessions with live children/background tasks, with live process evidence. The Orchestrator seat remains while its process is alive. Other idle, waiting and finished sessions stay off the map; Pulsar is always centred and reads Idle without work. Instance labels retain task briefs; same-type sibling fans above six collapse to an expandable count. Codex CLI descendants attach through process ancestry. Failed/empty reads retain the last graph, with a stale hint after ten seconds; changes crossfade per instance for 400 ms; only Orchestrator-pushed user actions appear in Needs you. The map has no historical mode or replay index. Paths are prepared by a bounded background routing cache, never in SwiftUI body. A routing hop alone never activates a session. Only delivered/queued SendMessage results create outbound hops; unresolved ids are dropped. All scheduled routine runs, retired, archived and tucked sessions are excluded.
- After a seat rotation the live map shows one Pulsar node. Seats a rotation retired (`retiredSeats` in `command-centre.json`) merge into the registered seat: their running agents and child sessions hang from it, and their own status and asks do not show. If the registered seat is archived or its process is gone, the newest live seat is the hub (`LiveMapGraph.mergeRotatedSeats`).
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

Install all hooks (8 total) with `scripts/install-hooks.sh`.

## Hooks

`scripts/install-hooks.sh` wires eight Claude Code hooks:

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

## Orchestrator session launcher

Connect Claude Code in Pulsar before activation. Pulsar checks CLI `auth status`
at launch, every 15 minutes, on focus, and with Check again. Login happens only
in Terminal using the displayed resolved executable; Pulsar never handles login
credentials. Missions, the map, and live session rows show a connection fix when
logged out. Voice playback and settings remain available.

The Settings/onboarding toggle **Let the Orchestrator start sessions automatically**
is OFF initially. Enabling it is standing approval to start work without a
per-session Mission approval, capped at five starts per rolling hour by default.
The Orchestrator writes a request atomically to
`~/.claude/pulsar/session-requests/<id>.json` (directory 0700, files at most 0644):

```json
{"id":"unique-request-id","title":"Repair launcher","brief":"Concrete task and success criteria","cwd":"/absolute/path/inside/your/home","worktree":true,"requested_by":"Orchestrator","mission":"ask-id-or-new","parent":"spawning-session-id"}
```

Use a fresh safe filename id for each request. Write a temporary file and rename
it into place only when complete. `briefPath` may replace `brief` with an absolute
UTF-8 file in the user's home; the brief is limited to 20 KB. Titles are at most
80 characters and display without emoji. Optional `model` accepts the allowlist
in `SessionLauncher.allowedModels`; omitting it uses the CLI default.

Use the installed `~/.claude/skills/pulsar/scripts/pulsar-spawn` (see the
`pulsar-spawn` sibling skill) only for a user-approved long-lived owner; otherwise delegate as the Orchestrator’s own Agent tool sub-agents with worktree isolation for branch/PR work. It accepts `--name`,
`--mission`, `--cwd`, `--worktree yes|no`, `--brief-file`, `--parent`, and optional
`--model`. It prints `{session_id, route, name, mission, transcript}` after a
transcript appears within 30 seconds; `route: queued` returns immediately.
Mission `new` becomes the request id. Parent is the spawning session, never a
shell parent. Mission and parent persist in launches.json and actions.log.
Both consumers seed via `-p "Reply with exactly: READY" --name <title>
--output-format json`, parse `session_id`, then start the real brief with
`-p --resume <id> --permission-mode default -- <brief>` (acceptEdits only with the Settings opt-in) without waiting for
the task to finish. The response reports `route: headless` and a `reason`:
Desktop import is deferred to preserve focus. Claude Desktop 6.28899.6
(bundled CLI 2.1.330) registers `claude`
in Info.plist and supports `claude://resume?session=<uuid>` for CLI import, but
its `open-url` handler explicitly calls `show()` and `focus()` even with `open -g`.
The existing `/epitaxy/local_<id>` link navigates an already imported session.
Neither automatic Desktop handoff nor reactivating the previous app is used.
Never use `--bg`. Both consumers share one lock and the same rolling-hour history. Offline
approval and cap come from Pulsar's saved preferences. Ask before starting new
sessions is off by default; the cap remains enforced.

Read `<id>.result.json` for `launching`, `started`, `queued`, `queued_cap`, `needs_login`, `rejected`, or
`failed`. `queued_cap` retries automatically; `needs_login` retries after the
connection is restored. Requests start immediately when Ask before starting new
sessions is off, including requests awaiting approval from an older build. Agents
shows a dismissible “Started: <name>” FYI. Turning that Advanced setting on
uses the approval card; blocked guards queue with visible reasons and retry
without a tap. Every request and outcome is recorded in `log.jsonl` with requester, title, brief hash,
first 200 characters and timestamp. `launches.json` retains names and rolling-hour
history; do not overwrite these acknowledgement/history files. An interrupted
launch reports its allocated session id and is never automatically launched again.
Started results include developer attachment metadata; default UI actions always
bring context back to the Orchestrator. The Orchestrator handles worker questions,
previews and results without asking the user to type in another session. Do not
resume headlessly once Desktop owns a live session.

Run `PULSAR_SPAWN_FOCUS_TEST=1 scripts/test-spawn-focus.sh` in a logged-in macOS
GUI session for the opt-in real-CLI acceptance test. It uses only READY, records
`lsappinfo front` before/during/after the spawn, and requires identical non-null
front app ids. It does not change approval preferences or submit a real task.
Stop in the live row asks inline, then invokes the CLI stop command.

Command Centre visibility and frame are written on show, close, move and resize.
A background/crash relaunch restores a previously open window behind other apps,
without activation; a previously closed window stays hidden.

## Workspace Claude account

Settings → Claude accounts selects one CLI account for the Orchestrator and its spawned sessions. Named accounts use their own `CLAUDE_CONFIG_DIR` under Pulsar/accounts (0700); Default leaves that variable unset and keeps the normal CLI paths. Add account opens Terminal only on the user's click with `CLAUDE_CONFIG_DIR="<folder>" "<cli>" auth login`. Pulsar persists names/selection, never credentials. Status and any optional CLI-configured API-key overflow come only from `auth status`. Every CLI child uses a clean environment. Queued/started sessions retain their account. Usage limits identify the account and wait for lane R's reset recovery; never switch or rotate accounts automatically. See [lane 3c](docs/native-chat-waveB-3c.md).

## Native CLI chat and inline artifacts

The Orchestrator chat module uses `Sources/Chat` by default when Claude Code is connected. It prefers the bundled CLI in a foreground PTY with Remote Control and a transcript-backed native renderer, falling back to stream-json when Remote Control is unavailable. It never uses the launcher's background mode. Chat and mission context are staged for review. Enter sends, Shift-Enter inserts a newline, Escape interrupts, and Command-K opens inline actions. Permissions use the shared permission lane and default to Deny after ten minutes.

Artifact tool results and claude.ai artifact URLs render inline cards with title, icon and lazy serial WebKit snapshots. Clicking expands the real page inside Pulsar using the existing claude.ai cookie store; ordinary chat links use the same pane. Close/Escape returns to the same transcript position. Web chat code is retained behind `chat.claudeWebFallback` (default false); the only toggle is Settings → Advanced → **Use the claude.ai chat instead (temporary)**. The old `chat.useNativeBeta` preference is ignored. CLI mode does not preload a legacy web-chat page.

See [lane 3e](docs/native-chat-waveB-3e.md) for implementation, offline fixture tests and screenshot commands, and [lane 3b](docs/native-chat-waveB-3b.md) for transport/trust details. All test windows are offscreen; no normal test publishes or navigates to an account-backed URL. The separate `scripts/test-artifact-card.sh` requires `PULSAR_ARTIFACT_LIVE_TEST=1` to publish a tiny private artifact in a real CLI session and verify its card.
