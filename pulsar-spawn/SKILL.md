---
name: pulsar-spawn
description: Exception path for a user-approved long-lived owner, using Pulsar's managed queue and Mission/parent links.
---

Sub-agent-first: the Orchestrator delegates by default as its own sub-agents with
the Agent tool. Use worktree isolation when work ends in a branch or PR.
Use pulsar-spawn only for a long-lived owner the user approves once, such as a
build session or an all-day campaign. The Orchestrator remains the user's only
chat: bring previews, questions and results back here. Never tell the user to go
to another session to type, approve or check anything. Live outward steps
(sends, CRM writes) happen in the Orchestrator's own session on the user's direct
ask there.
Triage first with the built-in intelligent-delegation skill; fan-out is the default.
Prepare every brief with the subagent-brief skill. Open it with
`PERSONA: You are <Name>.`, naming one drone: Pulsar, Voyager, Sentinel, Nova, Nebula,
Echo, Atlas, Iris, Vector or Meridian. A brief without it gets a warning, not a refusal.
Include files, success criteria,
verification, and "report back to the from= address on this message".
Drone toolkits: a drone with a toolkit (see `toolkits/toolkits.json` beside the
cast) gets its toolkit line from cast-data.py automatically. Give another drone a
toolkit's line only when its task needs that toolkit, for example a Braze
segmentation check for Voyager; quote the line from that toolkit's entry.
Every brief carries a NESTING line ("NESTING: none" or "NESTING: you may start up
to N agents, 1 layer below you") and asks for file paths plus a one-line headline
back, not file dumps. A long-lived owner that runs long hands off to a fresh
session with a self-contained handover instead of bloating.

Run the installed canonical script:

```bash
~/.claude/skills/pulsar/scripts/pulsar-spawn \
  --name "Repair session routing" --mission "<Missions ask id or new>" \
  --cwd "/absolute/project/path" --worktree yes \
  --brief-file "/absolute/brief.txt" --parent "<your spawning session id>" --task-kind coding
```

Every seed and resume uses `--permission-mode acceptEdits` by default. Choose
`--permission-mode default|acceptEdits|plan` when needed. `bypassPermissions` and
`--dangerously-skip-permissions` are rejected; never use them.

The target cwd may contain `.claude/pulsar-allow.json`:

```json
{"allowedTools": ["Bash(scripts/*)"]}
```

Both seed and resume pass exactly those project-authored rules as `--allowedTools`.
The file must be a regular file owned by the current user, at most 64 KB, mode
0644 or stricter, with an `allowedTools` array of nonempty strings. No file means
no extra rules. Never invent broad allow rules or create/change this file to
avoid a prompt. `acceptEdits` can still require approval for Bash. A permission
wait appears as Waiting on you in Pulsar with the tool and command; keep the
question and result in the Orchestrator chat. Pulsar never approves a tool call
for the user.

`--model` is optional. Use a plain title of at most 80 characters, a UTF-8 brief
of at most 20 KB and a working directory inside the user's home. Parent is the
spawning SESSION id, never a shell PID or shell parent. Omit model for Pulsar's
fit-first policy. Read the sibling `pulsar-delegation` skill before choosing a task
kind; its `policy.json` is also used by the app. Use `--task-kind` (reasoning,
architecture, ambiguous, build, integration, coding, tests, review, copy, outward,
browser, messaging, crm, large-surface, mechanical, lint, rename, summary, lookup,
classify). Any live or connector-bound task also needs `--outward` if its kind
is otherwise mechanical or coding. Usage never outranks fit; Fable is explicit-only.
Triage evidence is accepted through `--read-tokens`, `--independent-units`,
`--parallel-units`, `--context-fraction` and `--fresh-window`.

The script atomically submits to Pulsar's existing session-requests queue. When
Pulsar is running, its launcher checks provider health and resolves the route.
Claude routes use the bundled CLI. Both consumers first run
`claude -p "Reply with exactly: READY" --name <title> --output-format json`,
then deliver the brief inline using `claude -p --resume <session_id> -- <brief>`.
`--brief-file` is read by the launcher and embedded as text in the request and
first work prompt. The model never has to Read the original brief path, including
when that path is outside its sandbox. Provider wrappers read their transport
file before invoking the model; they pass the content inline too.
The route is currently `headless` to preserve focus: Claude's installed
`claude://resume?session=<id>` handler activates its window even with `open -g`.
No automatic Desktop/PTY handoff or focus restoration is performed. This route
creates the named session on Pulsar's map; Desktop sidebar import is deferred.
Precise coding, tests and review use `scripts/codex.sh` when available; its health
bridge falls back to Claude. Local routes are limited to low-risk mechanical
work and can never receive outward work. Claude-only installations are supported.
Never use `--bg`. Do not launch a parallel request or retry an interrupted launch
until its allocated session has been checked.

Read the single JSON response: `session_id`, `route`, `name`, `mission`, `transcript`, `reason`, and `modelRoute`. Always tell the user the route, session name,
and `modelRoute.label: modelRoute.why`.
`route: queued`
means a guard has queued the request with the returned reason. Requests start
immediately by default and Needs you shows a dismissible “Started: <name>” FYI.
Settings → Advanced → “Ask before starting new sessions” is off by default;
when the user enables it, the existing approval card waits for their answer.
Never bypass provider health, routing, permission limits, brief size, account
mapping or the rolling-hour cap. A started response means
a Claude transcript or worker log exists. A nonzero exit explains the failure on stderr.

To start a session, always use pulsar-spawn
(`~/.claude/skills/pulsar/scripts/pulsar-spawn`). Never start_session over Remote
Control, never a raw claude -p. A start_session refusal is a direction to this
managed command, never to another raw CLI launch. If a guard blocks, report its
queue reason in the Orchestrator chat.

Setup installs that canonical path and the convenience symlink
`~/.local/bin/pulsar-spawn`. The Bash PreToolUse hook denies unmanaged named print,
background and resume launches. The script sets `PULSAR_SPAWN_INTERNAL=1` for its
own internal calls. This is a guardrail against mistakes, not a security boundary;
it never bypasses a permission prompt. Read-only CLI checks remain allowed.
The script and launcher own result files, launches.json and audit logs; do not
edit them manually.
