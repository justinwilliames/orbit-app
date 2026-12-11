# Orbit — Privacy Posture

One page, written to be checked rather than trusted. Every claim below is verifiable
against the source in this repository.

## What Orbit sends, compared with using Claude on its own

Orbit runs on your Mac. It is largely a visual layer over the Claude Code and claude.ai you already use, with built-in agents that install locally. Orbit has no login of its own and no server of its own on the internet, so it holds none of your data anywhere else. On your Mac it runs one local daemon on `127.0.0.1:7865`, described under What stays on your machine.

It uses your own Claude account and that account's terms. It does not change what Anthropic receives, and it sends no new kind of data, to no new company.

It does make some Claude calls for you, built from the same sessions:
- short spoken status summaries, made with Claude Haiku
- sessions it starts from tasks you've queued
- a daily handover note when it rotates your claude.ai session

Voice is generated on your Mac. Orbit itself makes these network calls, and no others:

- **claude.ai pages** in its web panels: the claude.ai chat fallback, artifact cards and expanded artifacts, and links you open from chat. Each uses your own claude.ai sign-in, stored in Orbit's web store.
- **Answering a task from Needs you** sends your answer through that session's claude.ai Remote Control page, only when you press Send.
- **The Slack panel**, if you open it, loads Slack's own site with your Slack sign-in.
- **A preview link** on a Needs you approval is fetched again when you approve it, to check it has not changed, if the link is a web address.
- **The voice model**, downloaded once from Hugging Face (`huggingface.co`) when you choose to download it.
- **Update checks** against the public release feed on GitHub (`github.com/justinwilliames/orbit-releases`). They are off in private builds.

The Claude Code and Codex command-line tools that Orbit starts make their own calls to Anthropic and OpenAI under your accounts, as they do without Orbit. There is no analytics or tracking.

## What Orbit does on its own

- **Queued sessions wait for you.** A session requested through the queue waits in
  Needs you until you start it. You can turn "Ask before starting new sessions" off in
  Settings. Started sessions use Claude Code's default permission mode, so file edits
  ask first. "Let started sessions edit files without asking" is a separate setting,
  off by default.
- **Daily seat rotation is off by default.** Turn it on in Setup to start a fresh
  claude.ai seat each day.

## What stays on your machine

- **Spoken-line history** lives in the app's memory (bounded) and in an append-only
  local log at `~/.pulsar/speech.jsonl` — created by you, readable by you, never
  transmitted. It rotates at 5 MB to `~/.pulsar/speech.jsonl.1`, keeping two
  generations (~10 MB ceiling); older lines are discarded, not archived
  elsewhere. Delete either file any time — nothing depends on it.
- **Session logs** in `~/.claude/pulsar` (`permission-feed.jsonl`,
  `pulsar-events.jsonl`, `health-alerts.jsonl`) are readable only by you (`0600`). Each
  rotates at 5 MB to `.1`, keeping two older files; anything older is deleted.
- **The local daemon** (`127.0.0.1:7865`) binds to loopback only and requires a
  per-install token (`~/.pulsar/daemon-token`, created `0600`) on every route except
  `GET /health`. Without the token, `/health` answers only `{"status":"ok"}`. Requests
  with a non-local `Host` header are rejected. Your own hooks and scripts read the token
  file; nothing off your machine can.

*Questions or a claim that doesn't hold? Open an issue — a privacy claim that can't
survive an issue tracker isn't one.*
