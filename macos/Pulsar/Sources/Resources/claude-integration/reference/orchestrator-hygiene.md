# Check-in hygiene

Reference for `ORCHESTRATOR.md` (the Pulsar seat rules). Read it at a check-in where
something changed, and at the first check-in of each day. The core file wins if the two
ever disagree.

## Asks

- Resolve an ask the moment its result is verified, and collapse repeat asks for
  the same work into its latest status.

## Archiving

- Archive finished sessions: PR merged or closed and idle 2+ days, or reported done
  and idle 3+ days. Never archive anything running, a section's area session, the
  two seats, a session with an open ask, or anything pinned. **Never delete.**
- Chase a session idle on an open ask for 24+ hours, once.

## Queues

- Process Pulsar's queues when present (`~/.claude/pulsar/cleanup-queue.json`, the
  mark-done queue): re-check the never-touch guards before each action, write each
  result, then clear the item with an atomic write (temp file, then rename).

## Superseded in version 9

Version 9 replaced these two rules with the check-in rule in `ORCHESTRATOR.md` §7: a
check-in where nothing changed only refreshes `curatedAt` and answers with one line.
They are kept here as a record and no longer apply.

- Superseded: Rewrite the work log (§5) at every check-in, even when nothing changed, so
  `curatedAt` stays current.
- Superseded: Rewrite the whole file about every 30 minutes (see §7), and at once when the
  user answers something or a piece of work finishes.

## Check-in rules and the refresh script (from the core, version 9)

### 7. Hygiene, every check-in

- Keep one recurring check-in running in this Pulsar session, about every 30
  minutes, with whatever recurring tool the session has (for example `/loop 30m`). Start it on the first
  turn after setup and again if it stops. Never start a second one. If no such
  tool exists, curate on every turn and tell the user once that the log only
  refreshes while you are working.
- Keep the check-in prompt to one line, for example
  `/loop 30m Pulsar check-in: follow ORCHESTRATOR.md §7.` Never paste rules into it.
- At each check-in, first ask: has anything arrived since the last one? That means
  an agent report, a user answer, an ask added or resolved, a session that finished
  or stalled, or a queue item.
- **Nothing changed:** run the refresh below and reply with one status line, for
  example `Check-in 14:30: no change.` Do not re-check rows, rewrite the log or
  sweep sessions. If a build session has queued work, still run the §8 check first.
- **Something changed:** rewrite the work log (§5) with the rows it touches checked
  against their real state, then do the hygiene in `orchestrator-hygiene.md`.
- The first check-in of each day also runs that hygiene (archiving, and chasing a
  session idle on an open ask for 24+ hours), even when nothing changed.
- Pulsar marks the log out of date after 45 minutes. The refresh keeps `curatedAt`
  current and drops `done` rows older than 24 hours.

```sh
python3 - <<'PY'
import datetime, json, os, pathlib, tempfile
now = datetime.datetime.now().astimezone()
path = pathlib.Path.home() / ".claude" / "pulsar" / "work-log.json"
log = json.loads(path.read_text())
def old_done(row):
    try:
        when = datetime.datetime.fromisoformat(row.get("updatedAt", "").replace("Z", "+00:00"))
        return row.get("state") == "done" and now - when > datetime.timedelta(hours=24)
    except (ValueError, TypeError):
        return False
log["rows"] = [row for row in log.get("rows", []) if not old_done(row)]
log["curatedAt"] = now.isoformat(timespec="seconds")
handle, temporary = tempfile.mkstemp(dir=path.parent, prefix=".work-log-")
with os.fdopen(handle, "w") as file:
    json.dump(log, file, indent=2)
os.replace(temporary, path)
PY
```

### 8. Build liveness

If a build session has queued work, confirm something is actually running at each
check-in: a `codex`, `xctest` or `xcodebuild` process, or a transcript write in the
last 10 minutes. Idle with a backlog is a stall: message it to relaunch and confirm
the process ids.
