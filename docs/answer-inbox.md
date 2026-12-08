# Menu-bar answer inbox

This inbox is under **Needs you** in the menu-bar popover. The Missions module no
longer shows asks; it shows the [work log](work-log.md). "Missions" below names
the delivery code and the prefix on delivered answers.

The Orchestrator uses the Setup-installed `pulsar-needs add`, `resolve` and
`list` commands as the only way to create user actions. The CLI validates schema
2, integer versions and unique IDs, locks writers and atomically replaces
`asks.json`. Only open asks waiting on `user` or the configured owner's first
name show in Needs you. The count is exactly those rows. Other owners stay
hidden unless Settings enables the collapsed Waiting on others section.

Session state, idle/finished/question-ending turns, permissions, health and
recovery evidence never create rows. The Orchestrator reads permission-feed,
health-alerts and pulsar-events, then pushes only an action the user must take.
Started notices live in Agents, outside the count. Cards and notices present one
short plain-English evidence line; raw paths and diagnostics stay in feeds and
logs, with no UI details toggle. Permission buttons are available only within
an explicit pushed permission ask targeting that session.

Setup installs observational `PermissionRequest` and `Notification` hooks along
with `PreToolUse` and `PostToolUse`. A `permission_prompt` notification attaches
the latest PreToolUse tool and command for that session and publishes immediately.
PermissionRequest covers the initial tool prompt because Claude may delay its
notification by about six seconds. Neither hook prints a permission decision.
PostToolUse, UserPromptSubmit, and Stop clear the pending call. Desktop
`needs_input`/`needs_action` records use the same waiting state, showing the
command when a PreToolUse payload is known. Uninstall removes only Pulsar hooks.

The markdown log is read-only history and supplies no actions.

Missions answers each row in place. Decision and outward-approval suggestions use
**select, then Send answer**. Selection alone cannot send. Tab/Space and number
keys select; Command-Return sends. Outward options include the reviewed preview
hash. Asks without options retain the Review/Confirm path. Versions accept positive
integers or integer strings. Questions wrap without an arbitrary length cutoff.
A parked row is read-only; unknown kinds/states fail closed on that row instead
of disabling the whole source. Owner matching trims whitespace and ignores case. An action object is optional
for a hashed preview: sending a user answer does not itself perform an outward action.

## Delivery routes and limits

Every delivered answer is the user's own turn, prefixed
`<owner first name or You> (via Pulsar Missions): <answer>`.
The app does not ask a worker to read an outbox pointer or impersonate another agent.

| Session type | Route | Visible behavior |
| --- | --- | --- |
| Exact native chat connection owned by Pulsar | Existing `NativeChatModel` transport, `ChatWire.user`, role `user`; no new process | Sent to the session, then its current reply status. Busy/permission/usage waits refuse the send. |
| Ended Claude CLI session, including a completed pulsar-spawn worker | Explicit **Resume and send**, `claude --resume <id> -p <actual prefixed answer> --output-format json --permission-mode default`, in its cwd and original account | Transcript user-turn evidence changes Saved to Sent to / waiting for reply; a successful result naming the exact session changes it to Session replied. |
| Desktop session with Remote Control and a recorded bridge ID | UI-tap-authorized, isolated offscreen WKWebView loads that exact `https://claude.ai/code/session_…` URL in the owning account's store | A recognized versioned composer accepts the prefixed answer and submits once. Only an exact new user-message DOM confirmation supports **Sent to**. Unknown pages, existing drafts, and unconfirmed sends offer **Copy answer**; no automatic retry or headless resume. |
| Desktop session without a usable Remote Control bridge | No supported same-conversation input connection | One sentence explains Remote Control is off or its link is unavailable; **Copy answer** remains available. Saving is labeled **Save answer**, without claiming delivery. No concurrent headless resume. |
| Live CLI session not owned by Pulsar and without a desktop bridge record | No accessible stdin / supported send API | Explicit saved/copy fallback. Process flags alone do not authorize the desktop web route. |
| Unknown session/activity, unavailable process discovery, or other provider | No speculative resume | Saved/copy fallback until a safe supported route exists. |

The remote page never replaces or navigates the user's visible panel. Default uses the
existing claude.ai cookie store; named CLI accounts use separate deterministic stores
and never borrow Default's login. An unauthenticated or unsupported page falls back
without changing accounts or opening sign-in. Main-frame redirects and popups cannot
become send destinations. The DOM adapter version checks one visible main/composer,
a recognized textarea or ProseMirror textbox, and one explicitly labeled Send button.
No broad button/text search or synthetic Enter fallback is used. A pre-existing identical
turn that is re-rendered cannot count as new confirmation. Missing confirmation is
shown as unconfirmed, with no automatic replay.

`MissionRemoteDeliveryTests` load only `Fixtures/missions-remote-composer.html` in
an ephemeral local fixture view, including insert/submit/confirmation, unknown shape,
existing draft, changed adapter/composer, assistant echo, navigation mismatch, account
ownership and UI capability checks. The default test-only in-process WebKit view
works without XPC helper access; `PULSAR_WEBKIT_TESTS=1` runs the same fixture in
WKWebView on hosts that permit its helper services. Production always uses WKWebView.
No normal test navigates to claude.ai or uses an account-backed store.

Chat's existing PTY Remote Control adapter writes to the PTY it owns, rather than
posting to a Remote Control URL. `SessionLink.chat` stages context in the Orchestrator;
`SessionLink.open` navigates. Neither is a delivery route into an arbitrary live
conversation. pulsar-spawn's launch history proves identity/account, not that the
process has exited. Ten minutes of silence is also insufficient. Resume requires
an ended row, no live/running flags or live recorded PID, and a fresh process scan
that finds no owner of either target ID. The launch registry cannot override this.

Pulsar atomically writes a UUID outbox audit entry with the answer, version and
idempotency key. The UI Send path alone mints a single-use, in-memory capability.
Polling, startup, `asks.json`, outbox files (even `approved_by: user-click`), and
messages from other sessions cannot mint it. No file watcher delivers or retries.
A durable claim prevents repeated resumes or web submissions after crashes. A saved answer can be
sent after its session ends only with another explicit **Resume and send** tap.

On Send, Pulsar re-reads the exact ask. Approval requires the hash shown to the
user to match the current preview, including bytes freshly read from a URL or an absolute local preview path.
It checks again at delivery. Text, URL bytes, versions or target mutations refuse
stale approval. The target user turn also instructs the owning session to re-hash
its current draft before any outward action; the app never calls an outward API.
Edits are user input, not approval, and need a new ask version/hash for approval.

Only an existing transport write, transcript user-turn evidence, exact new user-message
DOM confirmation on the recorded Remote Control page, or a validated successful result
for the exact target supports delivery status. A bare successful
process exit cannot. Outbox files remain audit history, never delivery instructions.
The shipped Orchestrator rules make the same restriction explicit.

Every answer attempt appends intent/result to `actions.log`. Missing, duplicate or
conflicting IDs disable answers. Malformed sources and changed rows fail closed.
Tests use generic records and isolated homes. UI proofs use `OffscreenTestWindow`
and `SafeSleep`; no real ask text or user session appears in fixtures or screenshots.

Daemon stall recovery also calls the conservative resume guard. Its separate,
off-by-default standing approval and evidence detectors are described in
[Daemon session recovery](stall-recovery.md). Recovery never answers a Mission
or permission prompt.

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

The menu-bar Needs you list renders the `PermissionCard` for a pending prompt,
inside a pushed permission ask for that session. It is the only decision surface;
it does not send a chat message. Each card shows the session name, tool, and at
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
