# Pulsar — Privacy Posture

One page, written to be checked rather than trusted. Every claim below is verifiable
against the source in this repository.

## What Pulsar does with your data

- **Voice synthesis is 100% local.** Every spoken line is generated on your machine
  by Kokoro-82M through MLX. No account, API key, or speech service receives the
  text. The model is downloaded once, on the user's request, from Hugging Face.
- **No telemetry.** Pulsar collects no analytics and sends no usage data. There is
  no tracking code to opt out of because there is none at all.
- **Updates in the private build are manual.** Its Settings link opens the private
  repository's authenticated GitHub Releases page. The build sets
  `PulsarPrivateDistribution` in `macos/Pulsar/Info.plist`, which disables Sparkle's
  background checker because a private GitHub feed cannot authenticate. A future
  public distribution can clear that flag to use the signed Sparkle appcast.
- **No conversation is uploaded by Pulsar.** Network activity is limited to the
  one-time model download and the user-opened update page described above.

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
