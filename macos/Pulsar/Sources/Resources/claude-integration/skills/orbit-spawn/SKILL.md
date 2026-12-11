---
name: orbit-spawn
description: Exception path for a user-approved long-lived owner, using Orbit's managed queue and Mission/parent links.
---

Sub-agent-first: the Pulsar seat delegates by default as its own sub-agents with
the Agent tool. Use worktree isolation when work ends in a branch or PR.
Use pulsar-spawn only for a long-lived owner the user approves once, such as a
build session or an all-day campaign. The Pulsar chat remains the user's only
chat: bring previews, questions and results back here. Never tell the user to go
to another session to type, approve or check anything. Live outward steps
(sends, CRM writes) happen in the Pulsar seat's own session on the user's direct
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
Lean agents: give each worker only the tools it needs and a `maxTurns` cap where the
spawn takes them; findings go to a file and the worker returns the path; at most one
screenshot per check (prefer `read_page` and `get_page_text`); big exports go to a
file and are read in slices. The full defaults are in the `subagent-brief` skill.

Detail is in `reference/launch.md` beside this file: every flag, task kinds, how the
launcher routes a request, and what the JSON response means. Read it before your first
launch in a session.

Run the installed canonical script:

```bash
~/.claude/skills/pulsar/scripts/pulsar-spawn \
  --name "Repair session routing" --mission "<Missions ask id or new>" \
  --cwd "/absolute/project/path" --worktree yes \
  --brief-file "/absolute/brief.txt" --parent "<your spawning session id>" --task-kind coding
```

Every seed and resume uses Claude Code's `default` permission mode by default.
Choose `--permission-mode default|acceptEdits|plan` when needed. `acceptEdits` only
takes effect when the user has turned on "Let started sessions edit files without
asking" in Orbit Settings (off by default); otherwise the session starts in
`default` mode. New requests wait for the user's click in Needs you unless they
turned "Ask before starting new sessions" off. `bypassPermissions` and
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
question and result in the Pulsar chat. Pulsar never approves a tool call
for the user.

Parent is the spawning SESSION id, never a shell PID or shell parent. Omit `--model`
for Pulsar's fit-first policy; usage never outranks fit; Fable is explicit-only. Any
live or connector-bound task also needs `--outward`. Never use `--bg`. Do not launch a
parallel request or retry an interrupted launch until its allocated session has been
checked. Always tell the user the route, session name, and
`modelRoute.label: modelRoute.why`. Never bypass provider health, routing, permission
limits, brief size, account mapping or the rolling-hour cap.

To start a session, always use pulsar-spawn
(`~/.claude/skills/pulsar/scripts/pulsar-spawn`). Never start_session over Remote
Control, never a raw claude -p. A start_session refusal is a direction to this
managed command, never to another raw CLI launch. If a guard blocks, report its
queue reason in the Pulsar chat.
