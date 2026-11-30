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

1. Download the latest `Pulsar-*.dmg` from
   [GitHub releases](https://github.com/justinwilliames/pulsar-by-orbit/releases).
2. Mount it and drag `Pulsar.app` into `/Applications`.
3. Open Pulsar. The release is unsigned (no Apple Developer ID). If macOS blocks it,
   review the Gatekeeper prompt and **Privacy & Security** settings.
   **TODO `GATEKEEPER_ROUTE_VERIFIED`: test and document the exact first-open route on each supported macOS version before release.**
   If that route fails, use this fallback only for a download you trust:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Pulsar.app"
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

### Walkthrough integration

The integrator mounts `OnboardingView`; the existing Command Centre routing is untouched.
Add `@AppStorage("onboarding.complete") private var onboardingComplete = false` alongside
Command Centre's existing view state. Replace its `.setup` switch case with this one-line hook:

```swift
case .setup: if !onboardingComplete { OnboardingView(setup: setup, slack: slack, openPulsarTeam: { tab = .chief }, openSlack: { showSlack = true }) } else { SetupView(model: setup, store: store, slack: slack, openPulsarTeam: { tab = .chief }, openSlack: { showSlack = true }) }
```

Keeping the walkthrough inside `.setup` lets the sign-in button switch to `.chief` while
setup is incomplete. Return to Setup after signing in; the last walkthrough step is retained.
The Settings/Setup call passes the same navigation callbacks. Without callbacks,
Setup presents the same sign-in panels in a sheet. Setup lists every step with **Run again**.
The walkthrough persists acknowledgements and skips, refreshes permissions and sign-in state,
and records completion only when all required steps are Done and optional steps are Done or Skipped.
The opt-in flags `onboarding.notificationsEnabled` and `onboarding.voiceInputEnabled` record
permission choices; feature owners should honor those choices when enabling their features.

The plugin's source is absent from this repository. See the bundled
[plugin payload instructions](../macos/Pulsar/Sources/Resources/claude-integration/plugin/README.md).
A README placeholder is not treated as an installable marketplace. Supply its content before
release; otherwise only an explicitly configured `commandCentrePluginSource` is tried.
The build already copies the entire integration directory, including the plugin payload.

### Option B — build from source

```bash
# Builds the Swift binary, assembles Pulsar.app, copies it to /Applications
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
open -a Pulsar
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
xattr -dr com.apple.quarantine /Applications/Pulsar.app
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

## Next Steps

- **The drone swarm:** the marquee feature — see `README.md` for how sub-agents
  render as orbiting companion drones.
- **Dashboard:** the menu-bar popover — real-time queue with the animated
  portrait.
