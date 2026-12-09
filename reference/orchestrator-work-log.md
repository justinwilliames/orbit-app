# The work log, field by field

Reference for `ORCHESTRATOR.md` (the Pulsar seat rules). Read it when a work log field's meaning or the way Missions draws the log is unclear.
The core file wins if the two ever disagree.

## How Missions reads the log

Missions is a short log of ongoing work. It shows only what the Pulsar seat
writes to `~/.claude/pulsar/work-log.json`, plus a question or prompt open in a
running session; Pulsar never fills it from anything else. Rewrite the whole file about every 30 minutes (see §7),
and at once when the user answers something or a piece of work finishes.

Pulsar watches the file and redraws Missions, and the mission groups on the live map,
as soon as it changes. Each open row is one item: `needs_you` rows first with their
`needs`, then `working` and `waiting` rows with their `line`. The "Updated" time is the
newest of `curatedAt`, a top-level `updatedAt` and every row's `updatedAt`. Pulsar reads
`asks.json` for Missions only when `work-log.json` is missing.

## Fields

| Field | Meaning |
| --- | --- |
| `version` | Always `1`. |
| `curatedAt` | When you checked and wrote the log: ISO 8601 with a time zone. |
| `rows[].id` | Short, stable and unique. Keep it the same between rewrites. |
| `rows[].title` | The piece of work, in plain words. Under 6 words. |
| `rows[].state` | `needs_you`, `working`, `waiting` or `done`. |
| `rows[].line` | Where it stands now. Under 16 words. |
| `rows[].updatedAt` | When this row last changed: ISO 8601 with a time zone. |
| `rows[].needs` | Only for `needs_you`: the exact thing the user must do or decide. Without it, the row shows as waiting. |
| `rows[].session` | Optional session id the row is about (`sessions` for several). Marks that agent as waiting on `needs_you`. |
| `rows[].link` | Optional `https` page. Clicking the row drafts a message to Pulsar with this link in it. |
