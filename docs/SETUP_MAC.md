# macOS Setup Guide

**Requires:** macOS 26 (Tahoe) or later, Apple Silicon. The app uses Liquid
Glass APIs and Swift 6.1+, both bundled with macOS 26 — no separate runtime to
install.

Pulsar is a SwiftUI menu-bar app. It serves the HTTP API on
`127.0.0.1:7865` — it **is** the server. There is no Python process.

The voice runs locally through Kokoro-82M and MLX. Download the model once from
Pulsar's Settings screen; spoken text is then synthesised on this Mac. Nothing
is sent to a speech service, and there is no account or API key to configure.

## Install

### Option A — release build (recommended)

1. Download the latest `Orbit-*.dmg` from
   [GitHub releases](https://github.com/justinwilliames/pulsar-by-orbit/releases).
2. Mount it and drag `Orbit.app` into `/Applications`.
3. Open Pulsar. The release is unsigned (no Apple Developer ID). If macOS blocks it,
   review the Gatekeeper prompt and **Privacy & Security** settings.
   On macOS 27.2 the first open shows **"Pulsar" Not Opened — Apple could not verify "Pulsar" is
   free of malware…** with only **Done** and **Move to Bin**: right-click → Open no longer offers
   a way past it. Choose **Done**, then look in **System Settings** for Apple's **Open Anyway**
   button for Pulsar (the pane's name varies by macOS version; not yet confirmed on 27.2).
   If that route fails, use this fallback only for a download you trust:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Orbit.app"
   ```

4. Follow the setup walkthrough (each step reports **Done**, **Skipped**, or **Failed** with a fix):
   - **0 — Welcome:** read the unsigned-app and Gatekeeper note.
   - **1 — Connect to Claude:** install [Claude desktop](https://claude.ai/download), sign in,
     and start a Code session. Pulsar checks the desktop app, `~/.claude` and the Claude CLI.
   - **2 — Your two seats:** choose **Set up my workspace**, paste `/pulsar-workspace` into
     a Claude Code session and run it. It creates two unpinned seats in **🛰️**:
     **🧭 Orchestrator** (voice and front door) and **🛰️ Command Centre** (router).
     Orchestrator enables Remote Control on itself using the desktop session tool.
     The skill discovers both ids and merges `chiefOfStaffSessionId` and `commandCentreSessionId`
     into `~/.claude/command-centre.json`, preserving other keys. Return and **Check again**;
     both ids and their session files must exist.
   - **3 — Install into Claude:** install the hooks, skills and Orchestrator plugin.
     Settings are backed up and merged. Reload plugins or start a new Claude session afterward.
     A bundled plugin marketplace is preferred; if absent, configure an accessible marketplace
     with `commandCentrePluginSource` in `~/.claude/command-centre.json`. Missing or unreachable
     plugin sources (including HTTP 404) show a fix and do not count as Done.
   - **4 — Notifications:** turn notifications on to request permission, or **Skip**.
   - **5 — Microphone:** enable voice input features to request permission, or **Skip**.
     Voice output does not need the microphone.
   - **6 — Claude sign-in:** open the **Orchestrator** tab and sign in to claude.ai;
     completion follows the panel's sign-in status.
   - **7 — Slack (optional):** show the Slack panel and sign in to your own workspace, or **Skip**.
5. In Settings → **Installation options and voice output**, download **Kokoro (315 MB)** for local voice output.

Every walkthrough step is available in Settings/Setup with **Run again**.
The walkthrough View still needs mounting by the app integrator; see below.
This checkout contains a plugin payload placeholder rather than the separate plugin's source;
release packaging must supply that marketplace for a complete download-only install.

### Option B — build from source

```bash
# Builds the Swift binary, assembles Orbit.app, copies it to /Applications
scripts/install-pulsar-app.sh
```

### Auto-launch at login

```bash
scripts/install-pulsar-app-launchd.sh
```

Registers the `team.yourorbit.Pulsar` LaunchAgent (RunAtLoad +
KeepAlive) and retires any legacy daemon agent.

## Verify

```bash
# Health — the Swift app answers
curl http://127.0.0.1:7865/health
# → {"source":"swift","status":"ok","version":"swift-...","queue_size":0}

# Speak a test line
scripts/say.sh "Hello from Claude Code."

# Inspect settings (persona mode / muted)
scripts/say.sh --settings

# Open the popover dashboard from the menu-bar icon
```

## CLI Usage

```bash
# Basic speak
scripts/say.sh "Your message here"

# Tag a line to a sub-agent drone's voice (see the roster below)
scripts/say.sh "Search complete." --agent voyager

# Queue controls
scripts/say.sh --status
scripts/say.sh --pause
scripts/say.sh --resume
scripts/say.sh --skip
scripts/say.sh --clear

# History
scripts/say.sh --history --limit 10

# Inspect app-managed voice settings
scripts/say.sh --settings

# Mute controls
scripts/say.sh --mute
scripts/say.sh --unmute
```

## Troubleshooting

### Not reachable on 7865
The Pulsar app isn't running. Launch it and check the LaunchAgent:
```bash
open /Applications/Orbit.app
launchctl list | grep Pulsar
```

### 401 Unauthorized from a manual curl
Every route except `GET /health` requires the daemon's shared secret, which the
app writes to `~/.pulsar/daemon-token` (0600) the first time it starts. Pass it:
```bash
curl -H "X-Pulsar-Token: $(cat ~/.pulsar/daemon-token)" http://127.0.0.1:7865/settings
```
`say.sh` and the hooks read that file themselves — you only need this by hand.

### 400 Host not allowed
The request's `Host` header wasn't a loopback address on the daemon's port. The
server accepts `127.0.0.1:7865`, `localhost:7865`, and `[::1]:7865` only — a
hostname that merely resolves to loopback is rejected on purpose.

### App won't launch / Gatekeeper blocks it
The build is unsigned. Strip the quarantine flag:
```bash
xattr -dr com.apple.quarantine /Applications/Orbit.app
```

### No sound
Check the popover isn't muted (the menu-bar icon shows mute state), and confirm
the queue is moving with `scripts/say.sh --status`. Kokoro synthesizes speech
locally and Pulsar plays the resulting audio through `afplay`, so system output
volume and the selected output device apply as normal.

## The voice roster

Every line is spoken in a character voice — you don't pick one. Pulsar speaks as
itself; when Claude Code spawns a sub-agent, that drone speaks in its own voice.
The cast uses the locally downloaded Kokoro model with per-character voice
profiles. The model is shared by Claude Code and Codex:

| Character | Role |
|-----------|------|
| Pulsar | Host / orchestrator |
| Voyager | Data & analytics |
| Sentinel | QA & security |
| Nova | Software engineering |
| Nebula | Product design |
| Echo | Product marketing & docs |
| Iris | Growth & lifecycle |
| Atlas | Platform & SRE |
| Vector | Product management |
| Meridian | Counsel (optional review lens) |

Slack and claude.ai appear as their normal web apps; for dark mode in Slack, turn on Slack → Preferences → Themes → Sync with OS setting.

## Next Steps

- **The drone swarm:** the marquee feature — see `README.md` for how sub-agents
  render as orbiting companion drones.
- **Dashboard:** the menu-bar popover — real-time queue with the animated
  portrait.

### Developer screenshot flags

Leave these environment variables unset in normal use. They are temporary process overrides, never saved as preferences:

- `PULSAR_CC_TAB="Command Centre"` (or `Missions` / `Orchestrator`) selects the initial Command Centre tab.
- `PULSAR_CC_FIXTURE=8` substitutes public screenshot sessions with titles `Session 1` through `Session 8` and status `Running`. `PULSAR_MAP_FIXTURE` remains a compatible alias. Accepts 0–100, `8x3` for eight sessions with three children each, and named `drones1`, `drones3`, `two-sessions` and `traffic` fixtures. Command Centre, Missions and the speaking strip share the data. These opt-in flags work in release builds and are never persisted. The canvas shows Orchestrator → core only, with no You node.
- `PULSAR_APPEARANCE=light` or `dark` overrides appearance.
- Debug builds also accept the distributed notification `team.yourorbit.Pulsar.debugAppearance`, with object `light`, `dark` or `system`, to switch the running app and both web panels live. `system` clears the app override. For example: `swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(Notification.Name("team.yourorbit.Pulsar.debugAppearance"), object: "dark", userInfo: nil, deliverImmediately: true)'`. No reload is needed.


## Preload and tab performance

At launch, Pulsar builds the retained Command Centre window while it is ordered
out. Orchestrator and enabled Slack begin loading independently of the selected
tab. Missions and Command Centre stay mounted, and routing refreshes every three
seconds even while the window is closed. Opening or changing tabs reveals the
cached native snapshot immediately; subsequent snapshots update it in place.
The same web views stay attached to the window with nonzero viewport sizes.
Their public `WKPreferences.inactiveSchedulingPolicy` is `.none` (macOS 14+).
There is no private suspension API or automatic reload on reveal. WebKit process
termination still requires the existing explicit reconnect action.

Launch the built app executable with the opt-in environment variable:

```sh
PULSAR_PERF_LOG=1 /Applications/Orbit.app/Contents/MacOS/Pulsar 2>&1 | tee /tmp/pulsar-perf.log
```

Quit any running instance first. Select each tab with ⌘1, ⌘2 and ⌘3, then toggle
Slack with ⌘\. Search stderr (or Console.app) for `[PulsarPerf]`:

- `tab=Missions first_frame_ms=… switch=…` measures from selection mutation to
  the first AppKit display pass of the selected pane's marker and its Core
  Animation transaction completion. Each switch has a unique ID. This measures
  the first rendered host frame, including cached web content; it does not wait
  for a network navigation or claim a GPU presentation timestamp.
- `preload=mounted app_resident_bytes=…` records the app's resident memory after
  building the hidden view hierarchy. `preload=loaded app_resident_bytes=…`
  records it after Missions mounts, routing completes its first read, and the
  enabled web panes finish or fail their initial navigation. A stalled network
  load delays the latter log. Memory is app-process RSS; WebKit helper processes
  have separate resident memory, visible in Activity Monitor.

These measurements are compiled into all builds and emit only with
`PULSAR_PERF_LOG=1`. `PreloadTests` mounts both web panes in an ordered-out window,
switches tabs 60 times, toggles Slack, and reopens the window. It asserts exactly
two web-view creations, zero added navigation-delegate starts, and no native-pane
unmounts. The additional offline HTML/draft test uses the repository's existing
`PULSAR_WEBKIT_TESTS=1` opt-in because WebKit helper processes need macOS service
access outside a restricted execution sandbox. It also verifies both pages finish
loading before opening the window and drafts survive every reveal. Neither test
needs a network connection. From `macos/Pulsar`:

```sh
CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache PULSAR_WEBKIT_TESTS=1 PULSAR_PERF_LOG=1 swift test --build-system native --disable-sandbox --filter PreloadTests
```
