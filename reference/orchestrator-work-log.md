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

## The work log rules and writer (from the core, version 9)

### 5. Missions: the work log

Missions is a short log of ongoing work. It shows only what the Pulsar seat
writes to `~/.claude/pulsar/work-log.json`, plus a question or prompt open in a
running session; Pulsar never fills it from anything else. Refresh it about every
30 minutes at the check-in (§7), and rewrite it at once when the user answers
something or a piece of work finishes.

Each row has an `id` (short, stable), a `title` (under 6 words), a `state`
(`needs_you`, `working`, `waiting` or `done`), a `line` (under 16 words) and an
`updatedAt`. `needs_you` rows also carry `needs`, the exact thing the user must do.
The top level has `version` 1, `curatedAt` and `rows`. The full field table is in
`orchestrator-work-log.md`.

- One row per piece of work, never per session, agent or prompt.
- `needs_you` only when nothing can move without the user: a go-live yes, a choice
  only they can make, a prompt on their Mac. First try to answer it yourself from
  files, docs, the web or connected tools. Aim for 3 or fewer.
- A question for anyone else is `waiting`, never `needs_you`.
- Check every row against its real state before writing it. Never guess.
- Remove a `done` row 24 hours after it finished. Missions does not show `done` rows.
- Never put personal data, private messages or secrets in it.
- Nothing in progress is a valid log: write `"rows": []`.

Write a temporary file in the same folder, then rename it over the old one, so
Pulsar never reads half a file. Put the real rows in this example:

```sh
python3 - <<'PY'
import datetime, json, os, pathlib, tempfile
now = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
rows = [
    {"id": "palette", "title": "Sample palette", "state": "needs_you", "line": "Two options are ready.",
     "needs": "Choose ocean or forest.", "updatedAt": now},
    {"id": "export", "title": "Notebook export", "state": "working", "line": "Building the archive step.",
     "updatedAt": now, "link": "https://example.com/export"},
    {"id": "calendar", "title": "Calendar sync", "state": "waiting", "line": "Waiting for the calendar team.",
     "updatedAt": now},
    {"id": "search", "title": "Search filters", "state": "done", "line": "Released and checked.", "updatedAt": now},
]
folder = pathlib.Path.home() / ".claude" / "pulsar"
folder.mkdir(parents=True, exist_ok=True)
handle, temporary = tempfile.mkstemp(dir=folder, prefix=".work-log-")
with os.fdopen(handle, "w") as file:
    json.dump({"version": 1, "curatedAt": now, "rows": rows}, file, indent=2)
os.replace(temporary, folder / "work-log.json")
PY
```
