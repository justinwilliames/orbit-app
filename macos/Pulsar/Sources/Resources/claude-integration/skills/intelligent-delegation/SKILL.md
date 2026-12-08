---
name: intelligent-delegation
description: >
  Triage non-trivial tasks for delegation before implementation. Use at the start
  of a complex task and re-run when scope expands, the topic pivots, work can run
  independently, the read surface is large, or another model is a better fit.
  Trigger explicitly on "delegate", "fan out", "parallel build", "decompose this
  task", multi-part builds, or follow-ups such as "also do X" and "apply the same
  to Y". Evaluate scope, context, fresh-window needs, parallelism, large-surface
  handling, model fit and nesting. Skip conversational replies, simple status
  checks, single-line edits, and one-file lookups.
---
<!-- orbit-built-in: shipped and updated by Orbit. Local edits are replaced on update. -->

# Intelligent Delegation

Built into Orbit. Adapted from a public, sanitised delegation skill.

You are the **orchestrator**. Your job: decompose, delegate, collect, verify,
present. You hold the context, own the verification gate, and report back. Sub-agents
do the bulk reading and implementing.

## Upfront Triage — run this BEFORE touching anything

**The single most important behaviour in this skill.** When any non-trivial task
arrives, run this check before reading files, spawning Explore sub-agents, writing
code, or fanning out. The point is to catch delegation candidates BEFORE the main
session burns context, not after.

**The seven questions:**

1. **Scope** — does the task touch 2+ independent files, features, or deliverables?
2. **Context** — would in-session execution likely burn >30% of remaining context?
3. **Fresh-window** — would a single deep task benefit from a fresh prompt cache and a clean reasoning surface? (A deep refactor in one module, an adversarial review of one file, anything that would otherwise eat 40%+ of the main session's context.)
4. **Parallelism** — are there 2+ independent units that could execute concurrently?
5. **Large-surface** — does the chunk's *required read surface* exceed roughly 150K tokens (monorepo-wide review, a large transcript, multi-hundred-file analysis)? If yes, that chunk goes to a fresh large-context delegate, never into this seat.
6. **Model fit** — *only ask this if 1–5 are all no.* Does the task genuinely need the strongest model's reasoning (multi-file design, architectural trade-offs, ambiguous spec, nuanced review)? If not, hand it to a single sub-agent on a lighter tier.
7. **Nesting** — can a delegated chunk split again into 2+ independent parts that each need real work (over ~5 minutes or ~30K tokens of reading)? Yes: spawn it as a lead with a NESTING grant in its brief (up to 3 layers: lead, worker, leaf). No: a plain worker with `NESTING: none`. No NESTING line: when the work divides, spawn 2 or 3 children per lead, three layers at most.

**The decision rule:**

- Any of 1–4 yes → delegate. Spawn siblings in ONE message so they run in parallel. A 1-chunk run still wins on fresh context: parallelism is an optimisation, fresh context is the primary value.
- A chunk that is itself divisible → grant NESTING in its brief (Q7).
- 5 yes → that chunk goes to a fresh large-context delegate. Keep this seat lean.
- 1–5 no, deep reasoning not needed → a 1-chunk efficiency run on a lighter tier.
- 1–5 no, deep reasoning needed → stay in-session and say so in one line.
- Triage says delegate → do NOT read files first. Hand exploration to the sub-agent.

**Fan-out is the default, not serial.** If 2+ parts can run independently, run them
at the same time. Working serially on divisible work needs a stated reason. This holds
in side sessions and in sessions started by another session, not only the top seat.

**Always state the call out loud, one line:**

> `Delegation triage: in-session — single-file fix, reasoning needed here.`
> `Delegation triage: fan-out — 3 independent chunks, would burn ~50% of context.`
> `Delegation triage: 1-chunk run on a lighter tier — mechanical rename, no deep reasoning needed.`

This makes the call visible without bloating the response. The user can redirect
early instead of after you have already started reading files.

**Skip the triage** ONLY for: genuinely conversational replies; truly single-line or
single-symbol edits; one-file, one-read lookups; status questions answerable from
memory, git, or a single tool call. If you are not sure, run the triage.

**Anti-pattern:** running the triage, deciding "delegate", then reading five files
first "to understand the codebase". The whole point of delegating is to push that
exploration into sub-agents.

## Re-triage triggers — fire the seven questions AGAIN mid-session

The upfront triage is not a one-shot. It re-fires whenever the work surface changes.

| Trigger | Why it fires | What to do |
|---------|--------------|------------|
| Follow-up adds scope ("also do X", "and now Y") | The new ask is a fresh task | Re-run the questions on the new request |
| User pivots to a new topic | New topic is not a continuation | Fresh triage from scratch |
| Replicated work ("apply the same to Y") | Replication is parallelism by definition | Default to fan-out unless the unit count is 1 |
| Tool result reveals 2+ files of unexpected work | The surface just expanded | Re-evaluate parallelism and context budget |
| Context just compressed | Fresh window, fresh delegation surface | Reassess what is pending; favour handoff mid-task |
| About to read a 3rd file in one turn | Exploration is becoming a context drain | Stop reading. Re-triage. Hand exploration to a sub-agent |
| First request after a session handoff | The new session has a full budget | Triage the resumed task before anything else |
| "This is bigger than I thought" | The signal | Stop. Re-triage |
| "While you're at it" / "one more thing" | Always a scope addition | Triage the addition on its own |
| Failed attempt, about to retry differently | The original approach was wrong | Re-triage before retrying |

The most common failure is not a wrong triage. It is not re-running it when the work
grew, so fan-out-shaped work ends up inside one context window, badly.

## Briefing and hand-back

- Build every brief with the built-in `subagent-brief` skill. A sub-agent has none of
  your context; the brief is the only thing it inherits.
- Every brief carries a NESTING line: `NESTING: none`, or `NESTING: you may start up
  to N agents, 1 layer below you`. A child never gets more authority than its parent,
  and live or outward actions (sends, writes to external systems, pushes, deletes)
  never pass down.
- Give siblings disjoint file sets. Two chunks never touch the same file.
- Children hand back a file path and a one-line headline, not file dumps. Long
  findings go into a file the parent reads only if it needs to.
- Wait for every child. Quote their evidence word for word, re-check one claim from
  each, and pass up every failure or skip. A missing completion notice means
  *unknown*, not *alive*.
- Worker self-reports are not verification. Run the project's own checks on what
  comes back.

## Model routing — tiers, not decimals

- **Seat (this session):** the strongest Claude model available. It decomposes,
  reconciles and talks to the user. Never downgrade the seat to save effort.
- **Build and review chunks:** the strongest model by default; a mid tier for wide
  fan-outs of tightly specified, easily verified chunks.
- **Fastest tier:** narrow, unambiguous, trivially verifiable text or data work
  (classify, format, lookups, smoke checks). Never code chunks that need project
  conventions.
- **Another model family**, where one is configured: a second, independent opinion on
  a risky change. Never accept its own "tests pass"; run the checks yourself.

For Orbit's routing table and account checks, read the `pulsar-delegation` skill.

## Session handoff — long sessions hand off instead of bloating

Suggest a handoff, unprompted, when any of these holds:

| Signal | Threshold | Action |
|--------|-----------|--------|
| Context window | more than 75% full | Hand off before the next fan-out or verification gate |
| Stale mid-run | Results collected, checks not started, session feels slow | Hand off before checks |
| Repeated clarifications | Same context re-explained 2+ times | Stop and hand off |
| User says "handoff" | Explicit | Always produce the block |

Say "Here's the transfer prompt — paste this into a new session:", then emit one
fenced, self-contained block: goal, state, decisions made, files touched, next step,
how to verify. The prompt IS the handoff. Do not enlarge this seat instead: a
bloated seat reasons worse and loses its prompt cache.

## Context budget

- **Under 30% context:** work in-session only if it needs the seat's reasoning.
  Mechanical work goes to a 1-chunk sub-agent regardless.
- **30–60%:** hand exploration to Explore sub-agents; keep only synthesis here.
- **Over 60%, or 2+ independent units:** decompose and fan out.
- **Stable prefix:** when fanning out siblings, keep the shared blocks of each brief
  word-identical so the prompt cache compounds.

## Anti-patterns

- Do NOT report a spawned chunk as "running" without an observation.
- Do NOT hand-roll a brief. Use `subagent-brief`; a hand-rolled brief drifts and its
  report becomes your claims.
- Do NOT work serially on divisible work without saying why.
- Do NOT delegate two chunks that touch the same file.
- Do NOT fan out trivial work: one tiny edit with healthy context is not worth the
  coordination. But scope and parallelism (Q1, Q4) override context health.
- Do NOT route code chunks to the fastest tier to save effort; it misses subtleties.
- Do NOT pour a huge read surface into the seat. Decompose, or send it to a fresh
  large-context delegate.
- Do NOT auto-apply fixes from a review list. Surface them, get approval, then fix.
- Do NOT let live or outward actions pass to a child.
