# Missions, Requests and layouts

Reference for the pulsar skill (`SKILL.md` beside this folder). Read it when you write the work log, push a request with pulsar-needs, or describe the window layouts.
The core file wins if the two ever disagree.

## User actions and workspace layouts

Missions shows only the work log the Pulsar seat writes to
`~/.claude/pulsar/work-log.json` about every 30 minutes, and redraws when the
file changes. Its "Updated" time is the newest `updatedAt` in the file.
`asks.json` is read for Missions only when the work log is missing. The schema,
states and an example writer are in `ORCHESTRATOR.md` §5.

`pulsar-needs` is the only way to put an answerable request under Requests in
the menu bar. Setup installs it beside `pulsar-spawn` and links both
commands into the local bin. Use:

```sh
pulsar-needs add --id <id> --title <title> --question <question> --option <choice> --session <session-id>
pulsar-needs resolve --id <id> --note "Handled"
pulsar-needs list
```

Optional kinds: decision, approve_outward, permission, signin, tap. Outward
approval needs --preview-url and --preview-sha256. Add validates schema 2,
increments the integer version and atomically writes asks with waiting_on user.
Only user or the configured owner's first name is shown. Never push waiting on
another person, a finished/idle session, recovery or health evidence. Read
permission-feed.jsonl, health-alerts.jsonl and pulsar-events.jsonl to decide
whether a real user action is needed. Keep raw evidence in those feeds, never
in UI copy (including details). Use one plain-English line under 140 characters.

The three owner layouts are ⌘1 Default (Agents then Missions left; Pulsar
widest centre; Live map then System Health right; Slack hidden), ⌘2 Comms
(Agents, Pulsar, Slack only), and ⌘3 Map focus. Nothing in Default or Comms
is collapsed. Reset layout restores Default. Custom saved layouts are retained;
each built-in preset remembers its own column widths. Usage will go below
System Health, collapsed, when shipped.
