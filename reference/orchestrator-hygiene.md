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
