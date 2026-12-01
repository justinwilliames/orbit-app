---
name: pulsar-spawn
description: Start session-worthy work as a named Claude desktop session through Pulsar's approved request queue, linked to its Mission and spawning session.
---

Use this for work with its own PR or branch, or work the user will steer.
Prepare every brief with the subagent-brief skill. Include files, success criteria,
verification, and "report back to the from= address on this message".

Run the installed canonical script:

```bash
~/.claude/skills/pulsar/scripts/pulsar-spawn \
  --name "Repair session routing" --mission "<Missions ask id or new>" \
  --cwd "/absolute/project/path" --worktree yes \
  --brief-file "/absolute/brief.txt" --parent "<your spawning session id>"
```

`--model` is optional. Use a plain title of at most 80 characters, a UTF-8 brief
of at most 20 KB and a working directory inside the user's home. Parent is the
spawning SESSION id, never a shell PID or shell parent. Omit model for CLI default.

The script atomically submits to Pulsar's existing session-requests queue. When
Pulsar is running, its launcher uses the bundled CLI's `--desktop` mode. When it
is down, the script tries desktop mode and uses `-p` only if desktop launch fails.
Never use `--bg`. Do not launch a parallel request or retry an interrupted launch
until its allocated session has been checked.

Read the single JSON response: `session_id`, `route`, `name`, `mission`, and
`transcript`. Always tell the user the route and session name. `route: queued`
means Missions has the request for one-click approval (or the rolling-hour cap);
do not bypass it or change the automatic-start toggle. A started response means
the transcript exists. A nonzero exit explains the failure on stderr.

Use `start_session` only if pulsar-spawn reports that the app cannot launch.
Background subagents are only for quick reads reporting back in the same turn.
The script and launcher own result files, launches.json and audit logs; do not
edit them manually.
