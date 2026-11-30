---
name: pulsar
description: Use the installed Pulsar macOS app for spoken work updates and subagent voice cues while working in Codex. Trigger when the user asks to use, test, configure, mute, unmute, or troubleshoot Pulsar, or when Pulsar's session hook says voice is active.
---

# Pulsar for Codex

Pulsar supplements normal text responses with local speech. Text remains the source of truth.

## Runtime

- The app serves a loopback-only API at `http://127.0.0.1:7865`.
- The shared token is stored at `~/.pulsar/daemon-token`.
- The speaking helper is `{base}/../../scripts/say.sh`.
- If `GET /health` fails, remain silent and continue the user's task normally.
- Never speak secrets, credentials, tokens, private identifiers, or long verbatim content.

## Speaking

When the session hook says voice is active, end the turn with one freshly written contextual line:

```bash
{base}/../../scripts/say.sh "<fresh line about current work>"
```

Every spoken line is freshly written by the agent about its current work, with no canned pools or stock fallback. There is no length cap beyond say.sh's existing 200-character hard cap, which the speaking strip relies on. Seats are never announced; never speak a seat title or a title followed by a completion announcement. The Command Centre seat does not speak; only the Orchestrator and named drones speak, within the existing Orchestrator-only session channel. Each drone speaks in its own register. Do not merely read the written answer aloud. If the app is muted, already speaking, unavailable, or the helper exits non-zero, do not retry or mention the failure unless the user is troubleshooting Pulsar.

For a subagent voice, use the category supplied by the task when known:

```bash
{base}/../../scripts/say.sh "<fresh drone finding>" --agent sentinel
```

Supported categories include `pulsar`, `vector`, `voyager`, `sentinel`, `nova`, `nebula`, `echo`, `iris`, `meridian`, and `atlas`.

## Controls

```bash
{base}/../../scripts/say.sh --status
{base}/../../scripts/say.sh --mute
{base}/../../scripts/say.sh --unmute
{base}/../../scripts/say.sh --pause
{base}/../../scripts/say.sh --resume
{base}/../../scripts/say.sh --skip
```
