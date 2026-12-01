---
name: pulsar-spawn
description: Start session-worthy work as a named model session through Pulsar's approved request queue, linked to its Mission and spawning session.
---

Use this for work with its own PR or branch, or work the user will steer.
Prepare every brief with the subagent-brief skill. Include files, success criteria,
verification, and "report back to the from= address on this message".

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
wait appears as Waiting on you in Pulsar with the tool and command; use Open
session to review it in Claude. Pulsar never approves a tool call for the user.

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
then deliver the brief using `claude -p --resume <session_id> -- <brief>`.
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
means Missions has the request for one-click approval (or the rolling-hour cap);
do not bypass it or change the automatic-start toggle. A started response means
a Claude transcript or worker log exists. A nonzero exit explains the failure on stderr.

Use `start_session` only if pulsar-spawn reports that the app cannot launch.
Background subagents are only for quick reads reporting back in the same turn.
The script and launcher own result files, launches.json and audit logs; do not
edit them manually.
