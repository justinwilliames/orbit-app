# Missions answer inbox

The Orchestrator atomically writes `~/.claude/pulsar/asks.json`, schema 2,
using the ask contract. Mission names are labels only. Keep each ask ID stable,
bump its version on every change, and provide exact session IDs. Only open asks
whose `waiting_on` is `user` (or `you`, `me`, or the user's own first name: the Mac account's, or Settings → `missions.ownerName`) appear in Needs you. Colleagues' asks appear in
Waiting on others. The markdown log is read-only history and supplies no actions.

Missions answers each row in place. J/K moves between asks, Command-Return runs
the primary action, R composes a reply, E edits a text preview, O opens the owning
session, S snoozes for an hour, and Command-1 through Command-4 selects a group.
Decision options are also native buttons reachable with Tab and Space. Outward
asks require Review followed by Confirm; both show the exact target. The full
panel control preserves the selected ask. Changing counts never changes layout.

Pulsar writes UUID-named JSON entries in `~/.claude/pulsar/outbox`, with ask ID,
version, kind, the user's answer, the displayed preview hash for approvals, and a
persistent idempotency key. Editing sends `kind: edit` with `edited_text`; it
never approves. Publish a new ask version and hash before offering approval of
an edited draft. Pending answers remain locked, including after app restart.

The delivering session must re-read the ask and verify the version and the SHA256
of its current draft bytes before acting, then deduplicate the idempotency key.
It writes `outbox/acks/<uuid>.json` with `id`, `status` (`delivered`, `done`,
`refused`, or `stale`), optional `reason`, and ISO8601 `at`. Only that ack changes
Sent to Delivered/Done/Refused. Without an ack for ten minutes, Pulsar shows
Not picked up. Pulsar never substitutes a successful process exit for an ack.

Live desktop sessions stay in the outbox for the Orchestrator. A proven idle
session (no event for ten minutes), or a Pulsar-launched CLI session, may receive
an outbox pointer through `claude --resume <cli-id> -p <message> --output-format
stream-json --permission-mode default`. Unknown activity stays queued. Pulsar
never resumes a live desktop session and never calls outward service APIs.
A durable delivery claim prevents automatic repeat resumes after a crash.

Every attempted answer appends an intent and result to `actions.log`. Missing,
duplicate, or conflicting IDs disable answers. A changed row, invalid preview
hash, malformed source, or already-sent answer is refused locally. Approvals are
always preview-confirmed; there is no feature flag or bypass permission mode.
Outward approvals use the preview and an explicit confirm step; there is no Touch ID step (decided 1 Dec).

Daemon stall recovery shares this delivery guard. Its separate, off-by-default
standing approval, evidence detectors, retry budget, and manual Resume cards are
described in [Daemon session recovery](stall-recovery.md). Recovery never answers
a permission prompt and always targets the existing CLI session ID.
