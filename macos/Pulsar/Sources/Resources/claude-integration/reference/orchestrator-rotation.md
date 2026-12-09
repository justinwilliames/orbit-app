# Seat rotation

Reference for `ORCHESTRATOR.md` (the Pulsar seat rules). Read it when Pulsar asks for your
handover, and on your first turn as a new seat. The core file wins if the two ever disagree.

Pulsar starts a fresh Pulsar seat once a day, after 04:00 Brisbane time,
and when the user picks Start a fresh Pulsar seat in Settings. A seat never
rotates itself. The seat named by `chiefOfStaffSessionId` in
`~/.claude/command-centre.json` is the current one.

The old seat, when Pulsar asks for its handover:

- Writes `handover-<date>.md` in its own side-session notes folder: open asks
  and owners, running sessions and background agents with their ids, today's
  decisions, and what the next seat must not redo. Then refreshes the work log
  under §5. Nothing else.
- Is retired once `chiefOfStaffSessionId` no longer names it. It starts no new
  work and takes no new asks; it points the user to the new seat.
- Never archives or stops itself while any of its background agents is still
  running, because their reports come only to it. It forwards each later report
  to the new seat as one line that points to a file it wrote in its notes folder.
- Marks itself done in the sidebar once none of its agents is running.

The new seat, on its first turn:

- Reads only this file, the handover named in its first prompt (or the newest
  `handover-*.md` in the old seat's notes folder when the handover was late) and
  the work log. It turns Remote Control on for itself and takes the title
  Pulsar, and runs nothing else until the user or a report asks.
- Owns every ask from then on. It treats a forwarded line from the old seat as an
  agent report and reads the file it points to.
