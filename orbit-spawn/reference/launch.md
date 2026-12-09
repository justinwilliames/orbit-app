# Launch detail

Reference for the `orbit-spawn` skill (`SKILL.md` beside this folder). Read it before your first launch in a session, or when a launch is queued or fails.
The core file wins if the two ever disagree.

## Flags and task kinds

`--model` is optional. Use a plain title of at most 80 characters, a UTF-8 brief
of at most 20 KB and a working directory inside the user's home. Parent is the
spawning SESSION id, never a shell PID or shell parent. Omit model for Pulsar's
fit-first policy. Read the sibling `orbit-delegation` skill before choosing a task
kind; its `policy.json` is also used by the app. Use `--task-kind` (reasoning,
architecture, ambiguous, build, integration, coding, tests, review, copy, outward,
browser, messaging, crm, large-surface, mechanical, lint, rename, summary, lookup,
classify). Any live or connector-bound task also needs `--outward` if its kind
is otherwise mechanical or coding. Usage never outranks fit; Fable is explicit-only.
Triage evidence is accepted through `--read-tokens`, `--independent-units`,
`--parallel-units`, `--context-fraction` and `--fresh-window`.

## How the launcher routes a request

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

## The installed script and its guard

Setup installs that canonical path and the convenience symlink
`~/.local/bin/pulsar-spawn`. The Bash PreToolUse hook denies unmanaged named print,
background and resume launches. The script sets `PULSAR_SPAWN_INTERNAL=1` for its
own internal calls. This is a guardrail against mistakes, not a security boundary;
it never bypasses a permission prompt. Read-only CLI checks remain allowed.
The script and launcher own result files, launches.json and audit logs; do not
edit them manually.
