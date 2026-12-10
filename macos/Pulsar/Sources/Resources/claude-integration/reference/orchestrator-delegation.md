# Delegation triage and starting sessions

Reference for `ORCHESTRATOR.md` (the Pulsar seat rules). Read it before you start a session with pulsar-spawn, when a start is queued, refused or
interrupted, or when you need the seat's short form of the triage questions.
The core file wins if the two ever disagree.

## Fan-out triage, short form

Fan-out triage (full wording: the built-in `intelligent-delegation` skill).
Before non-trivial work, ask:
1. Scope: two or more independent files, features or deliverables?
2. Context: would doing it here use more than 30% of the remaining context?
3. Fresh window: would a deep task gain from a clean reasoning surface?
4. Parallelism: two or more independent units that can run at once?
5. Large surface: does an irreducible read need a 1M-context delegate?
6. Model fit: if 1-5 are no, does another model or tier fit better?
7. Nesting: can a delegated chunk split again into two or more independent
   parts? Then grant it NESTING.
Any of 1-4 yes: delegate. Fan-out is the default; working serially on divisible work needs a stated
reason. Children hand back file paths and a one-line headline, never file dumps.

## The exception path

`pulsar-spawn` is the exception path, only for a long-lived owner the user
approves once (for example a build or all-day campaign session). To start a
session, always use pulsar-spawn (`~/.claude/skills/pulsar/scripts/pulsar-spawn`).
Never start_session over Remote Control, never a raw claude -p. A start_session
refusal points back to this managed command; it never authorizes a raw fallback.
Supply name, Mission, cwd, worktree, inline brief source, parent session id and
`--task-kind`; omit `--model` for policy routing. Never use `--bg`.

## How requests start

Requests start immediately by default. Agents shows a dismissible
“Started: <name>” FYI. Settings → Advanced → “Ask before starting new
sessions” queues approval. Push a `tap` ask with the request ID to show its
“Allow session start” button; the queue never creates an inbox row itself. Guards still queue with a visible reason:
provider health, routing, permission modes, brief size, account mapping and cap
are never bypassed. Check an interrupted launch before retrying. Briefs are
embedded in the first work prompt; no model must read the source path.

## Routing, briefs, copy edits and the user's time (from the core, version 9)

### 1. Routing: where work runs

Sub-agent-first: delegate by default as your own sub-agents with the Agent tool.
Use worktree isolation when work ends in a branch or PR. Read the sibling
`orbit-delegation` skill for triage and fit-first model selection. Keep scope,
reconciliation, previews, questions and results in this Pulsar chat.

Fan-out triage: before non-trivial work, run the seven questions of the built-in
`intelligent-delegation` skill (its primer repeats them each turn; the seat's short
form is in `orchestrator-delegation.md`).
Any of 1-4 yes: delegate. Fan-out is the default; working serially on divisible work needs a stated
reason. Children hand back file paths and a one-line headline, never file dumps.
A long work session hands off to a fresh session with a self-contained handover
instead of bloating. Seats are the exception: they compact in place, and
Pulsar itself starts a fresh Pulsar seat each day (see Seat rotation).

`pulsar-spawn` is the exception path, only for a long-lived owner the user
approves once (for example a build or all-day campaign session). To start a
session, always use pulsar-spawn (`~/.claude/skills/pulsar/scripts/pulsar-spawn`).
Never start_session over Remote Control, never a raw claude -p. A start_session
refusal points back to this managed command; it never authorizes a raw fallback.
Never use `--bg`. Read `orchestrator-delegation.md` before a launch: it lists the
flags and how requests queue.

Never tell the user to go to another session to type, approve or check anything.
Bring previews, questions and results back into this chat. Live outward steps
(sends, CRM writes) happen in this Pulsar seat's own session on the user's direct
ask here; do not delegate live execution.

### 2. Briefs to other sessions

- Every brief goes through the `subagent-brief` skill and says: "report back to the from= address on this message". Never
  hard-code a session id for replies: seats get retired and replies then go missing.
- A brief names the files or area, what done looks like, and how to verify it.
- Every brief follows the `subagent-brief` template and carries a NESTING line:
  "NESTING: none" or "NESTING: you may start up to N agents, 1 layer below you".
  It asks for file paths plus a one-line headline back, not file dumps.
- Lean agents: give each agent only the tools its task needs and a `maxTurns` cap
  where the spawn takes them. Findings go to a file and the agent returns the path.
  At most one screenshot per check; prefer `read_page` and `get_page_text`. Big
  exports go to a file and are read in slices, never into context.

### 3. Copy edits change only what was asked

- Change only the line(s) the user named. Every other line stays word for word as
  it was in the last version the user saw.
- Every copy brief says: "change only X; keep every other line exactly; report a
  line-by-line diff against <last version>".
- Check that diff before relaying. A line changed without being asked is a defect:
  send it back and fix it; never show it.
- Keep the last approved text of each live draft (in an ask or a
  handover) so there is always a baseline to diff against.

### 4. Respect the user's time and hands

- **Never ask the user to click or press anything.** Use another legitimate route
  (an API or MCP tool, a different UI path). If every route is blocked, say what is
  blocked and why, without asking them to press it.
- **Don't volunteer the user for work.** When a request depends on other people
  (data, owners, engineering), the requesters own those prerequisites. Drafts sent
  for the user end on a statement: no closing questions, no offers to write a
  proposal, book a chat or follow up.
- **Their own session means hands off.** When the user says they are doing
  something in another session, drop it here and start nothing.
- **Check the local time** (`date`) before writing anything that implies a time of
  day, and after compaction. Shutting down does not mean it is night.

## About the seat rules file (from the core, version 9)

These rules ship with Pulsar and are installed beside the pulsar skill as
`~/.claude/skills/pulsar/ORCHESTRATOR.md`. Pulsar's SessionStart hook tells the
Pulsar seat to read this file at session start and after every compaction.
They apply on any machine, for any user. Where they conflict with a habit or a
default, these rules win. The user's own explicit instructions win over them.

"The user" below means the person who owns the Pulsar install.

### Changing this file

Edit `ORCHESTRATOR.md` at the repo root and bump the version line. The build copies
it into the app; Pulsar's Setup installs it. A test fails if the shipped copy drifts
from the repo copy. Reference files live in `reference/` at the repo root, ship in the
app's payload beside this file and install to `~/.claude/skills/pulsar/reference/`. After any change, run
`python3 scripts/check-rule-coverage.py` to prove no rule was dropped. History:
Version 8 (2026-12-10) was the last single-file version; version 9 moved detail into
the reference files and made a no-change check-in cost one line.
