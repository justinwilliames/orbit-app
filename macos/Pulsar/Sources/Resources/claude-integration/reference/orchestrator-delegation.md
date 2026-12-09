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
