# Pulsar — Privacy Posture

One page, written to be checked rather than trusted. Every claim below is verifiable
against the source in this repository.

## What Pulsar does with your data

- **Voice synthesis is 100% local.** Every spoken line is generated on your machine
  by Kokoro-82M through MLX. No account, API key, or speech service receives the
  text. The model is downloaded once, on the user's request, from Hugging Face.
- **No telemetry.** Pulsar collects no analytics, sends no usage data, and phones
  nothing home. There is no tracking code to opt out of because there is none at all.
- **The other outbound connection is the update check.** Sparkle asks
  `github.com` whether a newer release exists (`SUFeedURL` in `macos/Pulsar/Info.plist`).
  Sparkle requests your permission for this on first launch; decline it and the only
  update check is the one you trigger yourself via "Check for Updates…".
- **No conversation is uploaded by Pulsar.** Network activity is limited to the
  one-time model download and update checks described above.

## What stays on your machine

- **Spoken-line history** lives in the app's memory (bounded) and in an append-only
  local log at `~/.pulsar/speech.jsonl` — created by you, readable by you, never
  transmitted. It rotates at 5 MB to `~/.pulsar/speech.jsonl.1`, keeping two
  generations (~10 MB ceiling); older lines are discarded, not archived
  elsewhere. Delete either file any time — nothing depends on it.
- **The local daemon** (`127.0.0.1:7865`) binds to loopback only and requires a
  per-install token (`~/.pulsar/daemon-token`, created `0600`) on every route except
  `GET /health`. Requests with a non-local `Host` header are rejected. Your own
  hooks and scripts read the token file; nothing off your machine can.

## What Pulsar never has

No credentials, no message content from your conversations beyond the lines you route
to it for speech, no contacts, no files, no cloud copy of anything.

*Questions or a claim that doesn't hold? Open an issue — a privacy claim that can't
survive an issue tracker isn't one.*
