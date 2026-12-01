# Missions answer inbox

The Orchestrator atomically writes `~/.claude/pulsar/asks.json`, schema 2,
using the ask contract. Mission names are labels only. Keep each ask ID stable,
bump its version on every change, and provide exact session IDs. Only open asks
whose `waiting_on` is `user` (or `you`, `me`, or the user's own first name: the Mac account's, or Settings → `missions.ownerName`) appear in Needs you. Colleagues' asks appear in
Waiting on others. Live sessions waiting for tool permission also appear in
Needs you, without requiring an ask in asks.json. The amber Waiting on you row
names the session, tool, and exact command or file path (up to 200 characters).
Its only action is **Open session**, routed through SessionLink; approval stays
inside Claude. These waits contribute to the menu-bar attention count.

Setup installs observational `PermissionRequest` and `Notification` hooks along
with `PreToolUse` and `PostToolUse`. A `permission_prompt` notification attaches
the latest PreToolUse tool and command for that session and publishes immediately.
PermissionRequest covers the initial tool prompt because Claude may delay its
notification by about six seconds. Neither hook prints a permission decision.
PostToolUse, UserPromptSubmit, and Stop clear the pending call. Desktop
`needs_input`/`needs_action` records use the same waiting state, showing the
command when a PreToolUse payload is known. Uninstall removes only Pulsar hooks.

The markdown log is read-only history and supplies no actions.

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
Outward approvals use the preview and an explicit confirm step (decided 1 Dec).

Daemon stall recovery shares this delivery guard. Its separate, off-by-default
standing approval, evidence detectors, retry budget, and manual Resume cards are
described in [Daemon session recovery](stall-recovery.md). Recovery never answers
a permission prompt and always targets the existing CLI session ID.

Permission smoke test: `bash scripts/test-spawn-permissions.sh` skips by default.
Opt in with `PULSAR_SPAWN_PERMISSION_TEST=1 bash scripts/test-spawn-permissions.sh`
after Setup, with Pulsar running, CLI login, and automatic session starts enabled.
It makes real Claude turns with the brief “Run `echo READY` with Bash and reply
with its output”. From the first Bash attempt it allows five seconds for either
a successful READY tool result or a waiting row in `/sessions`. Model startup has
a separate 120-second limit. It leaves its session/artifacts for inspection and
never changes permission settings or approves a prompt.

### Lane 0.5d — permission cards

Pulsar-owned CLI processes register `pulsar_permissions` with a per-process
`--mcp-config` and select `mcp__pulsar_permissions__approve` as their
`--permission-prompt-tool`. Setup ships `pulsar-permissions` and its Python
implementation beside the Pulsar skill's scripts. No global MCP configuration
is written. The stdio server POSTs the original tool input and its host-supplied
session/cwd to authenticated `POST /permissions/request`, then waits up to ten
minutes. The daemon resumes the call only after a card button click; expiry
returns Deny. A missing bridge or daemon fails closed.

The Orchestrator slot renders Pulsar-owned cards above its chat. Missions Needs
you renders the same `PermissionCard` from the same pending array. Neither
surface sends a chat message. Each card shows the session name, tool, and at
most 200 characters of the command/path. Allow once preserves the original
input. Always allow writes one exact tool rule to the actual project/worktree's
`.claude/settings.local.json`, using atomic replacement and preserving other
settings. It is disabled for truncated commands, unsupported tools, or rule
metacharacters that cannot be represented exactly; Allow once remains available.
Absolute file paths use the CLI's `//` absolute-path rule notation. No wildcard
or inferred shorter command prefix is introduced.

Desktop/hook observations have only Open session through `SessionLink`. Pulsar
never answers them. A later PostToolUse hook proves an allowed outcome; a wait
that merely disappears has no known outcome and is removed without inventing
one. The daemon exposes authenticated `GET /permissions` and appends waiting and
known outcomes to `~/.claude/pulsar/permission-feed.jsonl`. `by: user-click` on a
waiting line identifies the pending user decision; timeout outcomes use
`by: timeout`. The feed is context the Orchestrator can read, never a chat send.

Protocol evidence: bundled Claude Code 2.1.330 `--help` documents per-process
`--mcp-config` and host permission prompts. Its embedded option documentation
names `--permission-prompt-tool <tool>`. Its actual permission-tool parser
requires the first MCP content block to be text containing JSON, with the
embedded diagnostic: `Expected {behavior: 'allow', updatedInput?: object} or
{behavior: 'deny', message: string}`. Pulsar returns the original input with an
allow, or a message with a deny. This confirms the shape against the bundled
CLI code; it is separate from running an authenticated real turn.

Default `PermissionCardTests` use the shipped MCP server as a fake CLI's stdio
peer, a file-backed HTTP transport fixture (no socket/account), the production
daemon request handler, and OffscreenTestWindow. They cover Allow, Deny,
timeout, both card uses, JSON feed records, and atomic exact-rule persistence.
For a real turn, launch the daemon with `PULSAR_PERMISSION_CARD_TEST=1`, then run
`PULSAR_PERMISSION_CARD_TEST=1 scripts/test-permission-card.sh`. Setup, CLI login,
and automatic session starts must already be enabled. The test creates an
isolated project with an ask rule for Bash, launches in default permission mode,
requires the `echo READY` card within five seconds of the tool attempt, clicks
Allow through the authenticated test endpoint, and waits for READY completion.
The test endpoint exists only with that daemon flag; the script skips by default.
