# Routing, handoff, context budget and anti-patterns

Reference for the `intelligent-delegation` skill (`SKILL.md` beside this folder). Read it when you pick a model tier, when context passes 60%, or before a large fan-out.
The core file wins if the two ever disagree.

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

For Orbit's routing table and account checks, read the `orbit-delegation` skill.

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
