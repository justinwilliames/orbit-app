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
3. The build is unsigned (no Apple Developer ID), so strip the quarantine flag
   or Gatekeeper will block it:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Pulsar.app
   ```
4. Launch Pulsar, open **Settings**, and choose **Download Kokoro (315 MB)**.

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
